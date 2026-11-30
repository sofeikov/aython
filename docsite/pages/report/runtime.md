<p class="lede">The assembly the frontend emits does almost nothing by itself: it boxes literals, moves pointers between stack slots, and calls helpers. Everything a Python program means, from <code>7 // -2</code> to the order a set prints in, is decided inside <code>runtime.s</code>, one hand-written file of [[ data.runtime.lines ]] lines. This chapter walks through it family by family, showing the instructions that make each result match CPython byte for byte, and the few places where it does not.</p>

## How the file is laid out

`runtime.s` exports [[ data.runtime.symbol_count ]] symbols with `.globl`. Generated code may call only those; everything else in the file is internal. The regions follow each other in this order, each opened by a banner comment:

| Region | Lines of runtime.s | Exported symbols | For example |
|---|---|---|---|
[% for f in data.runtime_tour.families %]
| [[ f.name ]] | [[ f.first ]]–[[ f.last ]] ([[ f.lines ]]) | [[ f.exported ]] | [% for s in f.sample %]`[[ s ]]`[% if not loop.last %], [% endif %][% endfor %] |
[% endfor %]

Every helper keeps the same three promises, and the rest of this chapter takes them for granted:

- **Arguments are borrowed, results are owned.** A helper never consumes the objects it is given. What it returns is a new reference the caller must release. [Objects in memory]([[ root ]]report/objects/) states this rule and the refcounts that follow from it.
- **The System V calling convention.** Arguments arrive in `rdi`, `rsi`, `rdx`, `rcx`; the result leaves in `rax`. A helper saves `rbx`, `rbp` and `r12` to `r15` before using them, and most open by pushing all six whether they need them or not, so every helper's frame looks the same. [x86-64 in fifteen minutes]([[ root ]]report/machine/) explains the convention. Six pushes after the return address leave `rsp` 8 bytes off a multiple of 16; that matters only for calls into libc, and `write_all`, the helper that calls `write`, subtracts 8 more first. That pad is right when `write_all` is itself called with an aligned stack; [the machine chapter]([[ root ]]report/machine/#stepping-through-a-call) shows the caller, `aython_print_newline`, that does not.
- **Failure never returns.** A helper that finds a bad operand jumps to an `abort_*` stub. With no `try` active the process prints one line to stderr and exits; inside a `try` the stub unwinds to the handler. [How that works](#exceptions-without-exception-objects) is near the end of this chapter.

## A typical helper: `int_add`

`a + b` in Python can mean integer addition, float addition, list, tuple or string concatenation, or a `TypeError`. The emitted code does not know which, because it does not track types. It calls `int_add` every time, and `int_add` decides by reading each operand's type pointer at offset 8:

```mermaid How int_add decides what a + b means, by the type pointers of its two operands.
flowchart TD
  start["int_add(rdi = a, rsi = b)"] --> fast{"both tags int or bool?"}
  fast -- yes --> add["add rax, [r12 + 16]"] --> ovf{"overflow flag?"}
  ovf -- no --> box["int_new(sum)"]
  ovf -- yes --> abortO["abort_overflow"]
  fast -- no --> flt{"either side a float?"}
  flt -- yes --> fadd["float_add"]
  flt -- no --> seq{"left is list, tuple or str?"}
  seq -- list --> lc["list_concat"]
  seq -- tuple --> tc["tuple_concat"]
  seq -- str --> sc["str_concat (right must be str)"]
  seq -- no --> abortT["abort_type"]
  class add,box accent
  class abortO,abortT bad
```

The integer case is tested first because loops such as `fib` and running sums spend nearly all their time there. A `bool` passes the same test: `True` and `False` carry 1 and 0 at offset 16, exactly where an int keeps its value, so `True + 1` needs no special case. The excerpt keeps the fast path and the addition itself:

[[ runtime("int_add", around="Fast path|^\.Ladd_lint|^\.Ladd_seq|^\.Ladd_compute|jo abort_overflow|call int_new", context=1) ]]

The `add` instruction sets the processor's overflow flag when the true sum does not fit in 64 signed bits, and `jo` ("jump if overflow") reads it. `sub` and `imul` set the same flag, so `int_sub` and `int_mul` end the same way. An aython int is a 64-bit value in a box, not CPython's arbitrary-precision integer: the decision table in `docs/core-design.md` records "Boxed i64, abort `OverflowError` on overflow. No bigint in MVP", because big integers would need an allocator and arithmetic of their own. `2 ** 63` is therefore an `OverflowError` here and a 19-digit number in CPython. The corpus pins that difference with `abort:OverflowError` programs, and [Where it differs from CPython]([[ root ]]report/limits/) lists it.

Boxing the result goes through `int_new`, which never allocates for small values. Ints from [[ data.runtime_tour.limits.small_first ]] to [[ data.runtime_tour.limits.small_last ]] are a table of immortal boxes in `.data`, the same range CPython caches:

[[ runtime("int_new") ]]

`lea rax, [rdi + 5]` turns the value into a table index, and `imul rax, rax, 24` multiplies by the box size. Everything outside the range takes a 24-byte block from the int free list, or from the arena when the list is empty.

## Floor division and modulo

C and the x86 `idiv` instruction divide by truncating toward zero: `-7 / 2` is `-3`, remainder `-1`. Python floors toward minus infinity: `-7 // 2` is `-4`, and `-7 % 2` is `1`, so that `a == (a // b) * b + a % b` holds and the remainder takes the divisor's sign. `int_floordiv` runs `idiv` and then repairs the result:

[[ runtime("int_floordiv", around="test rcx, rcx|INT64_MIN|idiv rcx|xor r8|dec rax", context=1) ]]

The repair needs one test. If the remainder is zero, truncating and flooring agree. Otherwise `xor r8, rcx` sets the sign flag exactly when the remainder and the divisor have different signs, and only then was the truncated quotient one too high. Two cases are handled before `idiv` because the instruction itself would fault on them: a zero divisor, and `INT64_MIN // -1`, whose true result does not fit in 64 bits.

`int_mod` uses the same sign test and, when the signs disagree, adds the divisor to the remainder:

[[ runtime("int_mod", around="test rcx, rcx|idiv rcx|xor r8|add rdx, rcx", context=1) ]]

The judge holds both helpers to CPython's output on `tests/mvp/pass_floor.py`:

[[ pyfile("tests/mvp/pass_floor.py") ]]

```text
[[ python_output("tests/mvp/pass_floor.py") ]]
```

::: warning One case the code does not guard
`int_mod` checks for a zero divisor but not for `INT64_MIN % -1`, the one other pair on which `idiv` faults. Reading the code, `a = -(2 ** 63)` followed by `a % -1` reaches `idiv rcx` with those operands. The processor then raises a divide error, which Linux delivers as the signal `SIGFPE`, so the process would be killed instead of printing CPython's `0`. `int_floordiv` has the guard; no corpus program exercises the `%` case.
:::

## Floats: boxes, promotion, and printing the shortest digits

A float is a 24-byte box like an int: refcount, a pointer to `type_float`, and the double's 64 bits at offset 16. `float_new` stores the bits exactly as it receives them, and a literal's bits are computed by the code generator with Python's own float parsing, so `0.1` in the source is the same double in aython as in CPython. Floats have their own free list and no small-value cache, because CPython caches none.

[[ runtime("float_new", around="^float_new:|free_float_head|alloc_raw|mov qword ptr \[rax\], 1|type_float|\[rax \+ 16\], rbx", context=0) ]]

Arithmetic with a float on either side goes through `num_arith_setup`, which converts both operands to doubles in `xmm0` and `xmm1`, and then one SSE instruction (`addsd`, `subsd`, `mulsd`, `divsd`). These are the IEEE-754 operations CPython's float type also uses, so the results agree to the bit. Overflow rounds to `inf` instead of aborting, and a zero divisor aborts `ZeroDivisionError`, both as in CPython. `/` always calls `float_div`. With two ints, converting each to a double first could round twice, so `float_div` hands them to `int_true_div_exact`, which computes the exact quotient with integer instructions and rounds it once, as CPython's `long_true_divide` does.

### Why printing a float is hard

The double nearest to `0.1` is 0.1000000000000000055511151231257827. Python prints `0.1` because it prints the **shortest** decimal string that reads back as the same double: no fewer digits would identify it, and more would be noise. Finding that string is a real algorithm. CPython uses David Gay's `dtoa.c`. aython ports Ryu, a later algorithm that needs only 64- and 128-bit integer arithmetic and two precomputed tables of powers of five, which suits hand-written assembly with no floating-point library:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.ryu_doc) ]]

Before Ryu runs, `print_float` sorts out the values that have no digits to find. It splits the 64 bits into sign, exponent field and mantissa with shifts and masks:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.print_float_classify) ]]

An exponent field of all ones means `inf` (mantissa zero) or `nan` (anything else; CPython prints `nan` without a sign, and so does this). An exponent and mantissa both zero means a zero, printed `0.0` or `-0.0`. Everything else, including the subnormals below 2<sup>−1022</sup>, goes to `ryu_d2d`, which returns the digits as an integer `M` and an exponent `e` with value = M × 10<sup>e</sup>.

### Fixed or scientific

`format_float` then lays the digits out the way CPython's `repr` does. Let `decpt` be where the decimal point falls: `e` plus the number of digits in `M`. CPython writes fixed notation when `decpt` is above [[ data.runtime_tour.float.sci_max_decpt ]] and at most [[ data.runtime_tour.float.fixed_max_decpt ]], and scientific notation otherwise, with at least two exponent digits. The two comparisons are these:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.format_float_choice) ]]

These are the float lines of `[[ data.runtime_tour.repr_program ]]`, with what CPython prints for them at build time. It is a `pass` program, so the judge requires aython's output to be the same bytes:

| Literal | Printed |
|---|---|
[% for x in data.runtime_tour.repr_examples.float %]
| `[[ x.expr ]]` | `[[ x.out ]]` |
[% endfor %]

`1e16` has one digit and `decpt` 17, one past the limit, so it prints as `1e+16`; `1000000000000000.0` has `decpt` 16 and stays fixed. JavaScript draws the same line at 21 digits instead, which is why the figure below shows both.

<figure class="widget">
<div data-widget="floatbits" data-value="1e16"></div>
<figcaption>A double three ways: its 64 bits, the box <code>float_new</code> fills, and the text <code>print_float</code> writes. Type any float literal or 64 bits in hex. The examples each land on a different rule: try <code>1e15</code> against <code>1e16</code>, <code>0.0001</code> against <code>1e-05</code>, and <code>5e-324</code>, the smallest subnormal.</figcaption>
</figure>

::: note Where the figure gets its digits
The figure does not run a copy of `ryu_d2d`. It takes the digits from the browser's `Number.prototype.toExponential()`, which the JavaScript standard defines as the shortest digit string that reads back as the same double, the same contract Ryu meets. The layout rules (`decpt`, the two thresholds, the exponent spelling) follow `format_float` and come from `runtime.s` at build time. Checked against CPython's `repr()` on several hundred thousand doubles (random bit patterns, every power of ten, the subnormal range), the figure's output disagreed nowhere. One thing it cannot know from JavaScript is a NaN's payload; for `1e400 - 1e400` it shows `0xfff8000000000000`, the NaN that `subsd` produces from two infinities on x86-64.
:::

### Hashing floats

A float used as a dict key or set member is hashed by `obj_hash_float`, a port of CPython's `_Py_HashDouble`:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.obj_hash_float_doc) ]]

Because an integral float hashes like the int it equals, `{1: "a"}[1.0]` finds its key, as in CPython. That holds only for magnitudes below 2<sup>61</sup> − 1. `obj_hash_float` reduces modulo 2<sup>61</sup> − 1, as CPython does for floats and ints alike, but the int case of `obj_hash` (below) returns the value unreduced. Reading the two, `{2**61: 1}[2.0**61]` hashes the float to 1 and the int to 2<sup>61</sup>, misses, and aborts `KeyError`, where CPython prints `1`. The NaN case is where the comment's argument is narrower than it sounds. For lookups it holds. For iteration order it does not: CPython 3.14 hashes each NaN by its address, and a set's print order depends on its members' hashes. aython puts every NaN in the bucket for hash 0, so a set holding NaNs and other numbers prints the NaNs where CPython would not, and CPython's own order changes with where its objects happen to sit in memory. No corpus program depends on it.

## Strings

A str is a 32-byte header (refcount, type, length, data pointer) and a separate buffer holding exactly `len` bytes, with no terminating zero. The frontend refuses any literal that is not ASCII, and at run time `read_file` and `argv()` abort `ValueError` on any byte of 128 or more, while `chr` refuses any code above 127. So a byte is always a character, `len` is the byte count, and `s[i]` is one load.

[[ runtime("str_new", around="^# |^str_new:|call alloc_raw|rep movsb|call str_from_buf|^str_from_buf:|mov \[rax \+ (16|24)\]", context=0) ]]

`str_new` copies bytes into a fresh buffer and wraps it; `str_from_buf` wraps a buffer that is already filled. Concatenation sizes the new buffer exactly and copies both operands with `rep movsb`, the x86 string-copy instruction that moves `rcx` bytes from `[rsi]` to `[rdi]`:

[[ runtime("str_concat", around="add r13|jo abort_overflow|call alloc_raw|rep movsb|call str_from_buf", context=0) ]]

`str_repeat` multiplies the length by the count with `imul` and aborts `OverflowError` if that overflows, before allocating; a count of zero or less gives an empty string. Every result is a new object, including a one-character `s[i]`. Old buffers are never freed. The headers return to a free list when their refcount reaches zero, but a byte buffer has no size class to go back to, so it leaks by design, as list and dict buffers do. A program has [[ data.runtime_tour.limits.arena_mib ]] MiB of arena before `MemoryError`.

Strings compare by unsigned bytes, which for ASCII is the same order as CPython's comparison by code point.

### The repr of a string

Inside a container, and under `repr()`, a string is printed with quotes. CPython's choice of quote has a rule, and both `print_quoted` (for printing) and `repr_quoted_new` (for `repr()`, which must build a str) apply it:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.print_quoted_doc) ]]

The string lines of `[[ data.runtime_tour.repr_program ]]` and what CPython prints for each:

| Literal in the source | Printed by `print(repr(...))` |
|---|---|
[% for x in data.runtime_tour.repr_examples.str %]
| `[[ x.expr ]]` | `[[ x.out ]]` |
[% endfor %]

## Printing

`print(a, b)` compiles to one `aython_print_obj` per argument, `aython_print_space` between them and `aython_print_newline` at the end. Each writes straight to file descriptor 1 through `write_all`, a loop around libc's `write` that retries until every byte is out. Nothing is buffered, so output and an abort message can never be reordered, and the process can leave through `_exit` without flushing anything.

`aython_print_obj` is `str()` and `print_repr` is `repr()`. They differ in one place: a str at the top level prints bare, while a str inside a container prints quoted. Both dispatch the same way, singletons by address first and then the type pointer:

[[ runtime("aython_print_obj", around="^aython_print_obj:|lea rcx, \[rip \+ (aython|type)_|je po_|jmp abort_type", context=0) ]]

`None`, `True` and `False` are recognised by their addresses before any tag is read. They are the only objects of their types a program can hold, so the dispatch has no case for the `type_bool` or `type_none` tags at all; a bool's payload, 1 or 0, is never read here, which is how `True` prints as `True` and not `1`. An int is written by `print_int_value`, which divides by 10 into a buffer from the right. `-9223372036854775808` is the one value whose negation does not fit in 64 bits, so it is written from a fixed string:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.print_int_value) ]]

A dict prints its dense entries front to back, in insertion order; a set prints its table slots in order, and an empty set prints `set()`, never `{}`. Nesting deeper than [[ data.runtime_tour.limits.print_depth ]] levels aborts `RecursionError` instead of overflowing the native stack.

::: warning Printing a list that contains itself
`repr()` keeps a stack of up to [[ data.runtime_tour.limits.repr_seen ]] containers on the current path and prints CPython's `[...]` when it meets one again. `print()` has no such stack, only the depth limit, so it aborts. The corpus pins the difference:

[[ pyfile("tests/mvp/abort_recursion_print.py") ]]

CPython prints `[1, [...]]`; aython aborts `RecursionError`. `print(repr(a))` prints the same as CPython.
:::

## Lists and tuples

A list is a 40-byte header and a separate array of pointers. `list_new` starts it at [[ data.runtime_tour.list.initial_cap ]] slots, and `list_append` doubles the array when it is full:

[[ runtime("list_append", around="cmp r13, r14|shl r15, 1|call alloc_raw|rep movsq|leaks by design|call aython_incref|inc qword", context=0) ]]

When `len` reaches `cap`, the new capacity is `cap` shifted left by one, a new array is taken from the arena, the `len` pointers are copied with `rep movsq` (eight bytes at a time), and the old array is abandoned. Doubling makes appending cost a constant amount per element on average: the copies after n appends add up to fewer than 2n pointers. CPython over-allocates by about an eighth instead, to waste less memory; the growth pattern is invisible to a program, so the simpler rule costs nothing in correctness. The appended item is increfed because the list now holds a reference of its own.

`list_concat` and `list_repeat` size their result exactly (`cap == len`), except that an empty result comes from `list_new`, so `append` always finds a capacity of at least one to double.

A tuple uses the same 40-byte header and the same free list. It is built with `tuple_new` and `tuple_append` while its display is evaluated, and nothing can change it afterwards: `obj_setitem` aborts `TypeError` on a tuple. Every empty tuple is one immortal object in `.data`, `empty_tuple`, so `() is ()` is `True`, as in CPython.

## Dicts

A dict is a 48-byte header and two buffers:

| Offset | Field | Holds |
|---|---|---|
| +16 | `len` | live entries |
| +24 | `cap` | slots in each buffer, a power of two, [[ data.runtime_tour.dict.initial_cap ]] at first |
| +32 | `indices` | `cap` 8-byte slots: 0 for empty, otherwise the number of an entry plus one |
| +40 | `entries` | `cap` 24-byte slots of (hash, key, value), dense, in insertion order |

This is the layout CPython has used since 3.6, the "compact dict". A lookup hashes the key, uses the hash to pick a slot in `indices`, and follows the number it finds there to an entry. Iteration and printing ignore `indices` altogether and walk `entries` from the front, so they see keys in the order they were inserted, which is what the Python language has guaranteed since 3.7.

### The hash function

`obj_hash` dispatches on the type:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.obj_hash) ]]

Ints hash to themselves and bools to 0 and 1. CPython first reduces an int modulo 2<sup>61</sup> − 1, so the two agree for every int of magnitude below that, about 2.3 × 10<sup>18</sup>, and differ above it. `-1` becomes `-2` because CPython reserves `-1` to mean "error" in its C API; copying that keeps the hashes of ordinary ints equal to CPython's, which matters for sets below. `None` hashes to the constant CPython 3.14 gives it ([[ data.runtime_tour.dict.none_hash ]]). Tuples combine their elements' hashes with the xxHash-based scheme of CPython's `tuple_hash`, and floats use `obj_hash_float` from above. Lists, dicts and sets abort `TypeError`, because they are mutable.

Strings are the exception. CPython hashes them with SipHash and a key chosen at random when the process starts, so that an attacker cannot pick strings that collide. aython uses 64-bit FNV-1a, which xors in a byte and multiplies by a prime, byte after byte:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.obj_hash_str) ]]

For dicts the choice is invisible: their order is insertion order whatever the hashes are. For sets of strings it is not, but there CPython disagrees with itself from one run to the next, so there is no fixed output to match. The corpus keeps order-dependent output of string sets out of its programs for that reason (`docs/core-design.md`, Program contract).

### Lookup, insert, grow

The probe is linear: start at bucket `hash & (cap - 1)` and step forward one bucket at a time, wrapping at the end, until the slot is empty (a miss) or holds an entry with the same key. The pointer comparison comes first, because the same object is always equal to itself and small ints and singletons are shared; then the stored hash; only then a call to `obj_eq`:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.dict_lookup_probe) ]]

`d[k] = v` is `obj_setitem`. Its dict path grows the table first if it is full, then looks the key up; a hit replaces the value in place, which keeps the key's position in the order, and a miss appends a new entry:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.dict_setitem) ]]

`dict_grow` doubles `cap`, takes two new buffers from the arena, and re-inserts every entry in order with the same linear probe. CPython's dict probes differently: it mixes the higher bits of the hash into each step (`perturb`) and grows when two thirds of the table is used. Neither choice can change what a dict prints, because printing does not look at `indices`. Linear probing is the simplest rule that finds every key, so it is the one used here.

### Delete

`del d[k]` and `d.pop(k)` go to `dict_remove_at`:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.dict_remove_at) ]]

Removing an entry would leave a gap in a probe chain, and a later lookup that reaches the gap would stop too early. CPython solves this by leaving a marker (a "dummy") in the index and a hole in the entries until the next resize. aython closes the gap in `entries` by moving the later entries down one, and then clears `indices` and rebuilds it from scratch, so there are never any markers:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.dict_remove_rebuild) ]]

That makes a deletion cost time in proportion to the size of the dict instead of a constant, and it keeps every probe loop simple. The order is the same as CPython's either way: the remaining keys keep their relative order, and a deleted key inserted again goes to the end.

<figure class="widget">
<div data-widget="dict"></div>
<figcaption>An aython dict, following <code>obj_setitem</code>, <code>dict_lookup</code>, <code>dict_grow</code> and <code>dict_remove_at</code> as written in <code>runtime.s</code>, with the same hash for every key. Insert keys, delete them, look them up. "Collide" fills one home bucket; "Fill to 8" builds a full table, and a lookup of a missing key then shows the problem described below.</figcaption>
</figure>

::: warning A full table and a missing key
The dict grows only when an insert finds `len == cap`. So after eight insertions into a fresh dict, all eight index slots are occupied and the table has not grown yet. A lookup of a key that is not there then probes every slot, finds neither the key nor an empty slot, and wraps around: `dict_lookup` has no other way out of its loop. Reading the code, this program would never finish its second line:

```python
d = {0: 0, 1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 7}
print(8 in d)
```

`d.get(8)`, `d[8]`, `d.pop(8)` and `del d[8]` loop the same way. So does `d.setdefault(8, 0)`, because `dict_setdefault` looks the key up before it checks whether to grow, and so does `d == e` when `e` is another 8-key dict with a key `d` lacks, because `obj_eq` looks each of `d`'s keys up in `e`. Any dict that holds exactly 16, 32, 64... keys is in the same state. CPython grows well before its table is full. No corpus program performs a missing lookup on a full table, which is why the judge has not seen it; `d[k] = v`, which grows before it looks, and any lookup of a key that is present, are unaffected.
:::

`for k in d` reads `entries` by position with `dict_key_at`. The generated loop compares the dict's length with its length at the start on every pass and aborts `RuntimeError` when they differ, which is what CPython raises for a dict resized during iteration (`tests/mvp/err_dict_resize.py`).

## Sets

Sets are where hash order becomes visible. CPython prints and iterates a set in the order of its hash table's slots, not in insertion order: `print({3, 1, 2})` prints `{1, 2, 3}`. To print the same thing, aython has to put every element into the same slot CPython would, which means the same hashes, the same table size, the same probe sequence, the same handling of deleted slots and the same growth rule. The set helpers are therefore a transliteration of CPython 3.14's `setobject.c`, and the dict's simpler probe is not reused. The comment that opens the region says so:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.set_doc) ]]

A set's 56-byte header holds `used` (live members), `fill` (slots ever taken, deleted ones included), `mask` (slots minus one) and a table of 16-byte (hash, key) entries. A probe reads up to [[ data.runtime_tour.set.linear_probes + 1 ]] consecutive slots, which are cheap to read because they sit next to each other in memory, and then jumps:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.set_lookup_outer) ]]

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.set_lookup_jump) ]]

The jump is `i = (i * 5 + 1 + perturb) & mask`, with `perturb` starting as the full hash and shifted right by [[ data.runtime_tour.set.perturb_shift ]] bits at every jump. On its own, `i * 5 + 1` modulo a power of two visits every slot; adding `perturb` brings in the hash's high bits, which `hash & mask` ignored, so keys that agree in their low bits soon part ways.

A removed member leaves `set_dummy` in its slot, with hash −1. Probes pass over a dummy, because something may have been placed beyond it; an insert reuses the last dummy it passed. A table grows when an insert into an empty slot makes `fill × [[ data.runtime_tour.set.fill_factor ]] ≥ mask × [[ data.runtime_tour.set.mask_factor ]]`, to the smallest power of two above four times `used` (twice `used` above [[ data.runtime_tour.set.double_past ]] members), and the rebuild drops every dummy:

[[ asmfile("runtime.s", lines=data.runtime_tour.spans.set_add_grow) ]]

The corpus program `tests/mvp/pass_set_basic.py` adds, removes and iterates; aython must print what CPython prints:

[[ pyfile("tests/mvp/pass_set_basic.py") ]]

```text
[[ python_output("tests/mvp/pass_set_basic.py") ]]
```

For bools, `None`, floats, ints of magnitude below 2<sup>61</sup> − 1, and tuples of them, the hashes equal CPython's, so the orders match. Above that the int hashes differ. Reading the code, `print({2**61 + 2, 3})` puts `2**61 + 2` in slot 2 and `3` in slot 3, so it prints `{2305843009213693954, 3}`; CPython hashes `2**61 + 2` to 3, moves the colliding `3` to slot 0, and prints `{3, 2305843009213693954}`. For strings they do not, as the dict section explained, and for NaNs see [Hashing floats](#hashing-floats).

## Exceptions without exception objects

aython has no exception objects. An exception is a small integer, its **kind**, read from these stubs and messages at build time:

| Kind | Exception | Stub | stderr when nothing catches it |
|---|---|---|---|
[% for k in data.runtime_tour.kinds %]
| [[ k.id ]] | `[[ k.name ]]` | `[[ k.stub ]]` | `[[ k.message ]]` |
[% endfor %]

Every helper that fails jumps to its stub, which loads the kind into `eax` and jumps to `exc_check`. `raise KeyError("m")` in a program calls `exc_raise` with the kind in `rdi`, which does the same; the message `"m"` is never stored anywhere.

### The handler stack

Entering a `try` calls `exc_push` with the handler's address. It records three things in parallel arrays: the frame base `rbp` of the function that contains the `try`, its stack pointer `rsp` as it was before the call, and the handler address. Up to [[ data.runtime_tour.limits.try_depth ]] `try` blocks can be active at once.

[[ runtime("exc_push") ]]

`exc_check` is the other half. With no handler active it prints the kind's message and exits with status [[ data.runtime_tour.limits.abort_status ]]. Otherwise it pops the top record, puts back `rbp` and `rsp`, and jumps:

[[ stepper(
  code=runtime_text("exc_check"),
  title="exc_check, unwinding a ZeroDivisionError",
  state_title="Machine state",
  steps=[
    {"label": "enter", "note": "A function `f` called inside a `try` in `main_main` computed `1 // 0`. `int_floordiv` found the zero divisor and jumped to `abort_zero`, which set `eax = 6` and jumped here. `rsp` and `rbp` still belong to `int_floordiv`'s frame, three calls deep.", "lines": [1], "state": {"rax": "6", "exc_depth": "1", "rbp": "int_floordiv's frame", "rsp": "inside int_floordiv", "exc_kind": "(old)"}},
    {"note": "One handler is active, so this is not the uncaught path. With `exc_depth` 0 the jump would go to `exc_abort_uncaught`, which writes `aython: ZeroDivisionError` and exits.", "lines": [2, 3], "state": {"rax": "6", "exc_depth": "1", "rbp": "int_floordiv's frame", "rsp": "inside int_floordiv", "exc_kind": "(old)"}},
    {"note": "The kind is stored where the handler's dispatch code will read it.", "lines": [4], "state": {"rax": "6", "exc_depth": "1", "rbp": "int_floordiv's frame", "rsp": "inside int_floordiv", "exc_kind": "6"}},
    {"note": "Printing, equality and `repr()` keep depth counters for their recursion guards. The frames that were counting are about to disappear, so the counters go back to zero; otherwise a later print could abort for nesting that no longer exists.", "lines": [5, 6, 7], "state": {"rax": "6", "exc_depth": "1", "rbp": "int_floordiv's frame", "rsp": "inside int_floordiv", "exc_kind": "6"}},
    {"note": "The top record is popped before it is used, so if the handler itself fails, the next `exc_check` sees the next handler out and cannot loop.", "lines": [8, 9, 10], "state": {"rax": "6", "exc_depth": "0", "rbp": "int_floordiv's frame", "rsp": "inside int_floordiv", "exc_kind": "6"}},
    {"note": "`rbp` becomes the frame base `exc_push` saved: `main_main`'s. Its local slots are addressed from `rbp`, so the handler can read them again.", "lines": [11, 12], "state": {"rax": "6", "exc_depth": "0", "rbp": "main_main's frame", "rsp": "inside int_floordiv", "exc_kind": "6"}},
    {"note": "`rsp` goes back to its value at the `try`. The frames of `f` and `int_floordiv`, and everything they pushed, are below the stack pointer now: discarded in one instruction, with nothing run on the way out.", "lines": [13, 14], "state": {"rax": "6", "exc_depth": "0", "rbp": "main_main's frame", "rsp": "main_main at the try", "exc_kind": "6"}},
    {"label": "handler", "note": "An indirect jump to the handler's label in `main_main`. The generated code there compares `exc_kind` with each `except` clause's kind and either runs that clause or jumps to `exc_propagate`, which re-enters `exc_check` for the next handler out.", "lines": [15, 16, 17], "state": {"rax": "6", "exc_depth": "0", "rbp": "main_main's frame", "rsp": "main_main at the try", "exc_kind": "6"}},
  ]) ]]

On the generated side, a `try` is an `exc_push` before the body, an `exc_pop` after it when it finished normally, and a handler label that dispatches on the kind. From `tests/mvp/pass_try_basic.py`, whose first `try` catches `ZeroDivisionError`:

[[ emit("tests/mvp/pass_try_basic.py", label="main_main", around="\.Ltry_handler_1\b|\.Ltry_end_1\b|\.Ltry_h1_0\b|cmp rax, 6", context=1) ]]

```mermaid What happens between a failing helper and the matching except clause.
sequenceDiagram
  participant M as main_main
  participant F as f()
  participant H as int_floordiv
  participant R as exc_check
  M->>R: exc_push(handler): save rbp, rsp, handler
  M->>F: call f
  F->>H: call int_floordiv(1, 0)
  H->>R: jmp abort_zero (eax = 6), jmp exc_check
  R->>M: restore rbp and rsp, jmp handler
  M->>M: exc_kind == 6? run the except body
  Note over M: the frames of f and int_floordiv are gone, and nothing in them was released
```

This design is cheap: a `try` costs one call on entry and one on exit, and a raise costs a few loads. What it gives up is cleanup. The frames between the failure and the handler are dropped without running anything, so references held by temporaries in them are never released. The runtime's comment calls this a leak by design: the frame is discarded whole, so nothing is freed twice, and nothing is freed at all. CPython would decref every frame's locals on the way out.

`exit(n)` does not go through this at all. `aython_exit` masks the status to its low byte ([[ data.runtime_tour.limits.exit_mask ]]) and calls `_exit`, so no handler runs. That matches `except Exception`, which never catches `SystemExit` in CPython, and differs from a bare `except:`, which would.

## Files and argv

The program's own I/O builtins are thin layers over libc:

- `read_file(path)` (`file_read_all`) opens the path read-only, reads it in chunks of [[ data.runtime_tour.limits.read_chunk ]] bytes into a buffer that doubles as needed, and aborts `ValueError` on any byte that is not ASCII.
- `write_file(path, s)` and `append_file(path, s)` open with `O_TRUNC` or `O_APPEND` and mode `0666`, like CPython's `open(path, "w")` and `open(path, "a")`, write through `write_all`, and return the byte count.
- A path is copied to a zero-terminated scratch buffer first, because aython strings have no terminator and libc's `open` needs one. Any failure to open aborts `FileNotFoundError`, whatever the cause, because there is no `OSError` kind.
- `argv()` (`argv_list`) builds a list of strs from the `argc` and `argv` that the C runtime passes to `main` in `rdi` and `rsi`. `main_main` takes no arguments, so `arena_init` saves both in globals for `argv_list` to read later:

[[ runtime("arena_init") ]]

The same call maps the [[ data.runtime_tour.limits.arena_mib ]] MiB arena every allocation comes from. `main` then calls `main_main`, the generated program, and returns 0.

## Where it differs from CPython

Everything above matches CPython except the following. [Where it differs from CPython]([[ root ]]report/limits/) has the full list across the project.

| Behaviour | aython | CPython | Seen in the corpus |
|---|---|---|---|
| Int overflow | Aborts `OverflowError` past 64 bits | Grows the integer | `abort:OverflowError` programs |
| Error output | One line, `aython: <Kind>`, exit status [[ data.runtime_tour.limits.abort_status ]]; the message argument is dropped | A traceback and the message | The judge compares only the kind |
| `print` of a self-containing container | Aborts `RecursionError` | Prints `[...]` | `abort_recursion_print.py` |
| Order of a set of strings | Fixed, from FNV-1a | Changes from run to run | Kept out of the corpus |
| Hash of an int of magnitude 2<sup>61</sup> − 1 or more | The value itself, from reading `obj_hash` | The value modulo 2<sup>61</sup> − 1 | Not exercised: set order and float-key lookups differ |
| Order of a set with NaN members | NaNs sit in the bucket for hash 0 | NaNs sit by address | Not exercised |
| `exit()` inside a bare `except:` | Exits | Caught | Documented in `docs/core-design.md` |
| An `open` that fails for a reason other than a missing file | `FileNotFoundError` | The specific `OSError` subclass | Not exercised (`err_io_missing.py` covers the missing file, where both agree) |
| Missing key in a dict of exactly 8, 16, 32... keys | Never returns, from reading `dict_lookup` | `False` or `KeyError` | Not exercised |
| `INT64_MIN % -1` | Killed by `SIGFPE`, from reading `int_mod` | `0` | Not exercised |

## Where this lives

| Concept | File | Symbol |
|---|---|---|
| Type tags, singletons, small-int cache | [runtime.s](repo:runtime.s) | `type_int`, `aython_none`, `small_ints`, `empty_tuple` |
| Int arithmetic and operator dispatch | [runtime.s](repo:runtime.s) | `int_add`, `int_sub`, `int_mul`, `int_new` |
| Floor division and modulo | [runtime.s](repo:runtime.s) | `int_floordiv`, `int_mod` |
| Float boxes and arithmetic | [runtime.s](repo:runtime.s) | `float_new`, `num_arith_setup`, `float_add`, `int_true_div_exact` |
| Shortest float printing | [runtime.s](repo:runtime.s) | `print_float`, `ryu_d2d`, `format_float`, `DOUBLE_POW5_SPLIT` |
| Strings | [runtime.s](repo:runtime.s) | `str_new`, `str_from_buf`, `str_concat`, `str_repeat`, `str_compare` |
| Printing and `repr()` | [runtime.s](repo:runtime.s) | `aython_print_obj`, `print_repr`, `print_int_value`, `print_quoted`, `repr_of` |
| Lists and tuples | [runtime.s](repo:runtime.s) | `list_new`, `list_append`, `list_concat`, `tuple_new`, `tuple_append` |
| Hashing | [runtime.s](repo:runtime.s) | `obj_hash`, `obj_hash_str`, `obj_hash_tuple`, `obj_hash_float` |
| Dicts | [runtime.s](repo:runtime.s) | `dict_new`, `dict_lookup`, `obj_setitem`, `dict_grow`, `dict_insert_fresh`, `dict_remove_at`, `dict_key_at` |
| Sets | [runtime.s](repo:runtime.s) | `set_new`, `set_lookup`, `set_add_entry`, `set_table_resize`, `set_dummy` |
| Exceptions | [runtime.s](repo:runtime.s) | `abort_*`, `exc_push`, `exc_pop`, `exc_raise`, `exc_check`, `exc_propagate` |
| Files, argv, exit, entry | [runtime.s](repo:runtime.s) | `file_read_all`, `file_write_all`, `file_append_all`, `argv_list`, `aython_exit`, `arena_init`, `main` |
| The decisions (i64 ints, abort format) | [docs/core-design.md](repo:docs/core-design.md) | Decisions made in review |
| This chapter's numbers and cut points | [docsite/figures/runtime_tour.py](repo:docsite/figures/runtime_tour.py) | `collect` |
| The two figures | [docsite/static/widgets/dict.js](repo:docsite/static/widgets/dict.js), [floatbits.js](repo:docsite/static/widgets/floatbits.js) | `setItem`, `lookup`, `delItem`; `reprBits` |

## Check yourself

[[ quiz([
  {"q": "For `-7 // 2`, `idiv` leaves quotient `-3` and remainder `-1` in `rax` and `rdx`. What does `int_floordiv` box?",
   "choices": ["`-3`: the remainder's sign does not matter", "`-4`: the remainder is nonzero and its sign differs from the divisor's", "`-3`, then `int_mod` corrects it"],
   "answer": 1,
   "explain": "`xor r8, rcx` of remainder `-1` and divisor `2` is negative, so `jns` does not jump and `dec rax` turns `-3` into `-4`, the floor of -3.5."},
  {"q": "A fresh dict has had the keys 0 to 7 inserted. Which of these never returns in `runtime.s`?",
   "choices": ["`d[8] = 0`", "`8 in d`", "`d[3]`", "`len(d)`"],
   "answer": 1,
   "explain": "All eight index slots are taken. `d[8] = 0` grows the table first because `len == cap`; `d[3]` finds its key. `8 in d` probes every slot, never meets an empty one, and `dict_lookup` has no other exit."},
  {"q": "Which of these does aython print in scientific notation?",
   "choices": ["`1000000000000000.0`", "`0.0001`", "`1e16`", "`123.456`"],
   "answer": 2,
   "explain": "`1e16` has the single digit 1 and `decpt` 17, above the limit of 16, so `format_float` writes `1e+16`. `1e15` has `decpt` 16 and `0.0001` has `decpt` -3, both inside the fixed range."},
  {"q": "Why do sets copy CPython's perturbed probe while dicts use plain linear probing?",
   "choices": ["Linear probing is faster for sets", "A set prints in table order, so its slots must be CPython's; a dict prints in insertion order whatever its probe does", "Dicts cannot have collisions"],
   "answer": 1,
   "explain": "Dict iteration walks the dense `entries` array, which is in insertion order on both sides. Set iteration walks the table, so every element must land in the slot CPython would put it in."},
  {"q": "A `try` in `main_main` calls `f()`, and `f` fails while it owns a temporary list. What happens to that list when `exc_check` unwinds?",
   "choices": ["`exc_check` decrefs it", "The handler frees it", "Nothing: `rsp` jumps past `f`'s frame, and the list is never released"],
   "answer": 2,
   "explain": "Unwinding restores `rbp` and `rsp` and jumps. No code runs for the abandoned frames, so their references leak, by design; nothing can be freed twice either."},
]) ]]

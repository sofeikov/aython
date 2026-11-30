<p class="lede">An aython program never handles a bare number. Every value, even <code>7</code> or <code>True</code>, is a pointer to a block of memory that starts with a reference count and a type tag, exactly the shape CPython gives its objects. This chapter lays those blocks out byte by byte, shows where they come from and how they are recycled, and states the one ownership rule that every runtime helper and every line of generated code obeys. The rest of the report assumes all of it.</p>

The model is a decision recorded in the review table of `docs/core-design.md`: "Boxed `PyObject` + refcount (not fixnums), to learn the real Python model". The rejected alternative, common in fast language implementations, stores small integers directly inside the pointer word and tells them apart by a spare bit. It is faster and it hides the very thing this project exists to show: what an object is in memory, and who is responsible for freeing it.

## The header

Every object starts with the same two 8-byte words:

| Offset | Field | Meaning |
|---|---|---|
| +0 | `refcnt` | How many references to this object exist: slots in frames, elements of containers, temporaries. At zero the object is freed. A huge sentinel value marks an object that is never counted |
| +8 | `type` | The address of the object's **type tag** in `.data`; it is what every type test compares |
| +16 onwards | the payload | The value itself, or a length and a pointer to a separate buffer |

Because the header is uniform, the helpers that only need the header work on any object: `aython_incref` and `aython_decref` touch `+0`, and every type test loads `+8`. The payload layouts are the ones the comment at the top of `runtime.s` draws ("draw this on paper"), and sets, which that comment leaves out, are drawn in `docs/core-design.md`. This table is read from those two comments at build time:

| Type | Bytes | +16 | +24 | +32 | +40 | +48 |
|---|---|---|---|---|---|---|
[% for l in data.objects.layouts %]
| `[[ l.name ]]` | [[ l.size ]] |[% for off in [16, 24, 32, 40, 48] %][% set names = l.fields | selectattr("offset", "equalto", off) | map(attribute="name") | list %] [% if names %]`[[ names[0] ]]`[% else %]–[% endif %] |[% endfor %]

[% endfor %]

Three families are visible in it:

- **The value is in the header.** An `int` holds a signed 64-bit value at `+16`; a `float` holds the 64 bits of an IEEE-754 double there. `None`, `True` and `False` use the int shape too, with payload 0, 1 and 0, which is why arithmetic accepts a bool wherever it accepts an int: the arithmetic helpers let both tags through (`check_intlike_rbx`) and read `+16` either way.
- **The header points to a buffer.** A `str` has its length at `+16` and a pointer to its bytes at `+24`. A `list` or `tuple` has length, capacity and a pointer to an array of object pointers. A `dict` has two buffers, an index table and a dense array of entries. A `set` has one table of hash-and-key pairs. The buffer lives elsewhere in the arena, so a container's header never moves when it grows; only its buffer pointers change (`+32` for a list, `+32` and `+40` for a dict, `+40` for a set).
- **The payload is plain numbers.** A `range` stores its length, start, step and stop as raw 64-bit integers, not as pointers to int objects, so a range costs one 48-byte header however long it is; only the values a loop actually takes out of it are boxed.

Every sized type keeps its length at `+16`, so `len()` is one load whatever the container is, once the type test has passed:

[[ runtime("obj_len", around="^obj_len_have:", context=3) ]]

### Drawing it

The figure compiles `v = <value>` with the real frontend and code generator, replays the emitted code against the runtime's allocation rules, and draws every block `v` leads to. Arena addresses are the ones a fresh arena gives, because nothing else has been allocated yet.

<figure class="widget">
<div data-widget="layout" data-example="list"></div>
<figcaption>The memory behind one value. Pick a value and follow the pointers: a list's header points to an 8-slot item buffer, whose first slot points to the int 1000 and whose second points into the small-int cache in <code>.data</code>. Try <code>dict</code> to see the index buckets and the dense entry array, and <code>str</code> to see a 32-byte header that starts at an address that is not a multiple of 8.</figcaption>
</figure>

## Type tags

The `type` field is not a number aython picks per type. It is the address of a label in `.data`, one per type, each holding an 8-byte constant:

[[ runtime("type_int") ]]

Only the address matters. Every type test in the runtime and in generated code loads the tag's address with `lea` and compares pointers, and nothing ever reads the eight bytes at the address. Here is the start of `obj_len`'s dispatch:

[[ runtime("obj_len", around="type_list\]|type_str\]", context=1) ]]

The constants are there for a person reading a memory dump: each spells its type's name. They also show little-endian byte order at work. The assembler stores the least significant byte first, so a literal that reads `int` in hexadecimal appears backwards in memory, and two tags were written the other way round, so that memory spells the name:

| Tag | `.quad` in runtime.s | The literal, read as text | The 8 bytes in memory, lowest address first |
|---|---|---|---|
[% for t in data.objects.tags %]
| `type_[[ t.name ]]` | `[[ t.hex ]]` | `[[ t.literal ]]` | `[[ t.memory ]]` ([[ t.bytes | join(" ") ]]) |
[% endfor %]

(A middle dot is a zero byte.) Since the content is never read, the inconsistency is harmless, and the tags could hold anything; what they must not do is share an address. Even `set_dummy`, the tombstone a set leaves in a deleted slot, borrows `type_none` as its tag only because something must be there: sets recognise it by its own address.

## Immortal objects

Some objects are referenced from everywhere and must never be freed: `None`, `True`, `False`, the empty tuple, and the small integers. They are written into `.data` by the assembler, fully formed, with a reference count no real count can reach:

[[ runtime("aython_none") ]]

The sentinel is `[[ data.objects.sentinel.hex ]]`, 2<sup>[[ data.objects.sentinel.power ]]</sup>. `aython_incref` and `aython_decref` begin by comparing the count with it, unsigned, and return at once if it is at least that large, so an immortal object's count never changes and its header is never written:

[[ runtime("aython_incref") ]]

The same test opens `aython_decref`, followed by the ordinary path: subtract one, and stop unless the count reached zero.

[[ runtime("aython_decref", around="SENTINEL|jae decref_ret|dec qword|jnz decref_ret", context=0) ]]

The **small-int cache** applies the same trick to integers. `small_ints` is a table of [[ data.objects.small_ints.count ]] ready-made int objects for the values [[ data.objects.small_ints.lo ]] to [[ data.objects.small_ints.hi ]], [[ "{:,}".format(data.objects.small_ints.bytes) ]] bytes in all, generated by a `.rept` loop in the assembler. `int_new` checks the range first and returns the cached object's address without touching the allocator:

[[ runtime("int_new", around="cmp rdi, -5|cmp rdi, 256|lea rax, \[rdi \+ 5\]|imul rax, rax, 24|small_ints\]|add rax, rcx", context=0) ]]

The range is CPython's own small-int cache. It is the reason loop counters, list lengths and most arithmetic results in ordinary programs never allocate, and it keeps identity in agreement with CPython where the corpus tests it: `print(1 is 1)` prints `True` on both sides, because both hand out the same cached object. (The comment above `small_ints` says identity is unobservable because the subset has no `is`. That comment is out of date: `is` is in the subset, and the cache is what makes it agree with CPython here.)

## The ownership rule

Reference counting only works if everyone agrees on who increments and who decrements. `runtime.s` states the rule in its header:

> [[ data.objects.ownership_rule ]]

In practice: a helper never takes a reference away from its caller, and anything it returns is the caller's to release. The generated code then makes every remaining transfer visible as an explicit call. That is principle 4 of the design, "No magic": "every transfer of ownership shows up explicitly as an increment or decrement of a reference count in the generated code. If you can't point at it, it shouldn't exist."

| Situation | What the generated code does | Where to see it |
|---|---|---|
| A helper returns a value | The code owns it, count 1 for a new object | `call int_new  # rax = new owned int box (refcnt 1)` |
| A variable's value is used | `aython_incref` first: the use gets its own reference, the slot keeps its own | `b = a` below |
| A name is assigned | Park the new value in a temporary slot, `aython_decref` the old one, then store | Every assignment |
| A temporary has been used | `aython_decref` it as soon as the helper that borrowed it returns | Operands of `int_add` |
| A container keeps a value | The helper increfs what it stores; the code then releases its own temporary | `list_append`, `obj_setitem`, `set_add` |
| A user function is called | Arguments' references travel with the call; the callee **adopts** them without counting | [The machine chapter]([[ root ]]report/machine/#the-calling-convention) |
| A function returns a local | The slot's reference is moved, not copied; the slot is set to `None` | `return n` in `fib` |
| A function ends | The epilogue decrefs every slot | `# epilogue: release every local` |

Here is `b = a` from `tests/mvp/pass_alias.py`, where `a` already holds a list:

[[ emit("tests/mvp/pass_alias.py", label="main_main", around="^# line 3:", context=8) ]]

The second half of that listing is the assignment pattern the whole code generator uses. The new value is computed first, because the expression may read the old one (`x = x + 1`). It is parked in memory, because the `call aython_decref` that follows may change `rax`. Only then is the old value released, which may free it on the spot, and the slot takes the new pointer.

```mermaid Ownership in b = a: the slot of a keeps its reference; the copy gets one of its own before it moves into b's slot, and b's old value is released.
flowchart TB
  A["slot a<br/>owns 1 reference"] -->|"mov rax, [rbp-8]"| R[rax: same pointer]
  R -->|"call aython_incref<br/>count + 1"| T["temporary [rbp-40]<br/>owns 1 reference"]
  OLD["old value of b"] -->|"call aython_decref<br/>count − 1, maybe freed"| GONE[released]
  T -->|"mov [rbp-16], rax"| B["slot b<br/>owns 1 reference"]
  class A,B accent
```

The figure below replays two corpus programs' generated `main_main` the same way and shows every object's count after each helper call and each store into a variable's slot. The replay also produces the program's output, and the build checks it against what CPython prints for the program.

<figure class="widget">
<div data-widget="refcount" data-program="alias"></div>
<figcaption>Reference counts, step by step, in a real program's generated code. In <code>pass_alias.py</code> the list reaches 3 while it is being printed (the slots of <code>a</code> and <code>b</code>, plus the print's own temporary reference) and is freed only in the epilogue, while every int stays immortal. Switch to <code>pass_leakflat.py</code> to watch big ints being freed onto the int free list and the next allocation reuse the header.</figcaption>
</figure>

The rule costs calls. Every use of a variable is an `aython_incref` and an `aython_decref`, even when the object is immortal and both return at once. The code generator removes a few of them where it can prove them unnecessary, and says so in its comments: a comparison returns an immortal bool, so its result is never released (`# test value is immortal (comparison or `not`): no decref call`), and `return <local>` moves the reference instead of incrementing and then decrementing the same pointer.

## The allocator

All objects live in one region of memory, the **arena**, requested once at start-up. `arena_init` asks libc's `mmap` for [[ data.objects.arena_mib ]] MiB of private, anonymous, readable and writable memory, and keeps three pointers to it in `.bss`: its start, its end, and the **bump pointer**, the first byte not yet handed out:

[[ runtime("arena_init", around="mmap|67108864|arena_base|arena_ptr|arena_end", context=0) ]]

Handing out memory is then a handful of instructions and no bookkeeping: move the bump pointer forward by the size asked for, and abort with `MemoryError` if that passes the end or wraps around:

[[ data.objects.listings.alloc_raw ]]

Nothing is ever given back to the bump pointer. Instead, when a count reaches zero, `aython_decref` releases what the object holds (a list's elements, a dict's keys and values, a set's active keys) and pushes the header onto a **free list** for its size. The list is threaded through the freed headers themselves: the old head goes into the freed header's `+16` word, and the header becomes the new head. Here is the int case:

[[ runtime("aython_decref", around="^decref_free_int:", context=4) ]]

and the other end, where `int_new` pops a recycled header before falling back to the bump pointer:

[[ runtime("int_new", around="free_int_head|test rax, rax|jz intnew_bump|alloc_raw", context=0) ]]

There is one free list per header size and kind, each a single 8-byte head in `.bss`:

| Free list | Header size | Holds |
|---|---|---|
[% for p in data.objects.pools %]
| `[[ p.label ]]` | [[ p.size ]] bytes | [[ p.what ]] |
[% endfor %]

Lists and tuples share a pool because they have the same 40-byte shape. Ints and floats are the same size but keep separate pools, and so do dicts and ranges, so a recycled header always comes back to the same kind of object.

Only headers are recycled. Item buffers, string bytes, dict index and entry buffers, and set tables are bump-allocated at their exact size and never reused: when a list grows past its capacity, `list_append` copies the pointers into a buffer twice the size and the old one is abandoned, and when a list is freed its buffer stays where it was. The comment on `aython_decref` gives the reason: "freeing them would need size classes we do not have yet". The consequences are bounded and tested. A program that keeps building and dropping containers eventually exhausts the arena and aborts with `MemoryError`, which `tests/mvp/abort_oom.py` pins with a 100-million-character string. And a program that only allocates headers must reuse them all: the judge's leak probe runs `main_main` twice in one process and requires that the second run moves the bump pointer by zero bytes, which catches any missing `aython_decref` in the generated code ([Proving it right]([[ root ]]report/judge/) describes it).

::: note Unaligned headers
`alloc_raw`'s comment asks for sizes that are multiples of 8, and every header and pointer buffer is. String bytes are not: `str_new` asks for exactly as many bytes as the string has, and allocates them before the header, so the string's own header, and everything allocated after it, starts wherever the bytes end. The `str` example in the figure above shows it: the bytes of `"hi"` at `arena+0x0`, its header at `arena+0x2`, which is not a multiple of 8; in the `dict` example the key `'a'` has one byte at `arena+0x130` and its header at the odd address `arena+0x131`. x86-64 allows 8-byte loads and stores at any address, so this is correct; such accesses can be slightly slower when they cross a cache line.
:::

CPython's allocator is more careful: it groups small blocks into size classes, frees buffers, and returns memory to the system. aython's is the smallest one that keeps memory use flat for the programs the judge runs, and every part of it fits on one screen.

## What reference counting cannot free

A reference count says how many references exist, not whether any of them can still be reached from the program. A container that holds itself keeps its own count above zero forever:

[[ pyfile("tests/mvp/abort_recursion_print.py") ]]

After `a.append(a)` the list's count is 2, one for the slot of `a` and one for its own element. Releasing the slot of `a`, which the epilogue would do if the program got that far, leaves the count at 1, and there it stays: the list is never freed. CPython has the same problem in its reference counting and solves it with a separate cycle collector, the `gc` module. aython has none: the decision table in `docs/core-design.md` says "Cycles: Leak by design, tested to not crash". The memory is reclaimed when the process exits.

The program above is in the corpus for a different reason. CPython prints `[1, [...]]`; aython's printer recurses into the list and aborts with `RecursionError` when the nesting depth reaches [[ data.objects.depth_cap ]], rather than overflowing the native stack. That is a pinned divergence; `repr()` detects cycles and prints CPython's markers instead. [Where it differs from CPython]([[ root ]]report/limits/) lists both.

One more path leaks on purpose. When an exception unwinds to an `except`, the code between the `raise` and the handler is abandoned mid-way, frames included, and any object it still held, local or temporary, leaks: it is neither released nor double-freed.

## Instances are dicts

User-defined classes add no new kind of object. `C(...)` allocates a fresh dict, the instance's namespace, and `__init__` stores into it; an attribute read or write is a dict lookup or store with the attribute's name as a `str` key:

[[ emit("tests/mvp/pass_class_basic.py", label="fn_Counter__read", around="# attr key", context=7) ]]

Methods are resolved by the compiler, not looked up at run time, so an instance needs no pointer to its class and the dict header is enough. The cost is that an instance behaves like the dict it is wherever CPython would consult the class:

| Program | CPython | aython |
|---|---|---|
| `print(c)` | `<__main__.Counter object at 0x...>` | `{'n': 0}`, the namespace |
| Reading a missing attribute | `AttributeError` | `KeyError` |
| `isinstance(c, dict)` | `False` | Refused at compile time: instances share the dict tag, so no run-time test could tell them apart |

`docs/core-design.md` ("Classes") lists the full set, and [the frontend chapter]([[ root ]]report/frontend/) shows how classes are flattened before code generation.

## Where aython differs from CPython

- Ints are one signed 64-bit word; overflow aborts with `OverflowError` instead of growing ([the machine chapter]([[ root ]]report/machine/#flags-and-the-overflow-check)).
- Reference cycles are never freed, and printing one aborts with `RecursionError`.
- Buffers are never reused, so a long-running program that churns containers can run out of its [[ data.objects.arena_mib ]] MiB arena.
- Instances are dicts, with the visible differences in the table above.
- Strings are ASCII bytes with no encoding; a string's length is its byte count.

## Where this lives

| Concept | Where |
|---|---|
| Every layout, and the ownership rule in the runtime's words | [runtime.s](repo:runtime.s), header comment "Object model" and "Ownership rule"; sets in [docs/core-design.md](repo:docs/core-design.md), "Object layout" |
| Type tags, singletons, the small-int cache, the sentinel | [runtime.s](repo:runtime.s) `.data`: `type_*`, `aython_none`, `aython_true`, `aython_false`, `empty_tuple`, `set_dummy`, `small_ints`, `SENTINEL` |
| Counting | [runtime.s](repo:runtime.s) `aython_incref`, `aython_decref` |
| The arena and the bump pointer | [runtime.s](repo:runtime.s) `arena_init`, `alloc_raw`, `arena_used`; `arena_base`, `arena_ptr`, `arena_end` in `.bss` |
| Free lists | [runtime.s](repo:runtime.s) `free_*` heads in `.bss`; the `decref_free_*` paths; the pop at the top of `int_new`, `float_new`, `str_from_buf`, `list_new`, `tuple_new`, `dict_new`, `range_new`, `set_new`, and of the few other helpers that build a header directly |
| The assignment pattern and the incref on every use | [src/aython/codegen.py](repo:src/aython/codegen.py), the comments it writes on every line; read them in the [assembly reader]([[ root ]]reader/) |
| Instances | [src/aython/codegen.py](repo:src/aython/codegen.py) the `C(...)` construction path (`dict_new` as the instance namespace) and attribute access through `obj_getitem` / `obj_setitem` |
| Cycles and arena exhaustion, pinned | [tests/mvp/abort_recursion_print.py](repo:tests/mvp/abort_recursion_print.py), [tests/mvp/abort_oom.py](repo:tests/mvp/abort_oom.py), [tests/mvp/pass_leakflat.py](repo:tests/mvp/pass_leakflat.py) |
| The figures | [docsite/figures/objects.py](repo:docsite/figures/objects.py), [docsite/static/widgets/layout.js](repo:docsite/static/widgets/layout.js), [docsite/static/widgets/refcount.js](repo:docsite/static/widgets/refcount.js) |

## Check yourself

[[ quiz([
  {"q": "In `pass_alias.py`, `a = [1, 2]` then `b = a`. What is the list's reference count after `b = a` finishes?",
   "choices": ["1: assignment only copies a pointer", "2: one for the slot of `a`, one for the slot of `b`", "3: the two slots plus the list's own header"],
   "answer": 1,
   "explain": "The code increfs the value it reads out of `a`'s slot, parks it, releases `b`'s old value (`None`, a no-op) and stores the pointer in `b`'s slot. Each slot owns one reference. It reaches 3 briefly when the program passes the list to `print`, which takes a reference for the call."},
  {"q": "`x = 10` and then `y = x`. What does the `aython_incref` emitted for `y = x` do to the int 10?",
   "choices": ["Raises its count from 1 to 2", "Nothing: 10 is in the small-int cache, its count is the sentinel, and `aython_incref` returns at once", "Copies it, so `x` and `y` point to different objects"],
   "answer": 1,
   "explain": "`int_new(10)` returns the cached object from `small_ints`. Its count is 2^62, at or above the sentinel, so the unsigned `jae` in `aython_incref` skips the increment. Both names point to the same immortal object."},
  {"q": "`aython_decref` drops a 24-byte int to zero. Where does its memory go?",
   "choices": ["Back to the bump pointer", "Onto `free_int_head`: the old head is written into the freed header's `+16` word and the header becomes the new head, to be popped by the next `int_new` of a value outside the cache", "To the kernel, with `munmap`"],
   "answer": 1,
   "explain": "Headers are recycled through per-size free lists threaded through the freed headers themselves. The bump pointer only ever moves forward, and the arena is never returned to the kernel before exit."},
  {"q": "A list's item buffer is full and `list_append` grows it. What happens to the old buffer?",
   "choices": ["It is freed onto a buffer free list", "It is abandoned: the pointers are copied into a buffer twice the size and the old one stays in the arena, never reused", "It is kept and linked to the new one"],
   "answer": 1,
   "explain": "Only headers are recycled. Buffers leak by design, because reusing them would need size classes the allocator does not have; the arena's size bounds the cost, and `abort_oom.py` pins what happens when it runs out."},
  {"q": "How does the runtime decide that an object is a list?",
   "choices": ["It reads the 8 bytes at the type tag and compares them with the text `list`", "It compares the pointer at `+8` with the address of `type_list`, loaded with `lea rcx, [rip + type_list]`", "It checks the object's size"],
   "answer": 1,
   "explain": "Only addresses are compared. The bytes stored at `type_list` spell its name for human readers, and nothing reads them, which is why the inconsistent byte order of `type_float` and `type_set` is harmless."},
]) ]]

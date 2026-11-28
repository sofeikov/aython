# aython: Python in assembly, MVP design

This is a proposal for review. Nothing here is implemented yet.

It covers the MVP only: straight-line tiny Python programs compiled by a host frontend into x86-64 assembly plus a hand-written assembly runtime, judged against CPython. There is no branching, looping, or function definition in the MVP. Everything beyond that is listed under [Later](#later) without a plan.

If you know `hotkernels/docs/core-design.md`, this follows the same shape: what we build, the contract, the correctness rule, phases with exit criteria, non-goals.

## What we are building

A command that runs tiny straight-line Python programs with no CPython at runtime:

```bash
aython run prog.py   # compiles prog.py -> ELF -> runs it
```

Behind that line sit two pieces that stay deliberately separate.

The first is a frontend written in Python that runs on your own machine. It reads `prog.py` using Python's own `ast` module, so we don't have to write a parser yet, checks whether the program only uses things from our small supported subset, and if so writes out `prog.s`, which is x86-64 assembly for that program. If the program uses anything fancy, the frontend just says so and stops, it never tries to guess.

The second is a runtime written by hand in assembly, `runtime.s`. This is the part that actually knows what a Python object looks like in memory, how to allocate memory for new objects, how to keep track of who is still using what, how to implement `print` or `len` or list append, and how to quit cleanly when something goes wrong. The generated `prog.s` is assembled with `as`, linked with `cc` together with `runtime.s` against libc, and becomes a normal dynamically linked Linux executable. The allocator, the object model, and the abort spellings are still hand-written assembly — only the kernel crossing (`write`, `mmap`, `exit`, `open`, `read`, `close` wrappers, crt startup calling our `main`) comes from libc.

```text
prog.py --[frontend.py]--> prog.s --[as + ld + runtime.s]--> prog.elf --[linux]--> stdout
                                                                    |
                                                              judge vs CPython
```

You can think of the frontend as a translator who only knows about fifty words. Show him a simple sentence and he writes down a precise step-by-step recipe for the kitchen. Show him poetry and he honestly tells you that word isn't in his dictionary. The runtime is that kitchen: the cupboards, the counter space, and the habit of cleaning up plates nobody is eating from anymore.

The only target is x86-64 Linux with libc. Every register name, every detail about how functions pass arguments is specific to one operating system and processor, so trying to support two at once would double the learning for no benefit. Hotkernels pins one architecture first for the same reason.

Priorities, in order:

1. Something tiny that runs and matches CPython on the subset.
2. Learning how the low level actually works: registers, the stack, syscalls, object memory.
3. Speed comes later. Control flow comes later. Correctness first.

## Principles

1. **Subset, honestly enforced.** If a program uses anything outside the subset, the frontend rejects it with a clear message naming the feature. It never silently generates wrong code.
2. **Correct by oracle.** Python has no formal spec on paper, so CPython itself is the spec. Producing the same output bytes on stdout means passing.
3. **Abort, don't raise — unless a handler is waiting.** With no `try` active, a type error, a division by zero, or a bad index prints one short line to stderr and exits with status 1. Inside a `try`, the same failure unwinds to the nearest matching `except` instead, carrying only its kind id. There are still no tracebacks and no exception objects.
4. **No magic.** Every object has a shape you can draw on paper, a 16-byte header plus its payload, and every transfer of ownership shows up explicitly as an increment or decrement of a reference count in the generated code. If you can't point at it, it shouldn't exist.
5. **Grow in slices.** The MVP started with no user-visible jumps at all: top to bottom, one block after another. Each control-flow statement lands as its own slice — `if` first — with labels to wire together and a corpus proving both paths, and ownership still needs no merge logic because values travel in slots.

## The machine in 2 minutes

You only need five ideas to follow the whole MVP, and they all build on each other.

The processor keeps its working data in registers, sixteen little slots that are extremely fast but very few in number, named things like `rax`, `rbx`, `rsi`, `rdi`, `rbp`, `rsp`, and `r8` through `r15`. A pointer to a Python object will usually sit in one of these for just a moment while we look at it. Some of them have house rules attached: if you borrow `rbx`, `rbp`, or `r12` through `r15` inside a function you have to put the old value back before you return, and the stack pointer `rsp` always has to point at the top of the stack.

The stack itself is just a pile of memory that grows and shrinks as functions call each other. Calling a function pushes the return address, returning pops it back off. The MVP program is a single straight-line `main`, so its variables live in one flat frame anchored by `rbp`, a row of eight-byte slots each holding a pointer to a Python object. Assigning to `x` means swapping which object that slot points at while tidying up the counts. There are no user branches to rejoin and no loop-carried values to reason about, which is exactly why this is the place to start learning.

When the program needs something only the kernel can do, like writing bytes to the terminal or asking for more memory, it calls a libc wrapper. You put the arguments into `rdi`, `rsi`, and `rdx` (with the fourth into `rcx`), then `call` the wrapper, which traps into the kernel and reports errors as `-1` with `errno` set. The MVP only needs three of these: `write` to print, `mmap` to get memory, and `_exit` to stop (plus `open`/`read`/`close` for file input). Going through libc instead of raw `syscall` instructions keeps the hand-written allocator and object model while letting the toolchain provide startup, the dynamic loader, and the kernel interface.

Memory comes from one big request up front. At startup the runtime asks Linux with `mmap` for a single 64 megabyte arena of plain readable and writable memory, like renting one large empty room instead of asking for one drawer at a time. Allocating a small object then just means bumping a pointer forward inside that room, and when an object dies its space goes onto a small free list for its size so it can be reused without another trip to the kernel.

On top of that arena sit the Python objects. Every value is a small box with a uniform label: an eight-byte reference count saying how many owners currently point at it, and an eight-byte type pointer saying what kind of box it is. An integer box then carries one more eight bytes with the actual signed value. A list box carries its length, its capacity, and a pointer to a separate shelf holding the pointers to its elements. Following one increment and one decrement through an assignment, where the old value is released and the new value is retained, teaches you most of how the runtime stays memory-safe.

## Program contract (the MVP subset)

This is the fifty words our translator knows, narrowed down to straight lines plus one branch. Anything else is politely refused.

There are ten kinds of values. An integer is a boxed signed 64-bit number, so it can hold anything up to about nine quintillion, and if an operation would overflow past that the program aborts rather than silently wrapping or growing into a big integer, because big integers would need a whole allocator of their own. Small ints from -5 to 256 are immortal singletons shared like CPython's small-int cache instead of allocated, so counters and bounds never touch the arena. A float is a boxed IEEE-754 double (24 bytes, like an int, but with no small-value cache: every float allocates); literals box the exact parsed bits, mixed int/float arithmetic promotes to float with CPython's semantics (`7 / 2` is `3.5`, `7 // 2.0` is `3.0`, `1.0 / 0.0` aborts `ZeroDivisionError`), comparisons across int and float are exact with no double-rounding in the verdict (`2**53+1 > 2.0**53` holds), and printing is shortest-round-trip repr via a Ryu port, byte-identical to CPython on every finite double (plus `inf`/`-inf` from overflowed literals like `1e400`, `nan`, and signed zero); `int()`/`float()` conversions are refused. Booleans and `None` are single shared objects that live forever and are never freed. A list is a growable array holding pointers to other objects, so lists can nest. Lists add two operations with CPython's own meanings: `+` concatenates two lists, and `*` repeats a list by an integer count (`True` counts as 1, non-positive counts give `[]`). Every other mixed-type arithmetic (`[1] - [2]`, `1 + None`) aborts `TypeError` on both sides. A tuple is an immutable sequence with the same header as a list; it supports `len`, indexing, slicing (a slice of a tuple is a tuple), `==`/`!=`, lexicographic ordering, `+`/`*` with CPython's meanings, unpacking, iteration, and `in`. Storing into one aborts `TypeError`, and a tuple is hashable exactly when all of its elements are, so `(1, "a")` works as a dict key while `(1, [2])` aborts `TypeError` like CPython. The empty tuple is one shared object, so `() is ()` holds. A string is an immutable byte string (ASCII-only: literals with anything else are refused, so bytes always equal characters); indexing a past-the-end position (after negative indices adjust by the length) aborts `IndexError`, while slices clamp exactly like CPython's. A dict maps hashable keys (ints, floats, bools, `None`, strings, tuples of those) to values in insertion order, growing by doubling with open addressing; float keys hash exactly like CPython so `{1: "a"}[1.0]` hits, like CPython; a missing key aborts `KeyError`, and using a list, dict, or set as a key aborts `TypeError` since none is hashable, matching CPython on both. A set holds hashable elements (the same key kinds as dicts) with no values, in a combined hash table transliterated from CPython 3.14's `setobject.c`: start bucket `hash & mask`, runs of 9 consecutive entries, then the perturbed jump `(i*5+1+perturb) & mask`, dummy tombstones on deletion (the last dummy in probe order wins a later insert), growth when `fill*5 >= mask*3` to the smallest power of two above `used*4`, and `pop` scanning from a finger that advances past the taken slot. Iteration and printing both walk table slots in order, so `{3, 1, 2}` spells `{1, 2, 3}` exactly like CPython — sets are the first hash-order-observable type (dicts iterate in insertion order on both sides, so no such question arises there). The table algorithm, the sizes, and the hashes for ints, floats (an exact `_Py_HashDouble` port, sign included), bools, `None` (a fixed constant; CPython hashes its own singleton address, which varies, so order-observable `None` sets can differ run to run — the corpus keeps them order-free, like strings), and tuples (an exact xxHash port) all match CPython, so sets of those spell and iterate byte-identically at every size, through resizes, dummy reuse, and multi-pop finger walks. Strings hash with FNV-1a instead of CPython's per-process-seeded SipHash, so order-observable operations (iteration, printing, `pop`) on sets containing strings follow aython's deterministic table instead of CPython's per-run randomization — CPython itself disagrees run to run there; membership, length, equality, and mutation stay exact. The task prescribes insertion-order set iteration, but measurements show CPython iterates (and prints) in table order, so the implementation follows CPython: a set display deduplicates (`{1, 1, 2}` holds one `1`), `len` counts live members, `in` probes the table, `==`/`!=` compare by content, `<`/`<=`/`>`/`>=` test subset relations, `-` takes the difference, `|`/`&`/`^` take union/intersection/symmetric difference (bitwise on two ints/bools instead), `add`/`remove`/`discard`/`pop`/`update`/`clear` mutate plus `copy`/`union`/`intersection`/`difference`/`symmetric_difference`/`issubset`/`issuperset`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update` build or test with CPython's kinds (`remove` on a miss and `pop` of an empty set abort `KeyError`; `pop` with an argument aborts `TypeError`), and an empty set spells `set()`, like CPython. Lists and tuples compare lexicographically exactly like CPython (pairwise elements, first unequal pair decides, shorter prefix sorts first); a list never equals a tuple, and ordering a list against a tuple aborts `TypeError`. Ordered comparisons on strings order lexicographically by bytes (memcmp-style), like CPython; ordering dicts still aborts `TypeError` (CPython also refuses dict ordering with `TypeError`). Identity (`is`/`is not`) is a pointer compare: singletons and shared small ints compare by address, and every display builds a fresh object (except `()`), so equal-but-separately-built values are identical only when CPython folds the same constant — compare with `==` instead. Membership (`in`/`not in`) works on lists, tuples (element equality), strings (substring, like CPython), dicts (key lookup, like CPython), sets (table probe, like CPython), and ranges (arithmetic, no allocation; non-int needles are simply absent, like CPython). Membership for floats works by equality like the other numbers. There are no bytes yet: printing spells out every value, with containers rendering their elements in `repr` form (strings quoted, escapes included) exactly like CPython.

```python
x = 42        # int: boxed signed i64. Overflow -> abort.
b = True      # bool: shared singleton
n = None      # None: shared singleton
a = [1, 2]    # list: growable array of object pointers
s = "hi"      # str: immutable ASCII bytes (non-ASCII literals refused)
d = {"a": 1}  # dict: insertion-ordered hash map, int/bool/None/str keys
t = {1, 2}    # set: CPython-ordered hash table, no values
```

Statements are the ones that run straight through, plus two branches, one loop, calls, iteration, unpacking, exceptions, and deletion. You can assign to a name or to a list slot, unpack a sized value into plain names (`a, b = b, a` swaps; a wrong count aborts `ValueError`), use augmented forms like `+=` (also `-=`, `*=`, `**=`), branch with `if` and `elif` and `else`, repeat with `while`, iterate with `for x in ...` over lists, tuples, strings, dicts, sets, and ranges (the target may unpack each element: `for k, v in pairs:`), guard failures with `try`/`except`/`finally` (named kinds, bare, or `Exception`; no `else` or `as`), raise with `raise <Kind>` (or `Kind(...)`) or a bare `raise` re-raising inside an `except` body, define top-level functions with positional args, return a value or nothing, delete with `del d[k]` / `del a[i]` (single index only), and call the supported builtins (`print`, `len`, `range`, `sorted`, `min`, `max`, `sum`, `abs`, `enumerate`, `zip`, `reversed`), methods, or user functions. That is the whole statement list. There is no `for`-`else`, no `try`-`else`, no `import`, no `assert`. `if` came first because joining needs no merge logic here; `while` second because loop-carried values ride the slots the test reads; `def` third because a call is just a frame with adopted arguments; `for` fourth because iteration is a `while` whose test and step the compiler writes — the only new machinery is the raw counter slot and the dict/set size-change guard; `try` fifth because unwinding is a jump to a recorded address with the frame restored — the only new machinery is the handler stack and the kind id; tuples sixth because they reuse the list header with construction-only appends plus membership and identity helpers; methods seventh because each one is a single runtime helper behind an arity-checked call; sets eighth because the table, the probe, and every hash must match CPython exactly for order-observable output to agree.

```python
x = expr          # assign (also x[i] = expr for lists/dicts)
x = x + 1         # += -= *= **= also allowed
if x < 10:        # if / elif / else; any supported test (truthiness, not ==True)
    ...
while i < n:      # while (no else clause); same truthiness as if
    ...
for x in items:   # over lists, tuples, strings, dicts (keys), sets, ranges
    ...
def f(a, b):      # top-level only; positional args, no defaults/annotations
    return a + b  # bare return means None; falling off returns None too
print(x, y)       # ints, bools, None, lists, strs, dicts, sets, ranges
len(a)            # builtin: works on lists, strs, dicts, sets, ranges
data = read_file(p)  # builtin: whole file as str (ASCII-only; see Program input and exit)
n = write_file(p, s)  # builtin: create/truncate p with s's bytes, returns byte count
m = append_file(p, s)  # builtin: create/append s's bytes after p's content, returns byte count
args = argv()     # builtin: process argv as list of str, argv[0] first
exit(n)           # builtin: exit status (low byte); no unwind, no traceback
a.append(v)       # list: append/extend/pop/remove; pop() pops the last one
t.add(v)          # set: add/remove/discard/pop; pop() pops an arbitrary one
s.split(sep)      # str: split/join/find/replace/strip/lstrip/rstrip/upper/lower/startswith/endswith/splitlines/count
d.get(k, df)      # dict: get/pop/keys/values/items/update/setdefault
del d[k]          # delete a dict entry or list element (also del a[i])
r = range(n)      # or range(a, b[, step]); step 0 aborts ValueError
try:              # guard failures; handlers match by kind id
    ...
except ValueError:  # or bare / Exception; no else or as
    ...
finally:          # runs on normal completion, on every unwind, and after handlers
    ...
raise ValueError  # or Kind(...); args ignored, kind is what unwinds
raise             # bare re-raise only inside an except body (outside is refused)
```

**Functions:** calls pass up to six arguments in registers (`rdi, rsi, rdx, rcx, r8, r9`, the count in `r10d`; wider calls spill the excess onto the stack); the callee checks arity first (wrong count aborts `TypeError`, like CPython), adopts each argument pointer (ownership transfers, no incref), and releases every local on return except the parked return value. `return <local>` moves the slot's reference instead of incref/decrefing the same pointer (the slot waits as borrowed `None`, whose release is a no-op). Ordering tests against an int constant (`n < 2`) borrow the slot and compare its payload against the raw bound with no box. Locals are invisible outside; globals and closures are refused — a body may only name its params and its own assignments, and nested `def` is refused. There are no first-class functions: a `def` name only ever appears as a call target. Recursion bottoms out on the native stack; depth that overflows it faults instead of aborting cleanly.

**Iteration:** `for x in ...` walks lists and tuples by index, strings by character, dicts by key in insertion order, sets by key in table order, and ranges by computed value. The iterable is evaluated once and parked; a raw (unboxed) counter walks `0 .. len-1` with the length re-read every pass, so a list appended to mid-loop is iterated live, like CPython. Dicts and sets record their entry count up front and abort `RuntimeError` on change, because CPython raises there instead of iterating garbage. The loop variable is an ordinary assignment each pass, and the counter slot holds a plain integer — never an object — so it joins no ownership discipline. A tuple target unpacks each element like a tuple assignment (dict elements unpack to their keys by position); a wrong element size aborts `ValueError`. A `range(n)` object is just start, stop, step, and length; indexing computes `start + i*step` without allocating anything, so ranges cost one header however long they run.

**Exceptions:** every abort carries a kind id (1 TypeError through 10 FileNotFoundError) and consults a 64-entry handler stack before exiting. `try` pushes the handler address plus the current `rbp`/`rsp`; the normal path pops it, runs the `finally` body when present, and skips the handlers, while a failure stores its kind in `exc_kind`, restores the entry's registers, and lands on the handler label. The handler entry spills the kind to a reserved frame slot (one per nesting level, so nested trys cannot overwrite it), then dispatches against each named handler in order (`Exception` or bare matches everything; `except RuntimeError` additionally matches `RecursionError`, mirroring CPython's subclass rule — the only such pair among supported kinds). With `finally` a total miss runs the cleanup and re-raises the saved kind; without it a miss jumps to `exc_propagate` to keep unwinding outward, and an empty stack spells the kind's message and exits exactly like the old abort path. Each handler body of a `try` with `finally` runs inside a synthetic finally-only guard so a `raise` or abort inside the handler still runs the cleanup before propagating; a `raise` (or abort) inside a finally body replaces the in-flight exception (the trailing re-raise is unreachable there). A bare `raise` reloads the innermost handler's saved slot and unwinds again; outside any `except` body it is refused at compile time (CPython would raise `RuntimeError` at runtime, but refusing matches the existing refusal style and keeps the message greppable). The `def` boundary resets that check: a bare `raise` inside a function body is refused even when the function is called from a handler, because the handler cannot be named lexically there. `return` inside a `try` parks the value in the return slot first (CPython evaluates it before running cleanup), then pops every active handler innermost-first running each finally body, so no stale entry can fire into a dead frame and a `return` inside a finally body overrides (its jump skips the rest). `exit()` never unwinds: it leaves the process without running handlers or finally bodies, like the old abort path. Objects abandoned mid-expression on the throw path leak by design — the frame is discarded whole, so nothing double-frees and nothing is released either.

**Program input and exit:** four builtins connect the program to the outside world, reusing the same borrow/own discipline as every other helper. `read_file(path)` opens the path read-only and returns the whole file as one `str` (an 8 KiB chunk buffer feeds a doubling arena buffer, so files cost their bytes plus growth slack). The path must be a `str` (anything else aborts `TypeError`, like CPython's `open`); strs are ASCII-only, so any byte at or above 128 aborts `ValueError` — the existing kind for bad values, chosen over adding an encoding kind, and NUL bytes pass through untouched (length-delimited, never terminated). A failed `open` aborts `FileNotFoundError` as kind 10 (every errno folds here: `EACCES`/`EISDIR` land with `ENOENT`, because no `OSError` kind exists); a failed `read` after a successful open aborts `RuntimeError`; a file bigger than the remaining arena aborts `MemoryError` inside the allocator. `write_file(path, data)` opens the path write-only, creating or truncating it with mode 0666 (like CPython's `open(path, "w")`), streams exactly the data bytes, and returns their count as an int (like `write()`'s return). The path checks match `read_file` (`TypeError` for non-str, `FileNotFoundError` when the open fails — e.g. a missing parent directory); the data checks run after the open, so a non-str data aborts `TypeError` and non-ASCII bytes abort `ValueError` with the file already created or truncated, like CPython failing the write after the open; a failed write after a successful open aborts `RuntimeError`. `append_file(path, data)` is the same helper with `O_APPEND` instead of `O_TRUNC`: bytes land after any existing content (a missing file is still created, like CPython's `open(path, "a")`), with identical error folding and the same byte-count return. The two-arg `write_file` form stays stable: no mode argument exists, so corpus written against truncation keeps meaning truncation. `argv()` returns the full process argument list as strs with `argv[0]` first, like CPython's `sys.argv` — read by `main` from crt's `argc`/`argv` into globals on entry, because the call frame below would otherwise lose it. Non-ASCII argument bytes abort `ValueError`, like file bytes. The ELF's `argv[0]` is the ELF path while the CPython oracle sees the source path, so corpus tests compare `argv()[1:]` only. `exit(n)` (or bare `exit()`, meaning 0) ends the process with status `n & 255`, the way wait status folds CPython's `SystemExit` code; a non-int status aborts `TypeError` (CPython would print the value to stderr and exit 1 — a known divergence, pinned by an `abort:TypeError` probe). `exit` never unwinds: not even a bare `except` runs, matching `except Exception` (which never catches `SystemExit`) and diverging from bare `except:` (which would catch it in CPython). Nonzero statuses cannot be `pass` cases — the judge requires exit 0 there — so they are verified by hand (`exit(3)` exits 3 on both sides) and documented here instead of in the corpus.

**Methods:** method calls work on any object, but each method checks its receiver first: `str` takes `split`/`join`/`find`/`replace`/`strip`/`lstrip`/`rstrip`/`upper`/`lower`/`startswith`/`endswith`/`splitlines`/`count`, `list` takes `append`/`extend`/`pop`/`remove`, `set` takes `add`/`remove`/`discard`/`pop`/`update`/`intersection`/`union`/`difference`/`symmetric_difference`/`issubset`/`issuperset`/`clear`/`copy`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update`, `dict` takes `get`/`pop`/`keys`/`values`/`items`/`update`/`setdefault`. A method on the wrong kind of object aborts `TypeError` (CPython raises `AttributeError` there — a known kind divergence). Omitted arguments take CPython defaults: `split()` splits on ASCII whitespace runs (bytes 9-13 and 28-32 — exactly CPython's default set over ASCII, pinned as the `is_ws` set), `find` searches from `0` to `len`, `replace` replaces all, `strip`/`lstrip`/`rstrip`/`get`/`setdefault`/`pop` default to `None`. `split` on an empty separator aborts `ValueError`; `find` returns `-1` when nothing matches; `strip` cuts both ends while `lstrip`/`rstrip` cut one end (same set and chars rules; empty chars strips nothing, like CPython). `upper`/`lower` map ASCII case bytewise — exact, because non-ASCII can never occur in a str. `startswith`/`endswith` take a plain str argument only: a tuple argument aborts `TypeError` (CPython accepts tuples of prefixes — a documented divergence, pinned by an `abort:TypeError` probe). `splitlines()` takes no arguments and splits on universal newlines (`\n`, `\r\n`, `\r`, `\v`, `\f`, `\x1c`, `\x1d`, `\x1e` — the full CPython set constructible from ASCII-only strings; `\x85`/`\u2028`/`\u2029` cannot occur since strs are ASCII-only), with no keepends variant; a trailing newline adds no empty tail and `""` gives `[]`, like CPython. `count` counts non-overlapping occurrences left to right (the empty sub matches at every gap, so `"aaa".count("")` is 4, like CPython). `extend` accepts a list, string, dict (keys), set (table-order elements), or range; `pop()` with no argument pops the last list element or an arbitrary set element (finger order, like CPython) while an explicit list index counts from the end like loads (an explicit index on a set aborts `TypeError`, like CPython); empty `pop` aborts `IndexError` on a list and `KeyError` on an empty set; missing list `remove` aborts `ValueError` while missing set `remove` aborts `KeyError`, like CPython; `discard` stays quiet on a miss, like CPython. `set.update` takes any iterable (list/tuple/str/dict-keys/set/range, like `extend`); `union`/`intersection`/`difference`/`symmetric_difference` each take one iterable-or-set and return a fresh set (iteration follows CPython: union copies left then updates, intersection iterates the smaller with ties going right, symmetric difference copies right then toggles left); `issubset`/`issuperset` take one iterable-or-set and return a bool. `set()` takes no argument (empty set) or one iterable like CPython `set([1, 2])` (list/tuple/str/dict-keys/set/range; unhashable elements abort `TypeError`, a non-iterable aborts `TypeError`); `pop` with an argument stays `TypeError` on sets; `clear` empties in place and returns `None` (finger reset, like CPython); `copy` returns a fresh set preserving table order; `isdisjoint` takes one iterable and returns a bool; `difference_update` discards every other element in place, then purges dummies past a quarter of the table via `set_table_resize(used*4)` (order follows CPython); `intersection_update` keeps only elements also in other via a rebuild-and-swap (fresh-table order, like CPython; a self-argument is a no-op); `symmetric_difference_update` toggles every other element in place (a self-argument clears, like CPython). `keys`/`values`/`items` return fresh lists in insertion order (`items` holds fresh 2-element `[key, value]` lists — no views exist); `update` takes a dict; missing `pop`/`del` aborts `KeyError` without a default. `del d[k]` / `del a[i]` take a single index; `del` of a bare name or slice is refused.

Expressions stay similarly linear. Arithmetic, including power (`**`, right-associative and tighter than unary, so `-2**2` is `-4`; int bases with non-negative int exponents stay ints with `OverflowError` on overflow, negative int exponents promote to float, float sides use libc `pow`, and the `INT64_MIN` spellings `-9223372036854775808` and `-(2 ** 63)` box directly; `**=` augassigns), comparison (strings order lexicographically by bytes; sets order by subset relation; dicts abort `TypeError`), set difference (`{1, 2} - {2}` keeps the left-only members) plus union/intersection/symmetric difference (`|`/`&`/`^` on two sets, bitwise on two ints/bools with a bool result for two bools; other mixes abort `TypeError`, like CPython), shifts (`<<`/`>>` on two ints/bools with CPython precedence, tighter than `&` and looser than `+`; always a fresh int, even for two bools; a negative count aborts `ValueError`; an overflowing left shift aborts `OverflowError`; right shifts are arithmetic, saturating past the sign bit), boolean chains with short-circuiting (`and`/`or` return the deciding operand, like CPython), unary negation, `~` (exactly `-x-1`), and `not`, list, tuple, dict, and set displays, list/dict/set comprehensions with one or more `for` clauses plus `if` filters (desugared to nested `for` loops + `append`/setitem/`add`; generator expressions refused — lazy iterator objects are out of scope; every target is flat, like the `for` target; targets share the enclosing scope), `f"..."` strings with plain `{expr}` interpolation over int/str/bool/None (conversions and format specs refused; other types abort `TypeError`), subscript loads and slices (`a[i]`, `a[lo:hi:step]`), `len`, `sorted`/`min`/`max`/`sum`/`abs`/`enumerate`/`zip`/`reversed`, and builtin or user-function calls are in. `and`/`or` chains short-circuit left to right with tiny branches: a falsy `and` operand (or truthy `or` operand) is kept as the answer and the rest never evaluated, so `False and (1 // 0)` is `False` instead of an error. Keeping `not` was already fine because it always evaluates its one operand. Indexing takes the form `a[i]` where a negative `i` counts from the end (`idx += len`) and still aborts `IndexError` if out of range; slicing takes `a[lo:hi:step]` with optional bounds and step (including negative strides like `a[::-1]`) and clamps like CPython. Slice stores stay refused. `del d[k]` / `del a[i]` remove one element (missing keys abort `KeyError`, bad indices `IndexError`).

```python
42, 1.5, None, True, False, [1, x+1], {"k": 1}, {1, 2},
"hi", -a, ~a, a+b, a-b, a*b, a/b, a//b, a%b, a<<b, a>>b, a**b
a<b, a<=b, a==b, a!=b, a>b, a>=b
not a
a[i], a[lo:hi:step], len(a), f(x)
sorted(a), min(a), max(a), sum(a), abs(x)
enumerate(a), zip(a, b), reversed(a)
[x*2 for x in a if x], {k: v for k, v in pairs}, {x for x in a},
[y for x in a for y in x], [[y for y in x] for x in a], f"val={x}"
```

Division and modulo use Python's floor semantics rather than C's truncation toward zero, which matters for negative numbers and is a classic porting trap worth learning early even in straight-line code. True division (`/`) always yields a float, like CPython (`7 / 2` is `3.5`), and mixed int/float arithmetic promotes to float (`7 // 2.0` is `3.0`); int/int division is correctly rounded exactly like CPython's, not truncated double division.

This was once a calculator with named slots and growable lists, exactly enough to learn object layout, allocation, reference counting, and printing. With `while`, functions, and now `for`, it is a small but complete imperative language:

```python
a = 6 * 7
b = a + 1
c = [a, b]
c.append(a // 2)
print(c)      # [42, 43, 21]
print(len(c)) # 3
```

The frontend turns something like `b = a + 1` into code that first releases the object `b` used to point at, then calls a small runtime helper that checks the operand really is an integer, adds while watching the overflow flag, wraps the result in a fresh integer box, and finally stores that new pointer into `b`'s slot. Ownership moves with the pointer, which is why every assignment in the generated assembly reads as release the old, compute the new, store the new.

```asm
; b = a + 1, with a's pointer in rbx and 1 already boxed in rcx
mov rdi, rbx
mov rsi, rcx
call int_add      ; returns a new owned pointer in rax, aborts on type or overflow
mov [rbp-16], rax ; b's slot takes ownership; the old value was released just before
```

## Object layout

It helps to draw these two pictures once and keep them beside you while reading any of the assembly.

An integer is 24 bytes: the reference count, the pointer identifying it as an integer, and the value itself. A list is 40 bytes plus a separate buffer elsewhere in the arena holding its element pointers: the reference count, the pointer identifying it as a list, the current length, the allocated capacity, and the address of that buffer. Growing a list means allocating a bigger buffer, usually doubling, copying the old pointers across, and continuing. The shared objects `None`, `True`, `False`, and the type markers themselves live in the executable's data section from the start, are never allocated or freed, and releasing them does nothing.

```text
int object (24 bytes):
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_int
  +16 ob_value  : i64 (signed)

float object (24 bytes):
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_float
  +16 ob_value  : f64 (IEEE-754 double bits; prints via Ryu, see below)

list object (40 bytes) + data buffer:
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_list
  +16 ob_len    : i64
  +24 ob_cap    : i64
  +32 ob_items  : ptr -> array of PyObject* (cap * 8 bytes)

str object (32 bytes) + byte buffer:
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_str
  +16 ob_len    : i64 (bytes == characters: ASCII only)
  +24 ob_data   : ptr -> bytes (len bytes, no terminator needed)

dict object (48 bytes) + index and entry buffers:
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_dict
  +16 ob_len    : i64 (live entries)
  +24 ob_cap    : i64 (power of two; index slots)
  +32 ob_indices: ptr -> cap i64 slots (0 = empty, else 1-based entry slot)
  +40 ob_entries: ptr -> dense entry run, 24 bytes each: hash, key, value

set object (56 bytes) + table buffer:
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_set
  +16 ob_used   : i64 (live entries; doubles as the truthiness length)
  +24 ob_fill   : i64 (virgin slots consumed, including dummies)
  +32 ob_mask   : i64 (slots - 1, always one less than a power of two)
  +40 ob_table  : ptr -> mask+1 entries, 16 bytes each: hash, key
  +48 ob_finger : i64 (where the next pop scan starts)
```

Allocation stays simple: one 64 MiB `mmap` arena with a bump pointer, plus free lists that recycle headers by size class (24-byte ints and floats in separate pools, 32-byte strs, 40-byte lists and tuples in one pool, 48-byte dicts and ranges in separate pools, 56-byte sets in their own pool). Item, byte, index, table, and entry buffers are exact-sized and leak by design once freed headers are reclaimed — straight-line tests never press the ceiling, and the fuzzer runs hundreds of programs through the same arena budget without touching it. When a count drops to zero the object is taken apart: a list releases each element, a dict releases each key and value, a set releases each active key (virgin and dummy slots hold nothing), and the header rejoins its free list. Reference cycles are the known hole here: if a list ever points to itself, its count can never reach zero and it leaks. The MVP accepts that leak as long as it never crashes, and real cycle collection waits for later.

Ownership follows one steady rule that the compiler applies everywhere. Helpers that create values hand back fresh owned references. Storing into a variable takes ownership while releasing whatever was there before. Straight lines have one path; `if` adds two that rejoin without negotiation because slots carry values; `while` repeats the same assignments each pass; `def` moves the same discipline into a fresh frame per call, with two additions: arguments arrive owned and are adopted (never increfed by the callee), and `return` parks its value where the epilogue's decrefs cannot reach before the locals die. There is no question of two branches disagreeing about who owns what, and no path — straight, branched, looped, or called — that leaks by leaving a temp unreleased.

## Correctness policy

Each test program declares whether it is expected to run or to be refused.

A program that is supposed to run must produce output bytes identical to running the same file with `python3`, and exit with status zero. Standard error is deliberately not compared, because where CPython prints a traceback the MVP prints a single line. Extra process arguments come from a `# mvp-argv:` marker and reach both sides (the ELF as process argv, CPython as `sys.argv[1:]`); files calling `read_file`/`write_file`/`append_file`/`argv` run their oracle through a shim that installs those four builtins with ELF-matching semantics, because CPython has neither. A program that steps outside the subset must be refused by the frontend with a message naming the unsupported feature and a non-zero exit, so `for`, `and`, `or`, non-ASCII string literals, dict unpacking, nested `def`, or reading a global inside a function can never slip through into broken assembly. A program that fails at runtime, like dividing by zero, indexing past the end, looking up a missing key, opening a missing file, or adding an integer to `None`, must exit non-zero and print one line such as `aython: ZeroDivisionError` to stderr. The exact wording beyond the error kind is not compared.

Hardening probes pin the edges. Mutating a dict while iterating it must fail on both sides with `RuntimeError`, like CPython; growing a set mid-iteration fails the same way on both sides. Printing a self-referential list is a documented divergence: CPython spells the cycle (`[1, [...]]`) while the ELF aborts `RecursionError` at the print depth guard, so that probe expects `abort:RecursionError` with the oracle skipped. Equality and membership over mutually-nested cycles abort the same way at the shared `obj_eq` depth guard (`abort_eq_cycle.py`, `abort_contains_cycle.py`, both oracle-skipped), while depth-50 acyclic nests still compare exactly (`pass_eq_deep.py`, `pass_contains_deep.py`). Calling a method on the wrong receiver is a second divergence: CPython raises `AttributeError` while the ELF aborts `TypeError`, pinned by an `abort:TypeError` probe. Spelling a set inside an f-string is a third of the same family: CPython renders it while the ELF aborts `TypeError` like it does for every other container, pinned by an `abort:TypeError` probe. Arena flatness is pinned by the double-call probe (`pass_leakflat.py` under `check --leak`); arena exhaustion by `abort_oom.py`, an `abort:MemoryError` case the ELF must abort while CPython is oracle-skipped. File output is pinned by write-then-read roundtrips (byte count returned, truncation on rewrite), append-then-read roundtrips (offsets accumulate across appends, creation on a missing file, byte count returned per call), a missing-parent-directory `FileNotFoundError`, and a non-str-path `TypeError`. Set ordering is pinned by table-order print/iteration/pop roundtrips over deterministic-hash members across resizes, dummy reuse, and multi-pop finger walks — plus fuzz coverage of the same; order-observable operations on string members are deliberately absent from the corpus, because CPython randomizes string hashes per run and disagrees with itself there. Str-member set comprehensions follow the same rule: they are allowed at runtime (membership, length, equality, and mutation stay exact), but the corpus and the fuzzer never print or iterate them. The refusal net covers the still-outside forms — `import`, `assert`, `class`, generator expressions, f-string conversions and format specs, str `format`/`encode` methods (plus the other cut string forms below: `%`-formatting, `decode`, `partition`, `zfill`, centering), unknown method names (refused as `method <name>`, pinned by `rej_set_method.py`), keyword-argument calls (including `sorted` key/reverse and multi-arg `min`/`max`, which take iterable form only), tuple `except` lists, bare `raise`, `raise`-`from`, and `raise Exception` — each refused with a message naming the feature. `aython run` kills the ELF after the same 5-second ceiling the judge uses, printing one `aython: timeout` line to stderr (lowercase and kind-less: `TimeoutError` is not a runtime kind, so naming one would pretend the program raised something it cannot raise). Bench reports record the CPython version plus the exact per-program commands timed.

The equivalent of hotkernels' `report()` is `aython check prog.py`, which runs both versions, diffs the output, and on success prints something like how many bytes matched and how allocation behaved, or otherwise shows the first difference.

## Phases

Each phase has an exit criterion. The next phase does not start until it is met.

### Phase 1: judge + harness

The judge comes first because everything else depends on trusting its verdict, the same lesson hotkernels records about building the judge before the kernels.

The `aython run` command chains the whole pipeline: parse with `ast`, check the subset, emit assembly, assemble and link with the runtime, and execute with a timeout. The `aython check` command runs that executable, captures its stdout and exit code, runs the same file under CPython, and compares. The test corpus lives in `tests/mvp/` and stays small but searching, around twenty files: straight-line arithmetic including negative operands for floor-division checks, variable reassignment, nested lists like `[[1], [2, 3]]`, list build plus index load and store plus append plus `len`, aliasing where two names share one list, plus runtime failures like division by zero, out-of-bounds indexing, and type mismatches, plus refusal cases covering `if`, `while`, `for`, `def`, `and`, `or`, string literals, dictionaries, and negative indices.

Two extra probes make the judge strong enough to catch the interesting bugs. One runs a header-only straight-line program twice in one process and asserts the rerun bumps zero fresh arena bytes (`judge.leak_check`, wired as `aython check --leak` on `tests/mvp/pass_leakflat.py`), which exposes forgotten decrements: a stranded header would force fresh bumps. Live-count-at-exit is never asserted because freed headers sit in free lists (bump bytes stay consumed) by design. The other is an `abort:MemoryError` corpus case (`tests/mvp/abort_oom.py`: a 100 MB string repeat) that exhausts the 64 MiB arena instantly on the ELF side while CPython stays the skipped oracle, forcing the out-of-memory abort path instead of letting an overflow silently corrupt memory.

The phase is done when the judge passes a handful of known-good straight-line programs, refuses a handful of control-flow ones with the right message, and demonstrably catches planted bugs such as a missing decrement or a `//` implemented with C truncation instead of Python flooring. A judge that only says yes is not a judge.

### Phase 2: runtime in assembly (`runtime.s`)

With the harness in place, the runtime is built by hand before the compiler exists, so it can be tested with small hand-written callers.

Startup maps the arena, sets up the shared singletons, runs the straight-line main body, and exits cleanly. Integer helpers check that both inputs really are integers and then do the arithmetic with the overflow flag watched, so an overflow becomes a clean abort instead of a wrapped value, and division and modulo include the extra adjustment that turns the processor's truncated quotient into Python's floored one, with a zero divisor aborting first. Float helpers accept int/bool/float operands (promoting ints exactly like CPython's `float(int)`), compute in SSE with CPython's own `_float_div_mod` formulation for `//` and `%` (bit-identical, including `inf // 1.0 = nan`), and divide ints with a correctly-rounded integer path exactly like CPython's `long_true_divide` (so `98 / -1407745727517588099` is not truncated double division). List helpers check bounds on every access, grow the buffer by doubling when append runs out of room while taking ownership of the appended item, and report length as a fresh integer. Printing walks values recursively with `write`, converting integers digit by digit including the edge case of the most negative number, spelling floats with a Ryu shortest-round-trip port (plus `inf`/`-inf`/`nan`/signed zero) that matches CPython repr byte for byte, spelling out the singletons by name, and bracketing lists with commas and spaces, with a depth cap so a self-referential list aborts instead of overflowing the native stack. Equality shares the same cap through `obj_eq` (covering `==`, `!=`, `in`, and subset paths via the shared helper), so mutually-nested cycles abort `RecursionError` the same way. Unwinding into a handler resets both depth counters (no live nesting survives the frame discard), so catching `RecursionError` and then comparing or printing works instead of tripping a stuck guard. Any failure funnels into one abort routine that writes a line to stderr and exits with status one.

This phase is done when hand-written assembly calling these helpers produces byte-exact output, stays inside the arena, and balances allocations against frees on straight-line tests.

### Phase 3: codegen, one slice at a time

The compiler started as exactly one basic block: assignment, arithmetic, `print`, `len`, list displays, subscript load and store, and append. `if`/`elif`/`else` was the first branch: a normalized truthiness test, labels, and two straight paths that rejoin. `while` is the first loop: the same test, a top label the end jumps back to. `def`/`return` is the first frame: one `fn_<name>` per function, args adopted off the caller stack, locals released on every return path.

The compiler emits one straight block per path, plus one frame per function. Assignment, arithmetic, `print`, `len`, list displays, subscript load and store, append, `if` branches, `while` loops, and `def` calls are enough to prove the whole journey from source file to running executable. Labels exist only where a branch, loop, or return needs them. Reassignment is just release plus store in the same slot, in order, on whichever path, pass, or call runs.

The MVP as a whole is done when every runnable test program prints byte-identical output to CPython, every refusal case is refused with a clear message, and allocation stays flat when a straight-line program is rerun. No timing requirement: finishing promptly is enough.

## Non-goals (MVP explicitly does not do)

No nested `def`, no first-class functions, no globals or closures in bodies, no `while`-`else`, `for`-`else`, or `try`-`else` clauses, no `except`-`as` bindings, no bare `raise` outside an `except` handler, no `raise`-`from`, no `global` or `nonlocal`, `del` of a bare name or slice is refused, no slice stores, no dict ordering comparisons (abort `TypeError`; strings order lexicographically, like CPython; lists and tuples order lexicographically, like CPython; sets order by subset relation, like CPython). No bytes, no slicing of non-sequences, no generator expressions (lazy iterators are out of scope); list/dict/set comprehensions with any number of flat-target `for` clauses plus `if` filters are in, nesting allowed, all sharing the enclosing scope. no `&`/`|`/`^`/`<<`/`>>` outside int/set operands or `~` outside ints (admitted syntax, aborts `TypeError` at runtime like CPython), no `**` (refused), no dict/set mutation during iteration (aborts `RuntimeError`, like CPython), no f-string conversions or format specs (plain `{expr}` over int/str/bool/None only; other types abort `TypeError`), no `str()` builtin (f-strings use the internal `str_of_value` helper), no `zip` with other than exactly two iterables, no `enumerate`/`sum` start other than int-like, no multi-arg `min`/`max`, no `sorted` key/reverse, no classes, generators, `with`, or imports (`read_file` reads whole files, `write_file` writes them, `append_file` appends to them, and `argv` reads the command line). `enumerate`/`zip`/`reversed` materialize fresh lists (not iterators), so printing them shows list contents unlike CPython. No `str` methods beyond the admitted packs: `format`, `%`-formatting (aborts `TypeError` at runtime on strs, pinned by an `abort:TypeError` probe), `encode`/`decode`, `partition`, `zfill`, and `center`/`ljust`/`rjust` stay out (the method forms are refused with a message naming the method). Integers never grow beyond 64 bits and overflow aborts. Reference cycles leak rather than being collected. Objects abandoned on the exception path leak rather than being released. Native-stack overflow from deep recursion faults instead of aborting cleanly. Performance beyond finishing promptly is not measured. Anything outside x86-64 Linux is out of scope.

The overflow behavior deserves one concrete example because it will surprise Python programmers: `2**62 + 1` runs fine, while `2**62 * 4` aborts with an overflow error where CPython would quietly produce a bigger integer.

## Later (not planned here)

Control flow arrives one statement at a time, each with its judge corpus. `if`/`elif`/`else` is done: labels plus a normalized truthiness test, no merge logic needed since slots carry values. `while` is done too: the same test, a top label the end jumps back to, loop-carried values riding the slots. `def`/`return` is done: register-passed args (stack spill past six) with a count register, per-call frames, adopted ownership, recursion on the native stack. Immutable strings and dicts are done too: pooled literals, concat/repeat/slices with CPython clamping, insertion-ordered open-addressed maps. `for` is done: a raw counter plus per-pass length checks, positional access per container kind, and a dict size-change guard. `try`/`except`/`finally`/`raise` is done: a 64-entry handler stack, kind-id dispatch with per-level saved kinds, cross-call unwinding that restores the entry frame, `finally` on normal/unwind/handler paths (raise-in-finally replaces), and bare `raise` re-raising inside `except` bodies. `and`/`or` is done too: left-to-right chains that return the deciding operand, the last expression-level control flow in the subset. Tuples are done as well: the list-shaped header with construction-only appends, hashable-when-elements-are for dict keys, flat unpacking in assignments and `for` targets with `ValueError` arity checks, and `in`/`is` comparisons across every container kind. Methods packs 1 and 2 are done too: pack 1 `str` split/join/find/replace/strip, `list` extend/pop/remove, `set` add/remove/discard/pop, `dict` get/pop/keys/values/items/update/setdefault, and `del d[k]` / `del a[i]`; pack 2 adds `str` lstrip/rstrip/upper/lower/startswith/endswith/splitlines/count (all with CPython error kinds except wrong-receiver calls, which abort `TypeError` where CPython raises `AttributeError`, and tuple prefixes, which abort `TypeError` where CPython accepts them); both packs refuse the cut string forms (`format`, `%`-formatting, `encode`/`decode`, `partition`, `zfill`, centering) with a refusal or an `abort:TypeError` probe. Program I/O is done too: `read_file`/`write_file`/`append_file`/`argv`/`exit` behind the same borrow/own discipline, with `FileNotFoundError` as kind 10, an `# mvp-argv:` corpus convention, and a builtin shim for the CPython oracle. Sets are done too: a combined hash table transliterated from CPython 3.14's `setobject.c` (start bucket, linear-9 runs, perturbed jumps, dummy tombstones with last-wins reuse, fill-ratio growth, finger pops), exact hashes for int/float/bool/`None`/tuples, table-order iteration and printing with `set()` for empty, content equality, subset ordering, `-` difference, and the shared iteration/unpacking/sorted protocol behind the dict/set size-change guard. Set operations pack 2 is done too: `|`/`&`/`^` on two sets plus bitwise on two ints/bools (both-bool results stay bools; other mixes abort `TypeError`) plus `update`/`intersection`/`union`/`difference`/`symmetric_difference`/`issubset`/`issuperset` over aython containers (copy-then-update unions, smaller-driven intersections with ties going right, copy-right-then-toggle symmetric differences, all with CPython table order). Set finish is done too: the `set()` constructor (no argument or one iterable, via `set_new` plus `set_update`) plus `clear`/`copy`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update` (difference_update purges dummies past a quarter of the table via `set_table_resize(used*4)`, intersection rebuilt-and-swapped for fresh-table order, symmetric toggles in place, all with CPython table order and error kinds); no set methods stay refused. Shifts and invert are done too: `<<`/`>>` on two ints/bools with CPython precedence (a new parser level between `&` and `+`, aux ids 11/12; unary `~` is aux 3 and exactly `-x-1`), overflow-checked left shifts with an arithmetic round-trip, saturating arithmetic right shifts past the sign bit, and `ValueError` on negative counts; counts past the i64 range abort `OverflowError` where CPython would grow a bigint (pinned by an `abort:OverflowError` probe). The self-hosted parser track has a design doc (`docs/parser-design.md`): reader, tokenizer, recursive-descent parser with a byte-stable tree printer, and a straight-line emitter (`parser/emit.s`, behavior-diffed against the host codegen by `parser/emitdiff.sh`) are all done — and every uncaught failure still exits exactly like the old abort path.
Everyday builtins plus comprehensions plus f-strings is done too: string ordering by bytes, `sorted`/`min`/`max`/`sum`/`abs`/`enumerate`/`zip`/`reversed` with CPython error kinds (iterable forms only; `enumerate`/`zip`/`reversed` materialize lists), single-`for` list/dict/set comprehensions with one or more flat-target `for` clauses plus `if` filters desugared to nested `for` loops + `append`/setitem/`add` (nesting allowed, all sharing the enclosing scope; generator expressions refused), and `f"..."` with plain `{expr}` over int/str/bool/None via `str_of_value`. Floats are done too: a boxed f64 with exact-bit literals, mixed int/float promotion, `/` always yielding float, exact cross-type comparisons, CPython-matching `//`/`%`, and shortest-round-trip printing via a Ryu port. Power is done too: `**` with CPython precedence (right-associative, tighter than unary), int squaring with `OverflowError` on overflow, negative int exponents promoting to float, float sides via libc `pow` (`ZeroDivisionError` for zero to a negative power, `ValueError` for a fractional power of a negative where CPython yields a complex, `OverflowError` on overflow), and `**=` augassign.
After that come the items deferred from before. The self-hosted parser written in assembly is underway: `docs/parser-design.md` holds the plan (reader, tokenizer, parser, tree printer), and slices 1–2 — the `open`/`read`/`write` file reader and the tokenizer with its 64 MiB arena — are done. Its two prerequisites — strings for names and dictionaries for symbol tables — now exist, so the recursive-descent parser comes next. The track is expected to total two to three times the size of the MVP runtime.

If the MVP and control flow both succeed, the subset grows in an order where each step unlocks the next: immutable strings with slicing first, then dictionaries, then `for` and the iteration protocol that depends on method lookup, then exceptions with the unwinding tables needed to run cleanup on the way out, then floats (done: Ryu printing, exact promotion, and correctly-rounded true division), classes, and imports. Packaging with `pip install` and continuous integration running `aython check` on Linux, and possibly a bytecode virtual machine or just-in-time compiler if startup or throughput ever demands it, all wait until after that.

## Runtime hardening (follow-ups, no design doc needed)

A second runtime draft reviewed against the committed one; both agree on the borrow/owned contract and the `==` generic vs ordering-strict split. Worth adopting when the corpus presses against current limits:

- Per-class item-buffer free lists. Currently buffers leak by design and only headers are reused; the 64 MiB arena makes this fine for straight-line tests.
- Depth guard for `obj_eq` (done). Printing already caps nesting at 100, and equality now shares the same cap through `eq_depth` in `obj_eq` (same limit, same `abort_recursion` path): mutually-nested cycles (`a` in `b`, `b` in `a`) abort `RecursionError` instead of recursing without bound, covering `==`/`!=` plus the `in`/subset paths that funnel through the shared helper. Identity (`a is a`) and self-print already terminate.
- Leak probe (done). `main` returns to crt after `main_main`'s epilogue releases its locals, but freed headers sit in free lists (bump bytes stay consumed) by design, so live-count-at-exit is always nonzero. The flatness probe uses bump-pointer delta across reruns via the exported `arena_used()` helper (`judge.leak_check`, `aython check --leak`), not a zero-balance assertion.

## Decisions made in review

| Question | Decision |
|---|---|
| Arch/OS | x86-64 Linux, libc-linked (`write`/`mmap`/`_exit` via libc; own arena kept) |
| Frontend location | Python host (`ast` + emitter); asm parser deferred to Later |
| Subset | Straight lines plus `if`/`while`/`def`/`for`/`try` plus `and`/`or` chains: ints/bools/None/lists/strs/dicts/ranges, assign, print/len/append, calls, slices, iteration, exceptions; no imports |
| Object model | Boxed `PyObject` + refcount (not fixnums), to learn the real Python model |
| Int width | Boxed i64, abort `OverflowError` on overflow. No bigint in MVP |
| `for`, `"hi"` strings, `a[-1]` | Out. First Later candidates because each needs a new type or protocol |
| Errors | Uncaught failures abort `exit(1)` + one stderr line; `try`/`except` catches by kind, `raise` unwinds the same way |
| Cycles | Leak by design, tested to not crash |
| Judge oracle | CPython stdout byte-identical; stderr/traceback not compared |

### What changed in the building (libc link)

The proposal above said "no libc, only direct Linux system calls". The
build now links with `cc` against libc instead: crt provides `_start`
and calls the runtime's `main`, and every kernel crossing (`write`,
`mmap`, `open`, `read`, `close`, `_exit`) goes through the libc
wrapper rather than a raw `syscall` instruction. Nothing else moved
with it — the 64 MiB bump arena, the free lists, the object layout,
the abort spellings, and the corpus verdicts are byte-for-byte what
they were. Error reporting follows the libc convention (`-1` with
`errno` set, `MAP_FAILED` from `mmap`) instead of the raw `-errno`
range check. The leak probe keeps its custom `-e leak_start` entry but
shares the new `arena_init` helper and uses only init-safe libc leaves.
Rationale: the hand-rolled `syscall` stubs taught what they had to
teach, and every new capability (file input, `argv`, the tokenizer's
arena) was paying the syscall-ABI tax again. The open question the
original decision was protecting — "where can behavior hide?" — is
answered by keeping all allocation and printing in hand-written code
and letting libc own only startup and the trap itself.

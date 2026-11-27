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

The second is a runtime written by hand in assembly, `runtime.s`. This is the part that actually knows what a Python object looks like in memory, how to allocate memory for new objects, how to keep track of who is still using what, how to implement `print` or `len` or list append, and how to quit cleanly when something goes wrong. The generated `prog.s` is assembled with `as`, linked together with `runtime.s`, and becomes a normal Linux executable. There is no libc involved, only direct Linux system calls.

```text
prog.py --[frontend.py]--> prog.s --[as + ld + runtime.s]--> prog.elf --[linux]--> stdout
                                                                    |
                                                              judge vs CPython
```

You can think of the frontend as a translator who only knows about fifty words. Show him a simple sentence and he writes down a precise step-by-step recipe for the kitchen. Show him poetry and he honestly tells you that word isn't in his dictionary. The runtime is that kitchen: the cupboards, the counter space, and the habit of cleaning up plates nobody is eating from anymore.

The only target is x86-64 Linux with raw system calls. Every syscall number, every register name, every detail about how functions pass arguments is specific to one operating system and processor, so trying to support two at once would double the learning for no benefit. Hotkernels pins one architecture first for the same reason.

Priorities, in order:

1. Something tiny that runs and matches CPython on the subset.
2. Learning how the low level actually works: registers, the stack, syscalls, object memory.
3. Speed comes later. Control flow comes later. Correctness first.

## Principles

1. **Subset, honestly enforced.** If a program uses anything outside the subset, the frontend rejects it with a clear message naming the feature. It never silently generates wrong code.
2. **Correct by oracle.** Python has no formal spec on paper, so CPython itself is the spec. Producing the same output bytes on stdout means passing.
3. **Abort, don't raise.** The MVP has no `try/except`, no tracebacks. A type error, a division by zero, or a bad index prints one short line to stderr and exits with status 1. Real exceptions are a whole project of their own and wait for later.
4. **No magic.** Every object has a shape you can draw on paper, a 16-byte header plus its payload, and every transfer of ownership shows up explicitly as an increment or decrement of a reference count in the generated code. If you can't point at it, it shouldn't exist.
5. **Grow in slices.** The MVP started with no user-visible jumps at all: top to bottom, one block after another. Each control-flow statement lands as its own slice — `if` first — with labels to wire together and a corpus proving both paths, and ownership still needs no merge logic because values travel in slots.

## The machine in 2 minutes

You only need five ideas to follow the whole MVP, and they all build on each other.

The processor keeps its working data in registers, sixteen little slots that are extremely fast but very few in number, named things like `rax`, `rbx`, `rsi`, `rdi`, `rbp`, `rsp`, and `r8` through `r15`. A pointer to a Python object will usually sit in one of these for just a moment while we look at it. Some of them have house rules attached: if you borrow `rbx`, `rbp`, or `r12` through `r15` inside a function you have to put the old value back before you return, and the stack pointer `rsp` always has to point at the top of the stack.

The stack itself is just a pile of memory that grows and shrinks as functions call each other. Calling a function pushes the return address, returning pops it back off. The MVP program is a single straight-line `main`, so its variables live in one flat frame anchored by `rbp`, a row of eight-byte slots each holding a pointer to a Python object. Assigning to `x` means swapping which object that slot points at while tidying up the counts. There are no user branches to rejoin and no loop-carried values to reason about, which is exactly why this is the place to start learning.

When the program needs something only the kernel can do, like writing bytes to the terminal or asking for more memory, it performs a system call with the `syscall` instruction. You put a number saying what you want into `rax` and the arguments into `rdi`, `rsi`, and `rdx`, then trap into the kernel. The MVP only needs three of these: `write` to print, `mmap` to get memory, and `exit` to stop. Skipping libc means we do this directly instead of calling a C wrapper, which is less convenient but leaves nowhere for behavior to hide.

Memory comes from one big request up front. At startup the runtime asks Linux with `mmap` for a single 64 megabyte arena of plain readable and writable memory, like renting one large empty room instead of asking for one drawer at a time. Allocating a small object then just means bumping a pointer forward inside that room, and when an object dies its space goes onto a small free list for its size so it can be reused without another trip to the kernel.

On top of that arena sit the Python objects. Every value is a small box with a uniform label: an eight-byte reference count saying how many owners currently point at it, and an eight-byte type pointer saying what kind of box it is. An integer box then carries one more eight bytes with the actual signed value. A list box carries its length, its capacity, and a pointer to a separate shelf holding the pointers to its elements. Following one increment and one decrement through an assignment, where the old value is released and the new value is retained, teaches you most of how the runtime stays memory-safe.

## Program contract (the MVP subset)

This is the fifty words our translator knows, narrowed down to straight lines plus one branch. Anything else is politely refused.

There are only four kinds of values. An integer is a boxed signed 64-bit number, so it can hold anything up to about nine quintillion, and if an operation would overflow past that the program aborts rather than silently wrapping or growing into a big integer, because big integers would need a whole allocator of their own. Booleans and `None` are single shared objects that live forever and are never freed. A list is a growable array holding pointers to other objects, so lists can nest. There are no floats, dictionaries, strings, tuples, sets, or bytes yet, which also means `print("hi")` is rejected for now: printing is done by code that knows how to spell out integers, `True`, `False`, `None`, and lists directly, without needing a string object at all.

```python
x = 42        # int: boxed signed i64. Overflow -> abort.
b = True      # bool: shared singleton
n = None      # None: shared singleton
a = [1, 2]    # list: growable array of object pointers
```

Statements are the ones that run straight through, plus one branch. You can assign to a name or to a list slot, use augmented forms like `+=`, branch with `if` and `elif` and `else`, and call the supported builtins. That is the whole statement list. There is no `while`, no `for`, no `def`, no `return`, no `import`, no `assert`. `if` came first because joining needs no merge logic here: variables live in memory slots and every statement releases-then-stores atomically, so both paths agree on ownership by construction; the only new machinery is labels and the rule that no call sits between the deciding compare and its jump. Loops, with their carried values, are the next project, not this one. Calls to runtime helpers like `int_add` still use the processor's `call` instruction internally, and an `if` test compiles to ordinary conditional jumps — user-visible branches, but each path is still a straight block.

```python
x = expr          # assign (also x[i] = expr for lists)
x = x + 1         # += -= *= also allowed
if x < 10:        # if / elif / else; any supported test (truthiness, not ==True)
    ...
print(x, y)       # ints, bools, None, lists; space-separated plus newline
len(a)            # builtin
a.append(v)       # the only list method in the MVP
```

Expressions stay similarly linear. Arithmetic, comparison, unary negation and `not`, list displays, subscript loads, `len`, and builtin calls are in. Short-circuiting `and` and `or` are out for now even though they look like plain expressions, because in Python they conditionally skip evaluating the right side, which is hidden control flow and would need jumps. Keeping `not` is fine because it always evaluates its one operand. Indexing takes the form `a[i]` where `i` must already be a non-negative integer smaller than the length.

```python
42, None, True, False, [1, x+1]
-a, a+b, a-b, a*b, a//b, a%b
a<b, a<=b, a==b, a!=b, a>b, a>=b
not a
a[i], len(a)
```

Division and modulo use Python's floor semantics rather than C's truncation toward zero, which matters for negative numbers and is a classic porting trap worth learning early even in straight-line code.

This is not Turing-complete and is not trying to be. It is a calculator with named slots and growable lists, which is exactly enough to learn object layout, allocation, reference counting, and printing without debugging jumps at the same time:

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

list object (40 bytes) + data buffer:
  +0  ob_refcnt : i64
  +8  ob_type   : ptr -> type_list
  +16 ob_len    : i64
  +24 ob_cap    : i64
  +32 ob_items  : ptr -> array of PyObject* (cap * 8 bytes)
```

Allocation stays in size classes so reuse is simple: 24-byte headers go on one free list, 40-byte headers on another, and list buffers are rounded up to powers of two so a buffer that held 64 pointers can later serve any list that needs up to 64. When a count drops to zero the object is taken apart, which for a list means releasing each element it pointed to before returning the header and its buffer to their free lists. Reference cycles are the known hole here: if a list ever points to itself, its count can never reach zero and it leaks. The MVP accepts that leak as long as it never crashes, and real cycle collection waits for later.

Ownership follows one steady rule that the compiler applies everywhere. Helpers that create values hand back fresh owned references. Storing into a variable takes ownership while releasing whatever was there before. Straight-line code has only one path through; `if` adds two, but they rejoin without negotiation because slots, not registers, carry values across the branch: whichever path ran last wrote each slot it touched, and untouched slots still hold what they held before the test. There is no question of two branches disagreeing about who owns what, which is why branching could land before loops. Aliasing still matters, two names can point at the same list and an append through one name must be visible through the other, but that falls out naturally from sharing the pointer and counting both owners.

## Correctness policy

Each test program declares whether it is expected to run or to be refused.

A program that is supposed to run must produce output bytes identical to running the same file with `python3`, and exit with status zero. Standard error is deliberately not compared, because where CPython prints a traceback the MVP prints a single line. A program that steps outside the subset must be refused by the frontend with a message naming the unsupported feature and a non-zero exit, so `while`, `for`, `def`, `and`, `or`, `print("hi")`, or a dictionary literal can never slip through into broken assembly. A program that fails at runtime, like dividing by zero, indexing past the end, or adding an integer to `None`, must exit non-zero and print one line such as `aython: ZeroDivisionError` to stderr. The exact wording beyond the error kind is not compared.

The equivalent of hotkernels' `report()` is `aython check prog.py`, which runs both versions, diffs the output, and on success prints something like how many bytes matched and how allocation behaved, or otherwise shows the first difference.

## Phases

Each phase has an exit criterion. The next phase does not start until it is met.

### Phase 1: judge + harness

The judge comes first because everything else depends on trusting its verdict, the same lesson hotkernels records about building the judge before the kernels.

The `aython run` command chains the whole pipeline: parse with `ast`, check the subset, emit assembly, assemble and link with the runtime, and execute with a timeout. The `aython check` command runs that executable, captures its stdout and exit code, runs the same file under CPython, and compares. The test corpus lives in `tests/mvp/` and stays small but searching, around twenty files: straight-line arithmetic including negative operands for floor-division checks, variable reassignment, nested lists like `[[1], [2, 3]]`, list build plus index load and store plus append plus `len`, aliasing where two names share one list, plus runtime failures like division by zero, out-of-bounds indexing, and type mismatches, plus refusal cases covering `if`, `while`, `for`, `def`, `and`, `or`, string literals, dictionaries, and negative indices.

Two extra probes make the judge strong enough to catch the interesting bugs. One runs programs with allocation logging turned on and asserts that running the same straight-line program twice doesn't keep growing the live-object count, which exposes forgotten decrements. The other runs part of the suite under a tiny arena to force the out-of-memory abort path instead of letting an overflow silently corrupt memory.

The phase is done when the judge passes a handful of known-good straight-line programs, refuses a handful of control-flow ones with the right message, and demonstrably catches planted bugs such as a missing decrement or a `//` implemented with C truncation instead of Python flooring. A judge that only says yes is not a judge.

### Phase 2: runtime in assembly (`runtime.s`)

With the harness in place, the runtime is built by hand before the compiler exists, so it can be tested with small hand-written callers.

Startup maps the arena, sets up the shared singletons, runs the straight-line main body, and exits cleanly. Integer helpers check that both inputs really are integers and then do the arithmetic with the overflow flag watched, so an overflow becomes a clean abort instead of a wrapped value, and division and modulo include the extra adjustment that turns the processor's truncated quotient into Python's floored one, with a zero divisor aborting first. List helpers check bounds on every access, grow the buffer by doubling when append runs out of room while taking ownership of the appended item, and report length as a fresh integer. Printing walks values recursively with `write`, converting integers digit by digit including the edge case of the most negative number, spelling out the singletons by name, and bracketing lists with commas and spaces, with a depth cap so a self-referential list aborts instead of overflowing the native stack. Any failure funnels into one abort routine that writes a line to stderr and exits with status one.

This phase is done when hand-written assembly calling these helpers produces byte-exact output, stays inside the arena, and balances allocations against frees on straight-line tests.

### Phase 3: codegen, one slice at a time

The compiler started as exactly one basic block: assignment, arithmetic, `print`, `len`, list displays, subscript load and store, and append. `if`/`elif`/`else` is the first branch: a normalized truthiness test, labels, and two straight paths that rejoin. There are still no loop headers, no function prologues beyond the single main frame.

The compiler emits one straight block per path. Assignment, arithmetic, `print`, `len`, list displays, subscript load and store, append, and now `if` branches are enough to prove the whole journey from source file to running executable. Labels exist only where a branch needs them; there are no loop headers and no function prologues beyond the single main frame. Reassignment is just release plus store in the same slot, in order, on whichever path runs.

The MVP as a whole is done when every runnable test program prints byte-identical output to CPython, every refusal case is refused with a clear message, and allocation stays flat when a straight-line program is rerun. No timing requirement: finishing promptly is enough.

## Non-goals (MVP explicitly does not do)

No control flow beyond `if`/`elif`/`else`: no `while`, no `for`, no `and`/`or` short-circuiting, no `def` or `return`, no recursion, no closures, no `global` or `nonlocal`. No floats, dictionaries, strings or bytes, slicing, negative indices, comprehensions, `try` and `except` and `raise`, classes, generators, `with`, imports, string formatting, file input and output, or command-line arguments. Integers never grow beyond 64 bits and overflow aborts. Reference cycles leak rather than being collected. Performance beyond finishing promptly is not measured. Anything outside x86-64 Linux is out of scope.

The overflow behavior deserves one concrete example because it will surprise Python programmers: `2**62 + 1` runs fine, while `2**62 * 4` aborts with an overflow error where CPython would quietly produce a bigger integer.

## Later (not planned here)

Control flow arrives one statement at a time, each with its judge corpus. `if`/`elif`/`else` is done: labels plus a normalized truthiness test, no merge logic needed since slots carry values. The natural next slice is `while`, with loop-carried ownership and termination to think about, in this order because each step reuses the last: then short-circuiting `and`/`or` as tiny branches, then `def` and `return` with real frames and recursion. The loop milestone gets its own short design note and its own counting-style tests, which need repetition to terminate.

After that come the items deferred from before. The self-hosted parser written in assembly stays explicitly on the wishlist: it would read source files with `open` and `read`, tokenize and parse the grammar with a recursive-descent parser, and build syntax trees directly in the arena. The reason it waits is that a parser needs strings for names and dictionaries for symbol tables, neither of which exists in the MVP, so building it now would mean building those types prematurely. It is expected to be two to three times the size of the MVP runtime and will need a design doc of its own.

If the MVP and control flow both succeed, the subset grows in an order where each step unlocks the next: immutable strings with slicing first, then dictionaries, then `for` and the iteration protocol that depends on method lookup, then exceptions with the unwinding tables needed to run cleanup on the way out, then floats, classes, and imports. Packaging with `pip install` and continuous integration running `aython check` on Linux, and possibly a bytecode virtual machine or just-in-time compiler if startup or throughput ever demands it, all wait until after that.

## Runtime hardening (follow-ups, no design doc needed)

A second runtime draft reviewed against the committed one; both agree on the borrow/owned contract and the `==` generic vs ordering-strict split. Worth adopting when the corpus presses against current limits:

- Per-class item-buffer free lists. Currently buffers leak by design and only headers are reused; the 64 MiB arena makes this fine for straight-line tests.
- Depth guard for `obj_eq`. Printing already caps nesting at 100, but equality of mutually-nested cycles (`a` in `b`, `b` in `a`) would recurse without bound. Identity (`a is a`) and self-print already terminate.
- Leak probe design. `_start` exits without releasing `main`'s locals, so live-count-at-exit is always nonzero by construction. A flatness probe should use bump-pointer delta or free-list reuse across reruns, not a zero-balance assertion — or add an exported `arena_used()` helper.

## Decisions made in review

| Question | Decision |
|---|---|
| Arch/OS | x86-64 Linux, raw syscalls, no libc |
| Frontend location | Python host (`ast` + emitter); asm parser deferred to Later |
| Subset | Straight lines plus `if`/`elif`/`else`: ints/bools/None/lists, assign, print/len/append; no `while`/`for`/`def`, no `and`/`or` |
| Object model | Boxed `PyObject` + refcount (not fixnums), to learn the real Python model |
| Int width | Boxed i64, abort `OverflowError` on overflow. No bigint in MVP |
| `for`, `"hi"` strings, `a[-1]` | Out. First Later candidates because each needs a new type or protocol |
| Errors | Abort `exit(1)` + one stderr line. No `try/except` in MVP |
| Cycles | Leak by design, tested to not crash |
| Judge oracle | CPython stdout byte-identical; stderr/traceback not compared |

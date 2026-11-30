[% set S = data.emitter.stmt %]
[% set C = data.emitter.constants %]
<p class="lede">The code generator turns the checked tree into one assembly file. It has no optimiser, no register allocator and no intermediate form: each statement becomes a fixed pattern of instructions, every value lives in an 8-byte stack slot, and every change of ownership is a visible <code>call aython_incref</code> or <code>call aython_decref</code>. That plainness is deliberate. The output is meant to be read, and a pattern simple enough to read is also simple enough to trust. This chapter reads it: the frame, the ownership discipline, branches and loops, calls, exceptions, comprehensions and classes, each shown as the exact assembly the real code generator emits for a corpus program.</p>

The code generator is [`src/aython/codegen.py`](repo:src/aython/codegen.py). Everything quoted below is produced at site-build time by running it, so the listings are what `aython run` assembles. If you have not met `rdi`, `rax` or `[rbp-8]` before, [x86-64 in fifteen minutes](/report/machine/) is the background; the object layout behind every pointer here is in [Objects in memory](/report/objects/). The [Assembly reader](/reader/) shows the same output interactively, statement by statement.

## The shape of the output

`generate` writes the whole file in one pass:

[[ pydef("src/aython/codegen.py", "generate") ]]

```mermaid The sections of one generated file, top to bottom. The runtime's own main calls main_main; every user function is a separate symbol.
flowchart TB
  hdr[".intel_syntax noprefix<br/>.text"] --> mm["main_main:<br/>the module's top-level statements"]
  mm --> fns["fn_fib:, fn_Counter__bump:, ...<br/>one per function or method"]
  fns --> bss[".bss: one 8-byte static per default value"]
  bss --> ro[".rodata: pooled string literal bytes"]
  ro --> note[".note.GNU-stack: no executable stack"]
  class mm,fns accent
```

`main_main` holds the module's top-level statements. It is called by `main` in `runtime.s`, which libc's startup code calls; `main` sets up the memory arena first and returns 0 after `main_main` returns:

[[ runtime("main") ]]

Every emitted line carries a `#` comment saying what it does and, where ownership moves, whose reference is whose, and every statement other than a `def` or `class` starts with a `# line N:` comment naming its source line. Nothing reads those comments; they are there so the file can be read top to bottom.

## One frame, fixed for the whole function

Every function, `main_main` included, gets one stack frame, set up once in the prologue and never resized:

[[ emit("tests/mvp/pass_arith.py", label="main_main", around="prologue|push rbp|mov rbp, rsp|sub rsp|init ", context=0) ]]

The layout is fixed by two functions. Variable slot *k* (in the order the frontend listed the names) is at `[rbp - 8(k+1)]`; temporary *t* is above all the variables:

[[ pydef("src/aython/codegen.py", "_slot") ]]

[[ pydef("src/aython/codegen.py", "_temp") ]]

For `pass_arith.py`, with variables `[[ data.emitter.frames["pass_arith.py"].variables | join("`, `") ]]`:

| Address | Holds |
|---|---|
[% for v in data.emitter.frames["pass_arith.py"].variables %]
| `[rbp-[[ 8 * loop.index ]]]` | variable `[[ v ]]` |
[% endfor %]
| `[rbp-[[ 8 * (data.emitter.frames["pass_arith.py"].nvars + 1) ]]]` and up | temporaries 0, 1, 2, ... |

How many temporaries? The code generator does not compute the exact number; it reserves a safe upper bound, [[ C.slots_per_node ]] slots for every node of the module's syntax tree, plus [[ C.spare ]] spare, plus [[ C.exc_save ]] for saved exception kinds (one per possible `try` nesting level):

[[ pydef("src/aython/codegen.py", "_frame_bytes") ]]

| Program | Variables | Tree nodes | Temporary slots | Frame (bytes) |
|---|---|---|---|---|
[% for name, f in data.emitter.frames.items() %]
| [`[[ name ]]`](repo:tests/mvp/[[ name ]]) | [[ f.nvars ]] | [[ f.nodes ]] | [[ C.slots_per_node ]] × [[ f.nodes ]] + [[ C.spare ]] + [[ C.exc_save ]] = [[ f.temp_slots ]] | [[ f.bytes ]] |
[% endfor %]

The figure in the last column is checked at build time against the `sub rsp, N` in the emitted `main_main`. A frame of a few kilobytes for an eight-line program is wasteful, and that is the price of the decision.

::: aside Why a fixed frame
`rsp` never moves after `sub rsp, N`. The System V calling convention requires `rsp` to be a multiple of 16 at every `call`; on entry it is 8 off (the return address), `push rbp` fixes that, and `N` is rounded up to a multiple of [[ C.align ]]. So every one of the hundreds of `call` instructions in a function is aligned with no per-call padding, and a temporary's address is a constant the emitter can write down while generating. Values are never kept in registers across a call, which removes the need to know which registers a helper preserves. The design calls this "one flat frame anchored by `rbp`"; [`docs/bench-design.md`](repo:docs/bench-design.md) records a frameless alternative for small functions that was considered and rejected, because slots must stay addressable across helper calls and the exception unwinder restores `rbp` directly.
:::

Every variable slot starts holding `None`, a borrowed pointer to the immortal `aython_none` object. Releasing a slot is therefore always safe, even for a name that was never assigned on the path taken.

## Every value is owned by someone

The rule the whole file follows: **runtime helpers borrow their inputs and return a new owned reference.** A helper never frees what it is given, and whatever it returns, the caller now owns and must eventually release. The code generator applies the same rule to expressions: evaluating any expression leaves a pointer in `rax` that the surrounding code owns.

That makes reading a variable cost a call. The slot keeps its own reference, so the expression takes a second one with `aython_incref`, and releases it when the expression is done. Here is `y = x + 1`, the second statement of `pass_arith.py`; the first three instructions after the comment are the read of `x`:

[[ S["pass_arith.py"]["3"].html ]]

And it makes assignment a four-step dance, written once in `_emit_assign_name`: compute the new value, park it in memory, release the old value, store.

[[ pydef("src/aython/codegen.py", "_emit_assign_name") ]]

The order matters for `x = x`: the new value is computed (taking its own reference) before the old one is released, so the object cannot be freed in between. Step through `x = 6 * 7`, the first statement of `pass_arith.py`, as emitted:

[% set w = data.emitter.walks.assign %]
[[ stepper(code=w.code, state_title="Frame", title="x = 6 * 7", steps=[
  {"label": "start", "lines": [ w.at[0] ], "note": "The statement starts. `x`'s slot `[rbp-8]` still holds the `None` the prologue put there. The statement's spill slot is temporary 0, `[rbp-40]`; the multiplication will use temporaries 1 to 3.", "state": {"rax": "?", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "-", "[rbp-56] right": "-", "[rbp-64] result": "-"}},
  {"label": "box 6", "lines": [ w.at[1], w.at[2] ], "note": "`int_new` takes a raw 64-bit integer in `rdi` and returns an int object in `rax`. Values from -5 to 256 come from a table of immortal small ints, so no memory is allocated here.", "state": {"rax": "int 6", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "-", "[rbp-56] right": "-", "[rbp-64] result": "-"}},
  {"label": "park", "lines": [ w.at[3] ], "note": "`rax` is caller-saved: the next `call` may overwrite it. So the left operand goes to memory, into this level's first temporary.", "state": {"rax": "int 6", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "int 6", "[rbp-56] right": "-", "[rbp-64] result": "-"}},
  {"label": "box 7", "lines": [ w.at[4], w.at[5] ], "note": "The right operand, the same way, into the next temporary.", "state": {"rax": "int 7", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "int 6", "[rbp-56] right": "int 7", "[rbp-64] result": "-"}},
  {"label": "multiply", "lines": [ w.at[6] - 2, w.at[6] - 1, w.at[6] ], "note": "Both operands go into the argument registers `rdi` and `rsi`. `int_mul` borrows them and returns a new owned result, or aborts `OverflowError` if the product does not fit in 64 bits.", "state": {"rax": "int 42", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "int 6", "[rbp-56] right": "int 7", "[rbp-64] result": "-"}},
  {"label": "release", "lines": [ w.at[7], w.at[8] - 1, w.at[8], w.at[9] - 1, w.at[9] ], "note": "The result is parked first, because the two releases are calls. Then each operand is released: the expression owned one reference to each and is done with them. (Releasing an immortal small int changes nothing, but the code does not know the values are small.)", "state": {"rax": "?", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "released", "[rbp-56] right": "released", "[rbp-64] result": "int 42"}},
  {"label": "result", "lines": [ w.at[10] ], "note": "The multiplication's result is back in `rax`, owned by the assignment now. This is where `_emit_binary` returns to `_emit_assign_name`.", "state": {"rax": "int 42", "[rbp-8] x": "None", "[rbp-40] spill": "-", "[rbp-48] left": "released", "[rbp-56] right": "released", "[rbp-64] result": "int 42"}},
  {"label": "old x", "lines": [ w.at[11], w.at[12], w.at[13] ], "note": "Park the new value in the statement's spill slot, then release the old `x`. That call may free the old object, and may overwrite `rax`.", "state": {"rax": "?", "[rbp-8] x": "None (released)", "[rbp-40] spill": "int 42", "[rbp-48] left": "released", "[rbp-56] right": "released", "[rbp-64] result": "int 42"}},
  {"label": "store", "lines": [ w.at[13] + 1, w.at[14] ], "note": "Reload and store. `x`'s slot now owns the reference the multiplication created. The temporaries are dead: the next statement reuses the same slots.", "state": {"rax": "int 42", "[rbp-8] x": "int 42", "[rbp-40] spill": "int 42", "[rbp-48] left": "released", "[rbp-56] right": "released", "[rbp-64] result": "int 42"}},
]) ]]

Nothing in this is clever, and that is what makes it checkable: every owned reference created in the statement is released or stored exactly once, and the judge's leak probe (in [Proving it right](/report/judge/)) checks that the arena does not grow when the same work is done twice.

## Temporaries and the depth discipline

Each emitter is handed a `depth`, the first temporary it may use. It takes a fixed number of slots at that depth for its own values, and evaluates its sub-expressions at `depth + k`, so a nested expression can never overwrite a value its parent has parked. `_emit_binary` is the clearest case:

[[ pydef("src/aython/codegen.py", "_emit_binary") ]]

The number each emitter takes is a named constant. These are all of them, with the emitters that read each (found by walking `codegen.py`'s own syntax tree at build time):

| Constant | Slots | Used by |
|---|---|---|
[% for c in C.own %]
| `[[ c.name ]]` | [[ c.value ]] | [% if c.used_by %][% for f in c.used_by %]`[[ f ]]`[% if not loop.last %], [% endif %][% endfor %][% else %]no emitter reads it[% endif %] |
[% endfor %]

A top-level statement starts at depth 0 and a statement in a block starts at the depth its enclosing statement hands down (a `for` body starts six slots up, above the loop's own temporaries). Every statement releases the temporaries it used before it ends, so at every label boundary all temporaries above the enclosing loop's are dead, and the branches of an `if` or the passes of a loop reuse the same slots with no bookkeeping. The bound of [[ C.slots_per_node ]] slots per node rests on the invariant the constant's own comment states: no emitter level needs more than that many slots per AST node along any root-to-leaf path.

## Branches and loops

### if

An `if` test may be any expression, not only a comparison, so the code generator normalises truthiness first. `aython_not` turns any value into the immortal `True` or `False`; the branch compares the result with the address of `aython_false`:

[[ S["pass_if_basic.py"]["4"].own_html ]]

The `...` lines are where the two branch bodies go (`m = x` and `m = y`); the listing keeps only the lines the `if` statement itself emitted. Three details:

- **The test runs through `not`.** `!test == False` means the test was truthy. One helper call handles ints, strings, lists, `None` and everything else, so there is one branch shape for every test.
- **No call between `cmp` and the jump.** A `call` overwrites the flags register that `jne` reads, so the negation is parked, the test value released, the negation reloaded, and only then compared. The docstring of `_emit_if` states this as the one rule the layout obeys.
- **One decref is skipped.** A comparison or a `not` always returns an immortal bool, so releasing the test value would do nothing. `_test_yields_immortal` recognises those shapes and the emitted comment says so.

Labels are numbered by `_next_label`, a counter reset per program, so `.Lif_then_2` and `.Lif_end_2` belong to the same `if`. Both branches leave every variable in its slot, so nothing needs merging where they rejoin.

### while

A `while` is the same test at a label, a conditional jump out, the body, and a jump back:

```mermaid The labels of a while loop. Every pass starts at .Lwhile_top and reads the current slots; nothing is carried in registers between passes.
flowchart TB
  top[".Lwhile_top_N:<br/>evaluate test, call aython_not"] --> cmp{"!test == False ?"}
  cmp -- "no: test was falsy" --> done[".Lwhile_end_N:"]
  cmp -- "yes: truthy" --> body["body statements<br/>(each releases its own temps)"]
  body --> back["jmp .Lwhile_top_N"]
  back --> top
  class top,body accent
```

Step through the first pass of `while i <= 100:` in `pass_while_sum.py`, with `total = 0` and `i = 1`:

[% set w = data.emitter.walks["while"] %]
[[ stepper(code=w.code, state_title="Values", title="while i <= 100", steps=[
  {"label": "top", "lines": [ w.at[0], w.at[1] ], "note": "Every pass enters here. Nothing is in a register: the test reads `i` from its slot.", "state": {"i": "1", "total": "0", "test": "-", "flags": "-"}},
  {"label": "test", "lines": [ w.at[1] + 1, w.at[1] + 2, w.at[2] ], "note": "`i <= 100` compares a variable with an integer literal, so it takes the raw-bound path: `obj_le_imm` borrows the slot's pointer in `rdi` and takes `100` as a plain number in `rsi`. No int object is built for `100`, and `i` is not increfed.", "state": {"i": "1", "total": "0", "test": "True", "flags": "-"}},
  {"label": "normalise", "lines": [ w.at[3], w.at[4] ], "note": "`aython_not` turns the test into `False` (the test was truthy). The comment line after it records that the test value needs no release: comparisons return immortal bools.", "state": {"i": "1", "total": "0", "test": "True; !test = False", "flags": "-"}},
  {"label": "branch", "lines": [ w.at[5] - 2, w.at[5] - 1, w.at[5], w.at[6] ], "note": "Reload `!test`, load the address of `False`, compare. Equal means truthy, so `jne` (jump if not equal) does not leave the loop.", "state": {"i": "1", "total": "0", "test": "True; !test = False", "flags": "equal"}},
  {"label": "body", "lines": (range(w.at[7], w.at[9]) | list), "note": "The two body statements, each the release-compute-store pattern from the stepper above. They reuse the same temporaries as the test, which are dead by now.", "state": {"i": "2", "total": "1", "test": "-", "flags": "-"}},
  {"label": "back", "lines": [ w.at[9] ], "note": "Jump back to the top. The next pass sees the updated slots.", "state": {"i": "2", "total": "1", "test": "-", "flags": "-"}},
  {"label": "exit", "lines": [ w.at[10] ], "note": "After the hundredth pass `i` is 101, the compare finds `!test` is `True`, and `jne` lands here. The loop holds nothing that needs releasing.", "state": {"i": "101", "total": "5050", "test": "-", "flags": "not equal"}},
]) ]]

### for

A `for` loop is a `while` loop with more state, all in temporaries: the iterable (evaluated once and parked), a raw counter that is a plain machine integer and never an object, a snapshot of the length at entry, and the current index box. This is the skeleton of `for i in range(4):`, keeping the labels, jumps and helper calls:

[[ S["pass_for_range.py"]["2"].skeleton_html ]]

Every pass calls `obj_len` again, so a list that grows during the loop is iterated to its new end, exactly as CPython does. A dict or set whose length changed since entry jumps to `abort_runtime` instead, because CPython raises `RuntimeError` there. Elements come from `obj_getitem` for lists, strings, tuples and ranges, and from `dict_key_at` or `set_at` by position for dicts and sets; the type tag at offset 8 of the iterable decides which.

`break`, `continue` and the `else` clause of a loop do not exist in the subset; the frontend refuses each by name, so there is no jump to a loop's end from inside its body.

## Calls and the calling convention

A user function `fib` becomes the symbol `fn_fib`, with its own frame and an extra hidden slot for the return value. The call `fib(10)` in `pass_fn_fib.py`:

[[ S["pass_fn_fib.py"]["6"].html ]]

The argument is evaluated, parked, then moved into `rdi`, the first of the System V argument registers `[[ C.regs | join("`, `") ]]`. A seventh argument and beyond switch the whole call to pushes on the stack. The argument count goes in `r10d`, a scratch register no argument uses, and the callee checks it first thing:

[[ emit("tests/mvp/pass_fn_fib.py", label="fn_fib", around="^fn_fib:|^push rbp|^mov rbp, rsp|^sub rsp|init n|cmp r10d|jne abort_type|je .Lgeneral|adopted not increfed|jmp .Lbody|^.Lbody", context=0) ]]

A wrong count jumps to `abort_type`, which is how `fib(1, 2)` raises `TypeError` at run time, as in CPython. Then the callee **adopts** the argument: it stores `rdi` into the slot for `n` without an incref. The reference the caller created when it evaluated `10` now belongs to the callee, which releases it in its epilogue. No reference is copied at the boundary.

```mermaid Who owns the argument and the result across fib(10). Ownership moves with the pointer; neither side increfs at the boundary.
sequenceDiagram
  participant M as main_main
  participant F as fn_fib
  M->>M: int_new(10): owns the box
  M->>F: rdi = box, r10d = 1, call fn_fib
  F->>F: cmp r10d, 1 (else abort_type)
  F->>F: [rbp-8] = rdi (adopt: n owns it)
  F->>F: body, result parked in the return slot
  F->>F: epilogue: decref n
  F-->>M: rax = result (owned by the caller now)
  M->>M: print it, then decref it
```

### Two calling modes

That register path is the **fast mode**. A call with keywords or `*`/`**` unpacking, or any call to a function with defaults, `*args`, keyword-only parameters or `**kwargs`, uses the **general mode** instead: the caller builds an owned list of positional arguments and an owned dict of keywords, passes them in `rdi` and `rsi`, and sets `r10d` to [[ C.general_argc ]], a value no real count can take. The callee binds parameters from them by name (`_emit_general_bind`) and adopts both containers. A plain function like `fib` accepts both modes, which is why `fn_fib` starts with `cmp r10d, -1` and carries a long binding block after its fast path; a flexible one accepts only the general mode. Default values are evaluated once, when the `def` statement runs, into `.bss` statics, and increfed into the parameter on each call, so a mutable default is shared across calls as in CPython.

### Returning

Every `return` parks its value in the return slot and jumps to one shared epilogue, which releases every local and returns the parked value in `rax`:

[[ emit("tests/mvp/pass_fn_fib.py", label=".Lret_fn_fib", around="Lret_fn_fib|release local|aython_decref|rax = owned return|mov rsp, rbp|pop rbp|^ret", context=0) ]]

`return n` takes a shortcut: instead of increfing `n` for the return slot and then decref-ing it in the epilogue, it moves the slot's reference and leaves `None` behind:

[[ S["pass_fn_fib.py"]["4"].html ]]

Falling off the end of a function returns `None`. The machine stack is the only recursion limit: there is no depth counter, so recursion deep enough to exhaust it crashes the process instead of raising `RecursionError` (the docstring of `_emit_function` records this as documented, not guarded).

## Exceptions as jumps

There are no exception objects, only a kind number (the table is in [the frontend chapter](/report/frontend/#exceptions-as-kind-numbers)) and a stack of handlers in `runtime.s`. A `try` pushes a handler; `exc_push` records the current `rbp`, the caller's `rsp` and the handler's address:

[[ runtime("exc_push") ]]

A failure in a helper (an operand of the wrong type, a zero divisor, a missing key) jumps to an `abort_*` stub that loads its kind into `eax` and jumps to `exc_check`. With no handler, `exc_check` prints `aython: <Kind>` and exits with status 1. With one, it pops the top entry, puts back that entry's `rbp` and `rsp`, which throws away every frame called since the `try` began, and jumps to the handler with the kind in `exc_kind`:

[[ runtime("abort_type") ]]

[[ runtime("exc_check") ]]

The generated side of `try: return 10 // x  except ZeroDivisionError: return -1`, from `pass_try_fn.py`, keeping only the lines the `try` emitted itself (the `...` lines are its body and handler statements):

[[ S["pass_try_fn.py"]["3"].own_html ]]

```mermaid How a failure inside a call reaches a handler. Nothing in between runs: the frames of the functions called since exc_push are discarded by restoring rsp.
flowchart TB
  push["try: call exc_push(.Ltry_handler_N)"] --> body["body: ... call fn_g ... call int_floordiv"]
  body -- "divisor is 0" --> az["abort_zero: eax = 6"]
  az --> chk{"exc_check:<br/>a handler on the stack?"}
  chk -- "no" --> exit["write 'aython: ZeroDivisionError'<br/>exit status 1"]
  chk -- "yes" --> restore["pop it; restore rbp, rsp;<br/>jmp handler, exc_kind = 6"]
  restore --> disp{"handler: compare exc_kind<br/>with each except clause"}
  disp -- "match" --> h["handler body"]
  disp -- "no match" --> prop["exc_propagate:<br/>exc_check again, next handler"]
  body -- "no failure" --> pop["call exc_pop; skip the handlers"]
  class push,restore,disp accent
  class exit bad
```

The rest follows from that mechanism:

- **Matching is by number.** `except (KeyError, IndexError)` is two compares. `except RuntimeError` also matches `RecursionError` and `NotImplementedError`, the only parent-and-child pairs among the supported kinds, and `except Exception` or a bare `except` matches everything without a compare.
- **The kind is saved per `try`.** The handler's first act is to copy `exc_kind` into a slot reserved for this nesting level, so a nested `try` inside the handler cannot lose it; a bare `raise` reloads it from there.
- **`finally` is emitted more than once**: on the normal path, after each handler, and on the unwind path, which then re-raises the saved kind with `exc_raise`. A `return` inside a `try` pops the handler and runs the `finally` body before jumping to the epilogue.
- **What unwinding skips.** Restoring `rsp` does not run the epilogues of the discarded frames, so their locals and half-evaluated temporaries are never released. The docstring of `_emit_try` says it directly: such locals "leak by design (the frame is discarded whole)". The memory stays allocated in the arena; the program's output is unaffected.

## Comprehensions are loops

A comprehension compiles inline into the enclosing function: an empty result, one `for`-style loop per `for` clause, nested, and an insert at the innermost level (`list_append`, `obj_setitem` or `set_add`). Each loop level takes [[ C.comp_level ]] temporaries (iterable, counter, length snapshot, index, two for unpacking, two for the filter), and the element expression evaluates above all of them. This is the skeleton of `print([i * 2 for i in [1, 2, 3]])`:

[[ S["pass_comprehension.py"]["2"].skeleton_html ]]

The first `list_new` is the comprehension's result. The second, with the three `list_append` calls after it, builds the display `[1, 2, 3]` that the loop walks. From the `obj_len` length snapshot on, it is the loop, with the same live-length check as `for`, and the `list_append` near the end is the comprehension's insert. Because the loop variable is an ordinary slot of the enclosing function, it is still there after the comprehension, holding its last value, where CPython gives a comprehension its own scope. Generator expressions are refused by the frontend (`lazy iterator out of scope`): there is no object that could hold a paused loop.

## Classes and methods

An instance is a dict. `c = Counter()` in `pass_class_basic.py` emits a `dict_new`, a call to the flattened `__init__` with the dict as its first argument, and a check that `__init__` returned `None`:

[[ S["pass_class_basic.py"]["12"].html ]]

The dict gets a second reference before the call (`split ownership`), because the call adopts one: `__init__` releases its `self` when it returns, and the other reference becomes the value of `Counter()`. `Counter()` passes no argument for `start`, which has a default, so this call goes through the general mode. Class-level constants, when a class has any, are stored into the fresh dict before the call, base classes first.

A method call is an ordinary function call with the receiver as the first argument. The name alone decides which function: method names are unique in the program, so `c.bump(5)` can only be `fn_Counter__bump`:

[[ S["pass_class_basic.py"]["14"].html ]]

Attribute access, `self.n`, is a dict lookup by the string `"n"` (`_emit_attr_load`), which is why a missing attribute aborts `KeyError`.

## Small patterns that save calls

The code generator does no general optimisation, but a few patterns are emitted in a cheaper form when the saving is provable. Each keeps the result identical to the general form:

| Pattern | General form | Emitted form | Where |
|---|---|---|---|
| `local < 2` (`<`, `<=`, `>`, `>=` against an exact `int` literal) | incref the local, box the literal, `obj_lt`, release both | `obj_lt_imm` borrows the slot and takes the literal as a raw number in `rsi` | `_emit_compare_imm` |
| `return local` | incref for the return slot, decref in the epilogue | move the reference, leave `None` in the slot | `_emit_return` |
| `if`/`while` test that is a comparison or `not` | release the test value | skip it: the value is an immortal bool | `_test_yields_immortal` |
| An integer from -5 to 256 | allocate a box | `int_new` returns a prebuilt immortal box | `runtime.s` `int_new` |

The literal must be an exact `int`: `True` is an `int` subclass in Python, and the raw-bound helper's payload compare must match what the boxed helper would do. The runtime side of the same effort, helpers that test for ints before anything else, is in [The runtime](/report/runtime/); what each change was worth, measured on native hardware, is in [How fast](/report/speed/).

## What the code generator does not do

| It does not | Consequence | Recorded in |
|---|---|---|
| Keep values in registers across statements | Every value goes through memory; the frame is large | `_frame_bytes`, `_emit_binary` |
| Free the locals of frames discarded by an exception | Those objects stay allocated until exit | `_emit_try` docstring |
| Guard recursion depth | Very deep recursion crashes instead of raising `RecursionError` | `_emit_function` docstring |
| Inline or specialise calls | Every call has a frame, an arity check and an epilogue | [How fast](/report/speed/) |
| Collect reference cycles | A list containing itself is never freed | [Objects in memory](/report/objects/) |
| Decide which names are assigned on a path | A maybe-unassigned name reads `None` | `_prologue_lines` docstring |

## Where this lives

| Concept | Where |
|---|---|
| Whole-file emission | [`codegen.generate`](repo:src/aython/codegen.py) |
| Frame layout and size | `Frame`, `_slot`, `_temp`, `_ret_slot`, `_frame_bytes`, `SLOTS_PER_NODE`, `SPARE_SLOTS`, `EXC_SAVE_SLOTS` |
| Prologue and epilogue | `_prologue_lines`, `_epilogue_lines` |
| Expressions into owned `rax` | `_emit_expr`, `_emit_constant`, `_emit_binary`, `OWN_*` |
| Assignment | `_emit_assign_name`, `_emit_augassign`, `_emit_assign_unpack` |
| Branches and loops | `_emit_if`, `_emit_while`, `_emit_for`, `_test_yields_immortal`, `_next_label` |
| Calls | `_emit_user_call`, `_emit_fast_call`, `_emit_general_call`, `_emit_general_bind`, `REG_ARG_ORDER`, `GENERAL_ARGC` |
| Functions and returns | `_emit_function`, `_emit_return`, `_emit_def_defaults` |
| Exceptions | `_emit_try`, `_emit_raise`, `EXC_KIND_IDS`; `exc_push`, `exc_pop`, `exc_check`, `exc_propagate`, `abort_*` in [`runtime.s`](repo:runtime.s) |
| Comprehensions | `_emit_comprehension`, `_emit_comp_level`, `COMP_LEVEL_TEMPS`, `COMP_BODY_TEMPS` |
| Classes | `_class_tables`, `_emit_class_inst`, `_emit_class_values`, `_emit_method_user_call`, `_emit_attr_load` |
| The data on this page | [`docsite/figures/emitter.py`](repo:docsite/figures/emitter.py), [`docsite/figures/_spans.py`](repo:docsite/figures/_spans.py) |

## Check yourself

[[ quiz([
  {"q": "In `x = 6 * 7`, the product is parked in `[rbp-40]` before the old `x` is released, then reloaded into `rax`. Why not keep it in `rax`?",
   "choices": ["`rax` is too small for a pointer", "`aython_decref` is a call, and `rax` is a caller-saved register the call may overwrite", "The assembler does not allow `mov [rbp-8], rax` after a call"],
   "answer": 1,
   "explain": "Under System V, `rax`, `rcx`, `rdx`, `rsi`, `rdi` and `r8` to `r11` belong to the callee. The code generator never relies on a value surviving a call in a register; it parks every live value in a frame slot first."},
  {"q": "A call `f(a, b)` to a plain two-parameter function. Where does the callee find the number of arguments, and what does it do with a wrong one?",
   "choices": ["In `rcx`; it ignores extra arguments", "In `r10d`; `cmp r10d, 2` then `jne abort_type`, which raises `TypeError`", "On the stack above the return address; it returns `None`"],
   "answer": 1,
   "explain": "The count travels in `r10d` because System V leaves that register free at a call. `-1` there instead means general mode: a positional list in `rdi` and a keyword dict in `rsi`."},
  {"q": "Why does `_emit_if` park the result of `aython_not`, release the test value, and reload before the `cmp`, rather than compare straight after `aython_not`?",
   "choices": ["To keep `rsp` aligned", "Because the release is a call, a call overwrites the flags, and no call may sit between the `cmp` and the jump that reads it", "Because `aython_not` returns its answer in memory"],
   "answer": 1,
   "explain": "The flags register holds the result of the last compare. Any helper call in between would destroy it, so the order is always: park, release, reload, compare, jump."},
  {"q": "In `fn_fib`, how many increfs does `return n` emit?",
   "choices": ["One: the return slot needs its own reference", "None: the slot's reference moves to the return slot and the slot is left holding `None`", "Two: one for the caller and one for the epilogue"],
   "answer": 1,
   "explain": "Return-local forwarding. The net effect on the count is the same as incref-then-decref, with two fewer calls; the epilogue's `decref` of the now-`None` slot does nothing."},
  {"q": "`g(0)` divides by zero inside a `try` in `main_main`. What happens to `fn_g`'s local variables?",
   "choices": ["`fn_g`'s epilogue runs and releases them before the handler", "They are never released: `exc_check` restores the `rsp` saved by `exc_push`, which discards `fn_g`'s frame without running its epilogue", "The handler releases them by walking the stack"],
   "answer": 1,
   "explain": "Unwinding is two register restores and a jump. Nothing in the discarded frames runs, so what they owned stays allocated; `_emit_try` documents this as a leak by design. Output is unaffected."},
]) ]]

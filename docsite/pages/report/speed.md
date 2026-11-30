<p class="lede">An aython program is a native executable with no interpreter in it, so it is tempting to assume it is fast. It is not automatically: every value is a boxed object, every assignment releases the old value with a call, and no call is ever inlined. This chapter shows how the executables are timed against CPython, how to read the ratios that come out, what the recorded numbers are, and which design choices make them what they are.</p>

Speed was never the goal of the subset: the [correctness rule]([[ root ]]report/judge/) comes first, and [docs/bench-design.md](repo:docs/bench-design.md) says the harness exists "so the first optimization has something to move". But a compiler that cannot say how fast its output runs, or why, is hiding something. The numbers below are the only timings on this site. They are wall-clock seconds recorded on native x86-64 Linux, on one machine; nothing here was timed under emulation, and nothing was timed for this page.

## How a program is timed

`uv run aython bench` takes each program in [bench/programs/](repo:bench/programs), builds it once with the judge's `build_program`, and then times both sides in rounds. It does not compare output: `bench-design.md` requires a program to pass `aython check` before it is added, and the harness itself only requires each run to exit 0 (`time_argv` runs it with `check=True`).



[[ pydef("src/aython/bench.py", "bench_one") ]]

Each round runs the ELF and `python3 <program>` once each, as separate processes, timed with `time.perf_counter` around `subprocess.run` (`time_argv`). Three choices shape the result:

| Choice | What it does | What it protects against |
|---|---|---|
| Alternate the order | Even rounds run the ELF first, odd rounds CPython first | Slow drift (a warming CPU, a background job starting) always landing on the same side |
| Keep the best round | `min` over the rounds of each side | Rounds where something else took the core; for a short program the minimum is the run with the least interference |
| Time the whole process | From `fork`/`exec` to exit, including loading and start-up | Nothing; this is what a user waits for, and it is the reason small programs say little (below) |

The figure reported per program is the **ratio of the two best times, ELF over CPython**. Below 1 the ELF was faster; above 1 CPython was. `0.50x` means the ELF took half as long, `2.00x` twice as long. The report also lists every round, so a run whose rounds split into two clusters cannot hide behind its minimum.

## The recorded numbers

The results file is [[ data.bench.machines[0].file ]], best of [[ data.bench.machines[0].rounds ]] rounds, on `[[ data.bench.machines[0].machine ]]`:

| Program | ELF best | CPython best | ELF / CPython |
|---|---|---|---|
[% for r in data.bench.machines[0].rows -%]
| `[[ r.program ]]` | [[ "%.3f" | format(r.elf_s) ]] s | [[ "%.3f" | format(r.py_s) ]] s | [[ "%.2f" | format(r.ratio) ]]x |
[% endfor %]

[% if data.bench.unrecorded %]
[[ data.bench.unrecorded | length ]] programs in `bench/programs/` have no row in that file: [% for p in data.bench.unrecorded %][% if not loop.first %], [% endif %]`[[ p ]]`[% endfor %]. Each isolates one cost; their timings are recorded only in `bench-design.md`, in its optimisation sections and its table of discriminating programs.
[% endif %]

[% if data.speed.results_stage is not none and data.speed.results_stage + 1 < data.speed.stages | length %]
::: warning The results file is older than the code
Its `fib30.py` ratio is the one `bench-design.md` records after the **[[ data.speed.stages[data.speed.results_stage].title ]]**. The [[ data.speed.stages | length - data.speed.results_stage - 1 ]] optimisations recorded after it are in the current code but not in this file; their effect is recorded only as before/after tables in `bench-design.md`, shown further down. Read the table above as one consistent snapshot of an earlier state, not as the current code's speed.
:::
[% endif %]

<figure class="widget">
<div data-widget="bench" data-program="fib30.py"></div>
<figcaption>ELF time over CPython time for every recorded program, on a log scale centred on 1x. Pick a program (or use the arrow keys) to see what its loop makes the ELF do, its source, all [[ data.bench.machines[0].rounds ]] rounds of both sides, and the helper calls one pass of its loop makes in the assembly the current codegen emits.</figcaption>
</figure>

## Reading a ratio: three regimes

`bench-design.md` names three regimes, and the recorded file shows all three.

**Start-up dominated.** CPython has to start an interpreter, set up its runtime and import its start-up modules before it runs the first line; the ELF starts at `main` with only crt and libc initialisation in front of it. A program that finishes in a few milliseconds measures that difference and almost nothing else. The smallest CPython time in the file is [[ "%.3f" | format(data.bench.machines[0].rows | map(attribute="py_s") | min) ]] s, and since every CPython round includes the start-up, that is an upper bound on what start-up costs on that machine. Ratios near 0.1x say only that the process starts quickly.

There is a second reason to distrust those rows: `bench` records three decimals, so an ELF best of `0.001 s` means anywhere from half a millisecond to one and a half. A ratio computed from it can be off by a factor of three.

**Flat native loops.** `sum10m.py` runs ten million passes of `total = total + i`. The loop is a fixed sequence of helper calls with no dispatch between them, against CPython's bytecode interpreter. The ELF wins, modestly, once start-up stops mattering.

**Call-heavy code.** `fib30.py` spends its time building and tearing down frames, adopting arguments and releasing locals. Every ownership transfer is an explicit call and no call is inlined or specialised, so this is where the ELF has the most per-operation overhead.

### Separating start-up from work

Each start-up-sized program has a scaled-up sibling running the same code: `sumloop.py` (100,000 passes) with `sum10m.py` (10,000,000), and `fib20.py` with `fib30.py`. If a program's time is a fixed start-up cost plus a constant cost per unit of work, two sizes are enough to separate the two: the difference in time over the difference in work is the cost per unit, and what is left of the small program's time is start-up. Applied to the recorded file:

[% macro start(small, big, side) -%]
[%- set a = data.bench.by_program[small] -%][%- set b = data.bench.by_program[big] -%]
[%- set wa = (data.speed.programs | selectattr("name", "equalto", small) | first).work -%]
[%- set wb = (data.speed.programs | selectattr("name", "equalto", big) | first).work -%]
[%- set ta = a.elf_s if side == "elf" else a.py_s -%][%- set tb = b.elf_s if side == "elf" else b.py_s -%]
[[ ta - wa * (tb - ta) / (wb - wa) ]]
[%- endmacro %]
[% macro per(small, big, side) -%]
[%- set a = data.bench.by_program[small] -%][%- set b = data.bench.by_program[big] -%]
[%- set wa = (data.speed.programs | selectattr("name", "equalto", small) | first).work -%]
[%- set wb = (data.speed.programs | selectattr("name", "equalto", big) | first).work -%]
[%- set ta = a.elf_s if side == "elf" else a.py_s -%][%- set tb = b.elf_s if side == "elf" else b.py_s -%]
[[ (tb - ta) / (wb - wa) ]]
[%- endmacro %]

| Pair | Unit of work | Side | Fitted start-up | Fitted cost per unit |
|---|---|---|---|---|
[% for small, big, unit in [("sumloop.py", "sum10m.py", "loop pass"), ("fib20.py", "fib30.py", "call of `fib`")] -%]
[% if small in data.bench.by_program and big in data.bench.by_program -%]
| `[[ small ]]` / `[[ big ]]` | one [[ unit ]] | ELF | [[ "%.1f" | format(start(small, big, "elf") | float * 1000) ]] ms | [[ "%.1f" | format(per(small, big, "elf") | float * 1e9) ]] ns |
| | | CPython | [[ "%.1f" | format(start(small, big, "py") | float * 1000) ]] ms | [[ "%.1f" | format(per(small, big, "py") | float * 1e9) ]] ns |
[% endif -%]
[% endfor %]

`fib(20)` makes [[ "{:,}".format(data.speed.fib_calls["20"]) ]] calls and `fib(30)` makes [[ "{:,}".format(data.speed.fib_calls["30"]) ]] (each call of `fib(n)` with `n` of 2 or more makes two more), which is the unit for the second pair. Two points and one millisecond of resolution make this a rough reading, not a measurement, but it shows what the headline ratios hide. The ratio of the fitted per-unit costs, ELF over CPython, is [[ "%.2f" | format(per("sumloop.py", "sum10m.py", "elf") | float / per("sumloop.py", "sum10m.py", "py") | float) ]] for the loop and [[ "%.2f" | format(per("fib20.py", "fib30.py", "elf") | float / per("fib20.py", "fib30.py", "py") | float) ]] for the call. So the `fib30.py` ratio of [[ "%.2f" | format(data.bench.by_program["fib30.py"].ratio) ]]x understates the per-call gap in that file: about [[ "%.0f" | format(100 * start("fib20.py", "fib30.py", "py") | float / data.bench.by_program["fib30.py"].py_s) ]]% of CPython's `fib30.py` time is start-up, which the ELF does not pay.

## Where the time goes in one loop pass

Speed questions are answered by reading the generated code. This is one pass of `sum10m.py`'s loop as the current frontend and codegen emit it, from the loop's top label to its end label:

[[ emit("bench/programs/sum10m.py", label=".Lwhile_top_1") ]]

[% set s10 = data.speed.programs | selectattr("name", "equalto", "sum10m.py") | first %]
That is [[ s10.calls_per_pass ]] calls per pass: [% for fn, n in s10.calls.items() %][% if not loop.first %], [% endif %]`[[ fn ]]` ×[[ n ]][% endfor %]. They come from three rules the code generator applies everywhere, explained in the [codegen chapter]([[ root ]]report/codegen/):

- **A test produces an object.** `i < 10000000` returns the immortal `True` or `False`; `aython_not` normalises it and the jump compares against `False`'s address. Because both results are immortal, the test value needs no `decref`.
- **Reading a name produces an owned temporary.** `total + i` increfs both operands into temporaries, calls `int_add`, and decrefs both temporaries afterwards. Each incref is matched by a decref of the same temporary, so the pair changes nothing the program can see. `bench-design.md` records that removing such pairs was examined and not implemented: across the hot paths the code generator cannot prove which pairs cancel (an assignment's `decref`, for one, releases a value that is really dead).
- **Assignment releases the old value.** `total = ...` decrefs whatever `total` held before storing the new pointer. Once `total` passes 256 that object is a real heap int, so the `decref` frees it and the next `int_new` takes the same header back off the free list.

Every one of those calls is a `call`/`ret` pair, a few register moves and a tag compare. CPython runs the same loop as a handful of bytecodes, each with its own dispatch, but with no separate call per refcount change. Neither side is doing much work per pass; what differs is how the bookkeeping is spent.

## The optimisations, and how each one works

`bench-design.md` records four rounds of optimisation, each as a contained change with a before/after measurement on the reference machine. Each table below is that document's record, best of 5, before and after the change in the same session. The rounds were measured on different days, so compare within a row, not across tables: the document itself says relative movement is the signal, because absolute bests drift with code layout from day to day.

### Small ints, and the first skipped decref

Most integers a program touches are small: counters, bounds, indexes, `0` and `1`. The runtime keeps a table of 262 prebuilt int objects for -5 to 256, as CPython does, and `int_new` returns one of them instead of allocating:

[[ runtime("int_new") ]]

The cached objects carry the immortal sentinel as their refcount, so `aython_incref` and `aython_decref` return immediately for them, as they do for `True`, `False` and `None`. The cache covers the same range as CPython's, so `is` between two small ints answers as CPython does, and `==` compares ints by value either way. The same round stopped emitting the `decref` of `aython_not`'s result in `if`, `while`, `and` and `or` tests, since that result is always an immortal bool.

[% for row in data.speed.stages[0].rows %]
Recorded effect: `[[ row.program ]]` [[ "%.3f" | format(row.before_s) ]] s → [[ "%.3f" | format(row.after_s) ]] s, ratio [[ "%.2f" | format(row.ratio_before) ]]x → [[ "%.2f" | format(row.ratio_after) ]]x.
[% endfor %]

### Arguments in registers

A user call first passed every argument on the stack: a pad for alignment on odd counts, one `push` per argument, an `add rsp` to clean up, and a load-then-store in the callee. Now up to six arguments travel in the System V registers (`rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`) with the count in `r10d`, and the callee checks the count before adopting them. In `fib30.py` the call site and the callee's fast path are:

[[ emit("bench/programs/fib30.py", label="fn_fib", around="init n = None|r10d, 1|call fn_fib|adopted not increfed|jmp .Lbody_fn_fib", context=1) ]]

The arity check is one `cmp` and one `jne` that is never taken. Specialising it away was considered twice and rejected; the second time it was measured, by hand-editing the generated assembly, and replacing the ten bytes with ten `nop`s timed the same as keeping them. `bench-design.md` also says this round let adopted parameter slots skip their `None` initialisation. In the current code they do not: every function now also has a general entry (`r10d = -1`) that binds keyword and `*args` calls from a list and a dict, and that path releases each slot's initial `None` before storing, so the prologue initialises every slot again (`fn_fib` above still stores `n = None` first). The document records that the skip measured flat on its own, so nothing is lost.

| Program | ELF before | ELF after | Ratio before → after |
|---|---|---|---|
[% for row in data.speed.stages[1].rows -%]
| `[[ row.program ]]` | [[ "%.3f" | format(row.before_s) ]] s | [[ "%.3f" | format(row.after_s) ]] s | [[ "%.2f" | format(row.ratio_before) ]]x → [[ "%.2f" | format(row.ratio_after) ]]x |
[% endfor %]

### Int-first arithmetic, leaner boxing, cheaper lookups

`int_add` used to test its operands against every sequence type before reaching the add. Now the int and bool tags are tested first and fall straight through to the shared compute block, which adds with the overflow flag watched; floats, lists, tuples and strings take the slow path:

[[ runtime("int_add", around="Fast path first|^\\.Ladd_(lint|seq|compute):|jo abort_overflow", context=3) ]]

`int_new`'s allocating path also stopped saving four registers it never used: the `int_new` listing earlier on this page pushes only `rbp` and `rbx`, the one callee-saved register that path uses. And `dict_lookup` gained a pointer-identity check before it compares hashes: the same object is always equal to itself, so a small-int key, or `d[k]` inside `for k in d`, never reaches `obj_eq`:

[[ asmfile("runtime.s", lines=data.speed.lines.dict_lookup) ]]

| Program | ELF before | ELF after | Ratio before → after |
|---|---|---|---|
[% for row in data.speed.stages[2].rows -%]
| `[[ row.program ]]` | [[ "%.3f" | format(row.before_s) ]] s | [[ "%.3f" | format(row.after_s) ]] s | [[ "%.2f" | format(row.ratio_before) ]]x → [[ "%.2f" | format(row.ratio_after) ]]x |
[% endfor %]

### The call tax: return forwarding and raw-bound tests

Two kinds of ownership traffic were invisible to the program and still cost calls on every function return and every loop test.

`return n` used to incref `n` into the return slot and then decref it again in the shared epilogue: net zero, two calls. Now `_emit_return` moves the pointer instead and leaves the slot holding the immortal `None`, whose epilogue `decref` returns at the sentinel check.

`n < 2` used to box the `2` with `int_new`, incref `n` into a temporary, compare, and release both: six calls. When the left side is a plain name and the right side an exact `int` constant, the code generator now passes the slot pointer and the raw constant to a leaf helper:

[[ pydef("src/aython/codegen.py", "_emit_compare_imm") ]]

[[ runtime("obj_lt_imm") ]]

Both show up in `fn_fib`'s base case:

[[ emit("bench/programs/fib30.py", label=".Lbody_fn_fib", around="obj_lt_imm|raw bound|ownership moves|slot waits", context=1) ]]

Every `while i < N` loop in the benchmarks takes the raw-bound path too, which is why programs with no user calls at all moved in this round.

| Program | ELF before | ELF after | Ratio before → after |
|---|---|---|---|
[% for row in data.speed.stages[3].rows -%]
| `[[ row.program ]]` | [[ "%.3f" | format(row.before_s) ]] s | [[ "%.3f" | format(row.after_s) ]] s | [[ "%.2f" | format(row.ratio_before) ]]x → [[ "%.2f" | format(row.ratio_after) ]]x |
[% endfor %]

### What was tried and not kept

| Idea | Outcome | Reason recorded in bench-design.md |
|---|---|---|
| Fast paths for 0, 1 and 2 arguments that skip the arity check | Rejected twice | The check is one compare and a never-taken branch; replacing it with `nop`s timed the same |
| Eliding incref/decref pairs | Not implemented | The hot pairs are not provably balanced: an assignment's `decref` releases a value that is really dead |
| Leaving the last argument in `rax` instead of a temporary | Dropped | Measured flat on `fib30.py`: the memory operations all hit L1 |
| A frameless fast path for leaf functions | Rejected on analysis | Slots must be addressable across helper calls, and a function with `try` needs `rbp` for the unwinder; it would save three instructions per call |
| Removing the epilogue `decref` of a forwarded slot | Half done | The slot provably holds `None`, but the epilogue is shared by every return path, so the call stays |

`bench-design.md` also records a warning about method: the `callnull.py` loop proved so sensitive to code layout on that machine that shifting bytes without changing what executes moved it by up to 30%. Attributions were therefore checked with hand-edited single-change assemblies and `nop` controls, and with medians over interleaved pinned-core rounds, not with best-of-N alone.

## What the numbers do not say

- **Anything about another machine.** One machine, one day per table. The results file names its machine; rerun before quoting.
- **Anything about small programs' code.** Below a few hundred milliseconds the ratio is mostly start-up.
- **Variance.** Best-of-N flatters both sides equally and hides spread; the per-round lists exist so a reader can look.
- **Anything from CI.** CI runs `aython bench --quick` (two programs, one round) only to see that the harness still works, and never reads a number: timing on shared runners is noise.
- **How aython compares with other compilers.** Only CPython is measured.

Where aython is slower or faster is a property of the design: boxed values, an explicit call for every ownership change, no inlining, no specialisation. The [divergences chapter]([[ root ]]report/limits/) lists what that design gives up in behaviour; this chapter is what it gives up, and gains, in time.

## Where this lives

| Concept | Where |
|---|---|
| The harness | [src/aython/bench.py](repo:src/aython/bench.py) `bench_one`, `time_argv`, `render_markdown`; [src/aython/cli.py](repo:src/aython/cli.py) `bench` |
| The programs | [bench/programs/](repo:bench/programs) |
| The recorded results | [bench/results/](repo:bench/results) |
| Method, regimes, every optimisation | [docs/bench-design.md](repo:docs/bench-design.md) |
| Small-int cache | [runtime.s](repo:runtime.s) `small_ints`, `int_new` |
| Immortal test values | [src/aython/codegen.py](repo:src/aython/codegen.py) `_test_yields_immortal` |
| Register arguments | `codegen.py` `_emit_fast_call` (call site), `_emit_function` (callee prologue and adoption), `REG_ARG_ORDER` |
| Int-first arithmetic | `runtime.s` `int_add`, `int_mul`, the ordering compares |
| Identity-first dict lookup | `runtime.s` `dict_lookup` |
| Return forwarding | `codegen.py` `_emit_return` |
| Raw-bound tests | `codegen.py` `_emit_compare_imm`, `_CMP_IMM_HELPERS`; `runtime.s` `obj_lt_imm`, `obj_le_imm`, `obj_gt_imm`, `obj_ge_imm` |
| This page's data | [docsite/figures/bench.py](repo:docsite/figures/bench.py), [docsite/figures/speed.py](repo:docsite/figures/speed.py) |

## Check yourself

[[ quiz([
  {"q": "`dictbench.py` records an ELF best of " ~ ("%.3f" | format(data.bench.by_program["dictbench.py"].elf_s)) ~ " s and a CPython best of " ~ ("%.3f" | format(data.bench.by_program["dictbench.py"].py_s)) ~ " s. What does its ratio mostly measure?",
   "choices": ["How fast aython's dict probe is", "How long CPython takes to start, against an ELF that starts almost immediately", "The cost of `int_add`"],
   "answer": 1,
   "explain": "The whole program takes about a millisecond on the ELF. CPython's time is dominated by starting the interpreter, and three-decimal rounding makes the ELF figure itself uncertain by a factor of three."},
  {"q": "Why does `bench` alternate which side runs first in each round?",
   "choices": ["So that slow drift in the machine does not always favour the same side", "So that CPython's caches are warm", "Because the ELF must run before CPython to be checked"],
   "answer": 0,
   "explain": "Even rounds run the ELF first, odd rounds CPython first. A machine that slows down or speeds up over the run then affects both sides alike."},
  {"q": "In `while i < 10000000:`, what does the current code pass to `obj_lt_imm`?",
   "choices": ["Two boxed ints, both owned", "The slot pointer for `i`, borrowed, and the raw integer 10000000 in `rsi`", "The raw value of `i` and a boxed 10000000"],
   "answer": 1,
   "explain": "`_emit_compare_imm` loads the slot into `rdi` without an incref and the constant into `rsi` with `movabs`; no box is made and nothing needs releasing."},
  {"q": "`fib30.py` has a ratio above 1 in the recorded file. Why does the fitted per-call cost put the ELF further behind than the ratio does?",
   "choices": ["Because the ELF's start-up is slower than CPython's", "Because CPython's total includes several milliseconds of start-up the ELF does not pay, which dilutes the per-call difference in the ratio", "Because the ratio is taken over medians"],
   "answer": 1,
   "explain": "Total time is start-up plus work. CPython pays more start-up, so its total is closer to the ELF's than its per-call cost is."},
  {"q": "`return n` in a function used to cost an incref and an epilogue decref. What does it cost now?",
   "choices": ["No incref: the pointer moves to the return slot, the variable's slot is set to the immortal `None`, and the epilogue's `decref` of that slot returns at once", "One incref", "One decref, in the caller"],
   "answer": 0,
   "explain": "`_emit_return` moves the owned reference; the slot's `decref` in the shared epilogue then sees `None` and returns at the sentinel check."},
]) ]]

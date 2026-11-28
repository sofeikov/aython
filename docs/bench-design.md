# Bench design: how aython times itself against CPython

`uv run aython bench` builds each program in `bench/programs/` once, then
times the ELF and `python3` on the same source in alternating order
(even rounds run the ELF first, odd rounds CPython first), reporting the
best (minimum) round per side. Alternation cancels slow machine drift;
the minimum discards the runs where something else stole the core.

## Reading a ratio

Ratio is ELF best divided by CPython best, wall-clock seconds on native
x86-64 Linux. Below 1 favors the ELF, above 1 favors CPython.

Three regimes show up, and the current numbers (see
`bench/results/`) exhibit all three:

- **Startup-dominated.** Tiny programs finish before CPython finishes
  starting: the interpreter pays ~10 ms of startup while the ELF begins
  at `_start` with no runtime to initialize. Ratios near 0.1x say almost
  nothing about generated code quality — only that the process starts.
- **Flat native loops.** A tight loop of boxed-integer arithmetic
  compiles to a short native loop with no dispatch: one bounds-checked
  add per iteration against CPython's per-bytecode dispatch. The ELF
  wins modestly here even after startup stops mattering.
- **Call-heavy code.** Recursive `fib(30)` spends its time building and
  tearing down frames, adopting arguments, and releasing locals. The
  ELF's per-call bookkeeping currently costs more than CPython's,
  because every ownership transfer is explicit and no call is ever
  inlined or specialized.

## What the numbers do not say

- Nothing about one machine generalizes to another. Rerun on yours
  before quoting anything; the results file names its machine.
- Best-of-N flatters both sides equally and hides variance. The
  per-round table underneath exists so a bimodal run cannot hide.
- CI never compares numbers. Timing on shared runners is noise, so the
  `ci.yml` bench step runs `--quick` (builds, runs once, checks nothing
  numeric). Numeric claims only ever come from a quiet native machine.
- Speed was never the MVP's goal. The harness exists so the first
  optimization has something to move — and to keep every later one
  honest. The first one has now landed (see below).

## First optimization: small ints plus fewer no-op calls

Profiling `fib30` by reading the generated `fn_fib` showed ~6 fresh int
boxes per call (literals plus arithmetic results) and one provably
no-op `decref` per branch test. Two contained changes, both
CPython-identical in spirit:

- A small-int cache: `-5..256` are immortal singletons (262 prebuilt
  24-byte objects), so `int_new` returns shared instead of allocating.
  Identity is unobservable (no `is`; `==` is by value), and the sentinel
  refcount makes incref/decref no-ops, exactly like `True`/`False`.
- Skipping the `aython_not` result `decref` in `if`/`while`/`and`/`or`
  tests: `aython_not` provably returns only immortals, so the call was
  pure overhead. The generated comment now says so at each site.

Result on the reference machine: `fib30` best 0.085s → 0.076s (~10%,
ratio 1.64x → 1.48x), `sum10m` unchanged (0.68x). Small and honest: the
call path still dominates, which is where the next optimization goes.

## Adding a program

Drop a straight-line-plus-branches `.py` file in `bench/programs/`.
It must pass `uv run aython check` first (correctness before timing,
always). Size it so the slower side takes at least a few hundred
milliseconds: below that you are timing process startup, which is a
legitimate but separate story — pair such programs with a scaled-up
sibling the way `fib20`/`fib30` and `sumloop`/`sum10m` pair up.

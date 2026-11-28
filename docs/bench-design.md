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
  at `main` with only crt and libc init to pay. Ratios near 0.1x say almost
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

## Second optimization: arguments in registers

The stack-passing sequence cost every call a pad (`sub rsp, 8` on odd
counts), N pushes, a cleanup `add rsp`, and N load-then-store adopts in
the callee — plus a `None` init store per param that adoption
immediately overwrote. The new layout passes up to six arguments in the
SysV registers (`rdi, rsi, rdx, rcx, r8, r9`, count still in `r10d`);
wider calls keep the old stack layout behind the same length test, and
the callee arity-checks before adopting either way, so a wrong-count
call aborts before touching either layout. No stack traffic means the
odd-count pad and the cleanup disappear with it (`rsp` never moves, so
alignment holds by itself), and the callee adopts with one store per
arg while the prologue skips the `None` init for adopted param slots.

What was tried and what moved:

- The pad could not be removed on its own — any stack sequence needs
  it for 16-alignment. It fell out of the register layout instead.
- Arity-check specialization (0/1/2-arg fast paths) was rejected: the
  check is one `cmp` plus one `jne`, not worth a second code path.
- Incref/decref elision was examined and not implemented: the hot
  pairs are not provably balanced (an assignment's `decref` releases
  a genuinely dead value; statement-position `None` decrefs are cold).
- Skipping the param `None` init measured ~flat on its own (ablated:
  `fib30` 0.073s both ways), so it ships as dead-store hygiene, not
  as the win. Nearly all of the gain below is the register passing.

Result on this machine (i5-14600KF, CPython 3.14.4, best of 5):

| Program | ELF before (s) | ELF after (s) | Ratio before → after |
|---|---|---|---|
| `fib30.py` | 0.075 | 0.073 | 1.44x → 1.39x |
| `callnull.py` | 0.147 | 0.133 | 0.63x → 0.58x |
| `callargs4.py` | 0.153\* | 0.168 | 0.70x → 0.77x\* |
| `sum10m.py` | 0.327 | 0.323 | 0.66x → 0.67x |

\* `callargs4`'s "before" 0.153s was machine noise: a same-session A/B
retest measured base 0.168s vs opt 0.169s (flat), while the same
retest reproduced the narrow-call wins (`callnull` 0.143s → 0.124s,
`fib30` 0.075s → 0.072s). The pattern is consistent: the change removes
per-call *fixed* costs (pad/push/cleanup/init), so 1-arg calls
(`fib`, `ident`) move ~4–13% while 4-arg calls barely notice — their
time is dominated by per-argument evaluation, which is unchanged.

`sum10m` did not move (no user calls at all: its loop is
`int_add`/`int_new`/`decref` traffic, untouched), and neither did the
flat-loop newcomers below — which is the point of keeping them: they
confirm the change touched only the call path.

## Third optimization: int-first arithmetic, leaner boxing, cheaper tests

With calls in registers, profiling (by reading the generated `fib30`
and `dictlookup` loops) showed the next costs sitting in three places:
integer helpers checking sequence tags they never match, `int_new`
saving registers it never touches, and one no-op `decref` per branch
test plus two `numeric_value` calls per comparison. Four contained
changes, all semantics-preserving:

- `int_add`/`int_mul` (and the four ordering compares) check int-like
  tags first and fall through to a shared compute block; the list /
  tuple / str dispatch runs only on the slow path (`int_sub` was
  already int-first, so it needed nothing). The int path skips six
  tag compares plus the `check_intlike` call.
- `int_new`'s alloc path dropped four dead callee-saved pushes
  (`r12`–`r15` were saved and restored but never read; `push rbp` +
  `push rbx` already keeps 16-byte alignment).
- `if`/`while` tests that are comparisons or `not` skip the test-value
  `decref`: those helpers return only immortal `True`/`False`, so the
  call was a provable no-op (same rule the `aython_not` result already
  used). The `_test_yields_immortal` predicate in `codegen.py` records
  exactly which test shapes qualify.
- `dict_lookup` takes a pointer-identity fast path (identical objects
  are always equal — small-int singletons and `for k in d: d[k]` never
  reach `obj_eq` now), compares the `obj_eq` result directly instead of
  spilling plus a no-op `decref` plus reload (both helpers return only
  immortal bools by construction), and parks the capacity mask instead
  of reloading it every probe step.

Result on this machine (i5-14600KF, CPython 3.14.4, best of 5; before
= second-optimization code, after = this slice):

| Program | ELF before (s) | ELF after (s) | Ratio before → after |
|---|---|---|---|
| `fib30.py` | 0.073 | 0.068 | 1.42x → 1.32x |
| `sum10m.py` | 0.347 | 0.259 | 0.69x → 0.54x |
| `dictlookup.py` | 0.201 | 0.177 | 1.04x → 0.90x |
| `intsmall.py` | 0.248 | 0.195 | 1.01x → 0.79x |
| `callnull.py` | 0.128 | 0.115 | 0.55x → 0.50x |

`dictlookup` crossed into ELF-faster; `sum10m`/`intsmall` moved ~15–20%
(their loops are nearly pure arithmetic plus one compare). `fib30`
moved ~7%: its remaining cost is per-call frame build/teardown and
epilogue decrefs, which no callee-side tweak removes — inlining or
call-site specialization is the next track, not another helper trim.

## Fourth optimization: the call tax (return forwarding, raw-bound tests)

With calls in registers and helpers int-first, the remaining per-call
costs were ownership traffic the program never observes: `return n`
did an `incref` plus an epilogue `decref` on the same pointer (net
zero, two calls), and every loop-bound test (`n < 2`, `i < 5000000`)
boxed its constant (`int_new`), borrowed both sides, then decref'd
both (six calls per test). Two contained changes, both
semantics-preserving:

- **Return-local forwarding.** `return <local>` moves the slot's owned
  reference into the return slot instead of incref-then-decrefing the
  same pointer. The slot waits as borrowed immortal `None`, so the
  shared epilogue still sees a valid pointer and its `decref` stays a
  no-op. Net refcount effect is zero either way (one ref moves); the
  win is two fewer calls on every such return (`fib` base cases,
  `ident`, anywhere a function hands back a local).
- **Ordering against a raw bound.** `<local> <op> <int>` (all four of
  `<`, `<=`, `>`, `>=`, exact-`int` constants only — `True` is excluded
  by an exact-type test) goes to a new leaf helper `obj_<op>_imm`
  that takes the bound as a raw i64 in `rsi` and borrows the slot
  pointer directly: no `int_new` box, no right-side `decref`, and no
  eval-`incref`/release pair on the left (the slot keeps its reference
  throughout; the helper only reads the tag and payload, or aborts).
  Non-int-like left sides abort `TypeError`, exactly like the boxed
  form with an int right side (sequences need a same-tag partner;
  strs/dicts/ranges fail the numeric path there). Every loop-bound
  test in the corpus takes this path.

What was tried and what moved:

- Arity-check specialization was re-measured before dismissing, as
  required — and dismissed again, this time with evidence. Hand-editing
  the generated `callnull` to delete just `cmp r10d, 1; jne` slowed it
  ~29% on a pinned core, while replacing those 10 bytes with 10 `nop`
  bytes timed identically to base. The check's execution cost is nil
  (one compare plus one never-taken branch); the deltas are fetch
  layout, not work. Same verdict as before, now measured.
- The last-argument shortcut (leave the final arg in `rax` instead of
  round-tripping through a temp) measured exactly flat on `fib30`
  (hand-patch, pinned core, 9 rounds: identical medians) and was
  dropped — fewer memory ops that all hit L1 anyway.
- The frameless-leaf fast path was rejected on analysis: slots must
  live somewhere addressable across helper calls, functions containing
  `try` need a real `rbp` (the unwinder restores the recorded
  `rbp`/`rsp` directly), and the saving is three instructions per
  call — not worth reworking every slot address in the emitter.
- Epilogue `decref` specialization landed halfway: forwarded slots
  provably hold immortal `None` at `.Lret`, so their epilogue `decref`
  is a no-op — but the call itself stays, because the epilogue is
  shared by all return paths. Params are owned heap and never
  skippable. Only a per-return-site epilogue could remove the call,
  which is code bloat, not a fast path.
- A note on method: the `callnull` loop on this machine proved
  pathologically layout-sensitive (byte shifts with identical execution
  swing it ±30% on a fetch-limited core), so every attribution above
  was re-checked with hand-edited assemblies (single-feature deltas)
  and zero-cost `nop` controls, then confirmed with medians over
  interleaved pinned-core rounds — not just best-of-N.

Result on this machine (i5-14600KF, CPython 3.14.4, best of 5,
same machine state for both columns — base measured with the slice
stashed, opt with it applied):

| Program | ELF before (s) | ELF after (s) | Ratio before → after |
|---|---|---|---|
| `fib30.py` | 0.063 | 0.045 | 1.17x → 0.84x |
| `callnull.py` | 0.111 | 0.072 | 0.47x → 0.30x |
| `callargs4.py` | 0.159 | 0.138 | 0.72x → 0.63x |
| `sum10m.py` | 0.253 | 0.210 | 0.53x → 0.44x |
| `dictlookup.py` | 0.176 | 0.150 | 0.92x → 0.74x |

`fib30` crossed into ELF-faster (the ≤1.1x target, by margin); every
call-heavy and loop-test program moved with it, because the second
change fires on every `<local> <op> <int>` test, not just calls.
`sum10m` moved too (its loop bound is `i < 10000000`) — no user calls
at all, pure test traffic removed. Nothing regressed: the two changes
delete provably net-zero calls and shrink every path they touch. (An
earlier same-author run on a pre-`read_file` tree measured larger
absolute deltas with the same pattern; the table above is the
same-state rerun on current `main`, kept because fetch layout makes
absolute bests drift day to day — relative movement is the signal.)

## Discriminating programs

The second batch of programs isolates one cost each, so the next
optimization has somewhere specific to move. Every one passed
`uv run aython check` first and is sized so the slower side takes at
least ~0.2s (below that you are timing startup, not code).

| Program | What it isolates | ELF / CPython best (s), after |
|---|---|---|
| `callnull.py` | 1-arg call in a 5M loop (`y = ident(i)`) | 0.133 / 0.231 |
| `callargs4.py` | 4-arg call in a 3M loop (`add4(i,i,i,i)`) | 0.168 / 0.218 |
| `intsmall.py` | Small-int cache: `(x+1) % 256` cycles 0..255 forever, never allocating (vs `sum10m`, where the total escapes the cache) | 0.234 / 0.251 |
| `aliaschurn.py` | Owned-ref reassignment with no arithmetic (`a = b; b = a`, 6M) | 0.172 / 0.253 |
| `rangefor.py` | `for i in range(6000000)` vs the `while` of `sumloop` (per-pass `obj_len` + index box + `getitem`) | 0.136 / 0.213 |
| `listindex.py` | Index reads in a 4M loop (`a[i % 5]`, boxed index + `getitem` per pass) | 0.177 / 0.213 |
| `dictlookup.py` | Dict reads in a 4M loop (`d["c"]`, probe + `int_add` per pass); the one loop where the ELF loses (1.02x) | 0.197 / 0.193 |

## Adding a program

Drop a straight-line-plus-branches `.py` file in `bench/programs/`.
It must pass `uv run aython check` first (correctness before timing,
always). Size it so the slower side takes at least a few hundred
milliseconds: below that you are timing process startup, which is a
legitimate but separate story — pair such programs with a scaled-up
sibling the way `fib20`/`fib30` and `sumloop`/`sum10m` pair up.

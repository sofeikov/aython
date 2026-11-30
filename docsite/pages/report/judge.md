<p class="lede">The generated assembly and the runtime run to tens of thousands of lines that no person checks line by line. Something else has to decide that an aython executable is right, and has to be strict enough that "it passed" means something. That something is the differential judge: it runs every program as a native executable and under CPython, and requires the same bytes. This chapter is about the judge, the corpus it runs, and the leak probe, fuzzer and CI pipeline built around it.</p>

Python has no specification on paper that a compiler could be checked against. So aython does not try to write one. Its correctness rule, the second principle in [docs/core-design.md](repo:docs/core-design.md), is that **CPython is the specification**: whatever `python3` prints for a program is, by definition, what the aython executable must print. Every corner case nobody thought to write down (how `-7 // 2` rounds, how `print` spells `-0.0`, which order a set iterates in) is settled by asking CPython, not by reading a document.

The judge is the command that asks. `uv run aython check prog.py` builds the program into an ELF, runs the ELF and `python3` on the same source, and compares what they did. Every file in `tests/mvp/` carries a one-line marker that says which comparison applies.

## One file, one verdict

`check_file` in [judge.py](repo:src/aython/judge.py) is the whole decision. It reads the marker, and then either stops at the frontend (a refusal case), skips (a helper module), or builds the ELF, runs both sides and hands the four results to the check for that kind:

[[ pydef("src/aython/judge.py", "check_file") ]]

```mermaid What aython check does with one corpus file. Both sides run with the same arguments and a time limit; only the check at the end depends on the marker.
flowchart TD
  src["tests/mvp/prog.py<br/># mvp: kind[:detail]"] --> marker{"parse_expectation"}
  marker -->|"reject"| fe["frontend.compile_source<br/>must raise FrontendError"]
  marker -->|"skip"| skip["ok-skip<br/>(helper module)"]
  marker -->|"pass / error / abort"| build["build_program<br/>frontend → codegen → as → cc"]
  build --> elf["run the ELF<br/>stdout, stderr, exit status"]
  elf --> cpy["run python3<br/>stdout, stderr, exit status"]
  cpy --> cmp{"_check_pass<br/>_check_error<br/>_check_abort"}
  fe --> verdict["ok / FAIL, one line of evidence"]
  cmp --> verdict
  class build,elf accent
  class cpy py
  class verdict good
```

Both sides get the same limit, [[ data.judgeci.judge.elf_timeout_s ]] seconds for the ELF and [[ data.judgeci.judge.cpython_timeout_s ]] for CPython (`ELF_TIMEOUT_S`, `CPYTHON_TIMEOUT_S`). A timeout on either side fails the check, so an infinite loop in generated code shows up as a failure, not a hung CI job. The result is a `CheckResult` with one line of evidence, such as `13 stdout bytes match` or `stdout differs: b'3\n' vs b'4\n'`, which is what `aython check` logs.

## Five kinds of expectation

The marker is a comment, so the file is still an ordinary Python program that CPython runs unchanged. The corpus currently holds [[ data.corpus.total ]] files: [[ data.corpus.programs ]] programs plus [[ data.corpus.counts.skip ]] helper modules.

| Marker | Files | What the judge asserts | What a failure means |
|---|---|---|---|
| `# mvp: pass` | [[ data.corpus.counts.pass ]] | Both exit 0, and the ELF's stdout bytes equal CPython's exactly | The ELF computes or prints something differently |
| `# mvp: error:<Kind>` | [[ data.corpus.counts.error ]] | Both exit non-zero, and both stderrs contain `<Kind>`; stdout is not compared | aython fails in a different way, or not at all |
| `# mvp: abort:<Kind>` | [[ data.corpus.counts.abort ]] | The ELF exits non-zero with `<Kind>` on stderr; CPython's result is ignored | A recorded divergence stopped behaving as recorded |
| `# mvp: reject:<text>` | [[ data.corpus.counts.reject ]] | The frontend refuses with a message containing `aython: unsupported:` and `<text>`; nothing is built | Something outside the subset slipped through |
| `# mvp: skip` | [[ data.corpus.counts.skip ]] | Nothing: a module other files import (`inc_*.py`) | |

The `pass` check is the strictest and the simplest:

[[ pydef("src/aython/judge.py", "_check_pass") ]]

Exit status is checked before output, so a program that prints the right text and then crashes still fails. Standard error is never compared for `pass`, because it is where the two sides are allowed to differ most: CPython prints tracebacks and warnings, aython prints one line. That is also why the `error` check only asks for the kind name. For `err_divzero.py` (`y = x // 0`), CPython's traceback ends with

```text
[[ (data.judgecorpus.files | selectattr("name", "equalto", "err_divzero.py") | first).py.err ]]
```

while the ELF's whole stderr is `aython: ZeroDivisionError`. Both contain `ZeroDivisionError`, and that is the comparison. The error kinds the corpus pins most often are:

| Error kind | `error` files | `abort` files |
|---|---|---|
[% for kind, n in data.corpus.details.error.items() -%]
| `[[ kind ]]` | [[ n ]] | [[ data.corpus.details.abort.get(kind, 0) ]] |
[% endfor %]

### Turning a divergence into a test

The `abort` kind exists for the places where aython knowingly does something else. Integers are 64-bit, so `2**62 * 4` cannot be computed; CPython prints `18446744073709551616`, aython aborts `OverflowError`. Neither `pass` nor `error` can describe that, because one side succeeds. An `abort` file pins the aython side alone:

[[ pydef("src/aython/judge.py", "_check_abort") ]]

The judge still runs CPython on an `abort` file (a CPython timeout fails it), but the comparison never looks at the result. That makes every `abort` file a statement in executable form: "here aython differs, and this is how". [The divergences chapter]([[ root ]]report/limits/) lists them all with what CPython does instead; of the [[ data.corpus.counts.abort ]] `abort` files, [[ data.judgecorpus.abort_py_ok | length ]] run to a clean exit under CPython.

### Refusals are tests too

The first principle of the project is that the frontend never guesses: a program outside the subset is refused, naming the feature, before any assembly exists. A refusal that quietly went missing would be the worst kind of bug, because the frontend would then hand the code generator something it was never written for. So refusals are checked like everything else. `_check_reject` calls `frontend.compile_source` and passes only when it raises a `FrontendError` whose message contains `aython: unsupported:` and the marker's text; an accepted program, or a refusal for the wrong reason, fails.

A file with no marker at all is treated as `pass` by `parse_expectation`. Every file in the corpus has one ([[ data.corpus.unmarked | length ]] rely on the default).

## Browse the corpus

Every corpus file is below, with its marker, what the judge asserts, and the evidence from the other side. For `pass` and `error` programs that is what CPython printed when this page was built. For `abort` programs it is what CPython does instead, which the judge never compares. For `reject` programs it is the refusal the real frontend gives.

<figure class="widget">
<div data-widget="corpus" data-kind="all" data-file="abort_overflow.py"></div>
<figcaption>The judge's corpus, [[ data.corpus.total ]] files. Filter by kind, search names and source (try <code>read_file</code>, <code>class</code> or <code>while</code>), and use the arrow keys in the list. CPython [[ data.judgecorpus.python ]] produced the outputs at build time; no aython executable was run to make this figure. For a <code>pass</code> program the judge requires the ELF to print exactly the bytes shown.</figcaption>
</figure>

## Making the two sides comparable

A few things a program can do have no direct equivalent on the CPython side, and the judge bridges them rather than leaving them out of the corpus.

- **Arguments.** A `# mvp-argv: hello world` line gives extra arguments to both sides: to the ELF as its process arguments, to CPython as `sys.argv[1:]` (`parse_argv`).
- **The I/O builtins.** `read_file`, `write_file`, `append_file` and `argv` are aython builtins that CPython lacks. When a file calls one, the oracle runs it through `SHIM_DRIVER`, a one-line `python3 -c` program that installs the four as builtins with the ELF's semantics and then executes the source under its own path.
- **Relative imports.** `from . import m` only resolves inside a package, and a script run as `__main__` is never one. For those files `PKG_DRIVER` builds a synthetic package rooted at the corpus directory (and its parent, for `..`), so the same rule resolves the same sibling file on both sides.

[[ pydef("src/aython/judge.py", "run_cpython") ]]

One difference cannot be bridged: the ELF's `argv()[0]` is the path of the executable, while the shim's is the path of the source. Corpus programs only ever compare `argv()[1:]`.

## How the ELF is built

`build_program` is the same pipeline `aython run` uses. The frontend checks the program and returns its tree; the code generator turns that into one assembly file; GNU `as` assembles it and the runtime; `cc` links the two objects against libc and libm:

[[ pydef("src/aython/judge.py", "build_program") ]]

| Artifact, beside the source | Made by | What it is |
|---|---|---|
| `prog.s.gen` | `codegen.generate` | The program as x86-64 assembly: `main_main` plus one `fn_*` per function |
| `prog.o` | `[[ data.judgeci.judge.assembler ]] -o prog.o prog.s.gen` | The program's object file |
| `runtime.o` | `[[ data.judgeci.judge.assembler ]] -o runtime.o runtime.s` | The hand-written runtime: allocator, objects, `print`, `main` |
| `prog.elf` | `[[ data.judgeci.judge.linker ]] -o prog.elf prog.o runtime.o [[ data.judgeci.judge.math_lib ]]` | A dynamically linked Linux executable; crt calls the runtime's `main`, which calls `main_main` |

The runtime is found by `find_runtime`: an explicit `--runtime` path first, then `runtime.s` beside the program, then `runtime.s` in the current directory. CI passes `--runtime runtime.s` from the repository root. Linking with `cc` means crt provides `_start` and libc provides the `write`, `mmap`, `open`, `read`, `close` and `_exit` wrappers; the allocator, object model and abort spellings stay hand-written. The [machine chapter]([[ root ]]report/machine/) explains what those pieces are.

## The leak probe

Output comparison cannot see a reference-counting mistake. A forgotten `aython_decref` leaves an object alive with nobody pointing at it; the program still prints the right answer, and only a program that runs long enough to exhaust the arena would ever notice. The judge closes that gap with a second kind of run, `aython check --leak`.

The idea rests on how the allocator recycles memory (the [objects chapter]([[ root ]]report/objects/) has the detail). A new object header comes from the free list for its kind (ints, floats, strings, lists and tuples, dicts, sets and ranges each have one) if one is waiting, and otherwise from bumping a pointer forward in the [[ data.judgeci.judge.arena_mib ]] MiB arena. When a count reaches zero, the header goes back on its free list; the bump pointer never moves back. So if a program releases everything it allocated, running it a second time in the same process finds every header it needs on the free lists, and the bump pointer does not move at all. If one release is missing, that header never reaches a free list, the second run has to bump for it, and the pointer moves.

The probe runs exactly that experiment. `leak_check` links the program's `main_main` with the runtime and a small harness whose entry point replaces `main` (`cc -Wl,-e,[[ data.judgeci.judge.leak_entry ]]`):

[[ stepper(
  code=data.judgeci.leak_harness,
  state_title="Arena",
  title="The leak harness, as judge.leak_check writes it",
  steps=[
    {"label": "align", "note": "Entered directly at process start: the linker made this the entry point, so crt's `_start` never runs. `and rsp, -16` clears the low four bits of the stack pointer, so every `call` below sees the 16-byte alignment the System V ABI requires.", "lines": [data.judgeci.leak_lines.align], "state": {"bump used": "no arena yet", "free lists": "empty", "used1": "0"}},
    {"label": "map", "note": "`arena_init` receives argc 0 and argv NULL (probe programs never read `argv`) and maps the arena with one `mmap`. The bump pointer starts at the base.", "lines": [data.judgeci.leak_lines.init], "state": {"bump used": "0", "free lists": "empty", "used1": "0"}},
    {"label": "run 1", "note": "The program's body runs. Every int outside the small-int cache needs a header; the free lists are empty, so each one is bumped. On return the epilogue releases every local, and each header goes onto the int free list.", "lines": [data.judgeci.leak_lines.run1], "state": {"bump used": "U", "free lists": "every header from run 1", "used1": "0"}},
    {"label": "measure", "note": "`arena_used` returns the bump pointer minus the arena base: the bytes consumed so far. The harness parks it in `used1`, a `.bss` word, because no register is guaranteed to survive the next call.", "lines": [data.judgeci.leak_lines.used1, data.judgeci.leak_lines.park], "state": {"bump used": "U", "free lists": "every header from run 1", "used1": "U"}},
    {"label": "run 2", "note": "The same body again. Each allocation now pops a header off a free list, so nothing is bumped.", "lines": [data.judgeci.leak_lines.run2], "state": {"bump used": "U", "free lists": "every header again, after the epilogue", "used1": "U"}},
    {"label": "compare", "note": "`arena_used` again, compared with `used1`. Equal: the arena stayed flat, exit status 0. Had one `decref` been missing, its header would have been stranded in run 1, run 2 would have bumped for it, and `jne leak_grew` would print `leak: arena grew across reruns` and exit 1.", "lines": [data.judgeci.leak_lines.used2, data.judgeci.leak_lines.cmp, data.judgeci.leak_lines.jne, data.judgeci.leak_lines.exit0], "state": {"bump used": "U (flat)", "free lists": "every header", "used1": "U"}},
  ]) ]]

CI runs the probe on [[ data.judgeci.leak_files | join(", ") ]]:

[[ pyfile("tests/mvp/pass_leakflat.py") ]]

Every value it computes is above 256, so every one is a real heap header (the small-int cache would otherwise hide them), and every operation it uses is integer arithmetic and `print`. That restriction is the probe's one condition: only header-only programs qualify. List item buffers, string bytes and dict entry runs are exact-sized and never reused, by design, so a program that builds a container grows the bump pointer on every run and fails the probe whether or not it leaks.

::: aside Why not count live objects at exit?
A simpler-sounding check would count the objects still allocated when the program ends and require zero. That count is never zero here: freed headers sit on free lists, and their bump bytes stay consumed, so "allocated minus freed" cannot be read off the arena. Measuring the bump pointer's movement across a second run asks the question that matters, whether every header made it back, and needs nothing from the allocator but `arena_used`.
:::

## The fuzzer

The corpus is written by hand, and a hand-written test only checks what its author thought of. `aython fuzz` writes programs nobody thought of. Each one is generated from a seed by `Fuzzer.program` in [fuzz.py](repo:src/aython/fuzz.py), built with the judge's `build_program`, and compared with CPython by nearly the same rule as a `pass` or `error` file, without needing a marker: the generator only ever writes constructs inside the subset.

A random program generator has two problems a corpus does not: its programs must terminate, and both sides must agree on what they mean. The generator solves both by construction, not by timeouts.

| Rule | How it is kept | Why |
|---|---|---|
| Every `while` terminates | Always `i = 0` ... `while i < K` with `K` at most [[ data.judgeci.fuzz_bounds.max_loop ]] and the increment unconditionally last; no `if` inside the body | A counter that always reaches its bound |
| Every `for` terminates | Iterates a bounded iterable, usually built inline, never a name the body could rebind or grow | A bounded number of passes |
| Calls terminate | Later functions call earlier ones only, at most [[ data.judgeci.fuzz_bounds.max_funcs ]] functions | Calls form a DAG; recursion stays in the corpus |
| Ints stay inside 64 bits | Literals from [[ data.judgeci.fuzz_bounds.int_lo ]] to [[ data.judgeci.fuzz_bounds.int_hi ]], shift counts [[ data.judgeci.fuzz_bounds.shift_lo ]]-[[ data.judgeci.fuzz_bounds.shift_hi ]], `**` exponents 0-4 | Only a tall power tower can overflow |
| No division by zero by accident | `/`, `//`, `%` take nonzero literal divisors | A failure must be a real disagreement |
| Floats stay small | A fixed pool of small literals: [[ data.judgeci.fuzz_bounds.floats | join(", ") ]]; set elements may also be `1e400` (infinity), whose spelling both sides share | Results stay finite in practice, and `inf` and `nan` print the same on both sides anyway |
| Known divergences are avoided | `chr` only up to [[ data.judgeci.fuzz_bounds.chr_hi ]]; `enumerate`/`zip`/`reversed` only as `for` iterables; no `argv()[0]`; sets hold only small ints, bools, floats, `None` and int tuples, never strings | These differ by design; see [the divergences chapter]([[ root ]]report/limits/) |
| Strings are ASCII | A fixed pool of literals | Non-ASCII is refused |

Program `i` of a run uses seed `S + i`, so the stream is deterministic and any program can be regenerated from its number. This is the first program CI generates, `[[ data.judgeci.sample.name ]]` from seed [[ data.judgeci.sample.seed ]], by the real generator at build time (`<out>` stands for the run's output directory, where the generator writes its data files):

```python
[[ data.judgeci.sample.source ]]
```

and what CPython prints for it, which the ELF must match byte for byte:

```text
[[ data.judgeci.sample.stdout ]]
```

Nothing in it was chosen by a person: the seed picked every statement, name and literal, and the generator's bookkeeping (which names hold ints, how long each list is, which keys a dict has) kept every operation inside the subset and every value inside the range both sides agree on.

`compare_runs` sorts each generated program into one of four buckets:

[[ pydef("src/aython/fuzz.py", "compare_runs") ]]

| Bucket | Condition | Counts as |
|---|---|---|
| `pass` | Both exit 0, identical stdout | ok |
| `both-abort` | Both exit non-zero, and the ELF's `aython: <Kind>` names the kind on the last line of CPython's traceback | ok |
| `known-divergence` | Only the ELF fails, with `[[ data.judgeci.fuzz_bounds.known_divergence ]]` | ok: the 64-bit integer limit |
| `mismatch` | Anything else, including a timeout, a frontend refusal or a toolchain failure | failure: the run stops and prints the seed and a `uv run aython check ...` line to reproduce it |

CI runs the fuzzer [[ data.judgeci.fuzz_runs | length ]] times, [[ data.judgeci.fuzz_total ]] programs in all: [% for r in data.judgeci.fuzz_runs %][% if not loop.first %][% if loop.last %] and [% else %], [% endif %][% endif %][[ r.count ]] from seed [[ r.seed ]][% endfor %]. Replaying those same programs under CPython while this page was built, [[ data.judgeci.fuzz_py.exit0 ]] ran to exit 0 and [[ data.judgeci.fuzz_py.nonzero ]] ended in an error ([% for kind, n in data.judgeci.fuzz_py.kinds.items() %][% if not loop.first %], [% endif %][[ n ]] `[[ kind ]]`[% endfor %]). Those are the programs that must land in `both-abort`: the generator deliberately writes a final uncaught `raise` of an int, `read_file` of a missing path, and `raise` statements in `try` bodies whose handlers may not match the kind.

## CI, end to end

Every push and pull request runs one job, `.github/workflows/ci.yml`, on `ubuntu-latest`: native x86-64 Linux, the only platform the ELFs run on. Its steps, in order:

| # | Step | Commands | What it catches |
|---|---|---|---|
[% for g in data.judgeci.groups -%]
| [[ loop.index ]] | [[ g.what ]] | [% for r in g.runs %][% if not loop.first %]<br>[% endif %]`[[ r ]]`[% endfor %] | [[ g.catches ]] |
[% endfor %]

```mermaid The order of the CI job. Each box is one or more steps; a failing step fails the job.
flowchart LR
  corpus["corpus<br/>aython check"] --> leak["leak probe"]
  leak --> parser["self-hosted reader,<br/>tokenizer, parser,<br/>emitter diffs"]
  parser --> fuzz["fuzzer<br/>[[ data.judgeci.fuzz_total ]] programs"]
  fuzz --> census["stdlib census<br/>floor [[ data.census.ci_floor ]]"]
  census --> site["docsite build"]
  site --> bench["bench --quick"]
  class corpus,leak,fuzz accent
```

The steps between the leak probe and the fuzzer compare the self-hosted parser track against its references, the same differential idea applied to the [assembly tokenizer and parser]([[ root ]]report/parser/): `aython tokdump` and `aython sexpdump` print the reference token stream and tree for every corpus file, and the assembly versions must print the same bytes. The census step fails if the frontend accepts fewer than [[ data.census.ci_floor ]] files of CPython's own standard library, so a change that narrows the subset cannot land unnoticed ([the census chapter]([[ root ]]report/census/)). Building this site is a test as well: a page that quotes a runtime helper, a generated label or a corpus file that no longer exists stops the build. The last step only checks that the benchmark harness still builds and runs; timing on a shared runner is noise, so CI never reads a number ([the speed chapter]([[ root ]]report/speed/)).

## What the judge does not see

A test that has never been described as incomplete is not trustworthy. These are the things a green CI run does not establish:

- **Stderr beyond the kind.** The error message, and CPython's traceback, are never compared.
- **Exit statuses other than zero and non-zero.** A `pass` case must exit 0 and an `error` case non-zero, so `exit(3)` cannot be a corpus case; [docs/core-design.md](repo:docs/core-design.md) records that it was checked by hand.
- **The CPython side of an `abort` case.** By definition.
- **A divergence where aython succeeds and CPython fails.** No marker fits: `abort` needs the ELF to fail. The one recorded case, a store on a `__slots__`-only instance (issue #72), is therefore not in the corpus at all.
- **Leaks in programs that use containers.** The probe only works on header-only programs, and CI runs it on one file.
- **Which CPython.** The oracle is whatever `[[ data.judgeci.judge.cpython ]]` is on the runner's `PATH`; the judge does not pin a version.
- **Speed.** Correctness only; timing is a separate, manual measurement.

## Where this lives

| Concept | Where |
|---|---|
| The verdict for one file | [src/aython/judge.py](repo:src/aython/judge.py) `check_file`, `CheckResult` |
| Markers and arguments | `parse_expectation`, `parse_argv`, `MARKER_PREFIX`, `ARGV_MARKER_PREFIX` |
| The per-kind checks | `_check_pass`, `_check_error`, `_check_abort`, `_check_reject` |
| The CPython oracle and its shims | `run_cpython`, `SHIM_DRIVER`, `PKG_DRIVER`, `needs_shim`, `needs_package_shim` |
| Building the ELF | `build_program`, `find_runtime` |
| The leak probe | `leak_check`, `LEAK_HARNESS_ASM`; [runtime.s](repo:runtime.s) `arena_used`, `arena_init` |
| The command line | [src/aython/cli.py](repo:src/aython/cli.py) `check`, `fuzz` |
| The corpus | [tests/mvp/](repo:tests/mvp) |
| The fuzzer | [src/aython/fuzz.py](repo:src/aython/fuzz.py) `Fuzzer`, `compare_runs`, `check_source`, `fuzz` |
| CI | [.github/workflows/ci.yml](repo:.github/workflows/ci.yml) |
| The correctness rule in prose | [docs/core-design.md](repo:docs/core-design.md) Correctness policy, Phase 1 |
| This page's data | [docsite/figures/judgecorpus.py](repo:docsite/figures/judgecorpus.py), [docsite/figures/judgeci.py](repo:docsite/figures/judgeci.py) |

## Check yourself

[[ quiz([
  {"q": "A `# mvp: pass` program prints exactly CPython's output, then the ELF exits with status 1. What does `aython check` report?",
   "choices": ["ok: the stdout bytes match", "FAIL with `ELF exit 1`", "ok, with a warning about the exit status"],
   "answer": 1,
   "explain": "`_check_pass` tests the ELF's exit status before it compares output. A non-zero status fails the case whatever was printed."},
  {"q": "`print(2**62 * 4)` is in the corpus. Why is it marked `abort:OverflowError` and not `error:OverflowError`?",
   "choices": ["Because CPython also raises `OverflowError`", "Because CPython prints `18446744073709551616` and exits 0, so the error check, which needs both sides to fail, could never pass", "Because the judge does not run CPython on overflow cases"],
   "answer": 1,
   "explain": "`error` requires both sides to exit non-zero naming the kind. Here only aython fails, so the case is an `abort`: the ELF side is pinned and CPython's result is ignored."},
  {"q": "The leak probe runs `main_main` twice in one process. What must be true for it to pass?",
   "choices": ["No object is still allocated when the process exits", "`arena_used` returns the same value after the second run as after the first", "The second run prints the same output as the first"],
   "answer": 1,
   "explain": "Freed headers go to free lists and their bump bytes stay consumed, so a live count is never zero. If every header was released, the second run reuses them all and the bump pointer does not move."},
  {"q": "CI's second fuzz step is `aython fuzz --count 100 --seed 4242`. It fails on `fuzz_0042.py`. Which seed generated that program?",
   "choices": ["42", "4242", "4284"],
   "answer": 2,
   "explain": "Program `i` of a run uses seed `S + i`: 4242 + 42 = 4284. `fuzz` logs that seed and a `uv run aython check` line to reproduce it."},
  {"q": "Why does the fuzzer only use `enumerate(...)` as the iterable of a `for` loop, never as a printed value?",
   "choices": ["`enumerate` is refused by the frontend outside `for`", "aython's `enumerate` builds a list, so printing it shows the list where CPython shows an iterator object", "Printing would make the program too long"],
   "answer": 1,
   "explain": "Inside a `for` both sides iterate the same pairs. Printed, CPython spells `<enumerate object at 0x...>`; that is a recorded divergence, not a bug to find."},
]) ]]

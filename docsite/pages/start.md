[% macro cell(text) %][[ text | replace("|", "\\|") | replace("<", "&lt;") | replace(">", "&gt;") ]][% endmacro %]
You write an ordinary Python file, inside the subset. `aython run` turns it into a Linux executable and runs it; `aython check` runs it under CPython as well and says whether the two agree. This page is the whole workflow, every command with its real options, and a one-screen summary of what the subset admits.

## Requirements

| To | You need |
|---|---|
| Build and run programs, check `pass`, `error` and `abort` cases, fuzz, benchmark | Linux on x86-64, with GNU `as`, a C compiler driver `cc` (gcc or clang) that links against libc and libm, `python3` on `PATH` (the oracle), and [uv](https://docs.astral.sh/uv/) |
| Check `reject` cases, dump tokens and S-expressions, run the stdlib census, build this site | Any machine with uv. Nothing is assembled, so macOS and ARM work too |

The project needs Python 3.14 or later; uv fetches it if it is missing. The executables are x86-64 Linux programs: under emulation they run, but their timings mean nothing, so never quote them.

## Set up

```bash
git clone https://github.com/sofeikov/aython && cd aython
uv sync
```

Run every command from the repository root, so that `runtime.s` is found, or pass `--runtime path/to/runtime.s`.

## Write and run a program

A program is a `.py` file. This one is in the test corpus:

[[ pyfile("tests/mvp/pass_fn_fib.py") ]]

The first line is the judge's expectation marker, a comment that CPython ignores. Run it:

```bash
uv run aython run tests/mvp/pass_fn_fib.py
```

`run` writes four files next to the source and then executes the last one:

| File | What it is |
|---|---|
| `pass_fn_fib.s.gen` | The assembly the frontend and code generator wrote, one comment per line saying what the line is for. Open it: it is the best way into the code |
| `pass_fn_fib.o` | That assembly, assembled by `as` |
| `runtime.o` | `runtime.s`, assembled by `as`; shared by every program in the directory |
| `pass_fn_fib.elf` | The executable: the program linked with `runtime.s`, libc and libm by `cc` |

The executable's standard output and exit status are the program's. CPython prints this, and the judge requires the executable to print the same bytes:

```text
[[ python_output("tests/mvp/pass_fn_fib.py") ]]
```

Arguments after the file name reach the program's `argv()`: `uv run aython run prog.py one two`. The executable gets the same 5-second limit the judge uses; past it, `run` prints `aython: timeout` and exits 1.

## When a program is refused, or fails

Anything outside the subset is refused before anything is assembled, with the feature named. This needs no assembler, so it works on any machine:

```bash
uv run aython run tests/mvp/rej_genexp.py
# ERROR aython: build failed: aython: unsupported: generator expression (lazy iterator out of scope; use a list/set/dict comprehension)
```

A program that fails while running prints one line naming the error kind on standard error and exits with status 1, unless a `try` catches it. There is no traceback:

```bash
uv run aython run oops.py     # oops.py: x = 9223372036854775807; print(x + 1)
# aython: OverflowError
```

That one is a [documented difference]([[ root ]]report/limits/): integers stop at 64 bits, where CPython would print `9223372036854775808`.

## Check it against CPython

`aython check` judges corpus files against their markers:

```bash
uv run aython check tests/mvp/*.py
uv run aython check tests/mvp/pass_fn_fib.py tests/mvp/rej_assert.py
uv run aython check --leak tests/mvp/pass_leakflat.py
```

It prints one line per file and exits 0 only when all of them pass:

```text
INFO aython: ok rej_assert.py [reject] refused: aython: unsupported: assert statement
INFO aython: 1/1 checks passed
```

The marker on a file's first `# mvp:` line says what must happen:

| Marker | What the judge requires | Files in the corpus |
|---|---|---|
| `# mvp: pass` | The executable's standard output equals CPython's, byte for byte, and both exit 0 | [[ data.corpus.counts.pass ]] |
| `# mvp: error:ZeroDivisionError` | Both fail, and both name that kind on standard error. Standard output is not compared | [[ data.corpus.counts.error ]] |
| `# mvp: abort:OverflowError` | The executable fails naming that kind; CPython also runs, but its result is not compared. For the documented differences, and for failures CPython cannot reproduce, such as exhausting the arena | [[ data.corpus.counts.abort ]] |
| `# mvp: reject:assert statement` | The frontend refuses the file with a message containing that text. Nothing is assembled | [[ data.corpus.counts.reject ]] |
| `# mvp: skip` | A helper module that other corpus files import. Not run on its own | [[ data.corpus.counts.skip ]] |

A `# mvp-argv: one two` line passes extra arguments to both sides. `--leak` also runs the program's body twice in one process and fails if the second run allocates any fresh arena memory, which is how a forgotten release shows up. [Proving it right]([[ root ]]report/judge/) explains each check and why it is built the way it is.

To add a test, put a file in `tests/mvp/` with its marker and run `check` on it. CI runs `check` over the whole corpus on every push.

## Every command

These tables are read from the command-line programs themselves when the site is built. Every command also takes `--verbose` (`-v` for `docsite`) for debug logging.

| Command | What it does | Options |
|---|---|---|
[% for c in data.overview.commands %]
| `uv run [[ c.usage ]]` | [[ cell(c.help) ]][% for a in c.arguments %]<br>`[[ a.flag ]]`: [[ cell(a.help) ]][% endfor %] | [% for o in c.options %]`[[ o.flag ]]`[% if o.default %] (default `[[ o.default ]]`)[% endif %]: [[ cell(o.help) ]][% if not loop.last %]<br>[% endif %][% else %]none[% endfor %] |
[% endfor %]

In practice:

```bash
uv run aython fuzz --count 150 --seed 7          # 150 generated programs, judged against CPython
uv run aython bench                               # time bench/programs/*.py, write bench/results/<machine>.md
uv run aython bench --quick                       # build and run two programs once; checks nothing numeric
uv run aython stdlib-census --min-accepted [[ data.census.ci_floor ]]   # the census, failing below CI's floor
uv run aython tokdump tests/mvp/pass_arith.py     # the reference tokens parser/tok.s must reproduce
uv run aython sexpdump tests/mvp/pass_arith.py    # the reference S-expressions parser/parse.s must reproduce
uv run docsite serve                              # this site at http://127.0.0.1:8000/aython/, rebuilt on change
```

On every push CI runs the fuzzer with [% for r in data.overview.ci.fuzz %]`--count [[ r.count ]] --seed [[ r.seed ]]`[% if not loop.last %] and [% endif %][% endfor %], [[ data.overview.ci.fuzz_programs ]] programs in all. Benchmark numbers are only worth recording on a quiet native machine; [How fast, and why]([[ root ]]report/speed/) explains how to read them.

## What the subset admits

The exact contract, with every edge case, is the [Program contract in docs/core-design.md](repo:docs/core-design.md#program-contract-the-mvp-subset). In outline:

| Area | Admitted | Refused, among others |
|---|---|---|
| Values | `int` (signed 64-bit), `float`, `bool`, `None`, `str` (ASCII), `list`, `tuple`, `dict`, `set`, `range` | Non-ASCII strings, `bytes`, integers past 64 bits (abort `OverflowError`), `int()`, `float()`, `str()` |
| Assignment | `x = v`, `a, b = v`, `a = b = v`, `x[i] = v`, `a[lo:hi] = v`, `c.x = v`, `x: T = v`, every augmented operator on a name | Stepped slice stores, augmented assignment to `x[i]` or `c.x`, `global`, `nonlocal` |
| Control flow | `if`/`elif`/`else`, `while`, `for` over lists, tuples, strings, dicts, sets and ranges (targets may unpack), `return`, `del x[i]`, `del a[lo:hi]` | `while`-`else`, `for`-`else`, `assert`, `with`, `pass` outside a class, `yield` |
| Functions | Top-level `def` with defaults, `*args`, keyword-only parameters and `**kwargs`; calls with keywords, `*` and `**` | Nested `def`, `lambda`, decorators, functions as values, reading a module-level name inside a function |
| Exceptions | `try`/`except`/`else`/`finally`; `except` with a kind, a tuple of kinds, `Exception` or nothing; `raise Kind`; bare `raise` inside `except` | `except ... as`, `raise ... from`, `raise Exception` |
| Expressions | Arithmetic with Python's floor division, bitwise operators and shifts on ints, set operators, chained comparisons, `is`, `in`, `and`, `or`, `not`, displays, list/dict/set comprehensions, `f"{x}"`, indexing and slicing with a step | Conditional expressions (`a if c else b`), generator expressions, `lambda`, f-string conversions and format specs |
| Imports | Sibling files only, flattened at compile time: `import m`, `import a.b`, `from m import f as g`, `from . import m`, `from .m import f`, also inside functions | The standard library, `from m import *`, circular imports, a module as a value |
| Classes | Top-level `class` with methods, `__init__`, several bases in C3 order, class-level constants; an instance is a plain dict | Decorators, overriding an inherited method, `super()`, a class as a value |

The vocabulary below is read from the frontend's own tables (`BUILTIN_CALLABLES`, `METHOD_ARITIES`, `EXC_KINDS` and `ISINSTANCE_BITS` in [src/aython/frontend.py](repo:src/aython/frontend.py)) when the site is built:

| | |
|---|---|
| Builtins | [% for b in data.overview.subset.builtins %]`[[ b ]]`[% if not loop.last %], [% endif %][% endfor %] |
[% for m in data.overview.subset.methods %]
| `[[ m.receiver ]]` methods | [% for n in m.names %]`[[ n ]]`[% if not loop.last %], [% endif %][% endfor %] |
[% endfor %]
| Exception kinds | [% for k in data.overview.subset.raisable %]`[[ k ]]`[% if not loop.last %], [% endif %][% endfor %] |
| `isinstance` types | [% for t in data.overview.subset.isinstance %]`[[ t ]]`[% if not loop.last %], [% endif %][% endfor %] |

`min`, `max` and `sorted` take one iterable, `zip` exactly two, and builtins take no keyword arguments. A method name is accepted on any value, and the runtime aborts `TypeError` when the receiver has no such method, where CPython raises `AttributeError`. Every such difference is listed in [Where it differs from CPython]([[ root ]]report/limits/).

## Where next

- [How aython works]([[ root ]]report/) is the technical report, starting from what a register is.
- [The assembly reader]([[ root ]]reader/) shows a program, its generated assembly and the runtime helpers it calls side by side.
- The [glossary]([[ root ]]glossary/) defines every term the site uses.

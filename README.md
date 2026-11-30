# aython

aython compiles a small subset of Python into x86-64 assembly and runs it as a native Linux executable, with no Python interpreter at run time. A frontend written in Python reads the program with CPython's own `ast` parser, refuses anything outside the subset by name, and emits one assembly function per Python function. The assembly is linked against `runtime.s`, hand-written assembly that holds everything a program touches: objects, reference counts, the allocator, arithmetic, strings, lists, dicts, sets, printing and the clean abort. Correctness is not argued, it is tested: every program in the corpus is run under the executable and under CPython, and the two must print the same bytes.

It is a project for learning how a language runtime works at the bottom: registers, the stack, the calling convention, object memory and ownership. The documentation site, [sofeikov.github.io/aython](https://sofeikov.github.io/aython/), teaches all of it from the code.

```python
# demo.py
def fib(n):
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

words = "the quick brown fox".split()
print({w: len(w) for w in words})
print([fib(i) for i in range(10)])
try:
    print(1 // 0)
except ZeroDivisionError:
    print("caught")
```

```bash
uv run aython run demo.py
# {'the': 3, 'quick': 5, 'brown': 5, 'fox': 3}
# [0, 1, 1, 2, 3, 5, 8, 13, 21, 34]
# caught
```

That is what CPython prints for the same file, and the judge's rule is that the executable prints exactly those bytes.

## What is here

- **The frontend** (`src/aython/frontend.py`): parses with `ast`, checks the program construct by construct against the subset, flattens imported sibling modules into one program, and raises `aython: unsupported: <feature>` for anything else. Nothing outside the subset reaches assembly.
- **The code generator** (`src/aython/codegen.py`): turns the checked tree into GNU assembler source, `main_main` for the module body and one `fn_<name>` per function. Every value lives in an 8-byte stack slot, every ownership transfer is an explicit call to `aython_incref` or `aython_decref`, and every line carries a comment saying why it is there.
- **The runtime** (`runtime.s`): about 16,000 lines of hand-written x86-64 assembly. One 64 MiB arena from `mmap` with a bump pointer and per-size free lists; boxed objects with a 16-byte header (reference count, type pointer); integer, float, string, list, tuple, dict, set and range helpers; float printing through a port of Ryu; set tables transliterated from CPython's `setobject.c`; an 11-kind exception handler stack. libc provides only process startup and the kernel calls (`write`, `mmap`, `open`, `read`, `close`, `_exit`) and `pow`.
- **The judge** (`src/aython/judge.py`) and its **corpus** (`tests/mvp/`): every file states what must happen in a `# mvp:` comment. The corpus holds 106 `pass` programs whose output must equal CPython's byte for byte, 71 `error` programs that must fail with the same error kind on both sides, 22 `abort` programs where only the executable is judged (the documented differences from CPython, and failures CPython cannot reproduce, such as exhausting the arena), 71 `reject` programs the frontend must refuse with a given message, and 20 `skip` helper modules imported by other programs. A leak probe runs a program body twice in one process and requires the second run to allocate nothing new.
- **The fuzzer** (`src/aython/fuzz.py`): generates random in-subset programs from a seed, terminating by construction, and judges each one against CPython the same way. CI checks 250 generated programs on every push.
- **The benchmark harness** (`src/aython/bench.py`, `bench/programs/`): times each program as an executable and under CPython in alternating rounds and records the best of each in `bench/results/<machine>.md`. On the one machine recorded, an Intel Core i5-14600KF, `sum10m.py` at 0.68x runs faster than CPython and recursive `fib30.py` at 1.48x runs slower; most of the small programs measure only CPython's start-up. That file is older than the current code generator: [docs/bench-design.md](docs/bench-design.md) records the later optimisations, after which `fib30.py` also ran faster than CPython on the same machine.
- **The stdlib census** (`src/aython/stdlib.py`, `docs/stdlib-census.md`): runs the frontend over every file of CPython's standard library and counts how many it accepts as they are, and which construct stops each of the others. The latest census accepts 31 of 637 files on CPython 3.14; CI fails if that number drops.
- **The self-hosted parser track** (`parser/`): the beginnings of reading Python without CPython, in assembly. `dump.s` reads a file through libc, `tok.s` tokenizes it, `parse.s` parses it by recursive descent and prints one S-expression per statement, and `emit.s` turns the S-expressions of straight-line programs into assembly. Each is checked in CI against a Python oracle over the whole corpus: `aython tokdump`, `aython sexpdump`, and `parser/emitdiff.sh` for the emitter.
- **The documentation site** (`docsite/`): the pages published at [sofeikov.github.io/aython](https://sofeikov.github.io/aython/), with a technical report on how all of this works and an interactive assembly reader. Its listings and figures are generated from the files above when it is built.

The corpus counts are what `judge.parse_expectation` reads from the `# mvp:` comments, the runtime size is the line count of `runtime.s`, the fuzzer total is the sum of the `aython fuzz --count` steps in `.github/workflows/ci.yml`, the census figure is the latest entry of `docs/stdlib-census.md`, and the timings are the table in `bench/results/`. `uv run docsite build` checks each of these figures against the repository and fails, naming the sentence, when this file is out of date.

## Requirements

| To | You need |
|---|---|
| Build and run programs, check `pass`/`error`/`abort` cases, fuzz, benchmark | Linux on x86-64, GNU `as` and a C compiler driver `cc` (binutils and gcc or clang), `python3` on `PATH` as the oracle, [uv](https://docs.astral.sh/uv/) |
| Check `reject` cases, dump tokens and S-expressions, run the census, build the documentation site | Any machine with uv; nothing is assembled |

The project needs Python 3.14 or later (`requires-python` in `pyproject.toml`). Timings are only meaningful on native x86-64 Linux; never quote numbers taken under emulation.

```bash
uv sync
```

## Using aython

From the repository root, so that `runtime.s` is found (or pass `--runtime path/to/runtime.s`):

```bash
uv run aython run demo.py                 # compile, link and run; exit status is the program's
uv run aython run prog.py one two         # extra arguments reach the program's argv()
uv run aython check tests/mvp/*.py        # judge every corpus file against its # mvp: comment
uv run aython check --leak tests/mvp/pass_leakflat.py   # also run the arena-flatness probe
```

`run` writes `demo.s.gen` (the generated assembly), `demo.o`, `runtime.o` and `demo.elf` next to the source, then runs the executable with a 5-second limit. `check` prints one line per file:

```text
INFO aython: ok rej_assert.py [reject] refused: aython: unsupported: assert statement
```

A program outside the subset is refused before anything is assembled, with the feature named:

```bash
uv run aython run tests/mvp/rej_genexp.py
# ERROR aython: build failed: aython: unsupported: generator expression (lazy iterator out of scope; use a list/set/dict comprehension)
```

A program that fails at run time prints one line naming the error kind to standard error and exits with status 1. There are no tracebacks:

```bash
uv run aython run oops.py     # oops.py: x = 9223372036854775807; print(x + 1)
# aython: OverflowError
```

## Using the fuzzer, the benchmarks and the census

```bash
uv run aython fuzz --count 150 --seed 7        # generate, build and judge 150 programs; sources land in build/fuzz/
uv run aython bench                            # time every bench/programs/*.py, 7 rounds, write bench/results/<machine>.md
uv run aython bench bench/programs/fib30.py --repeat 15 --out /tmp/fib.md
uv run aython bench --quick                    # CI smoke test: two programs, one round, no report
uv run aython stdlib-census                    # census of this interpreter's stdlib, report in build/stdlib-census.md
uv run aython stdlib-census --min-accepted 31  # fail below a floor, as CI does
```

How a ratio is read, and why the small programs say little, is in [docs/bench-design.md](docs/bench-design.md). Commit a results file only from a quiet native machine.

## Using the parser track

```bash
uv run aython tokdump tests/mvp/pass_arith.py    # reference tokens, one per line: the oracle for parser/tok.s
uv run aython sexpdump tests/mvp/pass_arith.py   # reference S-expressions: the oracle for parser/parse.s
as -o tok.o parser/tok.s && cc -o tok.elf tok.o && ./tok.elf tests/mvp/pass_arith.py
as -o parse.o parser/parse.s && cc -o parse.elf parse.o && ./parse.elf tests/mvp/pass_arith.py
bash parser/emitdiff.sh                          # self-hosted chain vs host codegen on straight-line programs
```

The assembly programs need Linux on x86-64. [parser/README.md](parser/README.md) has the full set of checks CI runs.

## Using the documentation site

```bash
uv run docsite serve                      # build, serve at http://127.0.0.1:8000/aython/, rebuild on change
uv run docsite build                      # build into build/site/
uv run docsite build --out build/mine     # build somewhere else
```

Pages are Markdown under `docsite/pages/`, listed in `docsite/site.toml`. [docsite/README.md](docsite/README.md) is the reference for writing pages, build-time figure data and interactive figures.

## The subset

The exact contract, with every edge case, is the [Program contract in docs/core-design.md](docs/core-design.md#program-contract-the-mvp-subset). In outline:

| Area | Admitted | Refused, among others |
|---|---|---|
| Values | `int` (boxed signed 64-bit; -5 to 256 are shared immortal objects), `float` (IEEE-754 double, printed exactly as CPython does), `bool`, `None`, `str` (ASCII only), `list`, `tuple`, `dict` (insertion order; keys of int, float, bool, None, str, or tuples of them), `set` (CPython's own table order), `range` | Non-ASCII string literals, `bytes`, integers past 64 bits (they abort `OverflowError`) |
| Assignment | `x = v`; `a, b = v` unpacking; `a = b = v` over plain names; `x[i] = v`; `a[lo:hi] = v`; `c.x = v`; `x: T = v` and bare `x: T`; `+=`, `-=`, `*=`, `/=`, `//=`, `%=`, `&=`, `\|=`, `^=`, `<<=`, `>>=`, `**=` on names | Stepped slice stores (`a[::2] = v`), augmented assignment to anything but a name, chains through subscripts or attributes, `global`, `nonlocal` |
| Control flow | `if`/`elif`/`else`; `while`; `for` over lists, tuples, strings, dicts (keys), sets and ranges, with unpacking targets; `return`; `del d[k]`, `del a[i]`, `del a[lo:hi]`; calls as statements; docstrings, skipped | `while`-`else`, `for`-`else`, `assert`, `with`, `pass` outside a class body, other bare expressions, `del` of a name, generators |
| Functions | Top-level `def`, also inside a top-level branch; defaults (evaluated once, like CPython), `*args` or bare `*`, keyword-only parameters, `**kwargs`; calls with keywords, `*` and `**`; annotations, ignored | Nested `def`, `lambda`, decorators, positional-only parameters, functions as values, reading a module-level name inside a function |
| Exceptions | `try`/`except`/`else`/`finally`; `except` with a kind, a tuple of kinds, `Exception`, or bare; `raise Kind` or `Kind(...)`; `raise name` and `raise name(...)` (unwinds `TypeError`, as CPython does); bare `raise` inside an `except` body. Kinds: `TypeError`, `IndexError`, `KeyError`, `ValueError`, `RuntimeError`, `ZeroDivisionError`, `OverflowError`, `MemoryError`, `RecursionError`, `FileNotFoundError`, `NotImplementedError` | `except ... as`, `raise ... from`, `raise Exception`, raising instances of user classes |
| Expressions | `+ - * / // % **` with Python's floor semantics and int/float promotion; `<< >> & \| ^ ~`; set `- \| & ^`; comparisons, chained to any length, with `is`, `is not`, `in`, `not in`; `and`, `or`, `not`; list, tuple, dict and set displays; list, dict and set comprehensions with several `for` and `if` clauses; `f"..."` with plain `{expr}` over int, str, bool and None; `a[i]` and `a[lo:hi:step]` | Conditional expressions (`a if c else b`), generator expressions, `lambda`, f-string conversions (`{x!r}`) and format specs (`{x:>4}`); ordering comparisons on dicts abort `TypeError`, as in CPython |
| Builtins | `print`, `len`, `range`, `repr`, `isinstance` (over `int`, `bool`, `float`, `str`, `list`, `tuple`, `set`), `chr` (0 to 127), `ord`, `abs`, `sum`, `min` and `max` (one iterable), `sorted` (one iterable), `reversed`, `enumerate`, `zip` (two iterables), `set`; program I/O: `read_file(path)`, `write_file(path, data)`, `append_file(path, data)`, `argv()`, `exit(n)` | `int()`, `float()`, `str()`, `open`, `sorted` with `key` or `reverse`, `min`/`max` over several arguments, keyword arguments to builtins |
| Methods | `str`: `split`, `join`, `find`, `replace`, `strip`, `lstrip`, `rstrip`, `upper`, `lower`, `startswith`, `endswith`, `splitlines`, `count`. `list`: `append`, `extend`, `pop`, `remove`. `dict`: `get`, `pop`, `keys`, `values`, `items`, `update`, `setdefault`. `set`: `add`, `remove`, `discard`, `pop`, `update`, `clear`, `copy`, `union`, `intersection`, `difference`, `symmetric_difference`, the three `_update` forms, `issubset`, `issuperset`, `isdisjoint` | Every other method (`format`, `encode`, ...). A method on the wrong type aborts `TypeError` |
| Imports | Sibling files only, flattened into one program at compile time: `import m`, `import m as n`, `import a.b` (the file `a/b.py`), `from m import f [as g]`, `from . import m`, `from .m import f`, `from ..m import f`; also inside function bodies | The standard library and anything else that is not a file beside the program, `from m import *`, relative imports above two levels, circular imports, a module as a value, `del m.x` |
| Classes | Top-level `class` with methods taking `self` and an `__init__`; any number of bases (other user classes, `object`, or a builtin exception name), resolved in C3 order; class-level constants copied into each instance; `__slots__` tuples, accepted and ignored. An instance is a plain dict of its attributes | Decorators, keyword bases, overriding an inherited method, two classes defining the same method name, nested classes, `super()`, a class used as a value, `isinstance(x, C)` |

## Limits

aython differs from CPython in a short list of documented places, each pinned by a corpus program. The main ones: integers stop at 64 bits and overflow aborts `OverflowError`; strings are ASCII; instances are dicts, so `print(c)` spells their attributes and a missing attribute aborts `KeyError` instead of `AttributeError`; a method on the wrong type aborts `TypeError` instead of `AttributeError`; printing a list that contains itself aborts `RecursionError`; strings hash deterministically, so printing a set of strings can differ in order from CPython, which itself differs from run to run; and reference cycles are never freed. The [Where it differs from CPython](https://sofeikov.github.io/aython/report/limits/) chapter has every one, with why and where it is pinned.

## Documentation

- [sofeikov.github.io/aython](https://sofeikov.github.io/aython/): getting started, the interactive assembly reader, a glossary, and the technical report:
  [how aython works](https://sofeikov.github.io/aython/report/) (the overview),
  [x86-64 in fifteen minutes](https://sofeikov.github.io/aython/report/machine/),
  [objects in memory](https://sofeikov.github.io/aython/report/objects/),
  [the frontend](https://sofeikov.github.io/aython/report/frontend/),
  [emitting assembly](https://sofeikov.github.io/aython/report/codegen/),
  [the runtime](https://sofeikov.github.io/aython/report/runtime/),
  [proving it right](https://sofeikov.github.io/aython/report/judge/),
  [how fast](https://sofeikov.github.io/aython/report/speed/),
  [where it differs from CPython](https://sofeikov.github.io/aython/report/limits/),
  [Python without Python](https://sofeikov.github.io/aython/report/parser/),
  [the stdlib census](https://sofeikov.github.io/aython/report/census/) and
  [decisions, and why](https://sofeikov.github.io/aython/report/decisions/)
- [docs/core-design.md](docs/core-design.md): what aython is, the program contract, the object layout, the correctness policy and the decisions made in review
- [docs/parser-design.md](docs/parser-design.md): the self-hosted track, slice by slice: reader, tokenizer, parser, tree printer, emitter
- [docs/bench-design.md](docs/bench-design.md): how programs are timed against CPython, how to read a ratio, and each optimisation with its measured effect
- [docs/stdlib-census.md](docs/stdlib-census.md): the census method, its baseline, and what each change to the subset moved
- [parser/README.md](parser/README.md): how to build and check the parser track's programs
- [docsite/README.md](docsite/README.md): how the documentation site is built, and how to write its pages and figures
- [AGENTS.md](AGENTS.md): rules for coding agents working in this repository

## Licence

MIT, see [LICENSE](LICENSE).

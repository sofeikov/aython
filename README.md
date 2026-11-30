# aython

Tiny Python subset compiled to x86-64 assembly and run as a native Linux executable — no CPython at runtime. A host frontend checks the program, emits assembly, and links it with the hand-written `runtime.s`. Output is judged byte-identical against CPython.

See [docs/core-design.md](docs/core-design.md) for what is being built and why. Interactive reader (source, generated assembly, runtime side by side): https://sofeikov.github.io/aython/

## Requirements

- Linux on x86-64, `as` + `cc` (GNU binutils + a C compiler/linker), `python3`, [uv](https://docs.astral.sh/uv/).

## Setup

```bash
uv sync
```

## Write a program

Straight lines plus branches, loops, calls, iteration, unpacking, exceptions, deletion, and program I/O: assignment (including `a, b = ...` unpacking, `a = b = ...` multi-target chains over plain names sharing one value, `a[i] = v`, `a[lo:hi] = v`, `c.x = v` on class instances and `+=`/`-=`/`*=`/`/=`/`//=`/`%=`, `&=`/`|=`/`^=`/`<<=`/`>>=`/`**=`), `if`/`elif`/`else`, `while`, `for x in ...` over lists, tuples, strings, dicts (keys), sets, and `range(...)` (targets may unpack: `for k, v in pairs:`), `try`/`except`/`else`/`finally` (named kinds, tuples of kinds, bare, or `Exception`; `else` needs `except` and runs only when the body completes cleanly; no `as`), `raise <Kind>` (or `Kind(...)`), `raise <expr>` (a plain `Name` or a call through a plain `Name`: evaluated first, then unwinds `TypeError`), or bare `raise` re-raising inside an `except` body, `del d[k]` / `del a[i]` / `del a[lo:hi]`, top-level `def` (defaults, `*args` or bare `*`, keyword-only, `**kwargs`), minimal top-level `class` (methods with `self`, `__init__` at construction; instances are plain dicts; any number of bases — each a registered class, `object`, or an erased builtin exception kind — with methods and the nearest defining `__init__` inherited in C3 MRO order, never overridden; class bodies also admit bare `pass` plus `NAME = const` / `NAME: T = const` values with int/float/str/bool/None/tuple constants copied base-first at construction before `__init__`; `__slots__ = (...)` / valued `__slots__: T = (...)` of str-constant tuples skipped (bare `__slots__: T` a no-op; other `__slots__` shapes refused naming it; stores on slots-only-chain instances succeed where CPython raises `AttributeError`, tracked in issue #72); allowed in entry and imported modules via `from m import C` / `m.C(...)`) and `return` (bare string docstrings are skipped silently), `print`, `len`, `read_file(path)` (whole file as `str`), `write_file(path, data)` (create/truncate, returns byte count), `append_file(path, data)` (create/append, returns byte count), `argv()` (process args as list of `str`), `exit(n)` (exit status), `set` (no argument for an empty set, one iterable like `set([1, 2])`), `chr` (code point 0-127 to a one-char `str`; `ValueError` outside 0-0x10FFFF like CPython, `OverflowError` for 128-0x10FFFF, tracked in issue #81), `ord` (single-char `str` to its code point; `TypeError` otherwise, like CPython), `isinstance` (over `int`/`bool`/`float`/`str`/`list`/`tuple`/`set` or a flat tuple thereof, CPython-exact; `dict` is not admitted since class instances share its tag), `repr` (any value spelled exactly like CPython, cycles terminating in `[...]`, arity checked at runtime), `sorted`/`min`/`max`/`sum`/`abs`/`enumerate`/`zip`/`reversed` (iterable forms only), methods (`str`: `split`/`join`/`find`/`replace`/`strip`/`lstrip`/`rstrip`/`upper`/`lower`/`startswith`/`endswith`/`splitlines`/`count`; `list`: `append`/`extend`/`pop`/`remove`; `set`: `add`/`remove`/`discard`/`pop`/`update`/`intersection`/`union`/`difference`/`symmetric_difference`/`issubset`/`issuperset`/`clear`/`copy`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update`; `dict`: `get`/`pop`/`keys`/`values`/`items`/`update`/`setdefault`). Expressions: ints, floats, `True`/`False`/`None`, ASCII strings, lists, tuples, dicts (`{"k": v}`), sets (`{1, 2}`), list/dict/set comprehensions with one or more `for` clauses plus `if` filters (targets share the enclosing scope), `f"..."` with plain `{expr}` over int/str/bool/None, `+ - * / // % **` (Python floor semantics; `**` is right-associative and binds tighter than unary, with `OverflowError` on int overflow, `ZeroDivisionError` for zero to a negative power, and `ValueError` for a fractional power of a negative; `/` always yields a float; `+` concats and `*` repeats sequences; `-` on two sets is the difference), `<<`/`>>` on two ints/bools (negative counts abort `ValueError`, overflowing left shifts abort `OverflowError`), unary `-`, `~` (exactly `-x-1`), `not`, chained comparisons (any mix of operators, any length: each middle operand evaluates once, left to right, short-circuiting on the first false leg; string ordering by bytes, list/tuple lexicographic, set ordering by subset, dict ordering aborts `TypeError`; equality, `is`/`is not`, `in`/`not in`), `a[i]`, `a[lo:hi:step]` slices, `len(...)`, `range(...)`, `x and y` / `x or y` chains (short-circuiting, deciding operand), calls, `import m`, `import m as n`, `import a.b` (subdirectory `a/b.py` flattened with an `a__b__` prefix; `import a.b as c`, `from a.b import f`, `from a import b` for the submodule file, and chained `a.b.X` reads), `from m import f [, ...]`, `from m import f as g`, `from . import m`, `from .m import f` (sibling `m.py` flattened at compile time; a plain `import m` inside an imported `m.py` itself is a no-op binding the alias, like CPython's partially-initialized-module hit, while `from`-self-imports stay refused as circular; an entry importing its own basename re-expands the file, matching CPython's double execution (method-bearing classes still refuse as duplicates); level-2 `..` walks up one directory; dotted parts after relative dots/above-top-level/star imports refused; `import`/`from` also inline in function bodies with from-bindings as locals). Function bodies see only params and their own locals — no globals, no closures, no nested `def`.```python# demo.py
def fib(n):
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

a = 6 * 7
b = a + 1
c = [a, b]
c.append(a // 2)
print(c)      # [42, 43, 21]
print(len(c)) # 3
i = 0
while i < 3:
    print(i)  # 0 1 2
    i = i + 1
print(fib(10)) # 55
print("py" * 2)          # pypy
print({"k": [1, 2]}["k"][1:])  # [2]
for w in ["go", "yo"]:
    print(w + "!")       # go! / yo!
for i in range(2, 8, 2):
    print(i)             # 2 4 6
try:
    print(1 // 0)
except ZeroDivisionError:
    print("caught")      # caught
```

Integers are boxed signed 64-bit. Overflow aborts instead of growing a bigint. Small ints (-5 to 256) are immortal singletons, like CPython's cache:

```python
x = 4611686018427387904 * 4   # aborts: aython: OverflowError (CPython prints 18446744073709551616)
```

Floats are boxed IEEE-754 doubles with full CPython semantics: mixed int/float arithmetic promotes (`7 / 2` is `3.5`), `//` and `%` follow CPython exactly (including `inf // 1.0` is `nan`), comparisons across int and float are exact, and printing is shortest-round-trip `repr` (byte-identical on every finite double, plus `inf`/`-inf`/`nan`). `int()`/`float()` conversions are refused; `/=`, `//=`, and `%=` follow the same promotion and error rules as `/`, `//`, `%` (`x //= 0.0` aborts `ZeroDivisionError`, like the binop; `x /= 2` always yields a float).

## Run it

From the repo root (so `runtime.s` is found), or pass `--runtime path/to/runtime.s`:

```bash
uv run aython run demo.py
# [42, 43, 21]
# 3
# 0
# 1
# 2
# 55
# pypy
# [2]
# go!
# yo!
# 2
# 4
# 6
# caught
```

This writes `demo.s.gen`, `demo.o`, `demo.elf` next to the source, then executes the ELF. Exit status is the program's: `0` on success, `1` on a runtime failure.

## Check it against CPython

```bash
uv run aython check tests/mvp/pass_arith.py tests/mvp/pass_list_mut.py
# INFO aython: ok pass_arith.py [pass] 13 stdout bytes match
# ...
```

The corpus lives in `tests/mvp/` — 106 runnable programs, 93 runtime-failure cases (71 `error`, 22 `abort`), 71 refusal cases (plus 20 helper modules, marked `skip`, excluded from the recount: 18 `inc_*.py` beside the corpus and 2 under `tests/mvp/inc_dotpkg/` for dotted imports). Stdlib acceptance: 4.9% (31/637 files on CPython 3.14 — see `docs/stdlib-census.md`, moved up by every subset slice).## Time it against CPython```bash
uv run aython bench --repeat 7
# INFO aython: fib30.py: elf best 0.085s py best 0.052s ratio 1.64x
# ...
```

`bench` builds each program in `bench/programs/` once, then times both sides in alternating order and reports best-of-N with the ratio (below 1 favors the ELF). Small programs mostly measure CPython's startup; scaled-up siblings (`fib30`, `sum10m`) measure steady state. Numbers land in `bench/results/<machine>.md`. See [docs/bench-design.md](docs/bench-design.md) for the method and how to read a ratio — CI only smoke-tests the harness, never the numbers.

## Outside the subset

Using anything else is refused before anything is assembled:

```bash
$ uv run aython check tests/mvp/rej_for.py
# INFO aython: ok rej_for.py [reject] refused: aython: unsupported: for statement
```

A program that fails at runtime prints one line to stderr and exits 1 (no tracebacks in the MVP):

```bash
$ uv run aython run oops.py   # where oops.py is: x = 1 // 0
# aython: ZeroDivisionError
```

## Limits (MVP)

No first-class functions, no stepped slice stores or deletions (`a[::2] = v` is refused; slice keys on dicts abort `TypeError` where CPython keys by identity-hashed slice), no keyword/non-name/duplicate/inconsistent/unknown class bases (any number of plain-`Name` or dotted `m.B` bases admitted; subclass methods and the MRO-nearest defining `__init__` are inherited, never overridden), no decorated classes or methods, no `super()`, no `issubclass`. Instances are plain dicts with no class object: `print(c)` and `repr(c)` spell the namespace, `==` compares structurally (use `is` for identity), and a missing attribute aborts `KeyError` (CPython spells `<C object ...>`, uses identity, and raises `AttributeError`; only the adjacent f-string edge is pinned, by an `abort:TypeError` probe). Integers never exceed 64 bits (a left shift that would need more aborts `OverflowError` where CPython grows a bigint, pinned by an `abort:OverflowError` probe). Strings are ASCII-only. Methods on the wrong receiver abort `TypeError` (CPython raises `AttributeError` there); Explicit `pop`/`del` indices count from the end like loads. `enumerate`/`zip`/`reversed` materialize fresh lists (not iterators); `f"..."` spells only int/str/bool/None (other types abort `TypeError`); `min`/`max` take iterable form only; `sorted` takes one iterable with no key/reverse; `zip` takes exactly two iterables; dict ordering aborts `TypeError`; sets order by subset and combine with `-`/`|`/`&`/`^` (ints do bitwise `|`/`&`/`^`; other mixes abort `TypeError`) plus `update`/`intersection`/`union`/`difference`/`symmetric_difference`/`issubset`/`issuperset`/`clear`/`copy`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update` while `set()` with two arguments stays refused (arity is 0-1); every named set method is now admitted. No `int()`/`float()` conversions. NaN hashes to 0 (CPython uses a nondeterministic pointer hash instead; observably equivalent since `nan != nan`). Set iteration, printing, and `pop` follow CPython's table order exactly for int/float/bool/`None`/tuple members; string members hash deterministically instead of per-run randomly (CPython disagrees with itself there). Reference cycles leak instead of being collected. These are documented in the design doc under Non-goals and Later.
## Layout

- `src/aython/` — frontend (`frontend.py`), codegen (`codegen.py`), judge (`judge.py`), CLI (`cli.py`).
- `runtime.s` — the hand-written runtime: objects, refcounting, allocator, builtins, `main` (libc-linked).
- `tests/mvp/` — differential corpus with `# mvp:` expectations.
- `docs/core-design.md` — the MVP design: contract, object layout, phases, exit criteria.
- `docsite/` — the learning site (GitHub Pages): user pages plus an interactive assembly reader generated from these very sources. `uv run docsite build --out build/site`, preview with `uv run docsite serve`.
- `parser/` — the self-hosted track, slice by slice: `dump.s` copies a file to stdout through libc. Plan in `docs/parser-design.md`.

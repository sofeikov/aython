# aython

Tiny Python subset compiled to x86-64 assembly and run as a native Linux executable — no CPython at runtime. A host frontend checks the program, emits assembly, and links it with the hand-written `runtime.s`. Output is judged byte-identical against CPython.

See [docs/core-design.md](docs/core-design.md) for what is being built and why.

## Requirements

- Linux on x86-64, `as` + `ld` (GNU binutils), `python3`, [uv](https://docs.astral.sh/uv/).

## Setup

```bash
uv sync
```

## Write a program

Straight lines plus branches and loops: assignment (including `a[i] = v` and `+=`/`-=`/`*=`), `if`/`elif`/`else`, `while`, `print`, `len`, `a.append(v)`. Expressions: ints, `True`/`False`/`None`, lists, `+ - * // %` (Python floor semantics), unary `-`, `not`, single comparisons, `a[i]`, `len(...)`. No `for`/`def`, no `and`/`or`, no strings, dicts, or imports.

```python
# demo.py
a = 6 * 7
b = a + 1
c = [a, b]
c.append(a // 2)
print(c)      # [42, 43, 21]
print(len(c)) # 3
if len(c) > 2:
    print(c[0])   # 42
i = 0
while i < 3:
    print(i)  # 0 1 2
    i = i + 1
```

Integers are boxed signed 64-bit. Overflow aborts instead of growing a bigint:

```python
x = 4611686018427387904 * 4   # aborts: aython: OverflowError (CPython prints 18446744073709551616)
```

## Run it

From the repo root (so `runtime.s` is found), or pass `--runtime path/to/runtime.s`:

```bash
uv run aython run demo.py
# [42, 43, 21]
# 3
# 42
# 0
# 1
# 2
```

This writes `demo.s.gen`, `demo.o`, `demo.elf` next to the source, then executes the ELF. Exit status is the program's: `0` on success, `1` on a runtime failure.

## Check it against CPython

```bash
uv run aython check tests/mvp/pass_arith.py tests/mvp/pass_list_mut.py
# INFO aython: ok pass_arith.py [pass] 13 stdout bytes match
# ...
```

`check` builds each file, runs the ELF and `python3` on the same source, and compares. The corpus lives in `tests/mvp/` — 17 runnable programs, 5 runtime-failure cases, 5 refusal cases. Each file carries its expectation in a `# mvp:` marker (`pass`, `error:<Kind>`, `abort:<Kind>`, `reject:<substr>`).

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

No `for`, no functions, no strings/dicts/floats, no negative indexing, no `try/except`. Integers never exceed 64 bits. Reference cycles leak instead of being collected. These are documented in the design doc under Non-goals and Later.

## Layout

- `src/aython/` — frontend (`frontend.py`), codegen (`codegen.py`), judge (`judge.py`), CLI (`cli.py`).
- `runtime.s` — the hand-written runtime: objects, refcounting, allocator, builtins, `_start`.
- `tests/mvp/` — differential corpus with `# mvp:` expectations.
- `docs/core-design.md` — the MVP design: contract, object layout, phases, exit criteria.
- `docsite/` — the learning site (GitHub Pages): user pages plus an interactive assembly reader generated from these very sources. `uv run docsite build --out build/site`, preview with `uv run docsite serve`.

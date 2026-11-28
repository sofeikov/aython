# Get started

Write a program, run it as a native executable, and check it against CPython.

## Requirements

| | |
|---|---|
| Machine | Linux on x86-64 |
| Tools | `as` + `ld` (GNU binutils), `python3`, [uv](https://docs.astral.sh/uv/) |

## Setup

```bash
uv sync
```

## Write a program

```python
def fib(n):
    if n < 2:
        return n
    return fib(n - 1) + fib(n - 2)

for i in range(6):
    print(fib(i))  # 0 1 1 2 3 5
try:
    print(1 // 0)
except ZeroDivisionError:
    print("caught")
```

Allowed: assignment (including `a, b = ...` unpacking, `a[i] = v` and `+=`/`-=`/`*=`), `if`/`elif`/`else`, `while`, `for x in ...` over lists, tuples, strings, dicts (keys), and `range(...)` (targets may unpack: `for k, v in pairs:`), `try`/`except` (no `else`, `finally`, or `as`), `raise <Kind>`, `and`/`or` chains, top-level `def` with positional args and `return`, `del d[k]` / `del a[i]`, `print`, `len`, `read_file(path)` (whole file as `str`), `argv()` (process args as list of `str`, `argv[0]` first), `exit(n)` (exit status, low byte; no unwind), methods (`str`: `split`/`join`/`find`/`replace`/`strip`; `list`: `append`/`extend`/`pop`/`remove`; `dict`: `get`/`pop`/`keys`/`values`/`items`/`update`/`setdefault`); ints, `True`/`False`/`None`, ASCII strings, lists, tuples, dicts, ranges; `+ - * // %` with Python floor semantics, unary `-`, `not`, single comparisons (ordering, equality, `is`/`is not`, `in`/`not in`), `a[i]`, `a[lo:hi:step]` slices. Refused with `aython: unsupported: ...`: imports, and anything outside that list.

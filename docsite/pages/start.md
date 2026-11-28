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

Allowed: assignment (including `a[i] = v` and `+=`/`-=`/`*=`), `if`/`elif`/`else`, `while`, `for x in ...` over lists, strings, dicts (keys), and `range(...)`, `try`/`except` (no `else`, `finally`, or `as`), `raise <Kind>`, `and`/`or` chains, top-level `def` with positional args and `return`, `print`, `len`, `a.append(v)`; ints, `True`/`False`/`None`, ASCII strings, lists, dicts, ranges; `+ - * // %` with Python floor semantics, unary `-`, `not`, single comparisons, `a[i]`, `a[lo:hi:step]` slices. Refused with `aython: unsupported: ...`: imports, and anything outside that list.

Integers are boxed signed 64-bit (small ints from -5 to 256 are shared singletons, like CPython's cache). Overflow aborts (`aython: OverflowError`) instead of growing a bigint. A runtime failure with no matching `except` prints one line to stderr and exits 1 — no tracebacks.

## Run it

From the repo root:

```bash
uv run aython run demo.py
```

This writes `demo.s.gen`, `demo.o`, `demo.elf` next to the source, then executes the ELF.

## Check it against CPython

```bash
uv run aython check tests/mvp/pass_arith.py tests/mvp/pass_list_mut.py
```

Each corpus file in `tests/mvp/` carries its expectation in a `# mvp:` marker: `pass`, `error:<Kind>`, `abort:<Kind>`, or `reject:<substr>`.

## Next

[Read the assembly](reader/) to see what the frontend emits for these programs and what each runtime helper does — the page is generated from the same sources you just ran.

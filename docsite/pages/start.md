# Get started

Write a straight-line program, run it as a native executable, and check it against CPython.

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
a = 6 * 7
b = a + 1
c = [a, b]
c.append(a // 2)
print(c)      # [42, 43, 21]
print(len(c)) # 3
```

Allowed: assignment (including `a[i] = v` and `+=`/`-=`/`*=`), `print`, `len`, `a.append(v)`; ints, `True`/`False`/`None`, lists; `+ - * // %` with Python floor semantics, unary `-`, `not`, single comparisons, `a[i]`. Refused with `aython: unsupported: ...`: `if`, `while`, `for`, `def`, `and`/`or`, strings, dicts, imports.

Integers are boxed signed 64-bit. Overflow aborts (`aython: OverflowError`) instead of growing a bigint.

## Run it

From the repo root:

```bash
uv run aython run demo.py
```

This writes `demo.s.gen`, `demo.o`, `demo.elf` next to the source, then executes the ELF. A runtime failure prints one line to stderr and exits 1 — no tracebacks in the MVP.

## Check it against CPython

```bash
uv run aython check tests/mvp/pass_arith.py tests/mvp/pass_list_mut.py
```

Each corpus file in `tests/mvp/` carries its expectation in a `# mvp:` marker: `pass`, `error:<Kind>`, `abort:<Kind>`, or `reject:<substr>`.

## Next

[Read the assembly](reader/) to see what the frontend emits for these programs and what each runtime helper does — the page is generated from the same sources you just ran.

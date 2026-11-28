# aython

Tiny Python subset compiled to x86-64 assembly and run as a native Linux executable — no CPython at runtime. A host frontend checks the program, emits assembly, and links it with the hand-written `runtime.s`. Output is judged byte-identical against CPython.

See [docs/core-design.md](docs/core-design.md) for what is being built and why. Interactive reader (source, generated assembly, runtime side by side): https://sofeikov.github.io/aython/

## Requirements

- Linux on x86-64, `as` + `ld` (GNU binutils), `python3`, [uv](https://docs.astral.sh/uv/).

## Setup

```bash
uv sync
```

## Write a program

Straight lines plus branches, loops, calls, iteration, and exceptions: assignment (including `a[i] = v` and `+=`/`-=`/`*=`), `if`/`elif`/`else`, `while`, `for x in ...` over lists, strings, dicts (keys), and `range(...)`, `try`/`except` (named kinds, bare, or `Exception`; no `else`, `finally`, or `as`), `raise <Kind>` (or `Kind(...)`), top-level `def` with positional args and `return`, `print`, `len`, `a.append(v)`. Expressions: ints, `True`/`False`/`None`, ASCII strings, lists, dicts (`{"k": v}`), `+ - * // %` (Python floor semantics; `+` concats and `*` repeats sequences), unary `-`, `not`, single comparisons, `a[i]`, `a[lo:hi:step]` slices, `len(...)`, `range(...)`, `x and y` / `x or y` chains (short-circuiting, deciding operand), calls. No imports. Function bodies see only params and their own locals — no globals, no closures, no nested `def`.

```python
# demo.py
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


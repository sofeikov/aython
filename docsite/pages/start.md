# Get started

Write a program, run it as a native executable, and check it against CPython.

## Requirements

| | |
|---|---|
| Machine | Linux on x86-64 |
| Tools | `as` + `cc` (GNU binutils and a C linker), `python3`, [uv](https://docs.astral.sh/uv/) |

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

Allowed: assignment (including `a, b = ...` unpacking, `a = b = ...` multi-target chains over plain names sharing one value, `a[i] = v`, `a[lo:hi] = v`, `c.x = v` on class instances and `+=`/`-=`/`*=`/`**=`), `if`/`elif`/`else`, `while`, `for x in ...` over lists, tuples, strings, dicts (keys), sets, and `range(...)` (targets may unpack: `for k, v in pairs:`), `try`/`except`/`else`/`finally` (named kinds, tuples of kinds, bare, or `Exception`; `else` needs `except` and runs only when the body completes cleanly; no `as`), `raise <Kind>` (or `Kind(...)`), `raise <expr>` (a plain `Name` or a call through a plain `Name`: evaluated first, then unwinds `TypeError`), or bare `raise` re-raising inside an `except` body, `and`/`or` chains, top-level `def` (defaults, `*args` or bare `*`, keyword-only, `**kwargs`), minimal top-level `class` (methods with `self`, `__init__` at construction; instances are plain dicts; any number of bases — each a registered class, `object`, or an erased builtin exception kind — with methods and the nearest defining `__init__` inherited in C3 MRO order, never overridden; plus bare `pass` and `NAME = const` / `NAME: T = const` values with int/float/str/bool/None/tuple constants, copied along the reversed MRO at construction before `__init__`; `__slots__ = (...)` / valued `__slots__: T = (...)` of str-constant tuples skipped (bare `__slots__: T` a no-op; other `__slots__` shapes refused naming it; stores on slots-only-chain instances succeed where CPython raises `AttributeError`, tracked in issue #72)) and `return` (bare string docstrings are skipped silently) with keyword/`*`/`**` call args, `del d[k]` / `del a[i]` / `del a[lo:hi]`, `print`, `len`, `read_file(path)` (whole file as `str`), `write_file(path, data)` (create/truncate, returns byte count), `append_file(path, data)` (create/append, returns byte count), `argv()` (process args as list of `str`, `argv[0]` first), `exit(n)` (exit status, low byte; no unwind), `set` (no argument for an empty set, one iterable like `set([1, 2])`), `chr` (code point 0-127 to a one-char `str`), `ord` (single-char `str` to its code point), `isinstance` (over `int`/`bool`/`float`/`str`/`list`/`tuple`/`set` or a flat tuple thereof), `repr` (any value spelled exactly like CPython), `sorted`/`min`/`max`/`sum`/`abs`/`enumerate`/`zip`/`reversed` (iterable forms only), methods (`str`: `split`/`join`/`find`/`replace`/`strip`/`lstrip`/`rstrip`/`upper`/`lower`/`startswith`/`endswith`/`splitlines`/`count`; `list`: `append`/`extend`/`pop`/`remove`; `set`: `add`/`remove`/`discard`/`pop`/`update`/`intersection`/`union`/`difference`/`symmetric_difference`/`issubset`/`issuperset`/`clear`/`copy`/`isdisjoint`/`difference_update`/`intersection_update`/`symmetric_difference_update`; `dict`: `get`/`pop`/`keys`/`values`/`items`/`update`/`setdefault`); ints, floats, `True`/`False`/`None`, ASCII strings, lists, tuples, dicts, sets (`{1, 2}`), ranges, list/dict/set comprehensions with one or more `for` clauses plus `if` filters (targets share the enclosing scope), `f"..."` with plain `{expr}` over int/str/bool/None; `+ - * // % **` with Python floor semantics (`**` is right-associative and binds tighter than unary) (`-`/`|`/`&`/`^` on two sets are difference/union/intersection/symmetric difference; `<<`/`>>` shift two ints/bools, tighter than `&` and looser than `+`), unary `-`, `~`, `not`, chained comparisons (any mix of operators, any length: each middle operand evaluates once, left to right, short-circuiting on the first false leg; string ordering by bytes, list/tuple lexicographic, set ordering by subset, dict ordering aborts `TypeError`; equality, `is`/`is not`, `in`/`not in`), `a[i]`, `a[lo:hi:step]` slices, `a[lo:hi] = v` slice stores, `import m`, `import m as n`, `from m import f [, ...]`, `from m import f as g`, `from . import m`, `from .m import f` (sibling `m.py` flattened at compile time, no new object kind; level-2 `..` walks up one directory; `__name__` is a per-module constant; `import`/`from` also inline in function bodies with from-bindings as locals). Refused with `aython: unsupported: ...`: dotted/above-top-level/star imports, `from m import unknown`, `del mod.attr`, generator expressions, f-string conversions and format specs, and anything else outside that list.
# Stdlib census: measuring the subset against the real world

`uv run aython stdlib-census` validates every `.py` file under a stdlib
root with `frontend.compile_source` and reports how many files the
subset accepts outright plus a histogram of *first* blockers (the
feature named by each refusal). The report pins the running CPython
version; numbers compare only within one version.

## Method

The census is parse-level only: a file counts as accepted when the
frontend admits it, with no assembly, no execution, and no oracle. The
first blocker is the `unsupported: <feature>` tail of the refusal, so
each file votes once, for the shallowest wall. Deeper walls (classes
behind default arguments, exception payloads behind imports) stay
hidden until the shallow ones fall — re-running the census after each
slice shows the wall moving, which is the point.

The default root is the running interpreter's own stdlib
(`sysconfig.get_path("stdlib")`), currently 637 files on CPython 3.14.
`--stdlib` points it elsewhere; `--out` writes the Markdown report
(default `build/stdlib-census.md`, gitignored); `--min-accepted N`
fails below N accepted files, which is the CI regression floor.

## Baseline (CPython 3.14, main at the emitter slice)

18/637 files accepted (2.8%). First blockers:

| Blocker | Files |
|---|---|
| bare expression, mostly docstrings (only calls allowed) | 206 |
| `def` argument defaults | 152 |
| `import` statement | 114 |
| starred `*args` / keyword-only args | 84 |
| annotations / decorated `def` | 45 |
| `async def`, classes, misc | 16 |

## 2026-11-28: docstrings skipped (+4, floor 22)

Bare string-literal statements are skipped at all five layers
(frontend, codegen, sexp, parser, emitter). 22/637 files accepted
(3.5%). The `bare expression` blocker is gone; the wall is now
`def` argument defaults (152), then `import` (second-order counts
pending the re-scan).

## 2026-11-28: annotations ignored (+1, floor 23)

Parameter, return, and variable annotations are parsed and ignored
(never evaluated, never stored); `x: T = v` lowers exactly as `x = v`.
23/637 files accepted (3.6%). The re-scan shows the expected
second-order movement: `import` jumps to 309 as files behind the two
fallen walls reach it, defaults tick to 157, and `class definition`
emerges (13) — the deep wall, now visible.

## 2026-11-28: flexible signatures (+0, floor holds 23)

Defaults, `*args`, keyword-only params, `**kwargs`, keyword call
syntax, and call-site unpacking all admitted (defaults evaluate once
per `def` into hidden `.bss` statics; general calls bind through an
owned pos-list plus keyword dict). Accepted stays 23/637 (3.6%):
the 200+ freed files pile onto the `import` wall, now 491 — the
next slice. Second-order blockers surfacing: `except` kinds (4),
`except`-`as` (3), `try`-`else` (3), positional-only params (20).

## 2026-11-28: imports (+2, floor 25)

Sibling-module flattening (`import m`, `from m import f [as g]`,
per-module `__name__`): top-level defs gain an `m__` prefix, module
statements execute at the import point, from-imports bind locals.
25/637 files accepted (3.9%): the move is small by construction
(closure rule — an importing file counts only if its siblings also
pass), and the wall is now precise: missing C-extension/stdlib
modules (`_abc`, `sys`, `_io`, `_ast`, `_types`), relative imports
(24), dotted imports (7), in-function imports (6). `class`
definition (13) is the next wall after imports.

## 2026-11-28: minimal classes (+0, floor holds 25)

Top-level classes with methods, `__init__` at construction, and
instance attribute reads/writes over plain-dict instances (no new
heap object). 25/637 files accepted (3.9%): the count holds while the
wall sharpens — `class definition in imported module` (45) is now the
top blocker (cross-module classes refused by design), then `class`
bases (7, inheritance refused), dotted imports (7), and missing
C-extension modules.

## 2026-11-28: relative imports (+0, floor holds 25)

`from . import m` / `from .m import f [as g]` (level 1 same-dir,
level 2 walk-up, level 3+ refused) reuse the flattening machinery
with per-module `__name__` and mixed absolute/relative cycle
detection. Accepted stays 25/637 (3.9%): the 24-file relative
blocker dissolved into missing-module/dotted/in-function walls.
No new heap object kinds; bare module names and global subscript
stores in functions are refused at compile time (the latter closed
a runtime-abort hole the imports slice exposed).

## 2026-11-28: cross-module classes (+0, floor holds 25)

`from m import C` and `m.C(...)` work across modules (flattened
`m__C__method`, same dict-instance model, same no-new-heap-kind
guarantee). Accepted stays 25/637 (3.9%): the `class definition in
imported module` wall (45) dissolved into the usual missing-module,
dotted, and in-function blockers.

## 2026-11-28: in-function imports (+0, floor holds 25)

`import m` / `from m import ...` inside function bodies inline at the
import point like any other statements: from-imports bind true
locals, while defs would nest (refused as nested `def`) and bare
`m.attr` reads stay module-level names (refused as unassigned
globals). Accepted stays 25/637 (3.9%): the 9-file in-function wall
dissolved, leaving missing C-extension modules, dotted imports (7),
and `class` bases (7) on top.

## 2026-11-29: dotted imports (+0, floor holds 25)

`import a.b` compiles `a/b.py` with an `a__b__` prefix
(`import a.b as c` binds the leaf), `from a.b import f` binds like the
absolute form, `from a import b` falls back to the `a/b.py` submodule
file, and chained `a.b.X` reads resolve to the leaf — all with no new
heap object kind, and absolute imports resolving against the entry
directory (the CPython script-directory rule). Accepted stays 25/637
(3.9%): the 7-file dotted blocker dissolved into missing-module
walls (e.g. `collections/abc.py` for `types.py`); dotted parts after
relative dots stay refused by design (2 files). Top walls are now
missing C-extension modules (`_abc` 42), `class` bases (7), and the
usual missing-`sys`/`_types`/`_io` tail.

## 2026-11-29: try-else (+0, floor holds 25)

`try`/`except`/`else` and `try`/`except`/`else`/`finally` run the
`else` body only on the clean path (a caught exception or an early
`return` skips it), after the pop and before the `finally` body;
handler-less `else` stays refused (a CPython syntax error, reshaped
into an `unsupported` refusal). Accepted stays 25/637 (3.9%): the
1-file try-else wall (`_compat_pickle.py`) dissolved, now blocked on
an unsupported except kind.

## 2026-11-29: remaining augassign (+0, floor holds 25)

`/=`, `//=`, `%=`, `&=`, `|=`, `^=`, `<<=`, `>>=` each lower to
`x = x OP e` through the existing binop helper (Name targets only;
subscript targets refused; a fresh name aborts `TypeError` where
CPython raises `NameError`, like the pre-existing `+=`). Accepted
stays 25/637 (3.9%): no file had a remaining augassign op as its
first blocker (the family is now complete: `+=`/`-=`/`*=`/`**=`
plus the eight new ones).

## 2026-11-29: single-inheritance class bases (+0, floor holds 25)

`class D(B)` admits one base (a registered user class or `object`);
2+ bases, keyword bases, and unknown/forward-ref bases refuse, as do
non-dunder method overrides (short-name resolution stays sound with
no runtime or layout change). `__init__` is exempt and inherited down
the chain, including across modules. Accepted stays 25/637 (3.9%):
the 7-file `class bases (inheritance not supported)` wall dissolved
to zero (one multiple-inheritance remainder, `transports.py`, votes
in its own bucket).

## 2026-11-30: list slice stores (+0, floor holds 25)

`a[lo:hi] = v` through a `list_slice_store` helper (clamps like
loads, inverted spans anchor at `lo`, RHS snapshotted so `a[:] = a`
works, grow-by-doubling); `del a[lo:hi]` lowers to a store of `[]`;
stepped stores/deletions refuse at compile; non-list receivers abort
`TypeError` at runtime (dict slice keys included — the subset has no
slice objects, so CPython's identity-hashed slice key can't exist).
Accepted stays 25/637 (3.9%): the 2-file `slices` wall dissolved
(`pgo.py`, `tsan.py`, now blocked on the globals wall).

## 2026-11-30: builtin-exception class bases (+0, floor holds 25)

`class E(Exception)` (every raise kind plus `BaseException`, erased
exactly like `object`) removes the last `use of unassigned name
'Exception'` wall: 4 files move to their next correct walls
(decorated defs, class bodies, dunder `__init__` uses, multiple
inheritance). Instances stay plain dicts; user subclasses still can't
be raised and `except` never consults inheritance, so nothing behaves differently at runtime. Accepted stays 25/637 (3.9%).

## 2026-11-30: plain self-imports as no-ops (+0, floor holds 25)

A plain `import m` inside an imported `m.py` itself skips load/expand
and binds only (CPython's partially-initialized-module hit, same
execution count); `from`-self-imports stay refused as circular, as do
longer cycles. An entry importing its own basename re-expands the
file, matching CPython's double execution byte-for-byte (method-
bearing classes refuse as duplicates there). Accepted stays 25/637
(3.9%): the self-circular walls in `abc.py`, `simple.py`, and
`subprocess.py` dissolved to missing-module walls (star self-imports
in `compression/*` stay refused).

## 2026-11-30: class-level constant values + class-body pass (+0, floor holds 25)

Class bodies admit bare `pass` (skipped, class-only) and `NAME =
const` / `NAME: T = const` with int/float/str/bool/None or tuples
thereof; construction pre-populates the instance dict base-first
(subclass wins) before `__init__` runs. Mutable/call values,
value-method collisions, and builtin-vocab names refuse. Accepted
stays 25/637 (3.9%): the 4-file `class body` wall dissolved to its
correct remainders (`NodeFilter` → raise-kind, `keymap` → globals,
`textwrap` stays on computed values, `ann_module8` stays on nested
classes).
## 2026-11-30: `__slots__` as ignored no-ops (+0, floor holds 25)

Class bodies admit `__slots__ = (...)` of `str` constants (plus
valued/bare annotated forms) as pure skips — never stored, never
emitted, instances stay plain dicts; other shapes refuse naming
`__slots__`. Accepted stays 25/637 (3.9%): the 3-file slots wall
dissolved to correct next walls (`protocols.py` → duplicate method,
`transports.py` → multiple inheritance, `_crossinterp.py` →
decorated def). The one known gap (undeclared stores on all-slots
chains succeed where CPython raises `AttributeError`) is documented
and tracked in issue #72.

## 2026-11-30: multiple inheritance via C3 MRO (+0, floor holds 25)

Any number of bases (registered user classes; `object` and builtin
exceptions erase as before): C3 linearization over the user-class
portion, with duplicate-base, base-cycle, and inconsistent-MRO
refusals matching CPython's `TypeError`s. Method names stay unique
program-wide so MRO order is unobservable for methods; values
copy down MRO-order (subclass, then leftmost, wins) and construction
takes the nearest defining `__init__` (own-init tracked separately
in frontend and codegen twins). Accepted stays 25/637 (3.9%): the
2-file multiple-inheritance wall dissolved to correct next walls
(`transports.py` → duplicate method, `errors.py` → dunder
`__init__`).

## 2026-11-30: NotImplementedError as kind 11, EOFError as erased base (+1, floor 25 → 26)

`EXC_KINDS` gains `NotImplementedError` (id 11): raisable and
catchable including tuples, with the subclass rule mirroring
`RecursionError` (`except RuntimeError` catches it; `except
Exception` already catches everything). `EOFError` joins the erased
base set (never a kind — nothing in-subset can raise it). Accepted
rises 25 → **26/637 (4.1%)**: `xml/dom/NodeFilter.py` accepts outright
(constants, single raising method, no imports); `asyncio/exceptions.py`
moves to its next wall (`TimeoutError` base).

## 2026-11-30: multi-target assignment (+1, floor 26 -> 27)

`x = y = v` (and longer chains) over plain `Name` targets: the RHS
evaluates once into a parked slot that holds its own reference, each
target takes a shared incref (so `x = y = []` aliases one list and
even `x = x = v` binds twice, like CPython). Accepted rises
26 → **27/637 (4.2%)**: `tkinter/constants.py` (chained constant
assignments) accepts outright.

## 2026-11-30: raise Name / Name(...) as evaluate-then-abort TypeError (+1, floor 27 -> 28)

A `raise` operand that is a plain `Name` or a call through a plain
`Name` (exactly the shapes the self-hosted parser spells) evaluates
and unwinds `TypeError`: `xml/sax/handler.py` (`raise exception`)
accepts outright. Bare `raise Exception` stays refused as before, as
do attribute callees and exception-derived constructions (a user
class can never be constructed into a raisable value, so no admitted
program diverges). Accepted rises 27 → **28/637 (4.4%)**.

## 2026-11-30: scalar builtins chr/ord/isinstance (+1, floor 28 -> 29)

`chr` (0-127 exact; `ValueError` outside 0-0x10FFFF like CPython),
`ord` (exact on single-char strs, `TypeError` otherwise), and
`isinstance` over `int`/`bool`/`float`/`str`/`list`/`tuple`/`set` or a
flat tuple thereof (CPython-exact over the admitted set, including the
bool/int asymmetry and empty tuples; `dict` is not admitted since
class instances share the dict tag — a subset boundary, not a
divergence). The one documented divergence is `chr` of 128-0x10FFFF
aborting `OverflowError` where CPython returns a char the ASCII-only
model cannot name (tracked in issue #81, pinned by an ELF-only
abort probe). Accepted rises 28 → **29/637 (4.6%)**:
`this.py` (chained constant assignments over `chr`) accepts outright;
`curses/ascii.py` moves to the chained-comparison wall.

The ordering is the roadmap: docstring skipping and annotation

The ordering is the roadmap: docstring skipping and annotation
ignoring are near-zero-risk slices; default arguments are contained
frame-table work; `*args`/keyword args touch the calling convention;
`import` is the first big slice (multi-file programs). Each slice
updates this page and bumps the CI floor.

## 2026-11-30: chained comparisons (+1, floor 29 -> 30)

`a OP b OP c ...` (any mix of the supported comparison operators,
any length) evaluates each middle operand exactly once into a temp
and ANDs the pairwise legs with short-circuiting; the result is
always a real bool. Accepted rises 29 → **30/637 (4.7%)**:
`curses/ascii.py` (chained range tests) accepts outright.

## 2026-11-30: repr() builtin (+1, floor 30 -> 31)

`repr(x)` spells any value exactly like CPython 3.14 — ints/bools/`None` like printing (identity-checked before the int tag, mirroring the `isinstance` bool/int asymmetry), floats via the same Ryu shortest-round-trip bytes as printing, strings with CPython's quote choice and escapes, containers with CPython separators and cycle markers (`[...]`, `(...)`, `{...}` via a 512-entry identity stack; overflow aborts `RecursionError` defensively like the print/eq depth caps — see issue #89), and class instances as their namespace dict exactly like `print` (no `__repr__` lookup: instances carry no class tag). Accepted rises 30 → **31/637 (4.9%)**: `this.py` (rot13 via `chr` over ranges, dict-keyed) accepts outright.

## CI

`.github/workflows/ci.yml` runs the census with the current floor
(`--min-accepted 31`). The floor moves up with the slices above; the
report itself is regenerated, never committed.

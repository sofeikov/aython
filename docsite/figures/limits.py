"""Every recorded place where an aython program behaves differently from CPython, for the limits page.

The list below is gathered from what the repository itself records: README.md
"Limits", docs/core-design.md (Program contract, Non-goals, Later), the issue
references in both, the runtime.s comments at the point of each choice, and
the `abort:*` probes of tests/mvp/. Each entry names the corpus file that pins
it, or says why none can. The build checks every named probe: the file must
exist and carry the `# mvp:` marker the entry states (read with the judge's own
`parse_expectation`), so a renamed or re-marked probe stops the build instead of
leaving the table wrong. What CPython does on a pinned probe is not written
here: the page reads it from `data.judgecorpus`, which runs the probe under
CPython at build time.

Pages: `data.limits.categories` (each `key`, `title`), `data.limits.rows` (each
`category`, `what`, `aython`, `cpython`, `why`, `probe`, `marker`, `unpinned`,
`source`, `kind`; text fields are Markdown, for the page's tables), `data.limits.counts` (`pinned`,
`unpinned`, `total`), `data.limits.lines` (line ranges in runtime.s for asmfile),
`data.limits.kinds` (each abort stub's `stub`, kind `id` and `kind` name, from runtime.s).
"""
from __future__ import annotations

import logging
import re

from aython import judge

from ._asmlabels import label_lines
from ..sources import CORPUS_DIR, SourceError

log = logging.getLogger(__name__)

# The categories, in page order.
CATEGORIES = (
    ("ints", "Integers are 64-bit"),
    ("strings", "Strings are ASCII bytes"),
    ("instances", "Instances are plain dicts"),
    ("errors", "Errors are a kind, not an object"),
    ("memory", "Memory, depth and recursion"),
    ("hashing", "Hashes and order"),
    ("builtins", "Builtins and operators"),
)
# Row kinds: a behaviour CPython does not share, or a refusal at the subset's edge
# (the program never runs, so nothing can differ at run time).
DIVERGENCE, BOUNDARY = "divergence", "boundary"

# One entry per recorded difference. Text is Markdown. `probe` is a file under
# tests/mvp/ and `marker` the `# mvp:` line it must carry; `unpinned` says why no
# corpus file can hold the case when `probe` is None. `cpython` is only written for
# unpinned rows: for pinned ones the page shows what CPython printed at build time.
ROWS = (
    # ---------------------------------------------------------------- ints
    dict(category="ints", what="`2**62 * 4`, any int result past 64 bits",
         aython="Aborts `OverflowError` (`int_mul` checks the overflow flag with `jo abort_overflow`)",
         why="An int is a boxed signed i64; arbitrary precision would need its own allocator and arithmetic",
         probe="abort_overflow.py", marker="abort:OverflowError",
         source="README.md Limits; docs/core-design.md Decisions (Int width)"),
    dict(category="ints", what="`1 << 100`",
         aython="Aborts `OverflowError` (`int_shl` shifts the result back and requires the original value)",
         why="Same 64-bit box", probe="abort_shl_overflow.py", marker="abort:OverflowError",
         source="docs/core-design.md Later (shifts)"),
    dict(category="ints", what="`x <<= 100`",
         aython="Aborts `OverflowError`, like the binary form", why="Augmented assignment reuses the binary helper",
         probe="abort_augassign_overflow.py", marker="abort:OverflowError", source="docs/core-design.md Later"),
    dict(category="ints", what="`2 ** 63`",
         aython="Aborts `OverflowError` from int squaring", why="Same 64-bit box",
         probe="err_power_overflow.py", marker="abort:OverflowError", source="docs/core-design.md Later (power)"),
    dict(category="ints", what="`abs(-9223372036854775808)`",
         aython="Aborts `OverflowError`: the negation of `INT64_MIN` does not fit",
         why="Same 64-bit box; `INT64_MIN` itself boxes directly",
         probe="abort_abs_overflow.py", marker="abort:OverflowError", source="docs/core-design.md Program contract"),
    # ------------------------------------------------------------- strings
    dict(category="strings", what="A non-ASCII string literal, `\"h\\u00e9llo\"`",
         aython="Refused before anything is built: `unsupported: non-ascii`",
         cpython="Prints `héllo`",
         why="A str is a byte string whose length is its character count; one byte per character",
         probe="rej_nonstr.py", marker="reject:non-ascii", kind=BOUNDARY,
         source="docs/core-design.md Program contract"),
    dict(category="strings", what="`read_file` of a file holding bytes 128 and up",
         aython="Aborts `ValueError`, the existing kind for bad values, chosen over adding an encoding kind",
         why="Same ASCII model: the bytes could not be a str", probe="err_io_nonascii.py", marker="abort:ValueError",
         source="docs/core-design.md Program input and exit"),
    dict(category="strings", what="`chr(200)`, any code point 128 to 0x10FFFF",
         aython="Aborts `OverflowError` (0-127 is exact; outside 0-0x10FFFF is `ValueError`, like CPython)",
         why="The ASCII-only model cannot name the character; tracked in issue #81",
         probe="abort_chr_nonascii.py", marker="abort:OverflowError",
         source="docs/core-design.md Later (scalar builtins); runtime.s `chr_new`"),
    dict(category="strings", what="`\"a\" % \"b\"`, any `%`-formatting of a str",
         aython="Aborts `TypeError` for every `%` on strs",
         why="`%`-formatting is one of the cut string forms; the probe pins that it aborts rather than printing",
         probe="abort_str_modfmt.py", marker="abort:TypeError", source="docs/core-design.md Non-goals"),
    dict(category="strings", what="`\"abc\".startswith((\"a\", \"b\"))`",
         aython="Aborts `TypeError`: `startswith`/`endswith` take one str", why="Only the plain-str form is implemented",
         probe="abort_startswith_tuple.py", marker="abort:TypeError", source="docs/core-design.md Methods"),
    # ----------------------------------------------------------- instances
    dict(category="instances", what="`f\"{c}\"` on a class instance",
         aython="Aborts `TypeError`, as for every value other than an int, str, bool or None in an f-string",
         why="An instance is its namespace dict and carries no class tag, so there is no `<C object at ...>` to spell",
         probe="abort_class_display.py", marker="abort:TypeError",
         source="README.md Limits; docs/core-design.md Classes"),
    dict(category="instances", what="`print(c)` and `repr(c)` on a class instance",
         aython="Prints the namespace, e.g. `{'n': 1}`",
         cpython="Prints `<__main__.C object at 0x...>`",
         why="Same: the instance is a dict", probe=None,
         unpinned="CPython's line holds an address that changes run to run, so no `pass` file can match it; "
                  "the adjacent f-string edge is pinned instead",
         source="docs/core-design.md Classes"),
    dict(category="instances", what="`c.nope`, a missing attribute",
         aython="Aborts `KeyError`: an attribute read is a dict lookup",
         why="`c.nope` compiles to `obj_getitem` on the instance dict with the attribute name as a fresh str key",
         probe="abort_class_missing.py", marker="abort:KeyError", source="docs/core-design.md Classes"),
    dict(category="instances", what="`c1 == c2` for two instances with equal attributes",
         aython="`True`: dicts compare by content", cpython="`False`: instances compare by identity",
         why="Same representation; use `is` for identity", probe=None,
         unpinned="Not in the corpus; recorded in README.md Limits",
         source="README.md Limits"),
    dict(category="instances", what="`c.keys()` on an instance whose class defines no `keys`",
         aython="Answers the namespace's keys", cpython="Raises `AttributeError`",
         why="Method calls that name no user method fall through to the builtin dict methods; that is why builtin "
             "method names cannot be user method names", probe=None,
         unpinned="Not in the corpus; recorded in docs/core-design.md Classes",
         source="docs/core-design.md Classes"),
    dict(category="instances", what="A store to an undeclared attribute on a `__slots__`-only instance",
         aython="Succeeds: the dict accepts any key", cpython="Raises `AttributeError`",
         why="`__slots__` declarations are skipped; tracked in issue #72", probe=None,
         unpinned="It runs to completion here and fails there, which fits no marker: `abort` needs the ELF to fail",
         source="docs/core-design.md Classes"),
    # -------------------------------------------------------------- errors
    dict(category="errors", what="Any uncaught error",
         aython="One line, `aython: ZeroDivisionError`, on stderr; exit status 1",
         why="An exception is a kind id (1 to 11) plus an unwind; no object, message or frame list exists",
         probe="err_divzero.py", marker="error:ZeroDivisionError",
         source="docs/core-design.md Principles; judge.py `_check_error`"),
    dict(category="errors", what="`(1, 2).pop()`, a method on the wrong receiver",
         aython="Aborts `TypeError`", why="Each method helper checks its receiver's tag and aborts with the "
                                          "existing kind; there is no `AttributeError` kind",
         probe="abort_method_recv.py", marker="abort:TypeError", source="docs/core-design.md Methods"),
    dict(category="errors", what="`exit(\"boom\")`",
         aython="Aborts `TypeError`: the status must be an int",
         why="`exit` folds an int into the process status and never unwinds", probe="abort_exit_str.py",
         marker="abort:TypeError", source="docs/core-design.md Program input and exit"),
    dict(category="errors", what="`exit()` inside a bare `try: ... except:`",
         aython="Leaves the process; no handler runs", cpython="The bare `except:` catches `SystemExit`",
         why="`exit` never unwinds, which matches `except Exception` but not bare `except`", probe=None,
         unpinned="Recorded in docs/core-design.md Program input and exit; not in the corpus",
         source="docs/core-design.md Program input and exit"),
    dict(category="errors", what="Reading a name assigned on only one side of an `if`, when the other side ran",
         aython="Reads `None`: every slot starts as `None`", cpython="Raises `NameError`",
         why="Slots are initialised once in the prologue; the frontend refuses names never assigned at all, so "
             "only maybe-assigned names reach run time", probe=None,
         unpinned="Recorded as a gap in codegen.py `_prologue_lines`; not in the corpus",
         source="codegen.py `_prologue_lines`"),
    dict(category="errors", what="`x += 1` where `x` was never assigned",
         aython="Aborts `TypeError` (the slot holds its `None` initial value)", cpython="Raises `NameError`",
         why="Every slot starts as `None`; no `NameError` kind exists", probe=None,
         unpinned="Recorded in docs/core-design.md Non-goals; not in the corpus",
         source="docs/core-design.md Non-goals; codegen.py `_prologue_lines`"),
    # -------------------------------------------------------------- memory
    dict(category="memory", what="A list that contains itself, printed: `a.append(a); print(a)`",
         aython="Aborts `RecursionError` at the print depth cap (100)",
         why="Printing walks nesting with a counter instead of an identity set; `repr(a)` does keep one and "
             "spells `[1, [...]]` exactly",
         probe="abort_recursion_print.py", marker="abort:RecursionError",
         source="docs/core-design.md Correctness policy"),
    dict(category="memory", what="`a == b` where `a` and `b` contain each other",
         aython="Aborts `RecursionError` at the `obj_eq` depth cap (100)",
         why="Equality shares the print cap through `eq_depth` instead of recursing without bound",
         probe="abort_eq_cycle.py", marker="abort:RecursionError",
         source="docs/core-design.md Runtime hardening"),
    dict(category="memory", what="`a in c` over mutually nested lists",
         aython="Aborts `RecursionError`: membership funnels into `obj_eq`", why="Same guard",
         probe="abort_contains_cycle.py", marker="abort:RecursionError",
         source="docs/core-design.md Correctness policy"),
    dict(category="memory", what="An acyclic list nested more than 100 deep, printed or compared",
         aython="Aborts `RecursionError` at the same cap", cpython="Prints or compares it",
         why="The caps are a fixed depth (`cmp rax, 100` in `obj_eq` and the print walk), not cycle detection",
         probe=None,
         unpinned="Read from runtime.s; not in the corpus, which pins depth 50 as exact "
                  "(`pass_eq_deep.py`, `pass_contains_deep.py`)",
         source="runtime.s `obj_eq`, `print_depth`"),
    dict(category="memory", what="`\"x\" * 100000000`",
         aython="Aborts `MemoryError`", why="All memory is one 64 MiB arena, mapped once at start-up",
         probe="abort_oom.py", marker="abort:MemoryError", source="docs/core-design.md Phase 1"),
    dict(category="memory", what="Recursion deeper than the native stack",
         aython="The process faults", cpython="Raises `RecursionError` at its recursion limit",
         why="User calls recurse on the native stack with no depth counter", probe=None,
         unpinned="A fault is not an abort line, so no marker fits", source="docs/core-design.md Non-goals"),
    dict(category="memory", what="Reference cycles; objects abandoned mid-expression by an exception",
         aython="Leak: their arena bytes are never reused", cpython="The cycle collector frees cycles",
         why="Reference counting only; the frame is discarded whole on unwind, so nothing double-frees", probe=None,
         unpinned="Not visible in output; `check --leak` pins the opposite, that acyclic header-only code is flat",
         source="docs/core-design.md Non-goals, Object layout"),
    # ------------------------------------------------------------- hashing
    dict(category="hashing", what="Iterating, printing or `pop` of a set that holds strings",
         aython="Follows aython's table, filled with FNV-1a string hashes: the same order every run",
         cpython="Varies run to run: string hashes are seeded per process",
         why="A deterministic hash needs no seed; CPython disagrees with itself here", probe=None,
         unpinned="CPython has no single answer to compare with; the corpus and the fuzzer never print or iterate "
                  "such sets",
         source="docs/core-design.md Program contract; runtime.s `obj_hash`"),
    dict(category="hashing", what="Order-observable sets that hold `None`",
         aython="`None` hashes to a fixed constant", cpython="Hashes the singleton's address, which can vary",
         why="The constant is CPython's value as pinned on one build", probe=None,
         unpinned="Kept order-free in the corpus, like strings", source="runtime.s `obj_hash`"),
    dict(category="hashing", what="`hash` of a NaN key", aython="0",
         cpython="A pointer hash", why="Unobservable: `nan != nan`, so only the identical object can hit, and "
                                       "`dict_lookup` tests identity before it compares hashes", probe=None,
         unpinned="No output differs", source="runtime.s `obj_hash_float`"),
    # ------------------------------------------------------------ builtins
    dict(category="builtins", what="`print(enumerate(a))`, `zip`, `reversed`",
         aython="Prints a list: these build a fresh list", cpython="Prints an iterator object",
         why="Lazy iterator objects are out of scope; inside a `for` the two agree", probe=None,
         unpinned="CPython's line holds an address; the fuzzer uses them only as `for` iterables",
         source="README.md Limits"),
    dict(category="builtins", what="`print(d.items())`, `keys()`, `values()`",
         aython="Prints a list (of 2-element lists for `items`)", cpython="Prints a view, e.g. `dict_items([('a', 1)])`",
         why="No view objects exist; the methods return fresh lists", probe=None,
         unpinned="Not in the corpus; recorded in docs/core-design.md Methods", source="docs/core-design.md Methods"),
    dict(category="builtins", what="`a = 1000; b = 1000; a is b`",
         aython="`False`: each literal is boxed by its own `int_new`", cpython="`True` when its compiler shares the "
                                                                             "constant, as it does in one script",
         why="Every display and literal outside the small-int cache builds a fresh object (except `()`); `is` is a "
             "pointer compare", probe=None,
         unpinned="CPython's answer depends on how it folds constants, so the corpus compares with `==`",
         source="docs/core-design.md Program contract"),
    dict(category="builtins", what="`f\"{[1]}\"`, a list in an f-string",
         aython="Aborts `TypeError`: f-strings spell int, str, bool and None only",
         why="Interpolation goes through `str_of_value`, which covers the scalars", probe="abort_fstring_list.py",
         marker="abort:TypeError", source="README.md Limits"),
    dict(category="builtins", what="`f\"{s}\"` for a set `s`", aython="Aborts `TypeError`", why="Same",
         probe="abort_fstring_set.py", marker="abort:TypeError", source="docs/core-design.md Correctness policy"),
    dict(category="builtins", what="`(-2.0) ** 0.5`",
         aython="Aborts `ValueError`", why="There is no complex type", probe="err_power_value.py",
         marker="abort:ValueError", source="docs/core-design.md Later (power)"),
    dict(category="builtins", what="`d[1:2] = [1]` on a dict",
         aython="Aborts `TypeError`, as for any non-list slice store",
         why="A slice is not a value in the subset, so it cannot be a key", probe="abort_slice_store_dict.py",
         marker="abort:TypeError", source="docs/core-design.md Program contract"),
    dict(category="builtins", what="`del d[1:2]` on a dict", aython="Aborts `TypeError`", why="Same",
         probe="abort_slice_del_dict.py", marker="abort:TypeError", source="docs/core-design.md Program contract"),
    dict(category="builtins", what="`argv()[0]`",
         aython="The ELF's path", cpython="The shimmed `argv()` returns `sys.argv`, whose first item is the "
                                           "source path", why="Each side reports the program it actually ran",
         probe=None, unpinned="Corpus programs compare `argv()[1:]` only; the fuzzer never reads `[0]`",
         source="judge.py module docstring"),
)
# Row keys, and the ones that hold Markdown text.
ROW_KEYS = {"category", "what", "aython", "cpython", "why", "probe", "marker", "unpinned", "source", "kind"}
TEXT_KEYS = ("what", "aython", "cpython", "why", "unpinned", "source")
# "abort_type:  # entry ..." then "    mov eax, 1  # kind 1 = TypeError ...": the abort stubs and their kind ids.
_KIND_STUB = re.compile(r"^(abort_\w+):[^\n]*\n\s+mov eax, (\d+)\s+# kind \d+ = (\w+)", re.MULTILINE)
# runtime.s labels the limits page quotes with asmfile(...).
QUOTED_LABELS = ("obj_hash_str", "obj_hash_none")


def _check(row: dict, corpus) -> None:
    """Check one row's shape and, when it names a probe, the probe's marker.

    Args:
        row: An entry of `ROWS`.
        corpus: The corpus directory.

    Raises:
        SourceError: If the row is malformed, its probe is missing, or the probe's marker differs.
    """
    unknown = set(row) - ROW_KEYS
    if unknown or row["category"] not in dict(CATEGORIES):
        raise SourceError(f"docsite/figures/limits.py: bad row {row['what']!r} ({sorted(unknown)})")
    if row["probe"] is None:
        if not row.get("unpinned") or not row.get("cpython"):
            raise SourceError(f"docsite/figures/limits.py: {row['what']!r} has no probe, so it needs "
                              "`unpinned` and `cpython`")
        return
    path = corpus / row["probe"]
    if not path.is_file():
        raise SourceError(f"docsite/figures/limits.py: probe {row['probe']} is not in {CORPUS_DIR.as_posix()}/")
    kind, detail = judge.parse_expectation(path)
    marker = f"{kind}:{detail}" if detail else kind
    if marker != row["marker"]:
        raise SourceError(f"docsite/figures/limits.py: {row['probe']} is marked `{marker}`, not `{row['marker']}`")


def collect(ctx) -> dict:
    """Check every recorded difference against the corpus and render its text.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "categories", "rows", "counts", "lines" (see the module docstring).

    Raises:
        SourceError: If a row is malformed or a probe no longer matches.
    """
    corpus = ctx.root / CORPUS_DIR
    rows = []
    for row in ROWS:
        _check(row, corpus)
        out = {key: row.get(key) for key in ROW_KEYS}
        out["kind"] = row.get("kind", DIVERGENCE)
        for key in TEXT_KEYS:
            # Kept as Markdown: the page puts these into a Markdown table, which renders them once.
            # (HTML rendered here would be parsed again there, turning `__slots__` into emphasis.)
            out[key] = row.get(key) or None
        rows.append(out)
    runtime = ctx.repo.runtime_text()
    kinds = [{"stub": stub, "id": int(n), "kind": kind} for stub, n, kind in _KIND_STUB.findall(runtime)]
    if not kinds:
        raise SourceError("runtime.s: found no `abort_*` stubs with a `mov eax, N  # kind N = Kind` line")
    pinned = sum(1 for r in rows if r["probe"])
    return {
        "categories": [{"key": k, "title": t} for k, t in CATEGORIES],
        "rows": rows,
        "counts": {"pinned": pinned, "unpinned": len(rows) - pinned, "total": len(rows)},
        "lines": {label: label_lines(runtime, label) for label in QUOTED_LABELS},
        "kinds": kinds,
    }

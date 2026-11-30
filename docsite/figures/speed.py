"""What each benchmark program stresses, and what each recorded optimisation moved, for the speed page.

Three readings of the repository:

- `bench/programs/*.py`: every program's source, a description of what its hot
  loop makes the ELF do (written here, from reading the generated assembly; a
  program with no description, or a description of a program that no longer
  exists, stops the build), and the helper calls one pass of its `while` loop
  makes, counted in the assembly the real frontend and codegen emit.
- `docs/bench-design.md`: the "What it isolates" column of its discriminating-
  programs table, and the before/after figures of each optimisation section.
  Those figures are native wall-clock seconds on the machine the section names
  (AGENTS.md: never emulated); the page quotes them only as that document's
  record, next to the results file the `bench` data module reads.
- `runtime.s`: line ranges of file-local labels the page quotes (`dict_lookup`).

Pages: `data.speed.programs` (each `name`, `source`, `stresses`, `isolates`, `pair`,
`calls_per_pass`, `calls`, `work` and `work_unit`: loop passes or fib calls, read from the source), `data.speed.stages` (each `title`, `rows`: `program`,
`before_s`, `after_s`, `ratio_before`, `ratio_after`), `data.speed.results_stage`
(index of the stage whose fib30 "after" ratio the recorded results file shows, or
null), `data.speed.fib_calls` (calls `fib(n)` makes, by n), `data.speed.lines`.
Widgets: data/speed.json, read by widgets/bench.js with data/bench.json.
"""
from __future__ import annotations

import logging
import re
from collections import Counter

from ._asmlabels import label_lines
from ..sources import SourceError

log = logging.getLogger(__name__)

PUBLISH = True
PROGRAMS_DIR = "bench/programs"
BENCH_DESIGN = "docs/bench-design.md"
RESULTS_DIR = "bench/results"
# File-local runtime labels the speed page quotes with asmfile(...).
QUOTED_LABELS = ("dict_lookup",)

# What each program's hot path makes the ELF do, from the emitted assembly and runtime.s.
# Markdown; rendered once at build time.
STRESSES = {
    "aliaschurn.py": "`a = b; b = a` six million times, no arithmetic. Each assignment is an `aython_incref` of "
                     "the new value and an `aython_decref` of the old; both values are cached small ints, so both "
                     "calls return at the immortal-sentinel compare.",
    "callargs4.py": "A four-argument user call three million times. Each argument is an incref of `i`; the four "
                    "travel in `rdi`, `rsi`, `rdx`, `rcx` with the count in `r10d`; the body is three `int_add` "
                    "calls and the epilogue releases four params.",
    "callnull.py": "A one-argument call that returns its parameter, five million times: the fixed cost of a call "
                   "(arity check, adopt, shared epilogue) with almost no work inside. `return x` moves the slot's "
                   "reference instead of incref-then-decref.",
    "dictbench.py": "Builds a 2,000-entry int-keyed dict, then reads every key back. Finishes in about a "
                    "millisecond on the ELF, so the ratio mostly measures CPython's start-up.",
    "dictlookup.py": "`d[\"c\"]` four million times. Every pass boxes the literal `\"c\"` with `str_new`, hashes "
                     "it with FNV-1a in `obj_hash`, probes the table in `dict_lookup` and frees the box again.",
    "fib20.py": "`fib(20)`: the start-up-sized sibling of `fib30.py`. Too short to say anything about calls.",
    "fib30.py": "`fib(30)`: recursive calls, each a frame build and teardown, one raw-bound test (`n < 2`), two "
                "`int_sub`, one `int_add`, and the refcount traffic around them.",
    "intsmall.py": "`x = (x + 1) % 256` six million times. Every `x` is in the small-int cache, so that line's "
                   "`int_new` calls return shared objects and never allocate; only the counter `i = i + 1` does, once "
                   "`i` passes 256.",
    "listbuild.py": "10,000 `append` calls on one list, which doubles its buffer as it grows. Start-up-sized.",
    "listindex.py": "`a[i % 5]` four million times: an `int_mod`, then `obj_getitem` with a boxed index, then "
                    "`int_add`.",
    "rangefor.py": "`for i in range(6000000)`: each pass re-reads the length with `obj_len`, boxes the raw "
                   "counter with `int_new` and computes the value with `obj_getitem`, against `sumloop`'s "
                   "`while` with an explicit `i = i + 1`.",
    "strbuild.py": "2,000 string concatenations, each allocating a new exact-sized string and copying both "
                   "halves. Start-up-sized.",
    "sum10m.py": "`total = total + i` ten million times. `total` leaves the small-int cache after a few passes "
                 "and `i` after 256, so every pass allocates two int boxes (`total + i` and `i + 1`, from the free "
                 "list once warm) and frees the two they replace.",
    "sumloop.py": "The same loop as `sum10m.py` for 100,000 passes: the start-up-sized sibling.",
}
# Start-up-sized programs and the scaled-up sibling that measures the same code in steady state
# (docs/bench-design.md, "Adding a program").
PAIRS = {"fib20.py": "fib30.py", "fib30.py": "fib20.py", "sumloop.py": "sum10m.py", "sum10m.py": "sumloop.py"}
# The recursive benchmark whose call count the page states.
FIB_N = (20, 30)

# bench-design.md: "## First optimization: ..." up to the next "## ".
_SECTION = re.compile(r"^## (.+?)\n(.*?)(?=^## |\Z)", re.MULTILINE | re.DOTALL)
_OPT_TITLE = re.compile(r"optimization", re.IGNORECASE)
# "| `fib30.py` | 0.075 | 0.073 | 1.44x → 1.39x |", with optional "\*" footnote marks.
_STAGE_ROW = re.compile(
    r"^\| `([^`]+)` \| (\d+\.\d+)(?:\\\*)? \| (\d+\.\d+)(?:\\\*)? \| (\d+\.\d+)x → (\d+\.\d+)x(?:\\\*)? \|\s*$",
    re.MULTILINE)
# The first optimisation states its result in prose: "`fib30` best 0.085s → 0.076s (~10%, ratio 1.64x → 1.48x)".
_STAGE_PROSE = re.compile(
    r"`(\w+)` best (\d+\.\d+)s → (\d+\.\d+)s \([^,]*,\s+ratio (\d+\.\d+)x → (\d+\.\d+)x\)")
# "| `callnull.py` | 1-arg call in a 5M loop (`y = ident(i)`) | 0.133 / 0.231 |"
_ISOLATES_ROW = re.compile(r"^\| `([^`]+\.py)` \| (.+?) \| [\d.]+ / [\d.]+ \|\s*$", re.MULTILINE)
_DISCRIMINATING = "Discriminating programs"
# The bench results row for fib30, to tell which optimisation stage the recorded file shows.
_RESULT_FIB30 = re.compile(r"^\| `fib30\.py` \| [\d.]+ \| [\d.]+ \| (\d+\.\d+)x \|", re.MULTILINE)
REFERENCE_PROGRAM = "fib30.py"
# One pass of a `while` loop in the emitted assembly: from its top label to its end label.
_WHILE_LOOP = re.compile(r"^\.Lwhile_top_(\d+):.*?^\.Lwhile_end_\1:", re.MULTILINE | re.DOTALL)
_LOCAL_LABEL = re.compile(r"^\.L\w+:", re.MULTILINE)
_CALL = re.compile(r"^\s*call (\w+)", re.MULTILINE)
# How much work a program does, read from its source: the bound of its first counted loop
# ("while i < 10000000", "range(6000000)"), or the argument of its printed fib call.
_WHILE_BOUND = re.compile(r"^while \w+ < (\d+):", re.MULTILINE)
_RANGE_BOUND = re.compile(r"^for \w+ in range\((\d+)\):", re.MULTILINE)
_FIB_ARG = re.compile(r"^print\(fib\((\d+)\)\)", re.MULTILINE)


def _fib_calls(n: int) -> int:
    """Count the calls the benchmark's `fib(n)` makes, itself included.

    Args:
        n: The argument, as in `print(fib(30))`.

    Returns:
        1 for n < 2, else 1 + calls(n - 1) + calls(n - 2), computed iteratively.
    """
    a, b = 1, 1  # calls(0), calls(1)
    for _ in range(n - 1):
        a, b = b, 1 + a + b
    return b if n >= 1 else a


def _work(source: str) -> tuple[int | None, str | None]:
    """Read how much work a benchmark program does from its source.

    Args:
        source: The program text.

    Returns:
        (count, unit): passes of its first top-level `while i < N` or `for ... in range(N)`
        loop, or calls made by its `print(fib(n))`; (None, None) when it has none of these.
    """
    fib = _FIB_ARG.search(source)
    if fib:
        return _fib_calls(int(fib.group(1))), "calls"
    loop = _WHILE_BOUND.search(source) or _RANGE_BOUND.search(source)
    if loop:
        return int(loop.group(1)), "passes"
    return None, None


def _stages(text: str) -> list[dict]:
    """Parse every optimisation section of bench-design.md.

    Args:
        text: The document.

    Returns:
        One entry per "... optimization: ..." section, in document order, each with
        "title" and "rows" (program, before_s, after_s, ratio_before, ratio_after).

    Raises:
        SourceError: If there is no optimisation section, or one has no figures.
    """
    stages = []
    for title, body in _SECTION.findall(text):
        if not _OPT_TITLE.search(title):
            continue
        rows = [{"program": p, "before_s": float(b), "after_s": float(a), "ratio_before": float(rb),
                 "ratio_after": float(ra)} for p, b, a, rb, ra in _STAGE_ROW.findall(body)]
        if not rows:
            rows = [{"program": f"{p}.py", "before_s": float(b), "after_s": float(a), "ratio_before": float(rb),
                     "ratio_after": float(ra)} for p, b, a, rb, ra in _STAGE_PROSE.findall(body)]
        if not rows:
            raise SourceError(f"{BENCH_DESIGN}: section {title!r} states no before/after figures")
        stages.append({"title": title.strip(), "rows": rows})
    if not stages:
        raise SourceError(f"{BENCH_DESIGN}: found no optimisation sections")
    return stages


def _loop_calls(asm: str) -> tuple[int | None, dict]:
    """Count the helper calls one pass of a program's only `while` loop makes.

    Args:
        asm: The program's emitted assembly.

    Returns:
        (calls per pass, calls by helper), or (None, {}) when the program has no
        `while` loop, more than one, or a loop whose body branches (then the count
        would depend on the path).
    """
    loops = list(_WHILE_LOOP.finditer(asm))
    if len(loops) != 1:
        return None, {}
    body = loops[0].group(0)
    if len(_LOCAL_LABEL.findall(body)) != 2:  # only its own top and end labels
        return None, {}
    calls = Counter(_CALL.findall(body))
    return sum(calls.values()), dict(calls.most_common())


def collect(ctx) -> dict:
    """Read the benchmark programs, the optimisation record, and the quoted labels.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "programs", "stages", "results_stage", "fib_calls", "lines" (see the module docstring).

    Raises:
        SourceError: If a program has no description or a description names no program,
            or bench-design.md has lost the sections this reads.
    """
    paths = sorted((ctx.root / PROGRAMS_DIR).glob("*.py"))
    names = {p.name for p in paths}
    if not paths:
        raise SourceError(f"speed: no programs under {PROGRAMS_DIR}/")
    missing, stale = sorted(names - STRESSES.keys()), sorted(STRESSES.keys() - names)
    if missing or stale:
        raise SourceError(f"docsite/figures/speed.py: STRESSES lacks {missing} / names missing programs {stale}")
    design = ctx.repo.read(BENCH_DESIGN)
    discriminating = next((body for title, body in _SECTION.findall(design) if title.strip() == _DISCRIMINATING), "")
    isolates = dict(_ISOLATES_ROW.findall(discriminating))
    if not isolates:
        raise SourceError(f"{BENCH_DESIGN}: the {_DISCRIMINATING!r} table is missing or changed layout")
    programs = []
    for path in paths:
        rel = path.relative_to(ctx.root).as_posix()
        per_pass, calls = _loop_calls(ctx.repo.emitted(rel))
        work, unit = _work(path.read_text(encoding="utf-8"))
        programs.append({
            "name": path.name,
            "path": rel,
            "source": path.read_text(encoding="utf-8"),
            "stresses": ctx.inline(STRESSES[path.name]),
            "isolates": ctx.inline(isolates[path.name]) if path.name in isolates else None,
            "pair": PAIRS.get(path.name),
            "calls_per_pass": per_pass,
            "calls": calls,
            "work": work,
            "work_unit": unit,
        })
    stages = _stages(design)
    recorded = None
    for result in sorted((ctx.root / RESULTS_DIR).glob("*.md"))[:1]:
        match = _RESULT_FIB30.search(result.read_text(encoding="utf-8"))
        recorded = float(match.group(1)) if match else None
    results_stage = None
    for i, stage in enumerate(stages):
        for row in stage["rows"]:
            if row["program"] == REFERENCE_PROGRAM and recorded is not None and row["ratio_after"] == recorded:
                results_stage = i
    runtime = ctx.repo.runtime_text()
    log.debug("speed: %d programs, %d optimisation stages", len(programs), len(stages))
    return {
        "programs": programs,
        "stages": stages,
        "results_stage": results_stage,
        "fib_calls": {str(n): _fib_calls(n) for n in FIB_N},
        "lines": {label: label_lines(runtime, label) for label in QUOTED_LABELS},
    }

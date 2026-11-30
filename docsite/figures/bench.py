"""Recorded benchmark results: bench/results/<machine>.md, as `aython bench` writes them.

Only native x86-64 numbers are recorded there (AGENTS.md: never emulated), so
these are the only timings the site may quote. The parse follows the report
layout in `aython.bench`: an H1 naming the machine, a "Best of N" sentence, a
table of best times and ratios, and a per-round list.

Pages: `data.bench.machines[0].machine`, `data.bench.machines[0].rows` (each with
program, elf_s, py_s, ratio), `data.bench.by_program["fib30.py"].ratio` (first machine),
`data.bench.unrecorded` (programs in bench/programs/ with no recorded row).
Widgets: data/bench.json.
"""
from __future__ import annotations

import re

from ..sources import SourceError

PUBLISH = True
RESULTS_DIR = "bench/results"
PROGRAMS_DIR = "bench/programs"
# "# Bench results (sofeikov-mp-intel-r-core-tm-i5-14600kf)"
_TITLE = re.compile(r"^# Bench results \((.+)\)\s*$", re.MULTILINE)
# "Best of 7 alternating rounds per program."
_ROUNDS = re.compile(r"Best of (\d+) alternating rounds")
# "| `fib30.py` | 0.076 | 0.051 | 1.48x |"
_ROW = re.compile(r"^\| `([^`]+)` \| (\d+(?:\.\d+)?) \| (\d+(?:\.\d+)?) \| (\d+(?:\.\d+)?)x \|\s*$", re.MULTILINE)
# "- `fib30.py` ELF [0.094, 0.080] CPython [0.052, 0.057]"
_PER_ROUND = re.compile(r"^- `([^`]+)` ELF \[([^\]]*)\] CPython \[([^\]]*)\]\s*$", re.MULTILINE)


def _floats(text: str) -> list[float]:
    """Read a comma-separated list of numbers.

    Args:
        text: E.g. "0.094, 0.080, 0.077".

    Returns:
        The numbers, in order.
    """
    return [float(x) for x in text.split(",") if x.strip()]


def _machine(name: str, text: str) -> dict:
    """Parse one machine's results file.

    Args:
        name: The file's path relative to the repository, for messages.
        text: The file's contents.

    Returns:
        "machine", "file", "rounds", and "rows": per program, its best ELF and
        CPython wall-clock times in seconds, the ratio ELF/CPython (below 1 favours
        the ELF), and every round's times.

    Raises:
        SourceError: If the title, the round count or the table is missing.
    """
    title, rounds = _TITLE.search(text), _ROUNDS.search(text)
    rows = _ROW.findall(text)
    if not title or not rounds or not rows:
        raise SourceError(f"{name}: not in the layout `aython bench` writes (title, 'Best of N', results table)")
    per_round = {program: (_floats(elf), _floats(py)) for program, elf, py in _PER_ROUND.findall(text)}
    return {
        "machine": title.group(1),
        "file": name,
        "rounds": int(rounds.group(1)),
        "rows": [{
            "program": program,
            "elf_s": float(elf),
            "py_s": float(py),
            "ratio": float(ratio),
            "elf_rounds": per_round.get(program, ([], []))[0],
            "py_rounds": per_round.get(program, ([], []))[1],
        } for program, elf, py, ratio in rows],
    }


def collect(ctx) -> dict:
    """Read every recorded results file.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "machines": one parsed file each (see `_machine`), in file-name order;
        "by_program": the first machine's rows by program name;
        "programs": every program file under bench/programs/;
        "unrecorded": those with no row on the first machine.

    Raises:
        SourceError: If there is no results file.
    """
    files = sorted((ctx.root / RESULTS_DIR).glob("*.md"))
    if not files:
        raise SourceError(f"bench: no results under {RESULTS_DIR}/")
    machines = [_machine(f.relative_to(ctx.root).as_posix(), f.read_text(encoding="utf-8")) for f in files]
    programs = sorted(p.name for p in (ctx.root / PROGRAMS_DIR).glob("*.py"))
    by_program = {row["program"]: row for row in machines[0]["rows"]}
    return {
        "machines": machines,
        "by_program": by_program,
        "programs": programs,
        "unrecorded": [p for p in programs if p not in by_program],
    }

"""The parts of the stdlib census log that docsite/figures/census.py does not read.

census.py reads the counts: the baseline, one entry per slice, the CI floor.
This module reads what the census chapter shows beside them, from the same
file, docs/stdlib-census.md:

- the baseline's first-blocker table (`| Blocker | Files |` rows under the
  `## Baseline (...)` heading), which says what the subset met first;
- the stdlib file count and CPython version the Method section states
  ("currently 637 files on CPython 3.14").

Pages: `data.census_log.blockers` (a list of {"blocker", "files"}),
`data.census_log.blocker_files` (their sum), `data.census_log.method_files`,
`data.census_log.method_python`.
"""
from __future__ import annotations

import logging
import re

from ..sources import SourceError

log = logging.getLogger(__name__)

CENSUS_DOC = "docs/stdlib-census.md"
# "## Baseline (CPython 3.14, main at the emitter slice)"
_BASELINE = re.compile(r"^## Baseline\b")
# "| `def` argument defaults | 152 |": one table row with a count.
_ROW = re.compile(r"^\|\s*(.+?)\s*\|\s*(\d+)\s*\|\s*$")
# "currently 637 files on CPython 3.14" in the Method section.
_METHOD = re.compile(r"currently (\d+) files on CPython (\d+\.\d+)")


def _baseline_rows(lines: list[str]) -> list[dict]:
    """Read the blocker table under the baseline heading.

    Args:
        lines: The document's lines.

    Returns:
        [{"blocker": Markdown text, "files": int}] in table order.

    Raises:
        SourceError: If there is no baseline heading or no rows under it.
    """
    start = next((i for i, line in enumerate(lines) if _BASELINE.match(line)), None)
    if start is None:
        raise SourceError(f"{CENSUS_DOC}: no '## Baseline' section")
    rows = []
    for line in lines[start + 1:]:
        if line.startswith("## "):
            break
        if match := _ROW.match(line):
            rows.append({"blocker": match.group(1), "files": int(match.group(2))})
    if not rows:
        raise SourceError(f"{CENSUS_DOC}: the baseline section has no blocker rows")
    return rows


def collect(ctx) -> dict:
    """Parse the baseline's blocker table and the Method section's tree size.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "blockers": the baseline rows, their Markdown rendered inline as "html";
        "blocker_files": their sum; "method_files" and "method_python": the tree the
        Method section names.

    Raises:
        SourceError: If either part is missing.
    """
    text = ctx.repo.read(CENSUS_DOC)
    rows = _baseline_rows(text.splitlines())
    for row in rows:
        row["html"] = ctx.inline(row["blocker"])
    method = _METHOD.search(text)
    if not method:
        raise SourceError(f"{CENSUS_DOC}: the Method section names no 'currently N files on CPython X.Y'")
    return {"blockers": rows, "blocker_files": sum(r["files"] for r in rows),
            "method_files": int(method.group(1)), "method_python": method.group(2)}

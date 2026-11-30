"""The stdlib census log: docs/stdlib-census.md, one entry per slice that moved the subset.

`aython stdlib-census` counts how many files of CPython's own stdlib the
frontend accepts outright. Its report is regenerated, never committed; the
durable record is the log in docs/stdlib-census.md, parsed here. An entry is a
heading `## YYYY-MM-DD: what changed (+N, floor ...)` followed by prose that
states the count as `accepted/total`. The CI floor is read from the
`--min-accepted N` flag in .github/workflows/ci.yml, which is what CI enforces.

Pages: `data.census.latest.accepted`, `data.census.latest.total`,
`data.census.latest.percent`, `data.census.baseline.accepted`,
`data.census.ci_floor`, `data.census.entries` (a list, oldest first).
Widgets: data/census.json.
"""
from __future__ import annotations

import logging
import re

from ..sources import SourceError

log = logging.getLogger(__name__)

PUBLISH = True
CENSUS_DOC = "docs/stdlib-census.md"
CI_WORKFLOW = ".github/workflows/ci.yml"
# The heading of the first measurement, before any slice.
_BASELINE = re.compile(r"^## Baseline \((.+)\)\s*$")
# "## 2026-11-30: repr() builtin (+1, floor 30 -> 31)", "(+0, floor holds 25)", "(+1, floor 25 → 26)".
_ENTRY = re.compile(r"^## (\d{4}-\d{2}-\d{2}): (.+?) \(([+-]\d+), floor (?:holds )?(?:(\d+)\s*(?:->|→)\s*)?(\d+)\)\s*$")
# "31/637": accepted files out of all files. The last one in an entry is its result.
_COUNT = re.compile(r"(\d+)/(\d+)")
# "--min-accepted 31" in the CI workflow.
_CI_FLOOR = re.compile(r"--min-accepted (\d+)")
# Digits of the percentage pages show.
PERCENT_DIGITS = 1


def _sections(text: str) -> list[tuple[str, str]]:
    """Split the log into its second-level sections.

    Args:
        text: The whole document.

    Returns:
        (heading line, body) pairs in document order.
    """
    sections, heading, body = [], None, []
    for line in text.splitlines():
        if line.startswith("## "):
            if heading is not None:
                sections.append((heading, "\n".join(body)))
            heading, body = line, []
        elif heading is not None:
            body.append(line)
    if heading is not None:
        sections.append((heading, "\n".join(body)))
    return sections


def _count(heading: str, body: str) -> tuple[int, int]:
    """Read the accepted count an entry states.

    Args:
        heading: The entry's heading, for messages.
        body: The entry's prose.

    Returns:
        Accepted files and total files: the last `a/b` in the body.

    Raises:
        SourceError: If the entry states no count.
    """
    counts = _COUNT.findall(body)
    if not counts:
        raise SourceError(f"{CENSUS_DOC}: entry {heading!r} states no accepted/total count")
    accepted, total = counts[-1]
    return int(accepted), int(total)


def collect(ctx) -> dict:
    """Parse the census log and the CI floor.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "baseline": the first measurement (label, accepted, total, percent);
        "entries": per slice, oldest first: date, title, delta, floor_from (None when
        the floor held), floor, accepted, total, percent;
        "latest": the last entry; "ci_floor": the floor CI enforces;
        "total_files": the latest total.

    Raises:
        SourceError: If the log has no baseline or no entries, or CI sets no floor.
    """
    baseline, entries = None, []
    for heading, body in _sections(ctx.repo.read(CENSUS_DOC)):
        if match := _BASELINE.match(heading):
            accepted, total = _count(heading, body)
            baseline = {"label": match.group(1), "accepted": accepted, "total": total,
                        "percent": round(100 * accepted / total, PERCENT_DIGITS)}
        elif match := _ENTRY.match(heading):
            date, title, delta, floor_from, floor = match.groups()
            accepted, total = _count(heading, body)
            entries.append({"date": date, "title": title, "delta": int(delta),
                            "floor_from": int(floor_from) if floor_from else None, "floor": int(floor),
                            "accepted": accepted, "total": total,
                            "percent": round(100 * accepted / total, PERCENT_DIGITS)})
    if baseline is None or not entries:
        raise SourceError(f"{CENSUS_DOC}: found no baseline or no dated entries")
    ci = _CI_FLOOR.search(ctx.repo.read(CI_WORKFLOW))
    if not ci:
        raise SourceError(f"{CI_WORKFLOW}: no `--min-accepted N` census floor")
    latest = entries[-1]
    if int(ci.group(1)) != latest["floor"]:
        log.warning("census: CI floor %s differs from the log's latest floor %d", ci.group(1), latest["floor"])
    return {"baseline": baseline, "entries": entries, "latest": latest, "ci_floor": int(ci.group(1)),
            "total_files": latest["total"]}

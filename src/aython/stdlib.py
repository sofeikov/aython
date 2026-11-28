"""Stdlib acceptance census: how much of CPython's stdlib the frontend admits.

Every file under a stdlib root is parsed and validated with
:func:`aython.frontend.compile_source`. Files that pass are counted as
accepted; files that fail contribute their *first* blocking construct
(the ``unsupported: <feature>`` tail of the refusal, or the syntax-error
line) to a histogram. The report pins the running CPython version, so
numbers are comparable only within one version.
"""

import logging
import sysconfig
from collections import Counter
from pathlib import Path

from .frontend import FrontendError, compile_source

log = logging.getLogger(__name__)

# Pattern matched against each file under the stdlib root, recursively.
STDLIB_GLOB = "*.py"
# Bucket for files the frontend accepts outright.
ACCEPTED_BUCKET = "accepted"
# Bucket for files that do not parse under the running CPython (version
# skew between the census host and the tree being measured).
SYNTAX_BUCKET = "host SyntaxError"
# Read fallback: stdlib files are UTF-8, but a replacement Guarantee
# keeps one odd file from failing the whole census.
READ_ENCODING = "utf-8"


def feature_of(error: FrontendError) -> str:
    """Extract the blocking feature name from a frontend refusal.

    Args:
        error: The ``FrontendError`` raised by ``compile_source``.

    Returns:
        The text after ``unsupported: ``, or the whole message when the
        refusal carries no feature tail (e.g. syntax errors).
    """
    msg = str(error)
    marker = "unsupported:"
    if marker in msg:
        return msg.split(marker, 1)[1].strip()
    return msg[:80]


def census_file(path: Path) -> str:
    """Classify one file as accepted or by its first blocking construct.

    Args:
        path: Candidate ``.py`` file to validate.

    Returns:
        ``ACCEPTED_BUCKET`` when the frontend admits the file, else the
        feature string from :func:`feature_of`. Unreadable files report
        as ``unreadable`` instead of aborting the census.
    """
    try:
        source = path.read_text(encoding=READ_ENCODING, errors="replace")
    except OSError:
        return "unreadable"
    try:
        compile_source(source, str(path))
    except FrontendError as exc:
        return feature_of(exc)
    except SyntaxError:
        return SYNTAX_BUCKET
    return ACCEPTED_BUCKET


def census_dir(stdlib: Path) -> dict:
    """Run the census over every ``.py`` file under a stdlib root.

    Args:
        stdlib: Root directory to search recursively (usually the
            running interpreter's own stdlib).

    Returns:
        A report mapping with ``files`` (count examined), ``accepted``
        (count admitted), ``blockers`` (a ``Counter`` of feature to
        count, excluding accepted files), ``examples`` (feature to one
        filename), and ``python`` (the running version string).
    """
    blockers: Counter[str] = Counter()
    examples: dict[str, str] = {}
    files = sorted(stdlib.rglob(STDLIB_GLOB))
    accepted = 0
    for path in files:
        bucket = census_file(path)
        if bucket == ACCEPTED_BUCKET:
            accepted += 1
        else:
            blockers[bucket] += 1
            examples.setdefault(bucket, path.name)
    log.info("census: %d files, %d accepted", len(files), accepted)
    return {
        "files": len(files),
        "accepted": accepted,
        "blockers": blockers,
        "examples": examples,
        "python": sysconfig.get_python_version(),
    }


def render_markdown(report: dict) -> str:
    """Render a census report as Markdown.

    Args:
        report: Mapping from :func:`census_dir`.

    Returns:
        Markdown text with a header (version, totals, acceptance rate)
        and a first-blocker histogram table with one example file each.
    """
    files = report["files"]
    accepted = report["accepted"]
    rate = 100.0 * accepted / files if files else 0.0
    lines = [
        "# Stdlib acceptance census",
        "",
        f"CPython {report['python']}: {accepted}/{files} files accepted ({rate:.1f}%).",
        "",
        "| First blocker | Files | Example |",
        "|---|---|---|",
    ]
    blockers = report["blockers"]
    for feature, count in blockers.most_common():
        lines.append(f"| {feature} | {count} | {report['examples'][feature]} |")
    lines.append("")
    return "\n".join(lines)


def default_stdlib() -> Path:
    """Locate the running interpreter's standard library directory.

    Returns:
        The ``stdlib`` path from :mod:`sysconfig`.
    """
    return Path(sysconfig.get_path("stdlib"))

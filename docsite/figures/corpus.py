"""The judge's corpus: every program under tests/mvp/ and what the judge expects of it.

Each corpus file states its expectation in a `# mvp: kind[:detail]` comment,
read here with the judge's own parser (`aython.judge.parse_expectation`), so
the site counts exactly what `aython check` checks. Kinds: `pass`, `error`,
`abort`, `reject`, `skip` (helper modules imported by other programs).

Pages: `data.corpus.counts.pass`, `data.corpus.total`, `data.corpus.programs`,
`data.corpus.details.error.TypeError`, `data.corpus.files` (a list).
Widgets: data/corpus.json.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path

from aython import judge

from ..sources import CORPUS_DIR, SourceError

PUBLISH = True
# Where corpus programs live under tests/mvp/: the top level, and the one package
# directory of helpers that dotted-import tests use.
CORPUS_GLOBS = ("*.py", "inc_dotpkg/*.py")
# Every kind the judge knows, in the order pages list them.
KINDS = (judge.EXPECT_PASS, judge.EXPECT_ERROR, judge.EXPECT_ABORT, judge.EXPECT_REJECT, judge.EXPECT_SKIP)


def _has_marker(path: Path) -> bool:
    """Say whether a file states its expectation, rather than defaulting to `pass`.

    Args:
        path: A corpus file.

    Returns:
        True when some line starts with the judge's marker prefix.
    """
    return any(line.strip().startswith(judge.MARKER_PREFIX) for line in path.read_text(encoding="utf-8").splitlines())


def collect(ctx) -> dict:
    """Read every corpus file's expectation.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "files": one entry per file (path, name, kind, detail, argv, lines, marked);
        "counts": files per kind, every kind present (0 when none);
        "details": per kind with a detail (error, abort, reject), files per detail;
        "total": all files; "programs": files that are not `skip` helpers;
        "unmarked": files with no `# mvp:` line (the judge treats them as `pass`).

    Raises:
        SourceError: If the corpus is empty or a file names a kind the judge does not know.
    """
    corpus = ctx.root / CORPUS_DIR
    paths = sorted(p for pattern in CORPUS_GLOBS for p in corpus.glob(pattern))
    if not paths:
        raise SourceError(f"corpus: no programs under {CORPUS_DIR.as_posix()}/")
    files, counts, details = [], Counter(), {}
    for path in paths:
        kind, detail = judge.parse_expectation(path)
        if kind not in KINDS:
            raise SourceError(f"corpus: {path.name} has unknown expectation kind {kind!r}")
        counts[kind] += 1
        if detail:
            details.setdefault(kind, Counter())[detail] += 1
        files.append({
            "path": path.relative_to(ctx.root).as_posix(),
            "name": path.name,
            "kind": kind,
            "detail": detail,
            "argv": judge.parse_argv(path),
            "lines": len(path.read_text(encoding="utf-8").splitlines()),
            "marked": _has_marker(path),
        })
    return {
        "files": files,
        "counts": {kind: counts[kind] for kind in KINDS},
        "details": {kind: dict(sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))) for kind, c in details.items()},
        "total": len(files),
        "programs": len(files) - counts[judge.EXPECT_SKIP],
        "unmarked": [f["path"] for f in files if not f["marked"]],
    }

"""The whole judge corpus with what each side says, for the corpus browser on the judge page.

For every program under tests/mvp/ this records its source, its `# mvp:`
expectation (read with the judge's own `parse_expectation` and `parse_argv`),
and the evidence a reader needs to see what the judge compares:

- `pass`, `error` and `abort` programs are run under CPython the way the
  judge's oracle runs them (`judge.SHIM_DRIVER` / `judge.PKG_DRIVER`, the
  `# mvp-argv:` arguments, the working directory at the repository root), and
  stdout, exit status and the last line of stderr are kept, with object
  addresses (`0x10f3a2b50`) masked so that the build is reproducible. For `abort` the
  judge runs CPython too but never compares its result (only a CPython timeout
  fails the case); the result is recorded so a reader can see what CPython does
  where aython knowingly differs.
- `reject` programs are put through the real frontend (`frontend.compile_source`)
  and its refusal message is kept.

Nothing here runs an aython ELF: the build machine need not be x86-64 Linux.
The interpreter is the one running the build (`sys.executable`); the judge in CI
runs `python3` (`judge.CPYTHON_CMD`) on ubuntu-latest. Programs run in a private
temporary copy of tests/mvp/, several at a time, because some write files.

Pages: `data.judgecorpus.files` (each `name`, `path`, `kind`, `detail`, `argv`,
`source`, and `py` or `refusal`), `data.judgecorpus.python` (the CPython version),
`data.judgecorpus.abort_py_ok` (abort probes CPython runs to exit 0).
Widgets: data/judgecorpus.json, read by widgets/corpus.js.
"""
from __future__ import annotations

import logging
import os
import re
import platform
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from aython import frontend, judge

from ..sources import CORPUS_DIR, SourceError

log = logging.getLogger(__name__)

PUBLISH = True
# The same two places the corpus figure module reads: the top level and the dotted-import package.
CORPUS_GLOBS = ("*.py", "inc_dotpkg/*.py")
# Kinds whose programs CPython runs (the judge's oracle for pass and error; recorded only, for abort).
RUN_KINDS = (judge.EXPECT_PASS, judge.EXPECT_ERROR, judge.EXPECT_ABORT)
# Wall-clock limit per CPython run, seconds. The judge's own limit is judge.CPYTHON_TIMEOUT_S (5 s)
# on CI hardware; the build allows more so a slow laptop does not drop evidence.
RUN_TIMEOUT_S = 30
# Concurrent CPython processes. Each run is short and mostly process start-up.
WORKERS = 8
# Most stdout characters kept per program; the browser shows the rest as truncated.
MAX_STDOUT_CHARS = 4000
# Object addresses CPython prints (`<__main__.C object at 0x10f3a2b50>`) change on every run; they are
# masked so that two builds of the same repository produce the same pages.
_ADDRESS = re.compile(r"0x[0-9a-f]{6,}")
ADDRESS_MASK = "0x…"


def _oracle_argv(rel: str, source: Path) -> list[str]:
    """Build the command line the judge's `run_cpython` would use for one program.

    Args:
        rel: The program's path relative to the corpus copy's root, e.g. "tests/mvp/pass_argv.py".
        source: The program inside the copy, for reading its markers.

    Returns:
        The argument vector, with `sys.executable` in place of `judge.CPYTHON_CMD`.
    """
    extra = judge.parse_argv(source)
    if judge.needs_package_shim(source):
        return [sys.executable, "-c", judge.PKG_DRIVER, str(source.parent), str(source.parent.parent), rel, *extra]
    if extra or judge.needs_shim(source):
        return [sys.executable, "-c", judge.SHIM_DRIVER, rel, *extra]
    return [sys.executable, rel]


def _run(sandbox: Path, rel: str) -> dict:
    """Run one corpus program under CPython inside the sandbox.

    Args:
        sandbox: Root of the private corpus copy (it holds tests/mvp/).
        rel: The program's repository-relative path.

    Returns:
        "out" (stdout, cut to `MAX_STDOUT_CHARS`), "truncated", "rc" (exit status,
        -1 on timeout), "err" (last non-blank stderr line, or ""), "timeout".
    """
    argv = _oracle_argv(rel, sandbox / rel)
    # No __pycache__ beside helpers, and a fixed output encoding whatever the build's locale.
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONIOENCODING="utf-8")
    try:
        done = subprocess.run(argv, cwd=sandbox, capture_output=True, timeout=RUN_TIMEOUT_S, env=env)
    except subprocess.TimeoutExpired:
        return {"out": "", "truncated": False, "rc": -1, "err": "", "timeout": True}
    out = _ADDRESS.sub(ADDRESS_MASK, done.stdout.decode("utf-8", errors="replace"))
    err_text = _ADDRESS.sub(ADDRESS_MASK, done.stderr.decode("utf-8", errors="replace"))
    err_lines = [line for line in err_text.splitlines() if line.strip()]
    return {
        "out": out[:MAX_STDOUT_CHARS],
        "truncated": len(out) > MAX_STDOUT_CHARS,
        "rc": done.returncode,
        "err": err_lines[-1].strip() if err_lines else "",
        "timeout": False,
    }


def _refusal(path: Path) -> str:
    """Put a program through the real frontend and return its refusal.

    Args:
        path: The program in the repository.

    Returns:
        The frontend's message, or "" when the frontend accepts the program
        (which `aython check` would report as a failed reject case).
    """
    try:
        frontend.compile_source(path.read_text(encoding="utf-8"), str(path))
    except frontend.FrontendError as error:
        return str(error)
    return ""


def collect(ctx) -> dict:
    """Read every corpus program and gather each side's evidence.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "files": one entry per program in file-name order; "python": the CPython
        version that produced the outputs; "abort_py_ok": names of `abort` probes
        that CPython runs to exit status 0 (where aython aborts instead).

    Raises:
        SourceError: If the corpus is empty.
    """
    corpus = ctx.root / CORPUS_DIR
    paths = sorted(p for pattern in CORPUS_GLOBS for p in corpus.glob(pattern))
    if not paths:
        raise SourceError(f"judgecorpus: no programs under {CORPUS_DIR.as_posix()}/")
    files = []
    for path in paths:
        kind, detail = judge.parse_expectation(path)
        files.append({
            "name": path.name,
            "path": path.relative_to(ctx.root).as_posix(),
            "kind": kind,
            "detail": detail,
            "argv": judge.parse_argv(path),
            "source": path.read_text(encoding="utf-8"),
        })
    sandbox = Path(tempfile.mkdtemp(prefix="docsite-judgecorpus-"))
    try:
        shutil.copytree(corpus, sandbox / CORPUS_DIR)
        runnable = [f for f in files if f["kind"] in RUN_KINDS]
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            results = list(pool.map(lambda f: _run(sandbox, f["path"]), runnable))
    finally:
        shutil.rmtree(sandbox, ignore_errors=True)
    for entry, result in zip(runnable, results):
        entry["py"] = result
    for entry in files:
        if entry["kind"] == judge.EXPECT_REJECT:
            entry["refusal"] = _refusal(ctx.root / entry["path"])
    log.debug("judgecorpus: ran %d programs under CPython", len(runnable))
    return {
        "files": files,
        "python": platform.python_version(),
        "abort_py_ok": [f["name"] for f in runnable if f["kind"] == judge.EXPECT_ABORT and f["py"]["rc"] == 0],
    }

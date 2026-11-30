"""Typer command line: ``aython run``, ``check``, ``fuzz``, ``tokdump``, ``sexpdump``, ``bench`` and ``stdlib-census``."""

import logging
import subprocess
import sys
from pathlib import Path

import typer

from . import judge
from . import bench as bench_mod
from . import fuzz as fuzz_mod
from . import tokdump as tokdump_mod
from . import sexpdump as sexpdump_mod
from . import stdlib as stdlib_mod

log = logging.getLogger("aython")

app = typer.Typer(help="Compile a small Python subset to an x86-64 ELF and judge it against CPython.")

# Process exit codes.
EXIT_OK = 0
EXIT_FAIL = 1


def configure_logging(verbose: bool) -> None:
    """Install a stderr logging handler for the CLI.

    Args:
        verbose: Select debug level when true, info otherwise.

    Returns:
        Nothing; configures the ``aython`` logger exactly once.
    """
    handler = logging.StreamHandler(sys.stderr)
    handler.setFormatter(logging.Formatter("%(levelname)s %(name)s: %(message)s"))
    logger = logging.getLogger("aython")
    if not logger.handlers:
        logger.addHandler(handler)
    logger.setLevel(logging.DEBUG if verbose else logging.INFO)


@app.command()
def run(
    source: Path = typer.Argument(..., help="Program .py file to compile and execute."),
    args: list[str] = typer.Argument(None, help="Arguments forwarded to the program (seen via argv())."),
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: beside program or cwd)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Compile ``source`` to an ELF and execute it, inheriting stdio.

    The ELF runs under the same 5-second ceiling the judge uses
    (``judge.ELF_TIMEOUT_S``). On timeout the command writes one line,
    ``aython: timeout``, to stderr and exits 1. The word ``timeout`` is
    deliberately lowercase and kind-less: ``TimeoutError`` is not a
    runtime kind (see ``frontend.EXC_KINDS``), so naming one would
    pretend the program raised something it cannot raise.

    Args:
        source: Program file; ``.s.gen``/``.o``/``.elf`` land beside it.
        args: Extra process arguments, visible to the program's ``argv()``.
        runtime: Optional explicit ``runtime.s`` location.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits with the program's own exit status.
    """
    configure_logging(verbose)
    runtime_src = judge.find_runtime(source.parent, runtime)
    try:
        elf_path = judge.build_program(source, runtime_src)
    except Exception as exc:
        log.error("build failed: %s", exc)
        raise typer.Exit(EXIT_FAIL) from exc
    log.info("running %s", elf_path)
    try:
        completed = subprocess.run([str(elf_path)] + list(args or []), timeout=judge.ELF_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        sys.stderr.write("aython: timeout\n")
        log.error("timed out after %ds: %s", judge.ELF_TIMEOUT_S, elf_path)
        raise typer.Exit(EXIT_FAIL)
    raise typer.Exit(completed.returncode)


@app.command()
def check(
    files: list[Path] = typer.Argument(..., help="Corpus .py files to check."),
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: beside program or cwd)."),
    leak: bool = typer.Option(False, help="Also run the arena-flatness probe on each file (header-only programs only)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Differential-check corpus files against their ``# mvp:`` markers.

    With ``--leak``, each file additionally runs the double-call probe
    (``judge.leak_check``): the program body executes twice in one
    process and the second run must bump zero fresh arena bytes. Only
    header-only programs qualify — anything allocating item, byte, or
    entry buffers fails by design, since those buffers are never
    reused; in practice pass ``tests/mvp/pass_leak*.py`` files.

    Args:
        files: Corpus files, each checked per its marker.
        runtime: Optional explicit ``runtime.s`` location.
        leak: Run the arena-flatness probe on each file too.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 0 only when every file passes.
    """
    configure_logging(verbose)
    try:
        runtime_src = judge.find_runtime(files[0].parent, runtime)
    except (IndexError, FileNotFoundError) as exc:
        log.error("%s", exc)
        raise typer.Exit(EXIT_FAIL) from exc
    results = judge.check_many(list(files), runtime_src)
    if leak:
        results.extend(judge.leak_check(path, runtime_src) for path in files)
    failures = 0
    for result in results:
        if result.ok:
            log.info("ok %s [%s] %s", result.name, result.kind, result.detail)
        else:
            failures += 1
            log.error("FAIL %s [%s] %s", result.name, result.kind, result.detail)
    log.info("%d/%d checks passed", len(results) - failures, len(results))
    raise typer.Exit(EXIT_OK if failures == 0 else EXIT_FAIL)


@app.command()
def fuzz(
    count: int = typer.Option(100, help="How many seeded programs to generate and check."),
    seed: int = typer.Option(7, help="Base seed; program i uses seed + i."),
    out: Path = typer.Option(Path("build/fuzz"), help="Directory for generated sources (emptied first)."),
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: cwd)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Fuzz the subset against CPython with generated programs.

    Generates ``count`` terminating programs from ``seed``, builds each
    to an ELF, and diffs stdout/exit against ``python3``. Any error on
    both sides must name the same kind; only the documented bigint
    overflow gap may diverge.

    Args:
        count: How many programs to generate.
        seed: Base seed for the deterministic stream.
        out: Directory for generated sources.
        runtime: Optional explicit ``runtime.s`` location.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 0 only when every program passes.
    """
    configure_logging(verbose)
    try:
        runtime_src = judge.find_runtime(Path.cwd(), runtime)
    except FileNotFoundError as exc:
        log.error("%s", exc)
        raise typer.Exit(EXIT_FAIL) from exc
    raise typer.Exit(fuzz_mod.fuzz(count, seed, out, runtime_src))


@app.command()
def tokdump(
    source: Path = typer.Argument(..., help="Program .py file to tokenize."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Print the reference token lines for ``source``, one per line.

    This is the oracle for ``parser/tok.s``: the CI diff compares this
    output byte-for-byte against the assembly tokenizer. Tokenizer
    refusals exit 1 after one ``parser: ...`` stderr line, matching the
    runtime's error policy.

    Args:
        source: Program file to tokenize.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 1 on tokenizer errors.
    """
    configure_logging(verbose)
    try:
        lines = tokdump_mod.dump_path(source)
    except tokdump_mod.TokError as exc:
        sys.stderr.write(str(exc) + "\n")
        raise typer.Exit(EXIT_FAIL) from exc
    for line in lines:
        sys.stdout.write(line + "\n")
    raise typer.Exit(EXIT_OK)


@app.command()
def sexpdump(
    source: Path = typer.Argument(..., help="Program .py file to parse."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Print the canonical sexp for ``source``, one line per statement.

    This is the oracle for ``parser/parse.s``: the CI diff compares this
    output byte-for-byte against the assembly tree printer. Printer
    refusals exit 1 after one ``parser: ...`` stderr line, matching the
    runtime's error policy.

    Args:
        source: Program file to parse.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 1 on printer errors.
    """
    configure_logging(verbose)
    try:
        lines = sexpdump_mod.dump_path(source)
    except sexpdump_mod.SexpError as exc:
        sys.stderr.write(str(exc) + "\n")
        raise typer.Exit(EXIT_FAIL) from exc
    for line in lines:
        sys.stdout.write(line + "\n")
    raise typer.Exit(EXIT_OK)


@app.command()
def bench(
    files: list[Path] | None = typer.Argument(None, help="Benchmark .py files (default: bench/programs/*.py)."),
    repeat: int = typer.Option(7, help="Alternating rounds per program; best of N wins."),
    out: Path | None = typer.Option(None, help="Write the Markdown report here (default: bench/results/<machine>.md)."),
    quick: bool = typer.Option(False, help="Smoke mode for CI: 1 round over the first two programs by file name, no report."),
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: cwd)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Time benchmark programs, ELF vs CPython, best of N alternating rounds.

    Args:
        files: Programs to time; defaults to every bench/programs/*.py.
        repeat: Round count per program.
        out: Report path; defaults into bench/results/.
        quick: CI smoke mode (builds and runs once, checks nothing numeric).
        runtime: Optional explicit ``runtime.s`` location.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 0 after writing the report.
    """
    from pathlib import Path as _Path

    configure_logging(verbose)
    try:
        runtime_src = judge.find_runtime(_Path.cwd(), runtime)
    except FileNotFoundError as exc:
        log.error("%s", exc)
        raise typer.Exit(EXIT_FAIL) from exc
    if not files:
        files = sorted((_Path.cwd() / "bench" / "programs").glob("*.py"))
    if quick:
        files = sorted(files)[:2]
        repeat = 1
    results = bench_mod.bench_many(list(files), runtime_src, repeat)
    for r in results:
        log.info("%s: elf best %.3fs py best %.3fs ratio %.2fx", r.name, r.best_elf, r.best_py, r.ratio)
    if quick:
        raise typer.Exit(EXIT_OK)
    report = bench_mod.render_markdown(results, repeat)
    dest = out or (_Path.cwd() / "bench" / "results" / f"{bench_mod.machine_tag()}.md")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(report, encoding="utf-8")
    log.info("wrote %s", dest)
    raise typer.Exit(EXIT_OK)


@app.command()
def stdlib_census(
    stdlib: Path | None = typer.Option(None, help="Stdlib root to measure (default: running interpreter's)."),
    out: Path | None = typer.Option(None, help="Write the Markdown report here (default: build/stdlib-census.md)."),
    min_accepted: int = typer.Option(0, help="Fail when fewer than this many files are accepted (regression floor)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Measure how much of a stdlib tree the frontend accepts.

    Args:
        stdlib: Root to search recursively; defaults to the running
            interpreter's own standard library.
        out: Report destination; defaults into build/.
        min_accepted: Exit non-zero below this accepted count, so CI
            catches subset regressions.
        verbose: Enable debug logging.

    Returns:
        Nothing; exits 0 after writing the report.
    """
    configure_logging(verbose)
    root = stdlib or stdlib_mod.default_stdlib()
    if not root.is_dir():
        log.error("stdlib root not found: %s", root)
        raise typer.Exit(EXIT_FAIL)
    report = stdlib_mod.census_dir(root)
    for feature, count in report["blockers"].most_common(10):
        log.info("%4d  %s", count, feature)
    log.info("accepted %d/%d files", report["accepted"], report["files"])
    dest = out or (Path.cwd() / "build" / "stdlib-census.md")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(stdlib_mod.render_markdown(report), encoding="utf-8")
    log.info("wrote %s", dest)
    if report["accepted"] < min_accepted:
        log.error("accepted %d below floor %d", report["accepted"], min_accepted)
        raise typer.Exit(EXIT_FAIL)
    raise typer.Exit(EXIT_OK)


if __name__ == "__main__":
    app()

"""Typer command line: ``aython run`` and ``aython check``."""

import logging
import subprocess
import sys
from pathlib import Path

import typer

from . import judge
from . import fuzz as fuzz_mod

log = logging.getLogger("aython")

app = typer.Typer(help="Straight-line MVP: compile tiny Python to an ELF, judge vs CPython.")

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
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: beside program or cwd)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Compile ``source`` to an ELF and execute it, inheriting stdio.

    Args:
        source: Program file; ``.s.gen``/``.o``/``.elf`` land beside it.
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
    completed = subprocess.run([str(elf_path)])
    raise typer.Exit(completed.returncode)


@app.command()
def check(
    files: list[Path] = typer.Argument(..., help="Corpus .py files to check."),
    runtime: Path | None = typer.Option(None, help="Path to runtime.s (default: beside program or cwd)."),
    verbose: bool = typer.Option(False, help="Debug logging."),
) -> None:
    """Differential-check corpus files against their ``# mvp:`` markers.

    Args:
        files: Corpus files, each checked per its marker.
        runtime: Optional explicit ``runtime.s`` location.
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
    """Fuzz the straight-line-plus-branches subset against CPython.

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


if __name__ == "__main__":
    app()

"""The documentation site's command line.

Run with `uv run docsite <command>`.
"""
from __future__ import annotations

import logging
from pathlib import Path

import typer

from .build import DEFAULT_OUT, BuildError, build
from .serve import serve

log = logging.getLogger(__name__)

app = typer.Typer(add_completion=False, no_args_is_help=True,
                  help="Build and preview the aython documentation site.")

# Port `serve` listens on unless told otherwise.
DEFAULT_PORT = 8000
# Exit status of a failed build.
EXIT_FAILED = 1


@app.callback()
def main(verbose: bool = typer.Option(False, "--verbose", "-v", help="Also log every request and figure.")) -> None:
    """Configure logging for every command.

    Args:
        verbose: Log at debug level, which includes the server's request log.
    """
    logging.basicConfig(level=logging.DEBUG if verbose else logging.INFO, format="%(message)s")


@app.command("build")
def build_command(
    out: Path = typer.Option(DEFAULT_OUT, "--out", help="Directory to build into. It is replaced when the build succeeds."),
) -> None:
    """Build the site into a directory of static files.

    Args:
        out: Directory to build into.

    Raises:
        typer.Exit: With a non-zero status when the build fails.
    """
    try:
        build(out)
    except BuildError as error:
        log.error("Build failed: %s", error)
        raise typer.Exit(EXIT_FAILED) from error


@app.command("serve")
def serve_command(
    out: Path = typer.Option(DEFAULT_OUT, "--out", help="Directory to build into and serve from."),
    port: int = typer.Option(DEFAULT_PORT, "--port", help="Port to listen on."),
) -> None:
    """Build the site and serve it locally, rebuilding when a source changes.

    Args:
        out: Directory to build into and serve from.
        port: TCP port to listen on.
    """
    serve(out, port)


if __name__ == "__main__":
    app()

"""Serves the built site on this machine, rebuilding it when a source changes.

For writing and reviewing pages. The site is served under the same path
prefix as on GitHub Pages (`base` in site.toml, "/aython"), so what works here
works there; a request for "/" is redirected to the prefix. Each request for a
page first checks whether any source changed and rebuilds if so; a build that
fails is logged and the previous output keeps being served.
"""
from __future__ import annotations

import logging
import threading
from functools import partial
from http import HTTPStatus
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

from .build import SITE, build, load_config
from .sources import ROOT

log = logging.getLogger(__name__)

# Address the server listens on: this machine only.
HOST = "127.0.0.1"
# File suffixes that are bytecode caches, not sources.
_IGNORED_SUFFIXES = {".pyc"}
# Repository files and directories a build reads, besides docsite/ itself.
_REPO_SOURCES = ("runtime.s", "src/aython", "tests/mvp", "docs", "bench", "parser", "README.md",
                 ".github/workflows/ci.yml")


def _sources() -> list[Path]:
    """List every file a build reads: the site's own, and the repository files it quotes.

    Returns:
        The files.
    """
    paths = list(SITE.rglob("*"))
    for name in _REPO_SOURCES:
        path = ROOT / name
        paths += list(path.rglob("*")) if path.is_dir() else [path]
    return [p for p in paths if p.is_file() and p.suffix not in _IGNORED_SUFFIXES]


def _newest_change() -> float:
    """Find when a build source last changed.

    Returns:
        The latest modification time among the sources, in seconds since the epoch.
    """
    return max(p.stat().st_mtime for p in _sources())


class _Server(ThreadingHTTPServer):
    """An HTTP server that keeps the site it serves up to date with its sources."""

    def __init__(self, address: tuple[str, int], out: Path, base: str) -> None:
        """Build the site once and start listening.

        Args:
            address: Host and port to listen on.
            out: Directory the site is built into and served from.
            base: URL prefix the site is served under, "" or like "/aython".
        """
        self.out = out
        self.base = base
        # Modification time of the newest source at the last build.
        self.built_at = 0.0
        # Requests arrive on several threads; only one may rebuild at a time.
        self.build_lock = threading.Lock()
        self.rebuild_if_stale()
        super().__init__(address, partial(_Handler, directory=str(out)))

    def rebuild_if_stale(self) -> None:
        """Rebuild the site if any source changed since the last build.

        A build that fails is logged and the previous output stays in place,
        so a half-edited page does not take the server down.
        """
        with self.build_lock:
            newest = _newest_change()
            if newest <= self.built_at:
                return
            self.built_at = newest
            try:
                build(self.out)
            except Exception:  # noqa: BLE001 - any build error is reported, not fatal
                log.exception("Build failed; serving the previous output")


class _Handler(SimpleHTTPRequestHandler):
    """Serves files from the output directory under the site's base path."""

    def do_GET(self) -> None:
        """Answer a GET: strip the base prefix, rebuild first for a page, then serve the file.

        A request for any other file waits for a build that is under way, so it is
        never answered from a half-written output directory.
        """
        base = self.server.base
        path = urlsplit(self.path).path
        if base and not (path == base or path.startswith(base + "/")):
            if path == "/":
                self.send_response(HTTPStatus.FOUND)
                self.send_header("Location", base + "/")
                self.end_headers()
                return
            self.send_error(HTTPStatus.NOT_FOUND, f"Not under the site's base {base}/")
            return
        if base:
            self.path = self.path[len(base):] or "/"
        if urlsplit(self.path).path.endswith("/"):
            self.server.rebuild_if_stale()
        else:
            with self.server.build_lock:
                pass
        super().do_GET()

    def send_error(self, code: int, message: str | None = None, explain: str | None = None) -> None:
        """Answer a missing file with the site's own 404 page, as GitHub Pages does.

        Args:
            code: The HTTP status.
            message: Short reason.
            explain: Longer explanation, for the default error page.
        """
        page = Path(self.directory) / "404.html"
        if code != HTTPStatus.NOT_FOUND or not page.is_file():
            super().send_error(code, message, explain)
            return
        body = page.read_bytes()
        self.send_response(code)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def end_headers(self) -> None:
        """Tell the browser not to cache, so an edit shows on reload."""
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def log_message(self, format: str, *args) -> None:
        """Send the request log through `logging` at debug level instead of to stderr.

        Args:
            format: printf-style format.
            args: Its values.
        """
        log.debug(format, *args)


def serve(out: Path, port: int) -> None:
    """Serve the site until interrupted.

    Args:
        out: Directory the site is built into and served from.
        port: TCP port to listen on.
    """
    config, _ = load_config()
    base = config.get("base", "").rstrip("/")
    server = _Server((HOST, port), out, base)
    log.info("Serving %s at http://%s:%d%s/ (Ctrl-C to stop)", out, HOST, port, base)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        log.info("Stopped")
    finally:
        server.server_close()

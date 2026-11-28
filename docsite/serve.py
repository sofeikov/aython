"""Serve the built site locally, rebuilding when sources change.

Polls the page sources, templates, and repo inputs the reader is
generated from (frontend, runtime, corpus); on any change it rebuilds
and the browser picks it up on reload.
"""

from __future__ import annotations

import functools
import http.server
import logging
import time
from pathlib import Path
from urllib.parse import urlsplit

from .build import CONFIG, PAGES, SITE, STATIC, TEMPLATES, build, load_config

log = logging.getLogger(__name__)

# How often to check source mtimes, in seconds.
POLL_INTERVAL = 1.0


class _Handler(http.server.SimpleHTTPRequestHandler):
    """Serve the build output under the site's base path.

    Local preview must behave like project pages: ``/aython/...`` maps
    into the output dir, ``/`` redirects there, and anything outside the
    base 404s instead of leaking directory listings. With an empty base
    this degrades to plain root serving.

    Args:
        base: The site base prefix from ``site.toml`` (``""`` or ``"/x"``).
    """

    base: str = ""

    def __init__(self, *args: object, base: str = "", **kwargs: object) -> None:
        """Bind the base prefix before serving any request.

        Args:
            args: Forwarded to the standard handler.
            base: Site base prefix to strip from request paths.
            kwargs: Forwarded to the standard handler.
        """
        self.base = base
        super().__init__(*args, **kwargs)  # type: ignore[arg-type]

    def do_GET(self) -> None:
        """Route one GET through the base prefix, then serve the file."""
        path = urlsplit(self.path).path
        base = self.base
        if base and not (path == base or path.startswith(base + "/")):
            if path == "/":
                self.send_response(302)
                self.send_header("Location", base + "/")
                self.end_headers()
                return
            self.send_error(404, "Not under site base")
            return
        if base and path != base:
            self.path = path[len(base):] or "/"
        super().do_GET()

    def log_message(self, *args: object) -> None:
        """Quiet the per-request chatter; rebuilds already log."""
        return


def _watched() -> list[Path]:
    """Collect every source file a rebuild depends on.

    Returns:
        Page Markdown, templates, static assets, config, plus the repo
        inputs the reader data is generated from.
    """
    root = SITE.parent
    paths = [CONFIG, *PAGES.rglob("*.md"), *TEMPLATES.iterdir(), *STATIC.iterdir()]
    paths += [root / "runtime.s"]
    paths += list((root / "src" / "aython").rglob("*.py"))
    paths += list((root / "tests" / "mvp").glob("*.py"))
    return [p for p in paths if p.is_file()]


def _mtime(paths: list[Path]) -> float:
    """Return the newest mtime among paths, or 0 if there are none.

    Args:
        paths: Files to inspect.

    Returns:
        The maximum modification time in seconds.
    """
    return max((p.stat().st_mtime for p in paths), default=0.0)


def serve(out: Path, port: int) -> None:
    """Build once, serve, and rebuild whenever a source changes.

    Args:
        out: Directory to build into and serve from.
        port: TCP port to listen on.
    """
    build(out)
    watched = _watched()
    last = _mtime(watched)
    base = load_config().base
    handler = functools.partial(_Handler, directory=str(out), base=base)
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    log.info("serving %s at http://127.0.0.1:%d%s (Ctrl-C to stop)", out, port, base or "/")
    server.timeout = POLL_INTERVAL
    try:
        while True:
            server.handle_request()
            now = _mtime(watched)
            if now > last:
                last = now
                log.info("sources changed; rebuilding")
                try:
                    build(out)
                except Exception as exc:  # keep serving the last good build
                    log.error("rebuild failed: %s", exc)
    except KeyboardInterrupt:
        pass

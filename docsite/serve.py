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

from .build import CONFIG, PAGES, SITE, STATIC, TEMPLATES, build

log = logging.getLogger(__name__)

# How often to check source mtimes, in seconds.
POLL_INTERVAL = 1.0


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
    handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=str(out))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    log.info("serving %s at http://127.0.0.1:%d (Ctrl-C to stop)", out, port)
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

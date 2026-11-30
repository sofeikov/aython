"""Build-time data: every module in this package reads part of the repository for the pages.

A module here exposes `collect(ctx) -> dict`. The build imports every module
in the package (no list to keep up to date), calls `collect` once, and makes
the result available to every page as `data.<module name>`, e.g.
`[[ data.corpus.counts.pass ]]`. A module that also sets `PUBLISH = True` has
its result written to `<out>/data/<module name>.json`, where a widget reads it
with `loadData("<module name>")`.

`collect` parses real repository files and raises `SourceError` when a parse
finds nothing, so a file whose layout has changed stops the build instead of
producing a page with holes in it. Modules do not read each other's results;
shared reading code belongs in `docsite/sources.py`.
"""
from __future__ import annotations

import importlib
import logging
import pkgutil
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType

from ..sources import Repo, SourceError

log = logging.getLogger(__name__)

# The function every figure module defines, and the flag that publishes its result as JSON.
COLLECT = "collect"
PUBLISH = "PUBLISH"


@dataclass
class Context:
    """What a figure module's `collect` is given.

    Attributes:
        repo: The build's view of the repository: file reading, runtime excerpts,
            cached codegen and CPython output (see `docsite/sources.py`).
        root: The repository's root directory.
        inline: Renders one line of Markdown to HTML, for text a widget shows.
    """

    repo: Repo
    root: Path
    inline: Callable[[str], str]


def discover() -> list[ModuleType]:
    """Import every module of this package, in name order.

    Returns:
        The modules. Each must define `collect`.

    Raises:
        SourceError: If a module has no `collect`.
    """
    modules = []
    for info in sorted(pkgutil.iter_modules(__path__), key=lambda m: m.name):
        if info.name.startswith("_"):
            continue
        module = importlib.import_module(f"{__name__}.{info.name}")
        if not callable(getattr(module, COLLECT, None)):
            raise SourceError(f"docsite/figures/{info.name}.py defines no collect(ctx)")
        modules.append(module)
    return modules


def collect_all(ctx: Context) -> tuple[dict[str, dict], list[str]]:
    """Run every figure module.

    Args:
        ctx: The build's context.

    Returns:
        The results by module name, and the names whose results are to be
        written as `data/<name>.json`.

    Raises:
        SourceError: If a module returns something other than a non-empty dict.
    """
    data, published = {}, []
    for module in discover():
        name = module.__name__.rsplit(".", 1)[1]
        result = module.collect(ctx)
        if not isinstance(result, dict) or not result:
            raise SourceError(f"figures/{name}.py: collect returned {type(result).__name__} with nothing in it")
        data[name] = result
        if getattr(module, PUBLISH, False):
            published.append(name)
        log.debug("figure data %s: %s", name, ", ".join(result))
    return data, published

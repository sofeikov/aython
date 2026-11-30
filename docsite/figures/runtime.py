"""The runtime: how big `runtime.s` is and what it exports.

Pages: `data.runtime.lines`, `data.runtime.symbol_count`, `data.runtime.symbols` (a list).
Widgets: data/runtime.json.
"""
from __future__ import annotations

from ..sources import RUNTIME, SourceError

PUBLISH = True
# A line that holds only a comment, after leading spaces.
COMMENT = "#"


def collect(ctx) -> dict:
    """Count `runtime.s`'s lines and list its exported symbols.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "lines": all lines; "comment_lines": lines that are only a comment;
        "blank_lines": empty lines; "symbols": `.globl` names in file order, each
        once; "symbol_count": how many.

    Raises:
        SourceError: If the file is empty or exports nothing.
    """
    lines = ctx.repo.runtime_text().splitlines()
    if not lines:
        raise SourceError("runtime.s is empty")
    symbols = ctx.repo.runtime_symbols()
    return {
        "path": RUNTIME.relative_to(ctx.root).as_posix(),
        "lines": len(lines),
        "comment_lines": sum(1 for line in lines if line.strip().startswith(COMMENT)),
        "blank_lines": sum(1 for line in lines if not line.strip()),
        "symbols": symbols,
        "symbol_count": len(symbols),
    }

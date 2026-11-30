"""Line ranges of unexported labels in runtime.s, for `asmfile("runtime.s", lines=...)`.

The engine's `runtime(symbol)` helper cuts only symbols that `runtime.s`
exports with `.globl`. Some helpers worth quoting are file-local (`dict_lookup`,
the per-type branches of `obj_hash`). The figure modules of the judge, speed and
limits chapters compute their line ranges here at build time, so a page quotes
them with `asmfile("runtime.s", lines=data.speed.lines.dict_lookup)` and the
range follows the code when lines move. The module name starts with `_`, so the
build does not treat it as a figure module of its own.
"""
from __future__ import annotations

import re

from ..sources import SourceError

# A label at the start of a line: "dict_lookup:", ".Lhash_zero:".
_LABEL = re.compile(r"^([A-Za-z_.][\w.$]*):")
# Labels local to the file's own helpers; a cut never ends at one of these.
LOCAL_PREFIX = ".L"


def label_lines(text: str, label: str) -> str:
    """Find the lines that belong to one top-level label of an assembly file.

    The range starts at the comment lines directly above the label (up to a blank
    line) and ends before the next top-level label that is neither a `.L` label nor
    one whose name extends this one (`obj_hash_str_loop` stays with
    `obj_hash_str`), with trailing blank and comment lines handed back to it.

    Args:
        text: The whole assembly file.
        label: The label's name, without the colon, e.g. "dict_lookup".

    Returns:
        "a-b": 1-based first and last line, inclusive, as `asmfile` takes it.

    Raises:
        SourceError: If no line defines the label.
    """
    lines = text.splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith(label + ":")), None)
    if start is None:
        raise SourceError(f"runtime.s: no line defines the label {label!r}")
    end = len(lines)
    for i in range(start + 1, len(lines)):
        match = _LABEL.match(lines[i])
        if match:
            name = match.group(1)
            if not name.startswith(LOCAL_PREFIX) and not name.startswith(label + "_"):
                end = i
                break
    begin = start
    while begin > 0 and lines[begin - 1].lstrip().startswith("#"):
        begin -= 1
    while end > start + 1 and (not lines[end - 1].strip() or lines[end - 1].lstrip().startswith(("#", "."))
                               and not _LABEL.match(lines[end - 1])):
        end -= 1
    return f"{begin + 1}-{end}"

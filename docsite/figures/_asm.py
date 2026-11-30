"""Reading GNU assembler lines (Intel syntax) for the figure modules that replay assembly.

`machine.py` traces the stack through a real call sequence and `objects.py`
replays reference counts through a real program. Both read the text that
`codegen.generate` emits (and a few lines of `runtime.s`) one line at a time;
this module splits such a line into its label, mnemonic, operands and trailing
comment, and classifies an operand. The leading underscore keeps the build's
figure discovery from treating this file as a figure module.
"""
from __future__ import annotations

import re
import tomllib
from dataclasses import dataclass, field

from ..sources import Excerpt, SourceError, listing

# The site's settings, which hold the repository's GitHub URL for listing headers.
SITE_TOML = "docsite/site.toml"

# `#` starts a comment in GNU as (outside a string literal).
COMMENT_CHAR = "#"
# A label definition at the start of a line: `name:` (`.L` labels included).
_LABEL = re.compile(r"^([A-Za-z_.][\w.$]*):")
# A memory operand relative to the frame base: `[rbp-8]`, `[rbp+16]`, `qword ptr [rbp-8]`.
_RBP_MEM = re.compile(r"^(?:qword ptr\s+)?\[rbp\s*([+-])\s*(\d+)\]$")
# A rip-relative address: `aython_none[rip]` (codegen's spelling) or `[rip + name]` (runtime.s's).
_RIP_SYM = re.compile(r"^(?:([A-Za-z_.][\w.$]*)\[rip\]|\[rip\s*\+\s*([A-Za-z_.][\w.$]*)\])$")
# An integer immediate in decimal or hex, possibly negative.
_IMM = re.compile(r"^-?(?:0x[0-9a-fA-F]+|\d+)$")

# The 64-bit general-purpose registers, and the 32-bit names that alias their low halves.
REGS64 = ("rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp", "rsp",
          "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15")
REGS32 = {"eax": "rax", "ebx": "rbx", "ecx": "rcx", "edx": "rdx", "esi": "rsi", "edi": "rdi",
          "r8d": "r8", "r9d": "r9", "r10d": "r10", "r11d": "r11"}


@dataclass(frozen=True)
class Line:
    """One line of an assembly listing, taken apart.

    Attributes:
        number: Line number in the listing it came from, counted from 1.
        text: The whole line, as written.
        label: The label the line defines, or None.
        mnemonic: The instruction or directive (lower case), or None for a
            line that is only a label, a comment or blank.
        operands: The operands, split at top-level commas and stripped.
        comment: The trailing comment without its `#`, stripped; "" if none.
    """

    number: int
    text: str
    label: str | None
    mnemonic: str | None
    operands: list[str] = field(default_factory=list)
    comment: str = ""

    @property
    def is_directive(self) -> bool:
        """Whether the line is an assembler directive such as `.globl` or `.quad`."""
        return bool(self.mnemonic) and self.mnemonic.startswith(".")

    @property
    def is_instruction(self) -> bool:
        """Whether the line holds a machine instruction."""
        return bool(self.mnemonic) and not self.mnemonic.startswith(".")

    @property
    def is_comment_only(self) -> bool:
        """Whether the line holds nothing but a comment."""
        return self.label is None and self.mnemonic is None and bool(self.comment)


def _split_comment(text: str) -> tuple[str, str]:
    """Split a line at its first `#` that is not inside a string literal.

    Args:
        text: One line of assembly.

    Returns:
        The code part and the comment (without `#`), both stripped.
    """
    in_string = False
    for i, char in enumerate(text):
        if char == '"' and (i == 0 or text[i - 1] != "\\"):
            in_string = not in_string
        elif char == COMMENT_CHAR and not in_string:
            return text[:i].strip(), text[i + 1:].strip()
    return text.strip(), ""


def _split_operands(text: str) -> list[str]:
    """Split an operand list at commas that are not inside brackets or a string.

    Args:
        text: Everything after the mnemonic, e.g. "rax, [rbx + 16]".

    Returns:
        The operands, stripped; an empty list for an empty text.
    """
    out, depth, current, in_string = [], 0, [], False
    for char in text:
        if char == '"':
            in_string = not in_string
        elif not in_string and char == "[":
            depth += 1
        elif not in_string and char == "]":
            depth -= 1
        if char == "," and depth == 0 and not in_string:
            out.append("".join(current).strip())
            current = []
            continue
        current.append(char)
    if "".join(current).strip():
        out.append("".join(current).strip())
    return out


def parse(text: str, first: int = 1) -> list[Line]:
    """Take a listing apart line by line.

    Args:
        text: The listing.
        first: Number to give the listing's first line.

    Returns:
        One `Line` per line of the text, blank lines included.
    """
    lines = []
    for offset, raw in enumerate(text.splitlines()):
        code, comment = _split_comment(raw)
        label = None
        match = _LABEL.match(code)
        if match:
            label = match.group(1)
            code = code[match.end():].strip()
        mnemonic, operands = None, []
        if code:
            head, _, rest = code.partition(" ")
            mnemonic, operands = head.lower(), _split_operands(rest)
        lines.append(Line(first + offset, raw, label, mnemonic, operands, comment))
    return lines


def rbp_offset(operand: str) -> int | None:
    """Read a frame-relative memory operand.

    Args:
        operand: One operand, e.g. "[rbp-16]" or "qword ptr [rbp+24]".

    Returns:
        The signed byte offset from rbp (-16, +24), or None if the operand is
        not of that form.
    """
    match = _RBP_MEM.match(operand)
    if not match:
        return None
    sign, amount = match.groups()
    return -int(amount) if sign == "-" else int(amount)


def rip_symbol(operand: str) -> str | None:
    """Read a rip-relative address operand.

    Args:
        operand: One operand, e.g. "aython_none[rip]" or "[rip + saved_argc]".

    Returns:
        The symbol named, or None if the operand is not rip-relative.
    """
    match = _RIP_SYM.match(operand)
    if not match:
        return None
    return match.group(1) or match.group(2)


def immediate(operand: str) -> int | None:
    """Read an integer immediate.

    Args:
        operand: One operand, e.g. "42", "-1", "0x22".

    Returns:
        Its value, or None if the operand is not an integer literal.
    """
    if not _IMM.match(operand):
        return None
    return int(operand, 0)


def register(operand: str) -> str | None:
    """Name the 64-bit register an operand refers to.

    Args:
        operand: One operand, e.g. "rdi", "r10d", "eax".

    Returns:
        The 64-bit register ("rdi", "r10", "rax"), or None if the operand is
        not a general-purpose register.
    """
    if operand in REGS64:
        return operand
    return REGS32.get(operand)


def labels(lines: list[Line]) -> dict[str, int]:
    """Index a parsed listing by the labels it defines.

    Args:
        lines: A parsed listing.

    Returns:
        Label name to its position in `lines` (from 0).

    Raises:
        SourceError: If a label is defined twice.
    """
    index: dict[str, int] = {}
    for i, line in enumerate(lines):
        if line.label:
            if line.label in index:
                raise SourceError(f"label {line.label!r} is defined twice in the listing")
            index[line.label] = i
    return index


def unsupported(line: Line, what: str) -> SourceError:
    """Make the error a tracer raises when it meets a line it does not model.

    Args:
        line: The line.
        what: Which tracer, for the message.

    Returns:
        A `SourceError` naming the line, so the build stops instead of showing a
        figure that no longer matches the code.
    """
    return SourceError(f"{what}: cannot replay line {line.number}: {line.text.strip()!r}; "
                       f"the figure's model of the code needs updating")


def listing_html(ctx, rel: str, first: int, last: int, lang: str, title: str | None = None) -> str:
    """Render lines of a repository file as the site's code listing, like the page helpers do.

    For code the page helpers cannot cut by name: an assignment in a Python
    module, or a runtime.s label that is not exported.

    Args:
        ctx: The build context.
        rel: The file, relative to the repository root.
        first: First line, counted from 1.
        last: Last line, inclusive.
        lang: Pygments lexer name.
        title: Text after the file name in the header.

    Returns:
        One HTML block starting with `<pre`, for a line of its own in a page.
    """
    lines = ctx.repo.read(rel).splitlines(keepends=True)
    repo_url = tomllib.loads(ctx.repo.read(SITE_TOML))["repo"].rstrip("/")
    return listing(Excerpt("".join(lines[first - 1:last]), rel, first, last), lang, repo_url, title)


def comment_block_start(lines: list[str], index: int) -> int:
    """Walk back from a line over the comment lines directly above it.

    Args:
        lines: The file's lines.
        index: Position (from 0) of the line the comments describe.

    Returns:
        Position of the first comment line of the block, or `index` if none.
    """
    start = index
    while start > 0 and lines[start - 1].lstrip().startswith(COMMENT_CHAR):
        start -= 1
    return start

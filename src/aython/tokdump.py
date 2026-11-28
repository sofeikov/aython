"""Reference tokenizer for the self-hosted parser track (slice 2).

Mirrors ``parser/tok.s`` byte-for-byte: same token lines on stdout,
same ``parser: ...`` stderr lines, same exit codes. The assembly is the
implementation under test; this module is the oracle the ``diff`` in CI
compares it against. Any rule change here must land in ``tok.s`` too.

Token lines (one per line, no line numbers — structure is carried by
the ``NEWLINE``/``INDENT``/``DEDENT`` markers)::

    NAME <text>   (identifiers and keywords alike; the parser tells them apart)
    INT <digits>  (raw digit runs, kept verbatim)
    STR <bytes>   (contents between the quotes, either quote style)
    OP <text>     (one- or two-character punctuation)
    NEWLINE INDENT DEDENT EOF  (bare markers)

Rules: ``#`` starts a comment outside strings; blank and comment-only
lines emit nothing; leading-space indentation pushes/pops an indent
stack (tabs there abort); newlines inside ``([{`` brackets are ignored
along with indentation; the first bad byte aborts with its line number.
"""

import logging
from pathlib import Path

log = logging.getLogger(__name__)

# Token rendering: kinds sharing the "WORD text" shape.
TEXT_KINDS = ("NAME", "INT", "STR", "OP")
# Two-character punctuation, matched greedily before single characters.
DOUBLE_OPS = ("//", "==", "!=", "<=", ">=", "+=", "-=", "*=")
# Single-character punctuation admitted anywhere outside strings.
# Covers the whole MVP subset plus the refusal-corpus spellings
# (``/``, f-string braces, ``@``) so every corpus file tokenizes.
SINGLE_OPS = set("+-*/%<>=!,.:;()[]{}@&|^~")
# Opening and closing bracket pairs tracked for newline suppression.
OPEN_BRACKETS = set("([{")
CLOSE_BRACKETS = set(")]}")
# Hard cap on indentation nesting; deeper aborts like the assembly.
MAX_INDENT = 64
# Byte values with meaning below.
BYTE_SPACE = 0x20
BYTE_TAB = 0x09
BYTE_NEWLINE = 0x0A
BYTE_CR = 0x0D
BYTE_HASH = 0x23
BYTE_BACKSLASH = 0x5C
BYTE_SINGLE_QUOTE = 0x27
BYTE_DOUBLE_QUOTE = 0x22
BYTE_NONASCII_MIN = 0x80


class TokError(Exception):
    """Tokenizer refusal carrying the exact stderr line (no newline)."""


def _line_error(what: str, line: int) -> TokError:
    """Build a line-numbered tokenizer error.

    Args:
        what: Error description, e.g. ``"bad byte"``.
        line: 1-based physical line number of the offending byte.

    Returns:
        A ``TokError`` spelling ``parser: <what> (line <N>)``.
    """
    return TokError(f"parser: {what} (line {line})")


def _is_name_start(byte: int) -> bool:
    """Check whether a byte can start an identifier.

    Args:
        byte: Single byte value.

    Returns:
        True for ASCII letters and underscore.
    """
    return byte == 0x5F or 0x41 <= byte <= 0x5A or 0x61 <= byte <= 0x7A


def _is_name_char(byte: int) -> bool:
    """Check whether a byte can continue an identifier.

    Args:
        byte: Single byte value.

    Returns:
        True for ASCII letters, digits, and underscore.
    """
    return _is_name_start(byte) or 0x30 <= byte <= 0x39


def _is_digit(byte: int) -> bool:
    """Check whether a byte is an ASCII digit.

    Args:
        byte: Single byte value.

    Returns:
        True for ``0`` through ``9``.
    """
    return 0x30 <= byte <= 0x39


def tokenize_bytes(data: bytes) -> list[str]:
    """Tokenize file bytes into canonical token lines.

    Args:
        data: Raw file bytes (ASCII only; anything else aborts).

    Returns:
        Token lines ending with ``EOF``, ready to join with newlines.

    Raises:
        TokError: On the first bad byte, with its line number.
    """
    lines: list[str] = []
    indent: list[int] = [0]
    bracket = 0
    pos = 0
    line = 1
    end = len(data)
    while pos < end:
        eol = data.find(BYTE_NEWLINE, pos)
        if eol == -1:
            eol = end
            has_newline = False
        else:
            has_newline = True
        cursor = pos
        while cursor < eol and data[cursor] == BYTE_SPACE:
            cursor += 1
        if cursor < eol and data[cursor] == BYTE_TAB:
            raise _line_error("tab indent", line)
        if cursor >= eol or data[cursor] == BYTE_HASH:
            pos, line = _advance(eol, has_newline, line)
            continue
        width = cursor - pos
        if bracket == 0:
            if width > indent[-1]:
                if len(indent) > MAX_INDENT:
                    raise _line_error("bad indent", line)
                indent.append(width)
                lines.append("INDENT")
            elif width < indent[-1]:
                while width < indent[-1]:
                    indent.pop()
                    lines.append("DEDENT")
                if width != indent[-1]:
                    raise _line_error("bad dedent", line)
        scan = cursor
        while scan < eol:
            byte = data[scan]
            if byte in (BYTE_SPACE, BYTE_TAB):
                scan += 1
                continue
            if byte == BYTE_HASH:
                break
            if byte == BYTE_CR:
                raise _line_error("bad byte", line)
            if byte >= BYTE_NONASCII_MIN:
                raise _line_error("non-ascii byte", line)
            if _is_name_start(byte):
                stop = scan + 1
                while stop < eol and _is_name_char(data[stop]):
                    stop += 1
                lines.append("NAME " + data[scan:stop].decode("ascii"))
                scan = stop
                continue
            if _is_digit(byte):
                stop = scan + 1
                while stop < eol and _is_digit(data[stop]):
                    stop += 1
                lines.append("INT " + data[scan:stop].decode("ascii"))
                scan = stop
                continue
            if byte in (BYTE_SINGLE_QUOTE, BYTE_DOUBLE_QUOTE):
                text, scan = _scan_string(data, scan, eol, line)
                lines.append("STR " + text)
                continue
            pair = data[scan : scan + 2].decode("ascii") if scan + 1 < eol else ""
            if pair in DOUBLE_OPS:
                lines.append("OP " + pair)
                scan += 2
                continue
            char = chr(byte)
            if char in SINGLE_OPS:
                lines.append("OP " + char)
                if char in OPEN_BRACKETS:
                    bracket += 1
                elif char in CLOSE_BRACKETS and bracket > 0:
                    bracket -= 1
                scan += 1
                continue
            raise _line_error("bad byte", line)
        if bracket == 0:
            lines.append("NEWLINE")
        pos, line = _advance(eol, has_newline, line)
    if bracket > 0:
        raise _line_error("unclosed bracket", line)
    while len(indent) > 1:
        indent.pop()
        lines.append("DEDENT")
    lines.append("EOF")
    return lines


def _advance(eol: int, has_newline: bool, line: int) -> tuple[int, int]:
    """Move past one physical line, counting its newline.

    Args:
        eol: Exclusive end of the line content.
        has_newline: True when ``eol`` points at a ``\\n`` to consume.
        line: Current 1-based line number.

    Returns:
        The next ``(pos, line)`` pair; a final unterminated line leaves
        ``pos`` at ``eol`` (the image end) so the outer loop exits.
    """
    if has_newline:
        return eol + 1, line + 1
    return eol, line


def _scan_string(data: bytes, start: int, eol: int, line: int) -> tuple[str, int]:
    """Scan one quoted string, handling backslash escapes.

    Args:
        data: Raw file bytes.
        start: Offset of the opening quote.
        eol: Exclusive end of the physical line (strings never span lines).
        line: 1-based line number for error reports.

    Returns:
        The ``(contents, next_offset)`` pair; contents exclude the
        quotes and keep escape sequences verbatim.

    Raises:
        TokError: On unterminated strings or non-ASCII bytes inside.
    """
    quote = data[start]
    cursor = start + 1
    while True:
        if cursor >= eol:
            raise _line_error("bad string", line)
        byte = data[cursor]
        if byte >= BYTE_NONASCII_MIN:
            raise _line_error("non-ascii byte", line)
        if byte == BYTE_CR:
            raise _line_error("bad byte", line)
        if byte == BYTE_BACKSLASH:
            cursor += 2
            if cursor > eol:
                raise _line_error("bad string", line)
            continue
        if byte == quote:
            return data[start + 1 : cursor].decode("ascii"), cursor + 1
        cursor += 1


def dump_path(path: Path) -> list[str]:
    """Tokenize one source file.

    Args:
        path: Program ``.py`` file to tokenize.

    Returns:
        Canonical token lines for the file.

    Raises:
        TokError: With ``parser: cannot open`` when the file cannot be
            read, or the first tokenizer error with its line number.
    """
    try:
        data = path.read_bytes()
    except OSError as exc:
        raise TokError("parser: cannot open") from exc
    return tokenize_bytes(data)

"""Token streams and syntax trees for a few corpus programs, from the self-hosted track's Python references.

The "tokens" figure shows, for each program here, its source, the token
lines `aython tokdump` prints (`aython.tokdump.tokenize_bytes`, the rules
`parser/tok.s` must reproduce byte for byte), and the canonical sexp
`aython sexpdump` prints (`aython.sexpdump`, which `parser/parse.s` must
reproduce), parsed into a tree.

Token lines carry no positions, so each token's source span is found here by
walking the source alongside the token list: skipping blanks and comments,
each `NAME`/`INT`/`OP` text must appear next, each `STR` must appear between
its quotes, each `NEWLINE` must sit on a newline byte (or the end of the
file). If the walk and the reference ever disagree, the build stops, so the
figure cannot highlight a span the tokenizer did not produce.

Each top-level sexp line is matched to its statement's source lines through
`ast`, and the joined lines are checked against `sexpdump.dump_source`.

Pages: `data.tokens.programs`. Widgets: data/tokens.json, read by
static/widgets/tokens.js.
"""
from __future__ import annotations

import ast
import logging

from aython import sexpdump, tokdump

from ..sources import CORPUS_DIR, SourceError

log = logging.getLogger(__name__)

PUBLISH = True
# Corpus programs shown, with what each one is there to show.
PROGRAMS = [
    ("pass_fn_fib.py", "Indentation becomes INDENT and DEDENT markers; a def is one sexp line."),
    ("pass_if_elif.py", "An elif chain has no node of its own: it is an if nested in the else block."),
    ("pass_float_imm.py", "The tokenizer has no float token: 1.5 is INT, OP ., INT, and the parser rejoins them."),
    ("pass_fstring.py", "An f-string is a NAME f followed by a STR; the parser re-reads the string's fields."),
    ("pass_docstring.py", "Both quote styles give the same STR token; a bare string statement becomes (doc ...)."),
]
# Kinds whose token line is "KIND text"; the rest are bare markers.
TEXT_KINDS = tokdump.TEXT_KINDS
# Characters skipped between tokens on one line (tokdump skips space and tab mid-line).
INLINE_BLANKS = " \t"
NEWLINE = "\n"
COMMENT = "#"
QUOTES = "'\""


def _skip(src: str, pos: int, newlines: bool) -> int:
    """Move past blanks and comments.

    Args:
        src: The source text.
        pos: Offset to start at.
        newlines: True to also move past newlines (between logical lines), False to
            stop at the first newline (looking for a NEWLINE token).

    Returns:
        The offset of the first byte that is not skipped.
    """
    while pos < len(src):
        char = src[pos]
        if char in INLINE_BLANKS or (newlines and char == NEWLINE):
            pos += 1
        elif char == COMMENT:
            while pos < len(src) and src[pos] != NEWLINE:
                pos += 1
        else:
            break
    return pos


def _line_start(src: str, pos: int) -> int:
    """Offset of the start of the line holding `pos`.

    Args:
        src: The source text.
        pos: Any offset in it.

    Returns:
        The offset just after the previous newline, or 0.
    """
    return src.rfind(NEWLINE, 0, pos) + 1


def spans(src: str, lines: list[str], name: str) -> list[dict]:
    """Find the source span of every token line, by walking the source alongside them.

    Args:
        src: The program's text.
        lines: `tokdump.tokenize_bytes` output for it.
        name: File name, for error messages.

    Returns:
        One {"kind", "text", "start", "end"} per token, offsets into `src` (end
        exclusive). INDENT spans the new indentation; DEDENT and EOF are empty spans
        where they take effect; NEWLINE spans its newline byte (empty at a file end
        with no final newline).

    Raises:
        SourceError: If a token is not where the walk expects it.
    """
    out, pos = [], 0
    for line in lines:
        kind, _, text = line.partition(" ")
        if kind == "NEWLINE":
            at = _skip(src, pos, newlines=False)
            if at < len(src) and src[at] != NEWLINE:
                raise SourceError(f"tokens: {name}: NEWLINE expected at offset {at}")
            end = min(at + 1, len(src))
            out.append({"kind": kind, "text": "", "start": at, "end": end})
            pos = end
            continue
        at = _skip(src, pos, newlines=True)
        if kind in ("INDENT", "DEDENT"):
            # The marker belongs to the next code line: INDENT covers its new indentation.
            first = _line_start(src, at)
            out.append({"kind": kind, "text": "", "start": first if kind == "INDENT" else at, "end": at})
            continue
        if kind == "EOF":
            out.append({"kind": kind, "text": "", "start": len(src), "end": len(src)})
            continue
        if kind not in TEXT_KINDS:
            raise SourceError(f"tokens: {name}: unknown token line {line!r}")
        if kind == "STR":
            quote = src[at] if at < len(src) else ""
            close = at + 1 + len(text)
            if quote not in QUOTES or src[at + 1:close] != text or src[close:close + 1] != quote:
                raise SourceError(f"tokens: {name}: STR {text!r} is not at offset {at}")
            end = close + 1
        else:
            if not src.startswith(text, at):
                raise SourceError(f"tokens: {name}: {kind} {text!r} is not at offset {at}")
            end = at + len(text)
        out.append({"kind": kind, "text": text, "start": at, "end": end})
        pos = end
    return out


def parse_sexp(text: str) -> list:
    """Read one canonical sexp line into nested lists.

    Atoms stay strings; a quoted string stays one atom with its quotes and escapes,
    exactly as the line spells it.

    Args:
        text: One line of `aython sexpdump` output.

    Returns:
        The expression as nested lists of strings.

    Raises:
        SourceError: If the parentheses do not balance.
    """
    stack: list[list] = [[]]
    i = 0
    while i < len(text):
        char = text[i]
        if char == "(":
            stack.append([])
            i += 1
        elif char == ")":
            if len(stack) < 2:
                raise SourceError(f"tokens: unbalanced sexp {text!r}")
            done = stack.pop()
            stack[-1].append(done)
            i += 1
        elif char == " ":
            i += 1
        elif char == '"':
            j = i + 1
            while j < len(text) and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            stack[-1].append(text[i:j + 1])
            i = j + 1
        else:
            j = i
            while j < len(text) and text[j] not in '() "':
                j += 1
            stack[-1].append(text[i:j])
            i = j
    if len(stack) != 1 or len(stack[0]) != 1:
        raise SourceError(f"tokens: unbalanced sexp {text!r}")
    return stack[0][0]


def statements(src: str, name: str) -> list[dict]:
    """The canonical sexp of each top-level statement, with its source lines.

    Args:
        src: The program's text.
        name: File name, for error messages and `ast.parse`.

    Returns:
        [{"sexp": line, "tree": nested lists, "first": line number, "last": line number}].

    Raises:
        SourceError: If the reference refuses the program, or the per-statement
            rendering disagrees with `sexpdump.dump_source`.
    """
    try:
        whole = sexpdump.dump_source(src, name)
    except sexpdump.SexpError as exc:
        raise SourceError(f"tokens: {name}: the sexp reference refuses it: {exc}") from exc
    dumper = sexpdump._Dumper(src.splitlines())  # the reference's own per-statement printer
    out = []
    for node in ast.parse(src, filename=name).body:
        line = dumper.statement(node, 0)
        if line is None:  # a bare `x: T`, which spells no line
            continue
        out.append({"sexp": line, "tree": parse_sexp(line), "first": node.lineno, "last": node.end_lineno})
    if [s["sexp"] for s in out] != whole:
        raise SourceError(f"tokens: {name}: per-statement sexp lines differ from dump_source")
    return out


def collect(ctx) -> dict:
    """Tokenize and parse the chosen programs with the references.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "programs": per program its name, path, what it shows, source, tokens (with
        spans), the token lines as tokdump prints them, and its statements.
    """
    programs = []
    for name, note in PROGRAMS:
        rel = (CORPUS_DIR / name).as_posix()
        src = ctx.repo.read(rel)
        try:
            lines = tokdump.tokenize_bytes(src.encode("ascii"))
        except tokdump.TokError as exc:
            raise SourceError(f"tokens: {name}: the token reference refuses it: {exc}") from exc
        programs.append({
            "name": name, "path": rel, "note": note, "source": src,
            "tokens": spans(src, lines, name), "token_lines": lines,
            "statements": statements(src, name),
        })
    return {"programs": programs}

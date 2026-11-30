"""The Assembly reader's programs: source, generated assembly, which statement emitted which line, and the helpers called.

Everything is produced at build time from the repository: each program from
tests/mvp/ (plus any helper module it imports), the assembly by running the
real frontend and codegen over it, and the runtime helpers cut out of the real
runtime.s. The statement-to-assembly mapping comes from `_spans.py`, which
brackets codegen's own statement emitters with markers for one run and proves
the assembly with the markers removed is byte-identical to the real output.

Pages: `data.examples.examples` (a list), `data.examples.helpers` (by name).
Widgets: data/examples.json, read by static/widgets/reader.js.
"""
from __future__ import annotations

import re
from html import escape

from ..sources import ASM_LEXER, CORPUS_DIR, PYTHON_LEXER, SourceError, highlight
from ._spans import NO_OWNER, emit_with_spans

PUBLISH = True

# The reader's programs, in the order the picker lists them. Each: corpus file,
# a short title, a note (Markdown) saying what to look for, and the runtime
# helpers to open first. Every other runtime helper the program calls is still
# one click away in the assembly.
READER_EXAMPLES = [
    ("pass_arith.py", "Arithmetic and assignment",
     "Each `x = ...` evaluates into temporaries, parks the result, releases the old value, then stores. "
     "Click line 2 and follow `int_mul`.", ["int_new", "int_mul", "aython_decref"]),
    ("pass_alias.py", "Aliasing and reference counts",
     "`b = a` is one `aython_incref`: two slots, one list. `y += 1` builds a new int and leaves `x` alone.",
     ["aython_incref", "aython_decref", "list_append"]),
    ("pass_if_basic.py", "if / else",
     "Every test goes through `aython_not` and one compare against `False`; the branch is one conditional jump.",
     ["obj_lt", "obj_eq", "aython_not"]),
    ("pass_while_sum.py", "while loop",
     "A `while` is a label at the top, the same test as `if`, and a `jmp` back. `i <= 100` uses the raw-bound "
     "helper: no box for `100`.", ["obj_le_imm", "aython_not", "int_add"]),
    ("pass_for_range.py", "for over a range",
     "A `for` parks the iterable, keeps a raw counter, and re-reads the length every pass.",
     ["range_new", "obj_len", "obj_getitem"]),
    ("pass_fn_fib.py", "A recursive function",
     "The call passes `n` in `rdi` with the count in `r10d`; `fn_fib` checks the count, adopts the argument, "
     "and every `return` jumps to one shared epilogue.", ["obj_lt_imm", "int_sub", "int_add", "abort_type"]),
    ("pass_list_mut.py", "Lists", "Item stores and appends: the list keeps its own reference to each element.",
     ["list_new", "list_append", "obj_setitem", "obj_getitem"]),
    ("pass_str_basic.py", "Strings", "Literals are pooled bytes in `.rodata`, copied into a fresh box by `str_new`.",
     ["str_new", "obj_slice", "obj_eq"]),
    ("pass_dict_basic.py", "Dicts", "A display is `dict_new` plus one `obj_setitem` per pair.",
     ["dict_new", "obj_setitem", "obj_getitem"]),
    ("pass_class_basic.py", "A class",
     "No class object exists: `Counter()` is a fresh dict plus a call to `fn_Counter____init__`, and "
     "`c.bump(5)` calls `fn_Counter__bump` with `c` as the first argument.",
     ["dict_new", "obj_setitem", "obj_getitem"]),
    ("pass_comprehension.py", "Comprehensions",
     "Each comprehension is an empty result plus one inline loop per `for`, appending at the innermost level.",
     ["list_new", "list_append", "obj_getitem"]),
    ("pass_import_from.py", "Imports",
     "The helper module's statements run where the `import` stood, with names prefixed "
     "`inc_import_from_helper__`. Both files are on the left.", ["int_add", "aython_print_obj"]),
    ("pass_try_basic.py", "try / except",
     "`exc_push` records where to land; a failure anywhere inside jumps to the handler label with the kind id "
     "in `exc_kind`, and the handlers compare it.", ["exc_push", "exc_pop", "exc_raise", "exc_propagate"]),
    ("pass_try_fn.py", "Exceptions across calls",
     "The `ZeroDivisionError` from `int_floordiv` inside `g` unwinds straight past `fn_g`'s frame to the "
     "handler in `main_main`.", ["int_floordiv", "exc_push", "exc_propagate"]),
    ("pass_try_finally_bare.py", "finally",
     "The `finally` body is emitted twice: once on the normal path and once on the unwind path, which then "
     "re-raises the saved kind.", ["exc_push", "exc_pop", "exc_raise"]),
]

# `call X` or a jump `jXX X` at the start of a line: an edge the reader can follow.
_EDGE = re.compile(r"^\s*(call|j[a-z]+)\s+([A-Za-z_.][\w.$]*)\s*(?:#|$)")
# A label definition at the start of a line.
_LABEL = re.compile(r"^([A-Za-z_.][\w.$]*):")
# How Pygments' gas lexer spells the target of a call or jump: the mnemonic as a
# function name, whitespace (already unwrapped by `_split_highlight`), then the target as a constant.
_EDGE_HTML = re.compile(r'(<span class="nf">(?:call|j[a-z]+)</span>\s+)<span class="no">([A-Za-z_.][\w.$]*)</span>')
# Pygments wraps runs of whitespace in a span of their own; the reader's code has no
# style for them, so they are unwrapped to keep the published data small.
_WHITESPACE_SPAN = re.compile(r'<span class="w">(\s*)</span>')
# Kinds of edge the widget draws: into runtime.s, or to a label in the same listing.
EDGE_HELPER = "helper"
EDGE_LABEL = "label"


def _split_highlight(text: str, lang: str) -> list[str]:
    """Highlight a whole text and cut the HTML into one string per source line.

    Pygments closes and reopens a token's span at each newline, so cutting the
    output at newlines keeps every line's markup balanced.

    Args:
        text: Source text.
        lang: Pygments lexer name.

    Returns:
        One HTML string per line of `text`.

    Raises:
        SourceError: If the highlighted text has a different number of lines.
    """
    lines = text.rstrip("\n").split("\n")
    html = _WHITESPACE_SPAN.sub(r"\1", highlight(text.rstrip("\n") + "\n", lang)).rstrip("\n").split("\n")
    if len(html) != len(lines):
        raise SourceError(f"highlighting changed the line count ({len(lines)} -> {len(html)})")
    return html


def _link_edges(raw: list[str], html: list[str], labels: dict[str, int], helpers: set[str]) -> list[list]:
    """Turn every call or jump target into a button the reader can follow.

    Args:
        raw: The assembly, one string per line.
        html: The same lines highlighted; edited in place.
        labels: Label name -> line index, for labels defined in this listing.
        helpers: The symbols runtime.s exports.

    Returns:
        [line index, kind, target] for every edge, kind `EDGE_HELPER` or `EDGE_LABEL`.

    Raises:
        SourceError: If a line has an edge but its highlighted form was not recognised,
            which means the highlighter's output changed and the links would vanish.
    """
    edges = []
    for i, line in enumerate(raw):
        match = _EDGE.match(line)
        if not match:
            continue
        target = match.group(2)
        kind = EDGE_LABEL if target in labels else EDGE_HELPER if target in helpers else None
        if kind is None:
            continue
        button = (f'<button type="button" class="rd-sym {kind}" tabindex="-1" data-sym="{escape(target)}">'
                  f'{escape(target)}</button>')
        linked, count = _EDGE_HTML.subn(lambda m: m.group(1) + button, html[i], count=1)
        if count != 1:
            raise SourceError(f"reader: could not find the target of {line.strip()!r} in its highlighted form")
        html[i] = linked
        edges.append([i, kind, target])
    return edges


def collect(ctx) -> dict:
    """Build the reader's dataset.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "examples": per program, its name, path, title, note (HTML), source files
        (each `path`, highlighted `lines`, and `imports`: lines holding an import
        statement), assembly (`asm`: highlighted lines with call/jump targets as
        buttons), `owner` (per assembly line, the index of the statement that emitted
        it, or -1), `stmts` (each `f` file index or -1, `a`/`b`
        first and last source line, `h` header line range, `anc` enclosing statement
        indices), `labels` (name -> line index), `edges` ([line, kind, target]),
        `featured` (helpers to open first) and `used` (every runtime helper it reaches).
        "helpers": per runtime helper reached by any program, its first and last line in
        runtime.s and its highlighted lines.

    Raises:
        SourceError: If a program is refused, a featured helper is not exported or not
            reached by its program, or the span recovery fails.
    """
    exported = set(ctx.repo.runtime_symbols())
    examples, wanted = [], set()
    for filename, title, note, featured in READER_EXAMPLES:
        rel = (CORPUS_DIR / filename).as_posix()
        spans = emit_with_spans(ctx.root, rel, ctx.repo.emitted(rel))
        asm_html = _split_highlight("\n".join(spans.lines), ASM_LEXER)
        labels = {m.group(1): i for i, line in enumerate(spans.lines) if (m := _LABEL.match(line))}
        edges = _link_edges(spans.lines, asm_html, labels, exported)
        used = sorted({target for _, kind, target in edges if kind == EDGE_HELPER})
        for symbol in featured:
            if symbol not in exported:
                raise SourceError(f"reader: {symbol!r} is not a .globl symbol of runtime.s")
            if symbol not in used:
                raise SourceError(f"reader: {filename} never reaches {symbol!r}; pick another featured helper")
        wanted.update(used)
        files = [{"path": path, "lines": _split_highlight(ctx.repo.read(path), PYTHON_LEXER),
                  "imports": spans.imports.get(path, [])} for path in spans.files]
        file_index = {path: i for i, path in enumerate(spans.files)}
        examples.append({
            "name": filename,
            "path": rel,
            "title": title,
            "note": ctx.inline(note),
            "files": files,
            "asm": asm_html,
            "owner": spans.owner,
            "stmts": [{"f": file_index.get(s.file, NO_OWNER), "a": s.first, "b": s.last, "h": list(s.head),
                       "anc": s.ancestors} for s in spans.stmts],
            "labels": labels,
            "edges": edges,
            "featured": featured,
            "used": used,
        })
    helpers = {}
    for symbol in sorted(wanted):
        excerpt = ctx.repo.runtime_excerpt(symbol)
        helpers[symbol] = {"first": excerpt.first, "last": excerpt.last,
                           "lines": _split_highlight(excerpt.text, ASM_LEXER)}
    return {"examples": examples, "helpers": helpers}

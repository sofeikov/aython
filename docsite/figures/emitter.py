"""The code generator's constants, frame sizes, and the exact assembly each chosen statement emits.

Read at build time from `aython.codegen` and from real runs of the frontend and
codegen over corpus programs:

- "constants": the machine-model and frame constants, the argument registers,
  the general-call marker, and every `OWN_*` temp reservation with the emitter
  functions that use it (found by walking codegen.py's own syntax tree);
- "frames": for chosen programs, the inputs of `_frame_bytes` (variables, AST
  nodes) and the frame size it gives, checked against the `sub rsp, N` that the
  emitted `main_main` really contains;
- "stmt": for chosen (program, line) pairs, the assembly that statement emitted
  (found with `_spans.py`), as a listing and as text, plus an "own" listing with
  the lines nested statements emitted replaced by a gap line;
- "walks": for the step-through figures, a statement's assembly text and the
  line numbers in it where each of a list of patterns first matches, searching
  forward, so a stepper's highlighted lines are found rather than typed.

Pages: `data.emitter.constants`, `data.emitter.frames["pass_arith.py"]`,
`data.emitter.stmt["pass_arith.py"]["2"].html`, `data.emitter.walks.assign.at`.
"""
from __future__ import annotations

import ast
import re
import tomllib

from aython import codegen, frontend

from ..sources import ASM_LEXER, CORPUS_DIR, GAP_MARKER, ROOT, Excerpt, SourceError, cut_around, listing
from ._spans import emit_with_spans

# Where the site's settings live; the listings link to the repository named there.
SITE_TOML = ROOT / "docsite" / "site.toml"
# Programs whose main_main frame size a page explains.
FRAME_PROGRAMS = ("pass_arith.py", "pass_while_sum.py", "pass_fn_fib.py")
# Statements whose emitted assembly a page shows: (corpus file, first source line),
# optionally with a regular expression; then the entry also has a "skeleton"
# listing keeping only the matching lines, with gaps marked.
STMT_BLOCKS = (
    ("pass_arith.py", 2), ("pass_arith.py", 3), ("pass_arith.py", 6),
    ("pass_while_sum.py", 2), ("pass_while_sum.py", 4), ("pass_while_sum.py", 5),
    ("pass_fn_fib.py", 3), ("pass_fn_fib.py", 4), ("pass_fn_fib.py", 5), ("pass_fn_fib.py", 6),
    ("pass_if_basic.py", 4),
    ("pass_try_fn.py", 3), ("pass_try_fn.py", 11),
    ("pass_for_range.py", 2,
     r"^# line|^\.L|j[a-z]+ \.L|call obj_len|call obj_getitem|call dict_key_at|call set_at|inc qword|abort_runtime"),
    ("pass_comprehension.py", 2,
     r"^# line|call list_new|^\.L|j[a-z]+ \.L|call list_append|call obj_getitem|call int_mul|call obj_len"),
    ("pass_class_basic.py", 12), ("pass_class_basic.py", 14),
    ("pass_alias.py", 3),
)
# Step-through figures: name -> (corpus file, statement line, patterns). Each
# pattern is a regular expression searched from the line after the previous
# match; the walk records the 1-based line of each match within the statement's text.
WALKS = {
    "assign": ("pass_arith.py", 2, [
        r"^# line 2:", r"movabs rdi, 6", r"call int_new", r"mov \[rbp-\d+\], rax  # park owned left",
        r"movabs rdi, 7", r"mov \[rbp-\d+\], rax  # park owned right", r"call int_mul",
        r"mov \[rbp-\d+\], rax  # park the result", r"call aython_decref", r"call aython_decref",
        r"mov rax, \[rbp-\d+\]  # rax = owned result", r"mov \[rbp-\d+\], rax  # park the new owned",
        r"mov rdi, \[rbp-8\]", r"call aython_decref", r"mov \[rbp-8\], rax",
    ]),
    "while": ("pass_while_sum.py", 4, [
        r"^# line 4:", r"^\.Lwhile_top_", r"call obj_le_imm", r"call aython_not", r"^# test value is immortal",
        r"cmp rax, rcx", r"jne \.Lwhile_end_", r"^# line 5:", r"^# line 6:", r"jmp \.Lwhile_top_",
        r"^\.Lwhile_end_",
    ]),
}
# Prefix of the generated `sub rsp, N` frame allocation, as `_prologue_lines` writes it.
_FRAME_SUB = re.compile(r"^sub rsp, (\d+)\s")


def _repo_url() -> str:
    """Read the repository URL from the site settings.

    Returns:
        The GitHub URL, without a trailing slash.
    """
    with SITE_TOML.open("rb") as handle:
        return tomllib.load(handle)["repo"].rstrip("/")


def _own_constants() -> list[dict]:
    """List codegen's `OWN_*` temp reservations and the functions that use each.

    Returns:
        One dict per constant, in file order: name, value, and the names of the
        codegen functions whose bodies mention it.

    Raises:
        SourceError: If codegen.py defines none.
    """
    source = codegen.__file__
    with open(source, encoding="utf-8") as handle:
        tree = ast.parse(handle.read())
    names = [t.id for node in tree.body if isinstance(node, ast.Assign) for t in node.targets
             if isinstance(t, ast.Name) and t.id.startswith("OWN_")]
    if not names:
        raise SourceError("codegen.py: no OWN_* constants")
    users: dict[str, list[str]] = {name: [] for name in names}
    for node in tree.body:
        if isinstance(node, ast.FunctionDef):
            mentioned = {n.id for n in ast.walk(node) if isinstance(n, ast.Name)}
            for name in names:
                if name in mentioned:
                    users[name].append(node.name)
    return [{"name": name, "value": getattr(codegen, name), "used_by": users[name]} for name in names]


def _frame(root, name: str, asm: str) -> dict:
    """Recompute main_main's frame size the way `_frame_bytes` does, and check it.

    Args:
        root: The repository root.
        name: Corpus file name.
        asm: Its emitted assembly.

    Returns:
        nvars, variables, nodes (AST nodes in the merged tree), temp_slots, raw
        (bytes before rounding) and bytes (the frame size, equal to the emitted one).

    Raises:
        SourceError: If the recomputed size differs from the emitted one.
    """
    path = root / CORPUS_DIR / name
    tree, variables, _ = frontend.compile_source(path.read_text(encoding="utf-8"), str(path))
    nodes = sum(1 for _ in ast.walk(tree))
    temp_slots = codegen.SLOTS_PER_NODE * nodes + codegen.SPARE_SLOTS + codegen.EXC_SAVE_SLOTS
    raw = (len(variables) + temp_slots) * codegen.WORD_SIZE
    size = codegen._align_up(raw, codegen.FRAME_ALIGN)
    main, _ = _cut_main(asm)
    emitted = next((int(m.group(1)) for line in main if (m := _FRAME_SUB.match(line))), None)
    if emitted != size:
        raise SourceError(f"{name}: recomputed frame {size} bytes, main_main reserves {emitted}")
    return {"nvars": len(variables), "variables": variables, "nodes": nodes, "temp_slots": temp_slots,
            "raw": raw, "bytes": size}


def _cut_main(asm: str) -> tuple[list[str], int]:
    """Cut main_main out of a listing.

    Args:
        asm: The whole generated file.

    Returns:
        Its lines from the `main_main:` label to the next exported function, and the
        index of the label.
    """
    lines = asm.split("\n")
    start = next(i for i, line in enumerate(lines) if line.startswith("main_main:"))
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith(".globl ")), len(lines))
    return lines[start:end], start


def _own_text(spans, index: int, start: int, end: int) -> str:
    """Keep only the lines a statement emitted itself, replacing nested runs with a gap line.

    Args:
        spans: The program's `Spans`.
        index: The statement's index.
        start: First line of its block.
        end: One past its last line.

    Returns:
        The kept lines, joined, ending in a newline.
    """
    out, gap = [], False
    for i in range(start, end):
        if spans.owner[i] == index:
            out.append(spans.lines[i])
            gap = False
        elif not gap:
            out.append(GAP_MARKER)
            gap = True
    return "\n".join(out) + "\n"


def _walk(text: str, patterns: list[str], name: str) -> list[int]:
    """Find each pattern's first match in a listing, each search starting after the previous match.

    Args:
        text: The statement's assembly.
        patterns: Regular expressions, in the order the walk visits them.
        name: The walk's name, for errors.

    Returns:
        1-based line numbers, one per pattern.

    Raises:
        SourceError: If a pattern matches no later line.
    """
    lines = text.rstrip("\n").split("\n")
    at, position = [], 0
    for pattern in patterns:
        regex = re.compile(pattern)
        hit = next((i for i in range(position, len(lines)) if regex.search(lines[i])), None)
        if hit is None:
            raise SourceError(f"walk {name}: {pattern!r} matches no line after line {position}")
        at.append(hit + 1)
        position = hit + 1
    return at


def collect(ctx) -> dict:
    """Read codegen's constants and the assembly of the chosen statements.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "constants", "frames", "stmt" and "walks", as described in the module docstring.
        Each "stmt" entry has `html` (a listing of the whole block), `own_html` (only
        its own lines), `text`, `lines` (count), `source` (the statement's first
        source line) and, when `STMT_BLOCKS` gives a pattern, `skeleton_html`.
    """
    repo_url = _repo_url()
    # Each program's spans, recovered once per build.
    spans_by_program = {name: emit_with_spans(ctx.root, (CORPUS_DIR / name).as_posix(),
                                              ctx.repo.emitted((CORPUS_DIR / name).as_posix()))
                         for name in sorted({entry[0] for entry in STMT_BLOCKS} | {w[0] for w in WALKS.values()})}

    stmt: dict[str, dict[str, dict]] = {}
    for name, line, *pattern in STMT_BLOCKS:
        rel = (CORPUS_DIR / name).as_posix()
        spans = spans_by_program[name]
        start, end = spans.block(rel, line)
        index = spans.owner[start]
        text = "\n".join(spans.lines[start:end]) + "\n"
        source = ctx.repo.read(rel).split("\n")[line - 1].strip()
        title = f"emitted for line {line}"
        stmt.setdefault(name, {})[str(line)] = {
            "html": listing(Excerpt(text, rel), ASM_LEXER, repo_url, title),
            "own_html": listing(Excerpt(_own_text(spans, index, start, end), rel), ASM_LEXER, repo_url,
                                title + " (its own lines)"),
            "text": text,
            "lines": end - start,
            "source": source,
        }
        if pattern:
            stmt[name][str(line)]["skeleton_html"] = listing(
                Excerpt(cut_around(text, pattern[0], 0), rel), ASM_LEXER, repo_url, title + " (skeleton)")
    walks = {}
    for walk, (name, line, patterns) in WALKS.items():
        rel = (CORPUS_DIR / name).as_posix()
        spans = spans_by_program[name]
        start, end = spans.block(rel, line)
        text = "\n".join(spans.lines[start:end]) + "\n"
        walks[walk] = {"code": text, "at": _walk(text, patterns, walk)}
    frames = {name: _frame(ctx.root, name, ctx.repo.emitted((CORPUS_DIR / name).as_posix())) for name in FRAME_PROGRAMS}
    constants = {
        "word": codegen.WORD_SIZE,
        "align": codegen.FRAME_ALIGN,
        "slots_per_node": codegen.SLOTS_PER_NODE,
        "spare": codegen.SPARE_SLOTS,
        "exc_save": codegen.EXC_SAVE_SLOTS,
        "regs": list(codegen.REG_ARG_ORDER),
        "general_argc": codegen.GENERAL_ARGC,
        "comp_level": codegen.COMP_LEVEL_TEMPS,
        "comp_body": codegen.COMP_BODY_TEMPS,
        "exc_kind_ids": codegen.EXC_KIND_IDS,
        "own": _own_constants(),
    }
    return {"constants": constants, "frames": frames, "stmt": stmt, "walks": walks}

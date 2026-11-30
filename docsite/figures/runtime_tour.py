"""The runtime chapter's numbers and cut points, read out of `runtime.s`.

`report/runtime.md` walks through `runtime.s` family by family, and two of its
widgets (`dict.js`, `floatbits.js`) simulate helpers from it. Everything they
state as a number comes from here, parsed from the instructions that implement
it, so a changed constant changes the page and a reshaped helper stops the build:

- `families`: the file's regions in order, with their line counts and the
  exported symbols that fall in each.
- `kinds`: the exception kinds (id, name, abort stub, the exact stderr line).
- `dict`, `set`, `list`, `float`, `limits`: constants the helpers hard-code.
- `repr_examples`: the str and float lines of tests/mvp/pass_repr.py with
  what CPython prints for them (the judge holds aython to the same bytes).
- `spans`: `"a-b"` line ranges of internal (non-exported) code, for
  `asmfile("runtime.s", lines=...)` excerpts that `runtime(symbol)` cannot cut.

Pages: `data.runtime_tour.<key>`. Widgets: data/runtime_tour.json.
"""
from __future__ import annotations

import ast
import re

from ..sources import SourceError

PUBLISH = True

# Regions of runtime.s, in file order: a label for the table, and a regular
# expression for the line that opens the region (a banner comment). A region
# runs to the line before the next region's opening line.
FAMILIES = [
    ("Type tags, singletons, the small-int cache, globals", r"^# -+ data$"),
    ("Abort stubs and try/except unwinding", r"^# ---- abort helpers"),
    ("Operand checks, the allocator, the write loop, reference counts", r"^# ---- shared int-or-bool"),
    ("Integer arithmetic, and the operator dispatch to other types", r"^# ---- int_new"),
    ("Strings: build, concatenate, repeat, slice, index", r"^# A str is a 32-byte header"),
    ("Truthiness and comparisons", r"^# ---- truthiness"),
    ("len, lists, tuples", r"^# ---- obj_len"),
    ("Dicts: hash, lookup, insert, grow", r"^# ---- dict helpers"),
    ("Ranges, subscripts and slices", r"^# ---- range_new"),
    ("Printing and repr()", r"^# ---- fixed-word prints"),
    ("Methods of str, list and dict", r"^# ---- Slice 3: methods"),
    ("Sets", r"^# ---- Goal 3: sets"),
    ("Files, argv, exit", r"^# ---- Goal 2: program I/O"),
    ("Everyday builtins (sum, sorted, min, chr, isinstance, ...)", r"^# ---- Goal 3: everyday builtins"),
    ("Process entry: arena_init and main", r"^# ---- entry: arena_init"),
    ("Floats: arithmetic, comparison, hashing, Ryu printing", r"^# ---- Slice: floats"),
]
# How many exported names a family row lists as examples.
SAMPLE_SYMBOLS = 4

# A label at the start of a line: `name:` (local `.L` labels included).
_LABEL = re.compile(r"^([A-Za-z_.][\w.]*):")
# An exported symbol: `.globl name`.
_GLOBL = re.compile(r"^\.globl\s+(\w+)")
# One abort stub: `abort_type:` followed by `mov eax, 1`.
_ABORT_STUB = re.compile(r"^(abort_(\w+)):[^\n]*\n\s+mov eax, (\d+)", re.MULTILINE)
# One message: `msg_type:` followed by `.ascii "aython: TypeError\n"`.
_MESSAGE = re.compile(r'^msg_(\w+):[^\n]*\n\s+\.ascii "([^"\\]*)\\n"', re.MULTILINE)
# What every message starts with, before the kind's name.
MESSAGE_PREFIX = "aython: "

# Named line ranges of internal code: (label whose body to search, first-line
# pattern, last-line pattern). The range starts at the first line after the
# label's line (or the label itself) that matches the first pattern, and ends
# at the first line from there that matches the last pattern.
SPANS = {
    "obj_hash": ("obj_hash", r"^obj_hash:", r"^obj_hash_none:"),
    "obj_hash_str": ("obj_hash", r"^obj_hash_str:", r"^obj_hash_str_ret:"),
    "dict_lookup_probe": ("dict_lookup", r"^dict_lookup_probe:", r"jmp dict_lookup_probe"),
    "dict_insert_probe": ("dict_insert_fresh", r"^dict_insert_probe:", r"jmp dict_insert_probe"),
    "dict_setitem": ("obj_setitem", r"^obj_setitem_dict:", r"call dict_insert_fresh"),
    "dict_grow": ("dict_grow", r"^dict_grow:", r"jo abort_overflow"),
    "dict_remove_at": ("dict_remove_at", r"^# ---- internal: dict_remove_at", r"^dict_remove_at:"),
    "dict_remove_rebuild": ("dict_remove_at", r"^dict_remove_shrunk:", r"jl dict_remove_reinsert"),
    "set_doc": ("set_new", r"^# ---- Goal 3: sets", r"^# why the dict's simpler"),
    "set_lookup_outer": ("set_lookup", r"^set_lookup_outer:", r"mov \[rsp \+ 8\], rax  # park the run end$"),
    "set_lookup_jump": ("set_lookup", r"^set_lookup_jump:", r"jmp set_lookup_outer"),
    "set_add_grow": ("set_add_entry", r"inc qword ptr \[rbx \+ 24\]", r"call set_table_resize"),
    "obj_hash_float_doc": ("obj_hash_float", r"^# ---- obj_hash_float", r"^obj_hash_float:"),
    "ryu_doc": ("ryu_d2d", r"^# ---- ryu_d2d", r"^ryu_d2d:"),
    "print_float_classify": ("print_float", r"mov rax, \[rbx \+ 16\]", r"jz \.Lpf_zero"),
    "print_float_ryu": ("print_float", r"^\.Lpf_ryu:", r"call write_all"),
    "format_float_doc": ("format_float", r"^# ---- format_float", r"^format_float:"),
    "format_float_choice": ("format_float", r"^\.Lff_nosign:", r"jmp \.Lff_fixed"),
    "print_int_value": ("print_int_value", r"^print_int_value:", r"jmp piv_ret"),
    "print_quoted_doc": ("print_quoted", r"^# ---- print_quoted", r"^print_quoted:"),
}
# The corpus program whose repr() lines the chapter tabulates. It is a `pass`
# program, so the judge holds aython's output to be byte-identical to CPython's.
REPR_PROGRAM = "tests/mvp/pass_repr.py"
# The builtins a tabulated line calls: print(repr(<literal>)).
PRINT, REPR = "print", "repr"

# How far above a label a span's first pattern may be found (a banner comment
# sits a few lines above its label), in lines.
SPAN_LOOKBEHIND = 40


def _find(lines: list[str], pattern: str, start: int = 0, what: str = "") -> int:
    """Find the first line at or after `start` that matches a pattern.

    Args:
        lines: runtime.s, one entry per line, without line ends.
        pattern: A regular expression searched in each line.
        start: Index (from 0) of the first line to look at.
        what: What is being looked for, for the error message.

    Returns:
        The index (from 0) of the matching line.

    Raises:
        SourceError: If no line matches.
    """
    regex = re.compile(pattern)
    for i in range(start, len(lines)):
        if regex.search(lines[i]):
            return i
    raise SourceError(f"runtime.s: no line matches {pattern!r} ({what})")


def _const(text: str, pattern: str, what: str) -> str:
    """Read one constant out of the runtime's text.

    Args:
        text: runtime.s.
        pattern: A regular expression with one group, the constant.
        what: What the constant is, for the error message.

    Returns:
        The group's text.

    Raises:
        SourceError: If the pattern does not match: the helper has changed shape.
    """
    match = re.search(pattern, text, re.MULTILINE)
    if not match:
        raise SourceError(f"runtime.s: could not find {what} (pattern {pattern!r})")
    return match.group(1)


def _families(lines: list[str]) -> list[dict]:
    """Split runtime.s into the regions of FAMILIES and list each one's exports.

    Args:
        lines: runtime.s, one entry per line.

    Returns:
        One dict per region: "name", "first" and "last" (1-based lines),
        "lines" (how many), "exported" (how many `.globl` names), "sample"
        (the first few of them).

    Raises:
        SourceError: If a banner is missing or the banners are out of order.
    """
    starts = []
    for name, pattern in FAMILIES:
        index = _find(lines, pattern, 0, name)
        if starts and index <= starts[-1][1]:
            raise SourceError(f"runtime.s: region {name!r} starts before the previous one")
        starts.append((name, index))
    rows = []
    for n, (name, index) in enumerate(starts):
        end = starts[n + 1][1] if n + 1 < len(starts) else len(lines)
        exported = []
        for line in lines[index:end]:
            match = _GLOBL.match(line)
            if match and match.group(1) not in exported:
                exported.append(match.group(1))
        rows.append({
            "name": name, "first": index + 1, "last": end, "lines": end - index,
            "exported": len(exported), "sample": exported[:SAMPLE_SYMBOLS],
        })
    return rows


def _kinds(text: str) -> list[dict]:
    """Pair each abort stub with its kind id and its stderr message.

    Args:
        text: runtime.s.

    Returns:
        One dict per kind, by id: "id", "name" (e.g. "TypeError"), "stub"
        (e.g. "abort_type"), "message" (the exact line, without the newline).

    Raises:
        SourceError: If no stub is found, or a stub has no message.
    """
    messages = {suffix: message for suffix, message in _MESSAGE.findall(text)}
    kinds = []
    for stub, suffix, kind in _ABORT_STUB.findall(text):
        message = messages.get(suffix)
        if message is None or not message.startswith(MESSAGE_PREFIX):
            raise SourceError(f"runtime.s: {stub} has no msg_{suffix} message")
        kinds.append({"id": int(kind), "name": message[len(MESSAGE_PREFIX):], "stub": stub, "message": message})
    if not kinds:
        raise SourceError("runtime.s: found no abort_* stubs")
    return sorted(kinds, key=lambda k: k["id"])


def _spans(lines: list[str]) -> dict[str, str]:
    """Locate every named excerpt in SPANS.

    Args:
        lines: runtime.s, one entry per line.

    Returns:
        Name -> "first-last", 1-based and inclusive, for `asmfile(lines=...)`.

    Raises:
        SourceError: If a label or a pattern is not found.
    """
    spans = {}
    for name, (label, first, last) in SPANS.items():
        anchor = _find(lines, rf"^{re.escape(label)}:", 0, f"label of span {name}")
        begin = _find(lines, first, max(0, anchor - SPAN_LOOKBEHIND), f"start of span {name}")
        end = _find(lines, last, begin, f"end of span {name}")
        spans[name] = f"{begin + 1}-{end + 1}"
    return spans


def _literal_kind(node: ast.expr) -> str | None:
    """Say whether an expression is a str literal or arithmetic on float literals.

    Args:
        node: The argument of a repr() call.

    Returns:
        "str", "float", or None for anything else (containers, names, ints).
    """
    if isinstance(node, ast.Constant) and isinstance(node.value, str):
        return "str"
    parts = list(ast.walk(node))
    allowed = (ast.Constant, ast.UnaryOp, ast.BinOp, ast.USub, ast.Sub, ast.Add, ast.operator, ast.unaryop)
    if all(isinstance(p, allowed) for p in parts) and any(
            isinstance(p, ast.Constant) and isinstance(p.value, float) for p in parts):
        return "float"
    return None


def _repr_examples(ctx) -> dict[str, list[dict]]:
    """Pair each `print(repr(<str or float literal>))` of REPR_PROGRAM with what it prints.

    Every top-level print() of the program writes exactly one line (a repr never
    holds a raw newline), so the n-th top-level print statement owns the n-th
    output line.

    Args:
        ctx: The build context; CPython runs the program through `ctx.repo`.

    Returns:
        "str" and "float": lists of {"expr": the literal's source, "out": the line}.

    Raises:
        SourceError: If CPython fails, prints a different number of lines than
            the program has top-level prints, or no example is found.
    """
    source = ctx.repo.read(REPR_PROGRAM)
    stdout, code = ctx.repo.python_stdout(REPR_PROGRAM)
    if code != 0:
        raise SourceError(f"{REPR_PROGRAM}: CPython exited {code}")
    outputs = stdout.splitlines()
    prints = [stmt.value for stmt in ast.parse(source).body
              if isinstance(stmt, ast.Expr) and isinstance(stmt.value, ast.Call)
              and isinstance(stmt.value.func, ast.Name) and stmt.value.func.id == PRINT]
    if len(prints) != len(outputs):
        raise SourceError(f"{REPR_PROGRAM}: {len(prints)} print() statements but {len(outputs)} output lines")
    found: dict[str, list[dict]] = {"str": [], "float": []}
    for call, out in zip(prints, outputs):
        if len(call.args) != 1 or not isinstance(call.args[0], ast.Call):
            continue
        inner = call.args[0]
        if not (isinstance(inner.func, ast.Name) and inner.func.id == REPR and len(inner.args) == 1):
            continue
        kind = _literal_kind(inner.args[0])
        if kind:
            found[kind].append({"expr": ast.get_source_segment(source, inner.args[0]), "out": out})
    if not found["str"] or not found["float"]:
        raise SourceError(f"{REPR_PROGRAM}: found no print(repr(<literal>)) lines")
    return found


def collect(ctx) -> dict:
    """Read the runtime chapter's numbers, tables and cut points from runtime.s.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "families", "kinds", "spans" (see the module docstring), and the
        constants "dict", "set", "list", "float", "limits".

    Raises:
        SourceError: If any expected instruction or banner is missing.
    """
    text = ctx.repo.runtime_text()
    lines = text.splitlines()
    # The dict grows only when an insert finds len == cap; the widget depends on it.
    _const(text, r"^\s+cmp rax, \[rbx \+ 24\]  # (full\? \(len == cap\))", "the dict's grow test")
    dict_consts = {
        "initial_cap": int(_const(text, r"^\s+mov qword ptr \[rbx \+ 24\], (\d+)  # cap = \d+ slots$", "dict_new capacity")),
        "entry_bytes": int(_const(text, r"^\s+imul rcx, rcx, (\d+)  # rcx = byte offset of the entry$", "dict entry size")),
        "header_bytes": int(_const(text, r"^\s+mov rdi, (\d+)  # arg = header bytes: refcnt type len cap indices entries", "dict header size")),
        "fnv_basis": _const(text, r"movabs rax, (0x[0-9a-f]+)  # FNV offset basis", "the FNV-1a offset basis"),
        "fnv_prime": _const(text, r"mov rcx, (0x[0-9a-f]+)  # FNV prime", "the FNV-1a prime"),
        "none_hash": _const(text, r"mov eax, (0x[0-9a-f]+)  # _Py_HashPointer\(&None\)", "hash(None)"),
        "minus_one_hash": int(_const(text, r"^obj_hash_int:[\s\S]*?mov rax, (-\d+)  # hash\(-1\)", "hash(-1)")),
    }
    set_consts = {
        "initial_mask": int(_const(text, r"mov qword ptr \[rbx \+ 32\], (\d+)  # mask = \d+, minimum", "set_new mask")),
        "linear_probes": int(_const(text, r"lea rcx, \[rax \+ (\d+)\]  # rcx = bucket \+ LINEAR_PROBES", "LINEAR_PROBES")),
        "perturb_shift": int(_const(text, r"shr rax, (\d+)  # perturb >>= PERTURB_SHIFT", "PERTURB_SHIFT")),
        "fill_factor": int(_const(text, r"imul rax, rax, (\d+)  # rax = fill \* \d+", "the fill multiplier")),
        "mask_factor": int(_const(text, r"imul rcx, rcx, (\d+)  # rcx = mask \* \d+", "the mask multiplier")),
        "double_past": int(_const(text, r"cmp rax, (\d+)  # huge tables double", "the doubling threshold")),
        "entry_bytes": int(_const(text, r"shl rax, 4  # rax = byte offset of the entry \((\d+) bytes each\)", "set entry size")),
    }
    list_consts = {
        "initial_cap": int(_const(text, r"mov qword ptr \[rbx \+ 24\], (\d+)  # cap is \d+ slots", "list_new capacity")),
        "header_bytes": int(_const(text, r"mov rdi, (\d+)  # rdi holds \d+ bytes for header: refcnt type len cap items", "list header size")),
    }
    float_consts = {
        "fixed_max_decpt": int(_const(text, r"cmp r10, (\d+)  # decpt > \d+\?", "the scientific threshold above")),
        "sci_max_decpt": int(_const(text, r"cmp r10, (-\d+)  # decpt <= -\d+\?", "the scientific threshold below")),
        "box_bytes": int(_const(text, r"mov rdi, (\d+)  # rdi gets \d+ byte float size", "float box size")),
        "tag": _const(text, r"^type_float:[^\n]*\n\s+\.quad (0x[0-9a-f]+)", "the float type tag"),
    }
    small_count = int(_const(text, r"^\s+\.rept (\d+)", "the small-int cache size"))
    small_first = int(_const(text, r"^\s+\.set SMALL_VAL, (-?\d+)$", "the small-int cache start"))
    limits = {
        "print_depth": int(_const(text, r"cmp rax, (\d+)  # compare against depth cap", "the print depth cap")),
        "try_depth": int(_const(text, r"cmp rax, (\d+)  # room for one more\?", "the handler stack size")),
        "repr_seen": int(_const(text, r"^\.equ REPR_SEEN_MAX, (\d+)", "the repr cycle stack size")),
        "small_first": small_first,
        "small_last": small_first + small_count - 1,
        "arena_bytes": int(_const(text, r"mov rsi, (\d+)  # ask for \d+ MiB arena", "the arena size")),
        "exit_mask": int(_const(text, r"and rdi, (\d+)  # fold to the low byte", "the exit status mask")),
        "abort_status": int(_const(text, r"mov edi, (\d+)  # rdi gets exit status", "the abort exit status")),
        "read_chunk": int(_const(text, r"^\s+\.skip (\d+)  # reserve \d+ bytes for the file read buffer", "the read chunk")),
    }
    limits["arena_mib"] = limits["arena_bytes"] // (1 << 20)
    return {
        "families": _families(lines),
        "kinds": _kinds(text),
        "spans": _spans(lines),
        "dict": dict_consts,
        "set": set_consts,
        "list": list_consts,
        "float": float_consts,
        "limits": limits,
        "repr_examples": _repr_examples(ctx),
        "repr_program": REPR_PROGRAM,
    }

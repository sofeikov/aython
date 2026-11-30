"""The objects chapter's data: object layouts, type tags, immortals, the allocator, and replayed refcounts.

Pages:
- `data.objects.layouts`: every object shape, from the "Object model" comment
  at the top of `runtime.s` (and, for sets, which that comment omits, from the
  layout block in `docs/core-design.md`); each `name`, `size`, `fields`
  (`offset`, `name`, `type`, `note`).
- `data.objects.tags`: each `type_*` tag in `runtime.s`'s `.data`: `name`,
  `hex` (the `.quad` literal), `literal` (the literal's bytes read as text, most
  significant first), `memory` (the eight bytes in memory order, as text).
- `data.objects.sentinel`, `data.objects.small_ints` (`lo`, `hi`, `count`,
  `bytes`), `data.objects.arena_bytes` / `arena_mib`, `data.objects.pools`
  (the free lists: `label`, `size`, `what`), `data.objects.initial` (starting
  capacities), `data.objects.depth_cap` (printing's nesting limit).
- `data.objects.ownership_rule`: the ownership paragraph of the runtime.s header.
- `data.objects.listings.alloc_raw`: a listing of the internal bump allocator.
- `data.objects.examples` and `data.objects.refcount`: what the `layout` and
  `refcount` widgets show (see below).
Widgets: data/objects.json, read by `static/widgets/layout.js` and `static/widgets/refcount.js`.

The two widgets' contents are made by replaying generated assembly: the real
frontend and codegen compile a program (a corpus file for `refcount`, a
one-line snippet `v = <value>` for `layout`), and this module executes the
emitted `main_main` instruction by instruction with a model of the runtime
helpers it calls. The model follows `runtime.s`: `int_new`'s small-int cache,
the bump allocator `alloc_raw` and the per-size free lists, the 8-slot starting
buffers of `list_new`, `dict_new` and `set_new`, `aython_incref`/`aython_decref`
with the immortal sentinel, and the borrow-in, own-out rule of every helper.
The replayed output of a corpus program must equal what CPython prints for it,
or the build stops. An instruction or helper outside the model also stops the
build, so the figures cannot quietly drift from the code.
"""
from __future__ import annotations

import ast
import re
import struct
from dataclasses import dataclass, field

from aython import codegen, frontend

from ..sources import RUNTIME, SourceError, cut_label, highlight
from . import _asm

PUBLISH = True

# Where the set layout is documented, since the runtime.s header comment has no set line.
CORE_DESIGN = "docs/core-design.md"
# The header comment's section that lists the layouts, and the line after it.
MODEL_START = "# Object model"
MODEL_END = "# Ownership rule"
# A layout line in the runtime.s header: `#   int   (24 bytes): +0 refcnt:i64 | ...`.
_LAYOUT_HEAD = re.compile(r"^#\s+(\w+)\s+\((\d+) bytes\):\s*(.*)$")
# A field inside such a line: `+16 value:i64`.
_FIELD = re.compile(r"\+(\d+)\s+(\w+):(\w+)")
# A continuation line of a layout (deeper indentation, starting with a field).
_LAYOUT_CONT = re.compile(r"^#\s{10,}(\+\d+.*)$")
# The core-design block heading for sets, and its field lines.
_SET_HEAD = re.compile(r"^set object \((\d+) bytes\)")
_DOC_FIELD = re.compile(r"^\s+\+(\d+)\s+ob_(\w+)\s*:\s*(\w+)(?:\s*\((.*)\))?")
# `.quad 0x...` under a `type_*:` label in .data.
_TAG = re.compile(r"^type_(\w+):")
_QUAD = re.compile(r"^\s*\.quad\s+(0x[0-9a-fA-F]+|-?\d+|\w+)")
_SENTINEL = re.compile(r"^\.equ\s+SENTINEL,\s*(0x[0-9a-fA-F]+)")
_SMALL_LO = re.compile(r"^\s*\.set\s+SMALL_VAL,\s*(-?\d+)\s*(?:#.*)?$")
_REPT = re.compile(r"^\s*\.rept\s+(\d+)")
# A free-list head in .bss: `free_int_head:  # head of free 24-byte int objects`.
_POOL = re.compile(r"^(free_\w+):\s*#\s*head of free (\d+)-byte (.*)$")
# arena_init's size argument to mmap.
_ARENA = re.compile(r"mov rsi, (\d+)\s+# ask for")
# A constant store into a header field: `mov qword ptr [rbx + 24], 8  # cap is 8 slots`.
_FIELD_STORE = re.compile(r"mov qword ptr \[rbx \+ (\d+)\], (\d+)")
# A buffer request: `mov rdi, 64  # ...` right before `call alloc_raw`.
_ALLOC_SIZE = re.compile(r"mov rdi, (\d+)")

WORD = codegen.WORD_SIZE
# The sizes of the objects the replay allocates, keyed by free list. They are
# checked against the parsed layouts, so a layout change stops the build.
POOL_OF = {"int": "int", "float": "float", "str": "str", "list": "list", "tuple": "list",
           "dict": "dict", "range": "range", "set": "set"}
# Hash constants of runtime.s's obj_hash: FNV-1a for strings, CPython's for None,
# and -1 (reserved by CPython as an error value) replaced by -2.
FNV_BASIS = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
NONE_HASH = 0xFCA86420
U64 = (1 << 64) - 1
I64_MIN, I64_MAX = -(1 << 63), (1 << 63) - 1
# Codegen heads each statement's code with a comment line starting with this,
# and main_main's epilogue with the second.
STATEMENT_COMMENT = "line "
EPILOGUE_COMMENT = "epilogue"
# Statics: the immortal objects in .data.
STATIC_NONE, STATIC_TRUE, STATIC_FALSE = "aython_none", "aython_true", "aython_false"
# The set's growth rule (runtime.s set_add_entry): grow when fill*5 >= mask*3.
SET_FILL_NUM, SET_FILL_DEN = 5, 3

# Values the `layout` widget can show, each compiled as `v = <source>`.
LAYOUT_EXAMPLES = (
    ("int", "1000"),
    ("small int", "7"),
    ("bool", "True"),
    ("None", "None"),
    ("float", "1.5"),
    ("str", '"hi"'),
    ("list", "[1000, 2]"),
    ("tuple", "(1, 2)"),
    ("dict", '{"a": 1}'),
    ("set", "{1, 2, 3}"),
    ("range", "range(0, 10, 2)"),
)
# Programs the `refcount` widget steps through.
REFCOUNT_PROGRAMS = (
    ("alias", "tests/mvp/pass_alias.py", "Two names, one list"),
    ("leakflat", "tests/mvp/pass_leakflat.py", "Big ints and the free list"),
)


# ------------------------------------------------------------------ static facts


def _layouts(ctx) -> list[dict]:
    """Read every object layout.

    Args:
        ctx: The build context.

    Returns:
        Layouts in the order the runtime.s comment lists them, then set.

    Raises:
        SourceError: If the comment block is missing, or a layout's offsets do
            not run 0, 8, 16, ... up to its stated size.
    """
    text = ctx.repo.runtime_text().splitlines()
    try:
        start = next(i for i, line in enumerate(text) if line.startswith(MODEL_START))
        end = next(i for i in range(start, len(text)) if text[i].startswith(MODEL_END))
    except StopIteration as error:
        raise SourceError("runtime.s: the 'Object model' header comment was not found") from error
    layouts: list[dict] = []
    current = None
    for line in text[start + 1:end]:
        head = _LAYOUT_HEAD.match(line)
        cont = _LAYOUT_CONT.match(line)
        if head:
            name, size, rest = head.group(1), int(head.group(2)), head.group(3)
            current = {"name": name, "size": size, "fields": [], "same_as": None}
            if rest.startswith("same header as a "):
                current["same_as"] = rest.split()[4].rstrip(".")
            layouts.append(current)
            _add_fields(current, rest)
        elif cont and current is not None:
            _add_fields(current, cont.group(1))
    by_name = {layout["name"]: layout for layout in layouts}
    for layout in layouts:
        if layout["same_as"]:
            layout["fields"] = [dict(f) for f in by_name[layout["same_as"]]["fields"]]
    layouts.append(_set_layout(ctx))
    for layout in layouts:
        offsets = [f["offset"] for f in layout["fields"]]
        if offsets != list(range(0, layout["size"], WORD)):
            raise SourceError(f"layout of {layout['name']}: offsets {offsets} do not fill {layout['size']} bytes")
    return layouts


def _add_fields(layout: dict, text: str) -> None:
    """Append the `+N name:type` fields found in one comment line, with any note in parentheses.

    Args:
        layout: The layout being built.
        text: The part of the line after the heading.
    """
    for match in _FIELD.finditer(text):
        note = ""
        tail = text[match.end():]
        paren = re.match(r"\s*\(([^)]*)\)", tail)
        if paren:
            note = paren.group(1)
        layout["fields"].append({"offset": int(match.group(1)), "name": match.group(2),
                                 "type": match.group(3), "note": note})


def _set_layout(ctx) -> dict:
    """Read the set layout from docs/core-design.md.

    Args:
        ctx: The build context.

    Returns:
        The layout, field names without their `ob_` prefix.

    Raises:
        SourceError: If the block is missing.
    """
    lines = ctx.repo.read(CORE_DESIGN).splitlines()
    for i, line in enumerate(lines):
        head = _SET_HEAD.match(line)
        if not head:
            continue
        layout = {"name": "set", "size": int(head.group(1)), "fields": [], "same_as": None,
                  "source": CORE_DESIGN}
        for field_line in lines[i + 1:]:
            match = _DOC_FIELD.match(field_line)
            if not match:
                break
            layout["fields"].append({"offset": int(match.group(1)), "name": match.group(2),
                                     "type": match.group(3), "note": match.group(4) or ""})
        return layout
    raise SourceError(f"{CORE_DESIGN}: no 'set object' layout block")


def _tags(ctx) -> list[dict]:
    """Read the type tags: each `type_*` label in .data and the 8-byte value under it.

    Args:
        ctx: The build context.

    Returns:
        One entry per tag, in file order.

    Raises:
        SourceError: If none is found.
    """
    lines = ctx.repo.runtime_text().splitlines()
    tags = []
    for i, line in enumerate(lines):
        match = _TAG.match(line)
        if not match:
            continue
        quad = _QUAD.match(lines[i + 1])
        if not quad:
            continue
        value = int(quad.group(1), 16)
        raw = value.to_bytes(WORD, "little")
        literal = value.to_bytes(WORD, "big").lstrip(b"\0")
        tags.append({"name": match.group(1), "hex": quad.group(1), "line": i + 1,
                     "literal": _printable(literal), "memory": _printable(raw),
                     "bytes": [f"{b:02x}" for b in raw]})
    if not tags:
        raise SourceError("runtime.s: no type_* tags found")
    return tags


def _printable(data: bytes) -> str:
    """Show bytes as text, with a middle dot for a zero byte and anything unprintable.

    Args:
        data: The bytes.

    Returns:
        One character per byte.
    """
    return "".join(chr(b) if 32 <= b < 127 else "·" for b in data)


def _scalar_facts(ctx) -> dict:
    """Read the sentinel, the small-int range, the arena size, the free lists and starting capacities.

    Args:
        ctx: The build context.

    Returns:
        "sentinel", "small_ints", "arena_bytes", "arena_mib", "pools", "initial",
        "depth_cap" (the nesting depth at which printing aborts).

    Raises:
        SourceError: If any of them cannot be found.
    """
    text = ctx.repo.runtime_text()
    lines = text.splitlines()
    sentinel = next((int(m.group(1), 16) for m in map(_SENTINEL.match, lines) if m), None)
    lo = next((int(m.group(1)) for m in map(_SMALL_LO.match, lines) if m), None)
    count = next((int(m.group(1)) for m in map(_REPT.match, lines) if m), None)
    arena = _ARENA.search(ctx.repo.runtime_excerpt("arena_init").text)
    pools = [{"label": m.group(1), "size": int(m.group(2)), "what": m.group(3).strip()}
             for m in map(_POOL.match, lines) if m]
    if None in (sentinel, lo, count) or not arena or not pools:
        raise SourceError("runtime.s: sentinel, small-int cache, arena size or free lists not found")
    depth = re.search(r"cmp rax, (\d+)\s+# compare against depth cap", text)
    if not depth:
        raise SourceError("runtime.s: the printers' depth cap was not found")
    initial = {}
    for symbol, offset, key in (("list_new", 24, "list_cap"), ("dict_new", 24, "dict_cap"),
                                ("set_new", 32, "set_mask")):
        stores = dict(_FIELD_STORE.findall(ctx.repo.runtime_excerpt(symbol).text))
        if str(offset) not in stores:
            raise SourceError(f"runtime.s {symbol}: no constant store to +{offset}")
        initial[key] = int(stores[str(offset)])
    return {
        "sentinel": {"hex": f"0x{sentinel:016x}", "value": sentinel, "power": sentinel.bit_length() - 1},
        "small_ints": {"lo": lo, "hi": lo + count - 1, "count": count, "bytes": count * 3 * WORD},
        "arena_bytes": int(arena.group(1)),
        "arena_mib": int(arena.group(1)) // (1 << 20),
        "pools": pools,
        "initial": initial,
        "depth_cap": int(depth.group(1)),
    }


# ------------------------------------------------------------------ the replay


@dataclass
class Obj:
    """One object the replayed program touches.

    Attributes:
        oid: Identity, unique within one replay.
        kind: "int", "float", "str", "list", "tuple", "dict", "set", "range", "none", "bool".
        rc: Reference count; None for an immortal object.
        addr: Arena offset of the header; None for a static object.
        static: Where a static object lives ("aython_none", "small_ints[12]").
        value: The payload: int, float bits, bytes, or range (len, start, step, stop).
        items: Element oids of a list or tuple.
        cap: Capacity of a list, tuple or dict, mask+1 of a set.
        bufs: Buffer name to (arena offset, bytes): "items", "data", "indices", "entries", "table".
        entries: A dict's (hash, key oid, value oid), insertion order.
        indices: A dict's index slots: 0 empty, else 1-based entry number.
        table: A set's slots: None, or (hash, key oid).
        fill: A set's consumed slots.
        freed: Whether its count reached zero.
        reused_from: The oid whose header this one's address recycled, if any.
    """

    oid: int
    kind: str
    rc: int | None = 1
    addr: int | None = None
    static: str | None = None
    value: object = None
    items: list[int] = field(default_factory=list)
    cap: int = 0
    bufs: dict[str, tuple[int, int]] = field(default_factory=dict)
    entries: list[tuple[int, int, int]] = field(default_factory=list)
    indices: list[int] = field(default_factory=list)
    table: list[tuple[int, int] | None] = field(default_factory=list)
    fill: int = 0
    freed: bool = False
    reused_from: int | None = None


class Replay:
    """Executes a generated `main_main` against a model of runtime.s's object helpers."""

    def __init__(self, ctx, asm: str, source: str, facts: dict, sizes: dict[str, int], what: str) -> None:
        """Prepare a replay.

        Args:
            ctx: The build context.
            asm: The whole generated assembly file.
            source: The program's text (for its variable names).
            facts: `_scalar_facts` output.
            sizes: Header size by free-list name, from the parsed layouts.
            what: Name for error messages.
        """
        self.ctx, self.facts, self.sizes, self.what = ctx, facts, sizes, what
        text, first = cut_label(asm, codegen_main())
        self.lines = _asm.parse(text, first)
        self.strings = _string_pool(asm)
        _, variables, _ = frontend.compile_source(source, "<replay>")
        self.names = {-WORD * (k + 1): name for k, name in enumerate(variables)}
        self.objs: dict[int, Obj] = {}
        self.statics: dict[str, int] = {}
        self.regs: dict[str, object] = {}
        self.slots: dict[int, int] = {}
        self.cursor = 0
        self.pools: dict[str, list[tuple[int, int]]] = {name: [] for name in set(POOL_OF.values())}
        self.stdout = ""
        self.events: list[dict] = []
        self.next_oid = 1

    # -- objects

    def _static(self, key: str, kind: str, value: object) -> int:
        """Find or make an immortal object in .data.

        Args:
            key: Its location, e.g. "aython_none", "small_ints[12]".
            kind: Its kind.
            value: Its payload.

        Returns:
            Its oid.
        """
        if key not in self.statics:
            obj = Obj(self.next_oid, kind, rc=None, static=key, value=value)
            self.objs[obj.oid] = obj
            self.statics[key] = obj.oid
            self.next_oid += 1
        return self.statics[key]

    def _bump(self, size: int) -> int:
        """Bump-allocate like runtime.s alloc_raw: no rounding, no reuse.

        Args:
            size: Bytes.

        Returns:
            The arena offset of the new block.
        """
        addr = self.cursor
        self.cursor += size
        if self.cursor > self.facts["arena_bytes"]:
            raise SourceError(f"{self.what}: the replay ran out of arena")
        return addr

    def _header(self, kind: str) -> Obj:
        """Get a header the way each `*_new` helper does: pop its free list, or bump.

        Args:
            kind: The object's kind.

        Returns:
            The new object, refcount 1.
        """
        pool = POOL_OF[kind]
        obj = Obj(self.next_oid, kind)
        self.next_oid += 1
        if self.pools[pool]:
            obj.addr, obj.reused_from = self.pools[pool].pop()
        else:
            obj.addr = self._bump(self.sizes[pool])
        self.objs[obj.oid] = obj
        return obj

    def _int(self, n: int) -> int:
        """runtime.s int_new: the small-int cache, else a 24-byte header.

        Args:
            n: The value.

        Returns:
            The oid of the (new, owned) int.
        """
        lo, hi = self.facts["small_ints"]["lo"], self.facts["small_ints"]["hi"]
        if lo <= n <= hi:
            return self._static(f"small_ints[{n - lo}]", "int", n)
        obj = self._header("int")
        obj.value = n
        return obj.oid

    def incref(self, oid: int) -> None:
        """runtime.s aython_incref: one more owner, unless immortal.

        Args:
            oid: The object.
        """
        obj = self.objs[oid]
        if obj.rc is not None:
            obj.rc += 1

    def decref(self, oid: int) -> list[int]:
        """runtime.s aython_decref: one owner fewer; at zero, release what it holds and recycle the header.

        Args:
            oid: The object.

        Returns:
            Every oid freed by this call, the object itself first.
        """
        obj = self.objs[oid]
        if obj.rc is None:
            return []
        if obj.freed or obj.rc <= 0:
            raise SourceError(f"{self.what}: object {oid} released after it was freed")
        obj.rc -= 1
        if obj.rc:
            return []
        obj.freed = True
        freed = [oid]
        if obj.kind in ("list", "tuple"):
            for item in obj.items:
                freed += self.decref(item)
        elif obj.kind == "dict":
            for _, key, value in obj.entries:
                freed += self.decref(key)
                freed += self.decref(value)
        elif obj.kind == "set":
            for slot in obj.table:
                if slot is not None:
                    freed += self.decref(slot[1])
        self.pools[POOL_OF[obj.kind]].append((obj.addr, oid))
        return freed

    # -- hashing and spelling, as runtime.s obj_hash and the printers do

    def _hash(self, oid: int) -> int:
        """runtime.s obj_hash, for the kinds the figures use.

        Args:
            oid: A hashable object.

        Returns:
            The hash, as an unsigned 64-bit number.
        """
        obj = self.objs[oid]
        if obj.kind == "int":
            h = -2 if obj.value == -1 else obj.value
        elif obj.kind == "bool":
            h = obj.value
        elif obj.kind == "none":
            h = NONE_HASH
        elif obj.kind == "str":
            h = FNV_BASIS
            for byte in obj.value:
                h = ((h ^ byte) * FNV_PRIME) & U64
            h = -2 if h == U64 else h
        else:
            raise SourceError(f"{self.what}: hashing a {obj.kind} is not modelled")
        return h & U64

    def spell(self, oid: int, top: bool = True) -> str:
        """What `aython_print_obj` writes for an object (strings bare at top level, repr inside).

        Args:
            oid: The object.
            top: Whether it is the printed value itself rather than an element.

        Returns:
            The text.
        """
        obj = self.objs[oid]
        if obj.kind in ("int",):
            return str(obj.value)
        if obj.kind == "bool":
            return "True" if obj.value else "False"
        if obj.kind == "none":
            return "None"
        if obj.kind == "str":
            text = obj.value.decode("ascii")
            return text if top else repr(text)
        if obj.kind == "float":
            return repr(struct.unpack("<d", struct.pack("<Q", obj.value))[0])
        if obj.kind == "list":
            return "[" + ", ".join(self.spell(i, False) for i in obj.items) + "]"
        if obj.kind == "tuple":
            inner = ", ".join(self.spell(i, False) for i in obj.items)
            return f"({inner},)" if len(obj.items) == 1 else f"({inner})"
        if obj.kind == "dict":
            return "{" + ", ".join(f"{self.spell(k, False)}: {self.spell(v, False)}" for _, k, v in obj.entries) + "}"
        if obj.kind == "set":
            keys = [slot[1] for slot in obj.table if slot is not None]
            return "{" + ", ".join(self.spell(k, False) for k in keys) + "}" if keys else "set()"
        if obj.kind == "range":
            _, start, step, stop = obj.value
            return f"range({start}, {stop})" if step == 1 else f"range({start}, {stop}, {step})"
        raise SourceError(f"{self.what}: printing a {obj.kind} is not modelled")

    def label(self, oid: int) -> str:
        """A short description of an object, for the widgets.

        Args:
            oid: The object.

        Returns:
            E.g. "list [1, 2, 3]", "int 1000000", "None".
        """
        obj = self.objs[oid]
        if obj.kind in ("none", "bool"):
            return self.spell(oid)
        text = self.spell(oid, top=False)
        if len(text) > 40:
            text = text[:37] + "..."
        return f"{obj.kind} {text}"

    # -- execution

    def run(self, stop: str | None = None) -> None:
        """Execute `main_main` from its first instruction.

        Args:
            stop: Stop at the first comment line containing this text (the
                epilogue, for a layout snapshot); None runs to `ret`.

        Raises:
            SourceError: For any jump, instruction or helper outside the model.
        """
        pending: list[int] = []
        in_prologue = True
        for line in self.lines:
            if stop and line.is_comment_only and stop in line.comment:
                return
            if in_prologue and line.is_comment_only and line.comment.startswith(STATEMENT_COMMENT):
                in_prologue = False
                self._event("prologue", pending)
                pending = []
            if not line.is_instruction:
                continue
            op, args = line.mnemonic, line.operands
            pending.append(line.number)
            if op in ("push", "pop", "ret") or (op in ("sub", "add") and args[0] == "rsp") \
                    or args in (["rbp", "rsp"], ["rsp", "rbp"]):
                continue
            if op == "call":
                self._call(args[0], line, pending)
                pending = []
                continue
            if op == "lea" and _asm.register(args[0]):
                symbol = _asm.rip_symbol(args[1])
                if symbol == STATIC_NONE:
                    self.regs[_asm.register(args[0])] = self._static(STATIC_NONE, "none", None)
                elif symbol in (STATIC_TRUE, STATIC_FALSE):
                    self.regs[_asm.register(args[0])] = self._static(symbol, "bool", int(symbol == STATIC_TRUE))
                elif symbol in self.strings:
                    self.regs[_asm.register(args[0])] = ("bytes", self.strings[symbol])
                else:
                    raise _asm.unsupported(line, self.what)
                continue
            if op in ("mov", "movabs") and len(args) == 2:
                dest, src = args
                value = self._read(src, line)
                offset = _asm.rbp_offset(dest)
                if offset is not None:
                    self.slots[offset] = value
                    if offset in self.names and isinstance(value, int) and not in_prologue:
                        self._event("bind", pending, name=self.names[offset], oid=value)
                        pending = []
                    continue
                if _asm.register(dest):
                    self.regs[_asm.register(dest)] = value
                    continue
            raise _asm.unsupported(line, self.what)

    def _read(self, operand: str, line: _asm.Line) -> object:
        """Read a source operand: a register, a frame slot, or an immediate.

        Args:
            operand: The operand.
            line: The line, for errors.

        Returns:
            An oid, a raw number, or a ("bytes", b"...") literal.
        """
        reg = _asm.register(operand)
        if reg:
            return self.regs.get(reg)
        offset = _asm.rbp_offset(operand)
        if offset is not None:
            return self.slots.get(offset)
        imm = _asm.immediate(operand)
        if imm is not None:
            return ("raw", imm)
        raise _asm.unsupported(line, self.what)

    def _oid(self, reg: str) -> int:
        """The object a register points at.

        Args:
            reg: The register.

        Returns:
            Its oid.

        Raises:
            SourceError: If the register does not hold an object pointer.
        """
        value = self.regs.get(reg)
        if not isinstance(value, int):
            raise SourceError(f"{self.what}: {reg} holds no object at a helper call")
        return value

    def _raw(self, reg: str) -> int:
        """The raw number a register holds (an immediate moved into it).

        Args:
            reg: The register.

        Returns:
            The number.
        """
        value = self.regs.get(reg)
        if not (isinstance(value, tuple) and value[0] == "raw"):
            raise SourceError(f"{self.what}: {reg} holds no raw number at a helper call")
        return value[1]

    def _event(self, kind: str, lines: list[int], **info) -> None:
        """Record one step for the refcount widget, with a snapshot.

        Args:
            kind: What happened: a helper's name, or "bind" for a name taking a value.
            lines: Line numbers (in the generated file) the step covers.
            **info: Details for the note.
        """
        self.events.append({"kind": kind, "lines": list(lines), "info": info, "snap": self._snapshot()})

    def _snapshot(self) -> dict:
        """Capture names, objects, free lists and the bump cursor.

        Returns:
            The snapshot.
        """
        names = {name: self.slots.get(offset) for offset, name in sorted(self.names.items(), reverse=True)}
        objs = []
        for oid, obj in self.objs.items():
            objs.append({"id": oid, "label": self.label(oid), "kind": obj.kind,
                         "rc": "immortal" if obj.rc is None else obj.rc,
                         "where": obj.static if obj.static else f"arena+0x{obj.addr:x}",
                         "freed": obj.freed, "reused": obj.reused_from})
        pools = {name: [f"arena+0x{addr:x}" for addr, _ in reversed(stack)]
                 for name, stack in self.pools.items() if stack}
        return {"names": {k: v for k, v in names.items() if isinstance(v, int)}, "objs": objs, "pools": pools,
                "used": self.cursor, "stdout": self.stdout}

    def _call(self, target: str, line: _asm.Line, pending: list[int]) -> None:
        """Model one runtime helper call, as runtime.s implements it.

        Args:
            target: The helper's symbol.
            line: The call line.
            pending: Lines since the last step.

        Raises:
            SourceError: For a helper outside the model.
        """
        info: dict = {}
        result: object = None
        if target == "int_new":
            n = self._raw("rdi")
            result = self._int(n)
            info = {"n": n, "oid": result}
        elif target == "float_new":
            obj = self._header("float")
            obj.value = self._raw("rdi") & U64
            result, info = obj.oid, {"oid": obj.oid}
        elif target == "str_new":
            data = self.regs.get("rdi")
            if not (isinstance(data, tuple) and data[0] == "bytes"):
                raise SourceError(f"{self.what}: str_new without a literal")
            length = self._raw("rsi")
            buf = self._bump(length)
            obj = self._header("str")
            obj.value, obj.bufs["data"] = data[1][:length], (buf, length)
            result, info = obj.oid, {"oid": obj.oid, "buf": buf}
        elif target in ("list_new", "tuple_new"):
            kind = target.split("_")[0]
            obj = self._header(kind)
            obj.cap = self.facts["initial"]["list_cap"]
            obj.bufs["items"] = (self._bump(obj.cap * WORD), obj.cap * WORD)
            result, info = obj.oid, {"oid": obj.oid}
        elif target in ("list_append", "tuple_append"):
            container, item = self._oid("rdi"), self._oid("rsi")
            obj = self.objs[container]
            if len(obj.items) == obj.cap:
                obj.cap *= 2
                obj.bufs["items"] = (self._bump(obj.cap * WORD), obj.cap * WORD)
            obj.items.append(item)
            self.incref(item)
            info = {"container": container, "oid": item}
        elif target == "dict_new":
            obj = self._header("dict")
            obj.cap = self.facts["initial"]["dict_cap"]
            obj.indices = [0] * obj.cap
            obj.bufs["indices"] = (self._bump(obj.cap * WORD), obj.cap * WORD)
            obj.bufs["entries"] = (self._bump(obj.cap * 3 * WORD), obj.cap * 3 * WORD)
            result, info = obj.oid, {"oid": obj.oid}
        elif target == "obj_setitem":
            info = self._setitem(self._oid("rdi"), self._oid("rsi"), self._oid("rdx"))
        elif target == "set_new":
            obj = self._header("set")
            obj.cap = self.facts["initial"]["set_mask"] + 1
            obj.table = [None] * obj.cap
            obj.bufs["table"] = (self._bump(obj.cap * 2 * WORD), obj.cap * 2 * WORD)
            result, info = obj.oid, {"oid": obj.oid}
        elif target == "set_add":
            info = self._set_add(self._oid("rdi"), self._oid("rsi"))
        elif target == "range_new":
            start, stop, step = (self.objs[self._oid(r)].value for r in ("rdi", "rsi", "rdx"))
            obj = self._header("range")
            obj.value = (len(range(start, stop, step)), start, step, stop)
            result, info = obj.oid, {"oid": obj.oid}
        elif target == "aython_incref":
            result = self._oid("rdi")
            self.incref(result)
            info = {"oid": result}
        elif target == "aython_decref":
            oid = self._oid("rdi")
            info = {"oid": oid, "freed": self.decref(oid)}
        elif target == "obj_len":
            obj = self.objs[self._oid("rdi")]
            length = len(obj.items) if obj.kind in ("list", "tuple") else len(obj.entries)
            result = self._int(length)
            info = {"container": obj.oid, "oid": result}
        elif target == "obj_getitem":
            container, index = self.objs[self._oid("rdi")], self.objs[self._oid("rsi")].value
            if container.kind not in ("list", "tuple"):
                raise SourceError(f"{self.what}: obj_getitem on a {container.kind} is not modelled")
            result = container.items[index]
            self.incref(result)
            info = {"container": container.oid, "oid": result}
        elif target in INT_OPS:
            left, right = (self.objs[self._oid(r)].value for r in ("rdi", "rsi"))
            value = INT_OPS[target](left, right)
            if not I64_MIN <= value <= I64_MAX:
                raise SourceError(f"{self.what}: {target} overflows; the abort path is not modelled")
            result = self._int(value)
            info = {"oid": result, "left": left, "right": right}
        elif target == "aython_print_obj":
            self.stdout += self.spell(self._oid("rdi"))
            info = {"oid": self._oid("rdi")}
        elif target == "aython_print_space":
            self.stdout += " "
        elif target == "aython_print_newline":
            self.stdout += "\n"
        else:
            raise SourceError(f"{self.what}: line {line.number} calls {target}, which the replay does not model")
        for reg in ("rax", "rdi", "rsi", "rdx", "rcx", "r8", "r9", "r10", "r11"):
            self.regs.pop(reg, None)
        if result is not None:
            self.regs["rax"] = result
        self._event(target, pending, **info)

    def _setitem(self, oid: int, key: int, value: int) -> dict:
        """runtime.s obj_setitem's dict path: hash, probe linearly from hash & mask, replace or insert.

        Args:
            oid: The dict.
            key: The key (borrowed; the dict takes its own reference).
            value: The value (borrowed; likewise).

        Returns:
            Details for the step's note.
        """
        obj = self.objs[oid]
        if obj.kind != "dict":
            raise SourceError(f"{self.what}: obj_setitem on a {obj.kind} is not modelled")
        if len(obj.entries) == obj.cap:
            raise SourceError(f"{self.what}: dict growth is not modelled")
        h = self._hash(key)
        mask = obj.cap - 1
        bucket = h & mask
        while obj.indices[bucket]:
            _, stored, _ = obj.entries[obj.indices[bucket] - 1]
            if stored == key or self.objs[stored].value == self.objs[key].value:
                raise SourceError(f"{self.what}: replacing a dict value is not modelled")
            bucket = (bucket + 1) & mask
        obj.entries.append((h, key, value))
        obj.indices[bucket] = len(obj.entries)
        self.incref(key)
        self.incref(value)
        return {"container": oid, "key": key, "value": value, "bucket": bucket, "hash": f"0x{h:016x}"}

    def _set_add(self, oid: int, key: int) -> dict:
        """runtime.s set_add_entry, for keys that land in a virgin start bucket.

        Args:
            oid: The set.
            key: The key (borrowed; the set takes its own reference).

        Returns:
            Details for the step's note.

        Raises:
            SourceError: When the start bucket is taken (the probe sequence is
                not modelled) or the insert would grow the table.
        """
        obj = self.objs[oid]
        h = self._hash(key)
        mask = obj.cap - 1
        bucket = h & mask
        if obj.table[bucket] is not None:
            raise SourceError(f"{self.what}: set probing past a taken bucket is not modelled")
        obj.table[bucket] = (h, key)
        obj.fill += 1
        self.incref(key)
        if obj.fill * SET_FILL_NUM >= mask * SET_FILL_DEN:
            raise SourceError(f"{self.what}: set growth is not modelled")
        return {"container": oid, "oid": key, "bucket": bucket}


INT_OPS = {
    "int_add": lambda a, b: a + b,
    "int_sub": lambda a, b: a - b,
    "int_mul": lambda a, b: a * b,
    "int_floordiv": lambda a, b: a // b,
    "int_mod": lambda a, b: a % b,
}


def codegen_main() -> str:
    """Name the symbol codegen gives the program body.

    Returns:
        "main_main".
    """
    return "main_main"


def _string_pool(asm: str) -> dict[str, bytes]:
    """Read the generated string literal pool: `.Lstr_N:` followed by `.ascii "..."`.

    Args:
        asm: The generated assembly.

    Returns:
        Label to the literal's bytes.
    """
    pool = {}
    lines = asm.splitlines()
    for i, line in enumerate(lines[:-1]):
        match = re.match(r"^(\.Lstr_\d+):", line)
        ascii_line = re.match(r'^\s*\.ascii\s+(".*")\s*(?:#.*)?$', lines[i + 1])
        if match and ascii_line:
            pool[match.group(1)] = ast.literal_eval(ascii_line.group(1)).encode("ascii")
    return pool


# ------------------------------------------------------------------ the layout widget


def _example(ctx, title: str, value_src: str, facts: dict, sizes: dict, layouts: dict) -> dict:
    """Compile `v = <value>`, replay it, and draw v's object graph as memory blocks.

    Args:
        ctx: The build context.
        title: The example's name.
        value_src: The Python expression.
        facts: `_scalar_facts` output.
        sizes: Header sizes by pool.
        layouts: Layouts by name.

    Returns:
        "title", "source", "asm" (the emitted lines that build it, highlighted),
        "blocks" (each "id", "title", "where", "kind", "rows" of "off", "field",
        "value", "note", "to").
    """
    source = f"v = {value_src}\n"
    tree, variables, funcs = frontend.compile_source(source, "<layout>")
    asm = codegen.generate(tree, variables, funcs)
    replay = Replay(ctx, asm, source, facts, sizes, f"layout example {title!r}")
    replay.run(stop=EPILOGUE_COMMENT)
    root = replay.slots.get(-WORD)
    if not isinstance(root, int):
        raise SourceError(f"layout example {title!r}: v holds no object after the replay")
    blocks, seen, order = [], set(), [root]
    while order:
        oid = order.pop(0)
        if oid in seen:
            continue
        seen.add(oid)
        new_blocks, refs = _blocks_for(replay, oid, layouts)
        blocks += new_blocks
        order += [r for r in refs if r not in seen]
    body = cut_label(asm, codegen_main())[0].splitlines()
    end = next(i for i, line in enumerate(body) if line.startswith(f"# {EPILOGUE_COMMENT}"))
    start = next(i for i, line in enumerate(body) if line.startswith(f"# {STATEMENT_COMMENT}"))
    code = [highlight(line, "gas").rstrip("\n") for line in body[start:end]]
    return {"title": title, "source": source.strip(), "asm": code, "blocks": blocks,
            "bytes": replay.cursor}


def _where(obj: Obj) -> str:
    """Say where an object's header lives.

    Args:
        obj: The object.

    Returns:
        Its static symbol, or "arena+0x..." for an allocated one.
    """
    return obj.static if obj.static else f"arena+0x{obj.addr:x}"


def _ref(replay: Replay, oid: int) -> str:
    """Describe a pointer to an object, for a field's value.

    Args:
        replay: The finished replay.
        oid: The object pointed to.

    Returns:
        E.g. "→ arena+0x68 (int 1000)".
    """
    return f"→ {_where(replay.objs[oid])} ({replay.label(oid)})"


def _blocks_for(replay: Replay, oid: int, layouts: dict) -> tuple[list[dict], list[int]]:
    """Draw one object: its header block, plus any buffer blocks it points to.

    Args:
        replay: The finished replay.
        oid: The object.
        layouts: Layouts by name.

    Returns:
        The blocks, and the oids its pointers lead to.
    """
    obj = replay.objs[oid]
    layout = layouts["int"] if obj.kind in ("none", "bool") else layouts[obj.kind]
    refs: list[int] = []
    rows = []
    payload = _payload(replay, obj, refs)
    for f in layout["fields"]:
        rows.append(dict(payload.get(f["name"], {"value": "", "note": ""}), off=f["offset"], field=f["name"]))
    if obj.kind in ("none", "bool"):
        rows[2]["field"] = "value"
    title = f"{obj.kind} header" if obj.kind not in ("none", "bool") else f"{replay.label(oid)} singleton"
    blocks = [{"id": f"o{oid}", "title": title, "where": _where(obj), "kind": "header",
               "size": layout["size"], "rows": rows}]
    blocks += _buffers(replay, obj, refs)
    return blocks, refs


def _payload(replay: Replay, obj: Obj, refs: list[int]) -> dict[str, dict]:
    """The value of each header field of an object.

    Args:
        replay: The finished replay.
        obj: The object.
        refs: Collects the oids of objects the header points to.

    Returns:
        Field name to {"value", "note", "to"}.
    """
    rc = {"value": "SENTINEL" if obj.rc is None else str(obj.rc),
          "note": f"immortal: 2^{replay.facts['sentinel']['power']}, never counted" if obj.rc is None
          else "one owner per reference"}
    tag = "bool" if obj.kind == "bool" else obj.kind
    out = {"refcnt": rc, "type": {"value": f"&type_{tag}", "note": "address of the tag in .data", "to": None}}
    if obj.kind in ("int", "bool"):
        out["value"] = {"value": str(obj.value), "note": "signed 64-bit payload"}
    elif obj.kind == "none":
        out["value"] = {"value": "0", "note": "unused"}
    elif obj.kind == "float":
        out["payload"] = {"value": f"0x{obj.value:016x}",
                          "note": f"IEEE-754 bits of {struct.unpack('<d', struct.pack('<Q', obj.value))[0]!r}"}
    elif obj.kind == "str":
        buf, length = obj.bufs["data"]
        out["len"] = {"value": str(length), "note": "bytes, which are characters: ASCII only"}
        out["data"] = {"value": f"→ arena+0x{buf:x}", "note": "the bytes, no terminator", "to": f"b{obj.oid}data"}
    elif obj.kind in ("list", "tuple"):
        buf, _ = obj.bufs["items"]
        out["len"] = {"value": str(len(obj.items)), "note": "elements in use"}
        out["cap"] = {"value": str(obj.cap), "note": "slots in the items buffer"}
        out["items"] = {"value": f"→ arena+0x{buf:x}", "note": "array of object pointers",
                        "to": f"b{obj.oid}items"}
    elif obj.kind == "dict":
        out["len"] = {"value": str(len(obj.entries)), "note": "live entries"}
        out["cap"] = {"value": str(obj.cap), "note": "index slots, a power of two"}
        out["indices"] = {"value": f"→ arena+0x{obj.bufs['indices'][0]:x}", "note": "bucket → entry number",
                          "to": f"b{obj.oid}indices"}
        out["entries"] = {"value": f"→ arena+0x{obj.bufs['entries'][0]:x}", "note": "entries in insertion order",
                          "to": f"b{obj.oid}entries"}
    elif obj.kind == "set":
        out["used"] = {"value": str(sum(1 for s in obj.table if s)), "note": "live keys"}
        out["fill"] = {"value": str(obj.fill), "note": "slots ever used, dummies included"}
        out["mask"] = {"value": str(obj.cap - 1), "note": "slots - 1"}
        out["table"] = {"value": f"→ arena+0x{obj.bufs['table'][0]:x}", "note": "hash, key per slot",
                        "to": f"b{obj.oid}table"}
        out["finger"] = {"value": "0", "note": "where the next pop() starts"}
    elif obj.kind == "range":
        length, start, step, stop = obj.value
        out["len"] = {"value": str(length), "note": "computed once"}
        out["start"] = {"value": str(start), "note": "raw i64, not a pointer"}
        out["step"] = {"value": str(step), "note": "raw i64"}
        out["stop"] = {"value": str(stop), "note": "raw i64"}
    return out


def _buffers(replay: Replay, obj: Obj, refs: list[int]) -> list[dict]:
    """The buffer blocks an object's header points to.

    Args:
        replay: The finished replay.
        obj: The object.
        refs: Collects the oids the buffers point to.

    Returns:
        The blocks.
    """
    blocks = []
    if obj.kind == "str":
        buf, length = obj.bufs["data"]
        rows = [{"off": i, "field": f"[{i}]", "value": f"0x{b:02x}", "note": repr(chr(b))}
                for i, b in enumerate(obj.value)]
        blocks.append({"id": f"b{obj.oid}data", "title": f"byte buffer ({length} bytes)",
                       "where": f"arena+0x{buf:x}", "kind": "buffer", "size": length, "rows": rows})
    elif obj.kind in ("list", "tuple"):
        buf, size = obj.bufs["items"]
        rows = []
        for i in range(obj.cap):
            if i < len(obj.items):
                refs.append(obj.items[i])
                rows.append({"off": i * WORD, "field": f"items[{i}]", "value": _ref(replay, obj.items[i]),
                             "to": f"o{obj.items[i]}", "note": "owned reference"})
            else:
                rows.append({"off": i * WORD, "field": f"items[{i}]", "value": "—", "note": "spare capacity"})
        blocks.append({"id": f"b{obj.oid}items", "title": f"items buffer ({obj.cap} × 8 bytes)",
                       "where": f"arena+0x{buf:x}", "kind": "buffer", "size": size, "rows": rows})
    elif obj.kind == "dict":
        buf, size = obj.bufs["indices"]
        rows = [{"off": i * WORD, "field": f"bucket {i}", "value": str(slot),
                 "note": f"entry {slot - 1}" if slot else "empty"} for i, slot in enumerate(obj.indices)]
        blocks.append({"id": f"b{obj.oid}indices", "title": f"index buffer ({obj.cap} × 8 bytes)",
                       "where": f"arena+0x{buf:x}", "kind": "buffer", "size": size, "rows": rows})
        buf, size = obj.bufs["entries"]
        rows = []
        for i in range(obj.cap):
            base = i * 3 * WORD
            if i < len(obj.entries):
                h, key, value = obj.entries[i]
                refs += [key, value]
                rows += [{"off": base, "field": f"entry {i}.hash", "value": f"0x{h:016x}", "note": "cached hash"},
                         {"off": base + WORD, "field": f"entry {i}.key", "value": _ref(replay, key),
                          "to": f"o{key}", "note": "owned reference"},
                         {"off": base + 2 * WORD, "field": f"entry {i}.value", "value": _ref(replay, value),
                          "to": f"o{value}", "note": "owned reference"}]
            else:
                rows.append({"off": base, "field": f"entry {i}", "value": "—", "note": "unused (24 bytes)"})
        blocks.append({"id": f"b{obj.oid}entries", "title": f"entry buffer ({obj.cap} × 24 bytes)",
                       "where": f"arena+0x{buf:x}", "kind": "buffer", "size": size, "rows": rows})
    elif obj.kind == "set":
        buf, size = obj.bufs["table"]
        rows = []
        for i, slot in enumerate(obj.table):
            if slot is None:
                rows.append({"off": i * 2 * WORD, "field": f"slot {i}", "value": "0, NULL", "note": "virgin"})
            else:
                h, key = slot
                refs.append(key)
                rows += [{"off": i * 2 * WORD, "field": f"slot {i}.hash", "value": f"0x{h:x}",
                          "note": f"{h} & {obj.cap - 1} = {i}"},
                         {"off": i * 2 * WORD + WORD, "field": f"slot {i}.key", "value": _ref(replay, key),
                          "to": f"o{key}", "note": "owned reference"}]
        blocks.append({"id": f"b{obj.oid}table", "title": f"table ({obj.cap} × 16 bytes)",
                       "where": f"arena+0x{buf:x}", "kind": "buffer", "size": size, "rows": rows})
    return blocks


# ------------------------------------------------------------------ the refcount widget


def _refcount_trace(ctx, key: str, path: str, title: str, facts: dict, sizes: dict) -> dict:
    """Replay a corpus program and turn its events into steps for the refcount widget.

    Args:
        ctx: The build context.
        key: Identifier for the widget.
        path: The corpus program.
        title: Its name in the widget.
        facts: `_scalar_facts` output.
        sizes: Header sizes by pool.

    Returns:
        "key", "title", "program", "python" (highlighted source), "lines"
        (main_main, each [number, html]), "steps" (each "lines", "note", "names",
        "objs", "pools", "used", "stdout", "changed").

    Raises:
        SourceError: If the replayed output differs from CPython's.
    """
    asm = ctx.repo.emitted(path)
    replay = Replay(ctx, asm, ctx.repo.read(path), facts, sizes, f"refcount replay of {path}")
    replay.run()
    expected, code = ctx.repo.python_stdout(path)
    if code != 0 or replay.stdout != expected:
        raise SourceError(f"refcount replay of {path}: replayed output {replay.stdout!r} is not CPython's "
                          f"{expected!r}; docsite/figures/objects.py's model needs updating")
    text, first = cut_label(asm, codegen_main())
    lines = [[first + i, highlight(line, "gas").rstrip("\n")] for i, line in enumerate(text.splitlines())]
    steps, previous = [], {}
    for event in replay.events:
        snap = event["snap"]
        rcs = {o["id"]: (o["rc"], o["freed"]) for o in snap["objs"]}
        changed = [oid for oid, value in rcs.items() if previous.get(oid) != value]
        previous = rcs
        steps.append({"lines": event["lines"], "note": ctx.inline(_note(replay, event)), "changed": changed,
                      **snap})
    python = [highlight(line, "python").rstrip("\n") for line in ctx.repo.read(path).splitlines()]
    return {"key": key, "title": title, "program": path, "python": python, "lines": lines, "steps": steps,
            "stdout": replay.stdout, "objects": len(replay.objs), "arena_used": replay.cursor}


def _note(replay: Replay, event: dict) -> str:
    """Explain one replay step in a sentence or two of Markdown.

    Args:
        replay: The finished replay (labels describe objects' final state, so
            notes name objects by kind and identity, not by contents).
        event: The step.

    Returns:
        The note.
    """
    kind, info = event["kind"], event["info"]
    objs = {o["id"]: o for o in event["snap"]["objs"]}

    def name(oid: int) -> str:
        """Name an object as the widget lists it.

        Args:
            oid: The object.

        Returns:
            Bold "#id" and its description at this step.
        """
        o = objs[oid]
        return f"**#{oid}** ({o['label']})"

    def count(oid: int) -> str:
        """Say an object's count at this step.

        Args:
            oid: The object.

        Returns:
            "immortal", "freed", or "refcount n".
        """
        o = objs[oid]
        return "immortal" if o["rc"] == "immortal" else ("freed" if o["freed"] else f"refcount {o['rc']}")

    def born(oid: int) -> str:
        """Describe a newly returned object and where its header came from.

        Args:
            oid: The object.

        Returns:
            A phrase naming the cache entry, the recycled header, or the fresh bump.
        """
        o = objs[oid]
        if o["rc"] == "immortal":
            return f"the cached {name(oid)} at `{o['where']}`, immortal"
        how = f"recycled from its free list (the header held **#{o['reused']}**)" if o["reused"] else "bumped fresh"
        return f"a new {name(oid)} at `{o['where']}`, {how}, refcount 1"

    if kind == "prologue":
        return "Prologue: the frame is reserved and every variable slot starts out holding the immortal `None`, " \
               "borrowed: no count changes, because `None` is never counted."
    if kind in ("aython_incref", "aython_decref") and objs[info["oid"]]["rc"] == "immortal":
        return f"`{kind}` on {name(info['oid'])} returns at once: its count is the sentinel, so immortal " \
               f"objects are never counted and never freed."
    if kind == "bind":
        return f"The slot of `{info['name']}` now holds {name(info['oid'])}. Storing a pointer is a plain `mov`: " \
               f"the reference the slot takes over was already counted."
    if kind == "int_new":
        o = objs[info["oid"]]
        if o["rc"] == "immortal":
            return f"`int_new({info['n']})` returns the cached {name(info['oid'])} from `{o['where']}`: no " \
                   f"allocation, and its count never changes."
        how = f"recycled from the int free list (it held **#{o['reused']}**)" if o["reused"] else "bumped fresh"
        return f"`int_new({info['n']})` makes {name(info['oid'])} at `{o['where']}`, {how}: refcount 1, owned by " \
               f"the generated code."
    if kind in ("list_new", "tuple_new", "dict_new", "set_new", "str_new", "float_new", "range_new"):
        return f"`{kind}` returns {born(info['oid'])}."
    if kind in ("list_append", "tuple_append"):
        if objs[info["oid"]]["rc"] == "immortal":
            return f"`{kind}` stores the element in {name(info['container'])} and calls `aython_incref` on it, " \
                   f"which changes nothing for the immortal {name(info['oid'])}."
        return f"`{kind}` stores the element in {name(info['container'])} and increfs it, since the container " \
               f"now holds a reference of its own: {name(info['oid'])} is at {count(info['oid'])}."
    if kind == "aython_incref":
        return f"`aython_incref`: one more owner for {name(info['oid'])}, now {count(info['oid'])}. The " \
               f"generated code copies a pointer out of a slot only after counting the copy."
    if kind == "aython_decref":
        freed = info["freed"]
        if not freed:
            return f"`aython_decref`: one owner fewer for {name(info['oid'])}, now {count(info['oid'])}."
        extra = f" Releasing it also freed {', '.join(f'**#{f}**' for f in freed[1:])}." if len(freed) > 1 else ""
        return f"`aython_decref` drops {name(info['oid'])} to zero: its header goes onto the free list for its " \
               f"size, to be handed out again by the next allocation of that size.{extra}"
    if kind == "obj_len":
        return f"`obj_len` borrows {name(info['container'])} and returns {born(info['oid'])}."
    if kind == "obj_getitem":
        return f"`obj_getitem` borrows the container and returns a new reference to the element: " \
               f"{name(info['oid'])} is at {count(info['oid'])}."
    if kind in INT_OPS:
        return f"`{kind}` borrows both operands ({info['left']} and {info['right']}) and returns " \
               f"{born(info['oid'])}."
    if kind == "aython_print_obj":
        return f"`aython_print_obj` borrows {name(info['oid'])} and writes its spelling; counts do not change."
    if kind in ("aython_print_newline", "aython_print_space"):
        return f"`{kind}` writes one byte."
    if kind == "obj_setitem":
        return f"`obj_setitem` inserts into {name(info['container'])} and increfs both key and value."
    if kind == "set_add":
        return f"`set_add` puts {name(info['oid'])} in bucket {info['bucket']} of {name(info['container'])} and " \
               f"increfs it."
    return f"`{kind}`."


# ------------------------------------------------------------------ listings


def _ownership_rule(ctx) -> str:
    """The ownership paragraph of the runtime.s header comment, as one line of text.

    Args:
        ctx: The build context.

    Returns:
        The paragraph without its `#` markers.

    Raises:
        SourceError: If the paragraph is missing.
    """
    lines = ctx.repo.runtime_text().splitlines()
    start = next((i for i, line in enumerate(lines) if line.startswith(MODEL_END)), None)
    if start is None:
        raise SourceError("runtime.s: no 'Ownership rule' paragraph in the header comment")
    words = []
    for line in lines[start:]:
        text = line.lstrip("#").strip()
        if not line.startswith("#") or not text:
            break
        words.append(text)
    return " ".join(words)


def _internal_listing(ctx, label: str) -> str:
    """List a runtime.s routine that is not exported, which the `runtime(...)` helper cannot cut.

    The listing runs from the comment block above the label to the routine's first `ret`.

    Args:
        ctx: The build context.
        label: The routine's label, e.g. "alloc_raw".

    Returns:
        The listing's HTML.

    Raises:
        SourceError: If the label or its `ret` is missing.
    """
    lines = ctx.repo.runtime_text().splitlines()
    index = next((i for i, line in enumerate(lines) if line.startswith(label + ":")), None)
    if index is None:
        raise SourceError(f"runtime.s: no label {label}")
    end = next((i for i in range(index, len(lines)) if lines[i].split("#")[0].split() == ["ret"]), None)
    if end is None:
        raise SourceError(f"runtime.s {label}: no ret")
    first = _asm.comment_block_start(lines, index)
    return _asm.listing_html(ctx, RUNTIME.relative_to(ctx.root).as_posix(), first + 1, end + 1, "gas", label)


# ------------------------------------------------------------------ collect


def collect(ctx) -> dict:
    """Read the object model and replay the widgets' programs.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        See the module docstring.

    Raises:
        SourceError: If a parse finds nothing or a replay leaves its model.
    """
    layouts = _layouts(ctx)
    by_name = {layout["name"]: layout for layout in layouts}
    sizes = {POOL_OF[name]: by_name[name]["size"] for name in POOL_OF}
    facts = _scalar_facts(ctx)
    for pool in facts["pools"]:
        kinds = [name for name in POOL_OF if by_name[name]["size"] == pool["size"]]
        if not kinds:
            raise SourceError(f"runtime.s {pool['label']}: no layout is {pool['size']} bytes")
    examples = [_example(ctx, title, src, facts, sizes, by_name) for title, src in LAYOUT_EXAMPLES]
    traces = [_refcount_trace(ctx, key, path, title, facts, sizes) for key, path, title in REFCOUNT_PROGRAMS]
    return {
        "layouts": layouts,
        "by_name": {name: {"size": layout["size"], "fields": len(layout["fields"])}
                    for name, layout in by_name.items()},
        "tags": _tags(ctx),
        **facts,
        "runtime_path": RUNTIME.relative_to(ctx.root).as_posix(),
        "ownership_rule": _ownership_rule(ctx),
        "listings": {"alloc_raw": _internal_listing(ctx, "alloc_raw")},
        "examples": examples,
        "refcount": traces,
        "refcount_by_key": {t["key"]: {"title": t["title"], "program": t["program"], "steps": len(t["steps"]),
                                       "objects": t["objects"], "arena_used": t["arena_used"]} for t in traces},
    }

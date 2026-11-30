"""The machine chapter's data: codegen's frame rules, and real call sequences traced through the stack.

Pages: `data.machine.rules` (codegen's frame constants), `data.machine.traces`
(per trace: `key`, `title`, `program`, `frames` with each function's frame size,
and the `steps` the `callframe` widget shows), `data.machine.jo_count` (how many
`jo` overflow checks `runtime.s` has).
Widgets: data/machine.json, read by `static/widgets/callframe.js`.

A trace is made by replaying, instruction by instruction, the assembly that the
real frontend and codegen emit for a corpus program, starting in `runtime.s`'s
own `main` as crt calls it. Only the instructions that move the stack pointer,
the frame base, registers and frame slots are modelled; a call into a runtime
helper is treated as one step that returns with rsp unchanged (every helper
restores rsp) and the caller-saved registers clobbered. A function body that
the figure does not walk through is skipped from its `.Lbody_` label to its
`.Lret_` label, which codegen emits around every function body. Any instruction
outside this model stops the build, so the figure cannot drift from the code.

Addresses are illustrative: the replay starts from `ENTRY_RSP`, a value with
the alignment the System V ABI guarantees at a function's entry. Differences
between addresses, and every address modulo 16, are fixed by the code.
"""
from __future__ import annotations

import ast
import re
from dataclasses import dataclass, field

from aython import codegen, frontend

from ..sources import RUNTIME, SourceError, cut_label, highlight
from . import _asm

PUBLISH = True

# rsp at the entry of runtime.s's `main`, as crt calls it. Illustrative, except
# that it is 8 more than a multiple of 16: the ABI promises rsp is a multiple of
# 16 at every `call`, and the call itself pushes an 8-byte return address.
ENTRY_RSP = 0x7FFFFFFFE0D8
# The stack alignment the ABI requires at a call, in bytes.
STACK_ALIGN = codegen.FRAME_ALIGN
WORD = codegen.WORD_SIZE
# Registers the widget shows, in display order. r10 shows as r10d: codegen
# passes the argument count in its low 32 bits.
SHOWN_REGS = ("rsp", "rbp", "rdi", "rsi", "rdx", "rcx", "r8", "r9", "r10", "rax")
# Registers a called function may change (System V caller-saved), which the
# replay marks as unknown after a call into a runtime helper. rax is set from
# the helper's result instead.
CALLER_SAVED = ("rdi", "rsi", "rdx", "rcx", "r8", "r9", "r10", "r11")
# The function crt calls, and the runtime.s symbol the replay starts in.
ENTRY_SYMBOL = "main"
# Prefixes codegen gives a function's body and shared-epilogue labels.
BODY_LABEL = ".Lbody_"
RET_LABEL = ".Lret_"
# Codegen's symbol for the program body, and the prefix of user functions.
MAIN_MAIN = "main_main"
FN_PREFIX = "fn_"
# Text shown for a register or cell whose value the replay does not know.
UNKNOWN = "?"
# Most lines one trace may execute before the build gives up on it (a guard
# against a jump the replay follows in a circle).
MAX_LINES = 5000
# Lines listed either side of each line a step highlights; the rest of a
# function is collapsed into "not listed" markers.
LISTING_CONTEXT = 1
# The smallest and largest values runtime.s's int_new returns from its cache.
SMALL_INT_MIN, SMALL_INT_MAX = -5, 256


@dataclass(frozen=True)
class TraceSpec:
    """Which call sequence to trace.

    Attributes:
        key: Identifier the widget uses.
        title: The trace's name in the widget.
        program: Corpus program, relative to the repository root.
        start: Regular expression on a `main_main` line; recording starts when
            execution reaches it. None records from `main`'s first instruction.
        stop: Regular expression on a `main_main` line; recording stops after
            executing it. None records until `main` returns to crt.
    """

    key: str
    title: str
    program: str
    start: str | None = None
    stop: str | None = None


TRACES = (
    TraceSpec("fib", "fib(10): one argument, in a register", "tests/mvp/pass_fn_fib.py"),
    TraceSpec("wide", "add7(1, ..., 7): seven arguments, on the stack", "tests/mvp/pass_fn_wide.py",
              start=r"^# call add7\(", stop=r"^add rsp, "),
)


# ------------------------------------------------------------------ values


@dataclass(frozen=True)
class Value:
    """What a register or stack cell holds, as the replay knows it.

    Attributes:
        text: How the widget shows it.
        addr: The address, when the value is a stack address.
        number: The integer, when the value is a plain number.
        resume: Where execution continues, when the value is a return address:
            (block index, line index).
    """

    text: str
    addr: int | None = None
    number: int | None = None
    resume: tuple[int, int] | None = None


def addr_value(addr: int) -> Value:
    """Wrap a stack address.

    Args:
        addr: The address.

    Returns:
        A value that shows as hex and remembers the address.
    """
    return Value(hex_addr(addr), addr=addr)


def num_value(n: int) -> Value:
    """Wrap a plain integer (not a pointer).

    Args:
        n: The integer.

    Returns:
        A value that shows in decimal and remembers the number.
    """
    return Value(str(n), number=n)


def hex_addr(addr: int) -> str:
    """Spell a stack address the way the widget shows it.

    Args:
        addr: The address.

    Returns:
        Hex with an underscore before the last four digits, e.g. "0x7fffffff_e0d8".
    """
    text = f"{addr:x}"
    return f"0x{text[:-4]}_{text[-4:]}"


def int_box(n: int) -> Value:
    """The reference `int_new` returns for a value: cached or freshly boxed.

    Args:
        n: The integer boxed.

    Returns:
        A value naming the object.
    """
    if SMALL_INT_MIN <= n <= SMALL_INT_MAX:
        return Value(f"→ int {n} (cached, immortal)")
    return Value(f"→ int {n} (new, refcount 1)")


@dataclass
class Cell:
    """An 8-byte stack cell the replay has written.

    Attributes:
        value: What it holds.
        role: What it is for: "return address", "saved rbp", "slot n", "arg 2", ...
        kind: Category the widget colours by: "ret", "rbp", "slot", "temp", "arg", "pad".
        owner: The function whose frame the cell belongs to.
    """

    value: Value
    role: str
    kind: str
    owner: str


@dataclass
class FrameInfo:
    """One active function's frame.

    Attributes:
        fn: The function's symbol.
        rbp: Its frame base, once `mov rbp, rsp` ran.
        low: The lowest address of its reserved slot area, once `sub rsp` ran.
        slots: Byte offset below rbp (8, 16, ...) to slot name, from codegen's layout.
        ret_offset: Offset below rbp of the return-value slot, for user functions.
    """

    fn: str
    rbp: int | None = None
    low: int | None = None
    slots: dict[int, str] = field(default_factory=dict)
    ret_offset: int | None = None


# ------------------------------------------------------------------ the code


@dataclass
class Block:
    """A contiguous piece of code the trace may execute.

    Attributes:
        title: Heading in the widget: where the code comes from.
        symbol: The function the block defines.
        lines: The parsed lines.
        labels: Label to index in `lines`.
        first: Line number of the block's first line in its file.
    """

    title: str
    symbol: str
    lines: list[_asm.Line]
    labels: dict[str, int]
    first: int


def _runtime_main(ctx) -> Block:
    """Cut runtime.s's `main` from its label to its `ret`.

    Args:
        ctx: The build context.

    Returns:
        The block.

    Raises:
        SourceError: If `main` has no `ret`.
    """
    excerpt = ctx.repo.runtime_excerpt(ENTRY_SYMBOL)
    lines = _asm.parse(excerpt.text, excerpt.first)
    start = next(i for i, line in enumerate(lines) if line.label == ENTRY_SYMBOL)
    end = next((i for i in range(start, len(lines)) if lines[i].mnemonic == "ret"), None)
    if end is None:
        raise SourceError("runtime.s main: no ret found")
    lines = lines[start:end + 1]
    path = RUNTIME.relative_to(ctx.root).as_posix()
    return Block(f"{path} · {ENTRY_SYMBOL}", ENTRY_SYMBOL, lines, _asm.labels(lines), lines[0].number)


def _generated(asm: str, symbol: str, program: str) -> Block:
    """Cut one generated function out of a program's assembly.

    Args:
        asm: The whole generated file.
        symbol: `main_main` or `fn_<name>`.
        program: The program's path, for the heading.

    Returns:
        The block, numbered as lines of the generated file.
    """
    text, first = cut_label(asm, symbol)
    lines = _asm.parse(text, first)
    return Block(f"generated from {program} · {symbol}", symbol, lines, _asm.labels(lines), first)


def _slot_maps(source: str) -> dict[str, tuple[dict[int, str], int | None, int]]:
    """Name every frame slot of a program's functions, using codegen's layout rule.

    Codegen puts slot k (0-based) at rbp - 8*(k+1); a user function has one
    more reserved slot, for the return value, right above its variables.

    Args:
        source: The program's text.

    Returns:
        Symbol to (offset-below-rbp to slot name, return-slot offset or None,
        number of AST nodes the frame size is computed from).
    """
    tree, variables, funcs = frontend.compile_source(source, "<trace>")
    nodes = sum(1 for _ in ast.walk(tree))
    maps = {MAIN_MAIN: ({WORD * (k + 1): name for k, name in enumerate(variables)}, None, nodes)}
    for name, slots in funcs.items():
        maps[FN_PREFIX + name] = ({WORD * (k + 1): s for k, s in enumerate(slots)}, WORD * (len(slots) + 1), nodes)
    return maps


def _expected_frame(nvars: int, reserved: int, nodes: int) -> int:
    """Recompute a frame's size the way `codegen._frame_bytes` does.

    Args:
        nvars: Variable slots.
        reserved: Hidden slots (1 for a user function's return value).
        nodes: AST nodes in the module.

    Returns:
        The byte count, rounded up to a multiple of 16.
    """
    temps = codegen.SLOTS_PER_NODE * nodes + codegen.SPARE_SLOTS + codegen.EXC_SAVE_SLOTS
    raw = (nvars + reserved + temps) * WORD
    return -(-raw // STACK_ALIGN) * STACK_ALIGN


# ------------------------------------------------------------------ the replay


class Tracer:
    """Replays a program's call sequence and records what the stack looks like after each step."""

    def __init__(self, ctx, spec: TraceSpec) -> None:
        """Prepare the code and the initial machine state.

        Args:
            ctx: The build context.
            spec: Which trace to make.
        """
        self.ctx, self.spec = ctx, spec
        asm = ctx.repo.emitted(spec.program)
        self.maps = _slot_maps(ctx.repo.read(spec.program))
        self.blocks = [_runtime_main(ctx), _generated(asm, MAIN_MAIN, spec.program)]
        for symbol in self.maps:
            if symbol.startswith(FN_PREFIX):
                self.blocks.append(_generated(asm, symbol, spec.program))
        self.by_symbol = {block.symbol: i for i, block in enumerate(self.blocks)}
        self.regs: dict[str, Value] = {reg: Value(UNKNOWN) for reg in SHOWN_REGS}
        self.regs["rsp"] = addr_value(ENTRY_RSP)
        self.regs["rbp"] = Value("crt's frame base")
        self.regs["rdi"] = Value("argc (from crt)")
        self.regs["rsi"] = Value("argv (from crt)")
        self.mem: dict[int, Cell] = {ENTRY_RSP: Cell(Value("into libc start-up code"), "return address", "ret", "crt")}
        self.frames: list[FrameInfo] = []
        self.flag_equal: bool | None = None
        self.recording = spec.start is None
        self.steps: list[dict] = []
        self.pending: list[tuple[int, int]] = []
        self.pending_calls: list[dict] = []
        self.heading = ""
        self.frame_sizes: dict[str, int] = {}

    # -- small accessors

    @property
    def rsp(self) -> int:
        """The current stack pointer."""
        return self.regs["rsp"].addr

    def _set_rsp(self, addr: int) -> None:
        """Move the stack pointer, forgetting cells that are now below it.

        Args:
            addr: The new rsp.
        """
        self.regs["rsp"] = addr_value(addr)
        for cell_addr in [a for a in self.mem if a < addr]:
            del self.mem[cell_addr]

    def _frame(self) -> FrameInfo:
        """Find the innermost active frame.

        Returns:
            The frame of the function now running.
        """
        return self.frames[-1]

    def _role(self, offset: int) -> tuple[str, str]:
        """Name a frame slot of the current function.

        Args:
            offset: Signed offset from rbp (negative for slots).

        Returns:
            (role, kind) for the cell.
        """
        frame = self._frame()
        below = -offset
        if below in frame.slots:
            return f"slot {frame.slots[below]}", "slot"
        if frame.ret_offset is not None and below == frame.ret_offset:
            return "return-value slot", "slot"
        base = max(list(frame.slots) + [frame.ret_offset or 0])
        return f"temp {(below - base) // WORD - 1}", "temp"

    def _operand(self, operand: str, line: _asm.Line) -> Value:
        """Read a source operand.

        Args:
            operand: The operand text.
            line: The line, for error messages.

        Returns:
            Its value.
        """
        reg = _asm.register(operand)
        if reg:
            return self.regs.get(reg, Value(UNKNOWN))
        imm = _asm.immediate(operand)
        if imm is not None:
            return num_value(imm)
        offset = _asm.rbp_offset(operand)
        if offset is not None:
            cell = self.mem.get(self._frame().rbp + offset)
            return cell.value if cell else Value(UNKNOWN)
        raise _asm.unsupported(line, "callframe")

    # -- recording

    def _flush(self) -> None:
        """Record the plain instructions run since the last step as one step."""
        if not self.pending:
            return
        frame = self._frame().fn if self.frames else ENTRY_SYMBOL
        texts = [self.blocks[b].lines[i] for b, i in self.pending]
        parts = []
        if self.heading:
            parts.append(f"*{self.heading}.*")
        for line in texts:
            if line.mnemonic != "cmp" or line.operands[:1] != ["r10d"]:
                continue
            wanted = _asm.immediate(line.operands[1])
            if wanted == codegen.GENERAL_ARGC:
                parts.append(f"`cmp r10d, {wanted}` asks whether the caller used the general calling mode "
                             f"(`r10d` = {wanted}: one list of positional arguments and one dict of keywords). "
                             f"It did not, so `je` falls through.")
            else:
                parts.append(f"`cmp r10d, {wanted}` checks the argument count the caller left in `r10d` against "
                             f"the {wanted} parameter{'s' if wanted != 1 else ''} this function takes; a mismatch "
                             f"would jump to `abort_type`.")
        reads = [line for line in texts if line.mnemonic == "mov" and len(line.operands) == 2
                 and (_asm.rbp_offset(line.operands[1]) or 0) > 0]
        if reads:
            parts.append(f"{len(reads)} `mov` read{'s' if len(reads) > 1 else ''} above rbp: stack argument *i* "
                         f"is at `rbp+{2 * WORD}+{WORD}*i`, just above the saved rbp and the return address.")
        if not reads and not self.pending_calls:
            parts.append(f"Only registers and frame slots change here; rsp stays at `{hex_addr(self.rsp)}`.")
        if self.pending_calls:
            targets = ", ".join(f"`call {call['target']}`" for call in self.pending_calls)
            mods = sorted({call["mod"] for call in self.pending_calls})
            aligned = all(call["ok"] for call in self.pending_calls)
            each = "runs" if len(self.pending_calls) == 1 else "each run"
            parts.append(f"{targets} {each} with rsp {' or '.join(map(str, mods))} mod {STACK_ALIGN}"
                         f"{' (aligned)' if aligned else ' (not always aligned)'}. A runtime helper returns with "
                         f"rsp unchanged, but may change any caller-saved register, so those show `?` afterwards.")
        self._record(self.pending, f"{frame}", " ".join(parts), self.pending_calls)
        self.pending, self.pending_calls = [], []

    def _record(self, at: list[tuple[int, int]], label: str, note: str, calls: list[dict] | None = None) -> None:
        """Store one step with a snapshot of the registers and the stack.

        Args:
            at: (block, line index) pairs to highlight.
            label: Short label: the function running.
            note: Markdown explaining the step.
            calls: Calls made in the step: target, rsp mod 16, whether aligned.
        """
        if not self.recording:
            return
        regs = {}
        for reg in SHOWN_REGS:
            name = "r10d" if reg == "r10" else reg
            regs[name] = self.regs[reg].text
        self.steps.append({
            "at": [[b, i] for b, i in at],
            "label": label,
            "note": self.ctx.inline(note),
            "regs": regs,
            "rows": self._rows(),
            "mod": self.rsp % STACK_ALIGN,
            "calls": calls or [],
        })

    def _rows(self) -> list[dict]:
        """Draw the live stack, from the first cell down to rsp.

        Returns:
            Rows, highest address first: written cells, and runs of unwritten
            reserved space collapsed into one row each.
        """
        rows: list[dict] = []
        rbp = self.regs["rbp"].addr
        gap_start = gap_owner = None
        addr = ENTRY_RSP
        while addr >= self.rsp:
            cell = self.mem.get(addr)
            if cell is None:
                owner = next((f.fn for f in self.frames if f.low is not None and f.low <= addr < (f.rbp or 0)), "")
                if gap_start is None or owner != gap_owner:
                    if gap_start is not None:
                        rows.append(self._gap(gap_start, addr + WORD, gap_owner))
                    gap_start, gap_owner = addr, owner
            else:
                if gap_start is not None:
                    rows.append(self._gap(gap_start, addr + WORD, gap_owner))
                    gap_start = None
                rows.append({"addr": hex_addr(addr), "text": cell.value.text, "role": cell.role,
                             "kind": cell.kind, "owner": cell.owner,
                             "rsp": addr == self.rsp, "rbp": addr == rbp})
            addr -= WORD
        if gap_start is not None:
            rows.append(self._gap(gap_start, self.rsp, gap_owner))
        return rows

    def _gap(self, high: int, low: int, owner: str) -> dict:
        """One row for a run of reserved but unwritten cells.

        Args:
            high: Highest address in the run.
            low: Lowest address in the run.
            owner: The frame the space belongs to.

        Returns:
            The row.
        """
        size = high - low + WORD
        return {"addr": hex_addr(high), "text": f"{size:,} bytes reserved, not written yet", "role": "",
                "kind": "gap", "owner": owner, "rsp": low == self.rsp, "rbp": False}

    # -- execution

    def run(self) -> dict:
        """Execute from runtime.s's `main` until the trace ends.

        Returns:
            The trace for the widget.

        Raises:
            SourceError: If execution meets an instruction outside the model,
                takes a jump the model does not expect, or never starts or stops
                recording.
        """
        block, index = self.by_symbol[ENTRY_SYMBOL], 0
        self.frames.append(FrameInfo(ENTRY_SYMBOL))
        for _ in range(MAX_LINES):
            if block is None:
                break
            line = self.blocks[block].lines[index]
            in_main_main = self.blocks[block].symbol == MAIN_MAIN
            if not self.recording and in_main_main and self.spec.start and re.search(self.spec.start, line.text):
                self.recording = True
            block, index, stop = self._step(block, index, line)
            if stop or (self.recording and in_main_main and self.spec.stop and line.is_instruction
                        and re.search(self.spec.stop, line.text)):
                self._flush()
                break
        else:
            raise SourceError(f"callframe {self.spec.key}: no end after {MAX_LINES} lines")
        if not self.steps:
            raise SourceError(f"callframe {self.spec.key}: nothing recorded")
        return self._result()

    def _step(self, block: int, index: int, line: _asm.Line) -> tuple[int | None, int, bool]:
        """Execute one line.

        Args:
            block: Current block.
            index: Line index in it.
            line: The line.

        Returns:
            The next (block, index), and whether the trace has finished.
        """
        here = (block, index)
        code = self.blocks[block]
        if line.label and line.label.startswith(BODY_LABEL):
            return self._skip_body(block, index, line)
        if line.label or line.is_comment_only:
            self._flush()
            if line.is_comment_only:
                self.heading = line.comment
            return block, index + 1, False
        if not line.is_instruction:
            return block, index + 1, False
        op, args = line.mnemonic, line.operands
        frame = self._frame()
        if op == "push":
            self._flush()
            value = self._operand(args[0], line)
            self._set_rsp(self.rsp - WORD)
            if args[0] == "rbp":
                self.mem[self.rsp] = Cell(value, "saved rbp", "rbp", frame.fn)
                note = ("`push rbp` moves rsp down 8 bytes and stores the caller's frame base there. "
                        "`pop rbp` will put it back just before `ret`.")
            else:
                arg_no = int(re.search(r"arg(\d+)", line.comment).group(1)) if "arg" in line.comment else None
                role = f"arg {arg_no}" if arg_no is not None else "pushed value"
                self.mem[self.rsp] = Cell(value, role, "arg", frame.fn)
                note = (f"`push` stores {role} ({value.text}) 8 bytes below the old rsp. Arguments are pushed last "
                        f"to first, so argument 0 ends up nearest the return address.")
            self._record([here], frame.fn, note)
            return block, index + 1, False
        if op == "pop":
            self._flush()
            cell = self.mem.get(self.rsp)
            self.regs[_asm.register(args[0])] = cell.value if cell else Value(UNKNOWN)
            self._set_rsp(self.rsp + WORD)
            self._record([here], frame.fn, f"`pop {args[0]}` reloads the saved value and moves rsp up 8 bytes. "
                                           f"rsp now points at the return address `call` pushed.")
            return block, index + 1, False
        if op in ("sub", "add") and args[0] == "rsp":
            self._flush()
            amount = _asm.immediate(args[1])
            if amount is None:
                raise _asm.unsupported(line, "callframe")
            if op == "sub":
                self._set_rsp(self.rsp - amount)
                if frame.rbp is not None and frame.low is None and self.rsp < frame.rbp - WORD:
                    frame.low = self.rsp
                    self.frame_sizes[frame.fn] = amount
                    nvars = len(frame.slots)
                    named = f"{nvars} variable slot{'s' if nvars != 1 else ''}"
                    if frame.ret_offset:
                        named += ", one return-value slot"
                    note = (f"One `sub` reserves all {amount:,} bytes of {frame.fn}'s frame: {named}, "
                            f"and room for every temporary the body can need. "
                            f"{amount:,} is a multiple of {STACK_ALIGN}, so rsp is still aligned, and it does not "
                            f"move again until the epilogue.")
                else:
                    self.mem[self.rsp] = Cell(Value("(never read)"), "pad", "pad", frame.fn)
                    note = (f"An 8-byte pad, pushed first: an odd number of 8-byte stack arguments would leave rsp "
                            f"8 bytes off a multiple of {STACK_ALIGN} at the call.")
            else:
                self._set_rsp(self.rsp + amount)
                note = (f"The caller drops the {amount // WORD} cells it pushed (arguments and pad). The arguments' "
                        f"references were adopted by the callee and released in its epilogue, so nothing is "
                        f"released here.")
            self._record([here], frame.fn, note)
            return block, index + 1, False
        if op == "mov" and args == ["rbp", "rsp"]:
            self._flush()
            self.regs["rbp"] = addr_value(self.rsp)
            frame.rbp = self.rsp
            self._record([here], frame.fn, "`mov rbp, rsp`: rbp now marks this frame. Its slots are addressed as "
                                           "`rbp` minus a multiple of 8, stack arguments as `rbp+16` and up.")
            return block, index + 1, False
        if op == "mov" and args == ["rsp", "rbp"]:
            self._flush()
            self._set_rsp(self.regs["rbp"].addr)
            self._record([here], frame.fn, "`mov rsp, rbp` drops the whole frame in one instruction: every slot "
                                           "and temporary is gone, and rsp points at the saved rbp.")
            return block, index + 1, False
        if op == "call":
            return self._call(block, index, line)
        if op == "ret":
            self._flush()
            cell = self.mem.get(self.rsp)
            self._set_rsp(self.rsp + WORD)
            self.frames.pop()
            if cell is None or cell.value.resume is None:
                self._record([here], frame.fn, "`ret` pops the return address and jumps there: back into libc's "
                                               "start-up code, which exits the process with `main`'s return value, 0.")
                return None, 0, True
            self.heading = ""
            caller = self.blocks[cell.value.resume[0]].symbol
            self._record([here], frame.fn, f"`ret` pops the return address and continues in {caller}, right "
                                           f"after its `call`. rsp is back where it was before the call.")
            return cell.value.resume[0], cell.value.resume[1], False
        if op == "jmp":
            self.pending.append(here)
            return block, code.labels[args[0]], False
        if op in ("je", "jne"):
            self.pending.append(here)
            taken = self.flag_equal if op == "je" else not self.flag_equal
            if taken:
                if args[0] not in code.labels:
                    raise SourceError(f"callframe {self.spec.key}: line {line.number} jumps to {args[0]}")
                return block, code.labels[args[0]], False
            return block, index + 1, False
        if op == "cmp":
            left, right = self._operand(args[0], line), self._operand(args[1], line)
            if left.number is None or right.number is None:
                raise _asm.unsupported(line, "callframe")
            self.flag_equal = left.number == right.number
            self.pending.append(here)
            return block, index + 1, False
        self._plain(line, frame)
        self.pending.append(here)
        return block, index + 1, False

    def _plain(self, line: _asm.Line, frame: FrameInfo) -> None:
        """Execute an instruction that moves a value and leaves rsp alone.

        Args:
            line: The instruction.
            frame: The current frame.

        Raises:
            SourceError: If the instruction is outside the model.
        """
        op, args = line.mnemonic, line.operands
        if op == "xor" and len(args) == 2 and args[0] == args[1] and _asm.register(args[0]):
            self.regs[_asm.register(args[0])] = num_value(0)
            return
        if op == "lea" and len(args) == 2 and _asm.register(args[0]):
            symbol = _asm.rip_symbol(args[1])
            if symbol is None:
                raise _asm.unsupported(line, "callframe")
            text = {"aython_none": "→ None (immortal)"}.get(symbol, f"→ {symbol}")
            self.regs[_asm.register(args[0])] = Value(text)
            return
        if op in ("mov", "movabs") and len(args) == 2:
            dest, src = args
            offset = _asm.rbp_offset(dest)
            if offset is not None:
                role, kind = self._role(offset)
                self.mem[frame.rbp + offset] = Cell(self._operand(src, line), role, kind, frame.fn)
                return
            reg = _asm.register(dest)
            if reg:
                self.regs[reg] = self._operand(src, line)
                return
        raise _asm.unsupported(line, "callframe")

    def _call(self, block: int, index: int, line: _asm.Line) -> tuple[int, int, bool]:
        """Execute a `call`: into generated code it is followed, into the runtime it is one step.

        Args:
            block: Current block.
            index: Line index of the call.
            line: The call.

        Returns:
            The next (block, index), and False.
        """
        target = line.operands[0]
        mod = self.rsp % STACK_ALIGN
        call = {"target": target, "mod": mod, "ok": mod == 0}
        frame = self._frame()
        if target in self.by_symbol:
            self._flush()
            self._set_rsp(self.rsp - WORD)
            resume = Value(f"into {frame.fn}, after call {target}", resume=(block, index + 1))
            self.mem[self.rsp] = Cell(resume, "return address", "ret", frame.fn)
            callee = target
            slots, ret_offset, _ = self.maps.get(callee, ({}, None, 0))
            self.frames.append(FrameInfo(callee, slots=dict(slots), ret_offset=ret_offset))
            self.heading = ""
            self._record([(block, index)], frame.fn,
                         f"`call {target}` runs with rsp {mod} mod {STACK_ALIGN}"
                         f"{' (aligned, as the ABI requires)' if mod == 0 else ' (misaligned)'}. It pushes the "
                         f"address of the next instruction, 8 bytes, and jumps: {target} starts with rsp 8 bytes "
                         f"off a multiple of {STACK_ALIGN}.", [call])
            return self.by_symbol[target], 0, False
        self.pending.append((block, index))
        self.pending_calls.append(call)
        result = self._helper_result(target)
        for reg in CALLER_SAVED:
            self.regs[reg] = Value(UNKNOWN)
        self.regs["rax"] = result
        return block, index + 1, False

    def _helper_result(self, target: str) -> Value:
        """What a runtime helper leaves in rax, as far as the trace needs to know.

        Args:
            target: The helper's symbol.

        Returns:
            The value.
        """
        if target == "int_new":
            n = self.regs["rdi"].number
            return int_box(n) if n is not None else Value("→ new int")
        if target == "aython_incref":
            return self.regs["rdi"]
        return Value(UNKNOWN)

    def _skip_body(self, block: int, index: int, line: _asm.Line) -> tuple[int, int, bool]:
        """Skip a user function's body, from its `.Lbody_` label to its `.Lret_` label.

        Args:
            block: Current block.
            index: Index of the `.Lbody_` label.
            line: The label line.

        Returns:
            The position of the `.Lret_` label, and False.
        """
        self._flush()
        code = self.blocks[block]
        fn = line.label[len(BODY_LABEL):]
        end = code.labels.get(RET_LABEL + fn)
        if end is None:
            raise SourceError(f"callframe {self.spec.key}: {fn} has no {RET_LABEL}{fn} label")
        frame = self._frame()
        if frame.ret_offset is not None:
            frame_value = Value(f"→ {fn[len(FN_PREFIX):]}(...)'s result (owned)")
            self.mem[frame.rbp - frame.ret_offset] = Cell(frame_value, "return-value slot", "slot", frame.fn)
        self.regs["rax"] = Value(UNKNOWN)
        self._record([(block, index), (block, end)], frame.fn,
                     f"The body of {fn} runs here ({end - index - 1} lines, not stepped through). Its own calls push "
                     f"and pop below this frame and leave rsp where it was. Every `return` parks the result in "
                     f"the return-value slot and jumps to `{RET_LABEL}{fn}`.")
        self.heading = ""
        return block, end, False

    def _result(self) -> dict:
        """Package the trace for the widget and the page.

        Returns:
            The trace.

        Raises:
            SourceError: If a recorded frame size differs from codegen's formula.
        """
        frames = []
        for symbol, size in self.frame_sizes.items():
            if symbol == ENTRY_SYMBOL:
                continue
            slots, ret_offset, nodes = self.maps[symbol]
            expected = _expected_frame(len(slots), 1 if ret_offset else 0, nodes)
            if expected != size:
                raise SourceError(f"callframe {self.spec.key}: {symbol} reserves {size} bytes, but codegen's "
                                  f"formula gives {expected}; docsite/figures/machine.py needs updating")
            frames.append({"fn": symbol, "bytes": size, "slots": len(slots) + (1 if ret_offset else 0),
                           "nodes": nodes})
        used = sorted({b for step in self.steps for b, _ in step["at"]})
        renumber = {b: n for n, b in enumerate(used)}
        blocks, where = [], {}
        for b in used:
            lines, positions = self._shown_lines(b)
            blocks.append({"title": self.blocks[b].title, "lines": lines})
            where.update({(b, i): pos for i, pos in positions.items()})
        steps = [dict(step, at=[[renumber[b], where[(b, i)]] for b, i in step["at"]]) for step in self.steps]
        return {"key": self.spec.key, "title": self.spec.title, "program": self.spec.program,
                "blocks": blocks, "steps": steps, "frames": frames}

    def _shown_lines(self, block: int) -> tuple[list[list], dict[int, int]]:
        """Choose which lines of a block the widget lists.

        Lines some step highlights are kept, with `LISTING_CONTEXT` lines either
        side; every other run of lines (a function body the trace skips, the
        general-mode binding a fast call never enters) becomes one marker line
        saying how many lines it stands for.

        Args:
            block: Index of the block.

        Returns:
            The listed lines, each [line number in its file, highlighted HTML],
            or [None, marker text]; and a map from a kept line's index in the
            block to its position in the listing.
        """
        code = self.blocks[block].lines
        hit = {i for step in self.steps for b, i in step["at"] if b == block}
        keep = {j for i in hit for j in range(i - LISTING_CONTEXT, i + LISTING_CONTEXT + 1) if 0 <= j < len(code)}
        lines, positions, skipped = [], {}, 0
        for i, line in enumerate(code):
            if i not in keep:
                skipped += 1
                continue
            if skipped:
                lines.append([None, f"⋯ {skipped} line{'s' if skipped > 1 else ''} not listed ⋯"])
                skipped = 0
            positions[i] = len(lines)
            lines.append([line.number, highlight(line.text, "gas").rstrip("\n")])
        if skipped:
            lines.append([None, f"⋯ {skipped} line{'s' if skipped > 1 else ''} not listed ⋯"])
        return lines, positions


def _jo_count(ctx) -> int:
    """Count the `jo` (jump if overflow) instructions in runtime.s.

    Args:
        ctx: The build context.

    Returns:
        The count.

    Raises:
        SourceError: If there are none.
    """
    count = sum(1 for line in _asm.parse(ctx.repo.runtime_text()) if line.mnemonic == "jo")
    if not count:
        raise SourceError("runtime.s: no jo instructions found")
    return count


def _constants_listing(ctx, rel: str, names: tuple[str, ...]) -> str:
    """List module-level assignments of a Python file with the comment above the first one.

    Args:
        ctx: The build context.
        rel: The file.
        names: Names assigned at module level, in file order.

    Returns:
        The listing's HTML.

    Raises:
        SourceError: If a name is not assigned at module level.
    """
    tree = ast.parse(ctx.repo.read(rel))
    spans = []
    for name in names:
        node = next((n for n in tree.body if isinstance(n, ast.Assign)
                     and any(isinstance(t, ast.Name) and t.id == name for t in n.targets)), None)
        if node is None:
            raise SourceError(f"{rel}: no module-level assignment to {name}")
        spans.append((node.lineno, node.end_lineno))
    lines = ctx.repo.read(rel).splitlines()
    first = _asm.comment_block_start(lines, spans[0][0] - 1) + 1
    return _asm.listing_html(ctx, rel, first, spans[-1][1], "python", ", ".join(names))


def collect(ctx) -> dict:
    """Trace each call sequence in `TRACES` and gather codegen's frame constants.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "rules": codegen's frame constants; "traces": one trace per `TRACES`
        entry; "by_key": each trace's title, program, frames and step count by
        key, for pages; "listings": code listings the page helpers cannot cut
        by name ("reg_args": codegen's REG_ARG_ORDER and GENERAL_ARGC); "jo_count"; "entry_rsp" (the illustrative
        starting address, as text).

    Raises:
        SourceError: If a trace cannot be made (see `Tracer.run`).
    """
    traces = [Tracer(ctx, spec).run() for spec in TRACES]
    rules = {
        "word": WORD,
        "align": STACK_ALIGN,
        "slots_per_node": codegen.SLOTS_PER_NODE,
        "spare_slots": codegen.SPARE_SLOTS,
        "exc_save_slots": codegen.EXC_SAVE_SLOTS,
        "reg_args": list(codegen.REG_ARG_ORDER),
        "general_argc": codegen.GENERAL_ARGC,
    }
    by_key = {t["key"]: {"title": t["title"], "program": t["program"], "frames": t["frames"],
                         "steps": len(t["steps"])} for t in traces}
    listings = {"reg_args": _constants_listing(ctx, "src/aython/codegen.py", ("REG_ARG_ORDER", "GENERAL_ARGC"))}
    return {"rules": rules, "traces": traces, "by_key": by_key, "listings": listings,
            "jo_count": _jo_count(ctx), "entry_rsp": hex_addr(ENTRY_RSP)}

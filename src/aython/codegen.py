"""Intel-syntax GAS emitter for straight-line MVP programs.

Generates one ``main_main`` function with a single flat frame: slot
``k`` (0-based) lives at ``[rbp - 8*(k+1)]`` and holds an owned object
pointer. Expression temporaries live above the variable slots at
``[rbp - 8*(nvars + t + 1)]``. The frame size is a fixed,
statically-computed upper bound (``4 * nodes + spare``), so ``rsp``
never moves after the prologue and every pre-call ``rsp`` is
16-aligned. Runtime helpers borrow all inputs and return new owned
references; the generated code shows every ownership transfer as an
explicit ``aython_incref``/``aython_decref`` call.

Every emitted line carries a trailing ``#`` comment saying what it does
and, where ownership moves, whose reference is whose. Labels and
directives get their own comment lines. Reading one generated file top
to bottom teaches the whole runtime contract.
"""

import ast
import logging
from dataclasses import dataclass

log = logging.getLogger(__name__)

# Machine model: 8-byte slots, 16-byte stack alignment (SysV).
WORD_SIZE = 8
FRAME_ALIGN = 16
# Conservative temp bound: no emitter level needs more than this many
# slots per AST node along any root-to-leaf path.
SLOTS_PER_NODE = 4
# Extra temp slots beyond the bound, for result saves.
SPARE_SLOTS = 8

# Slots reserved at the emitter's own level before recursing deeper.
OWN_BINOP = 3
OWN_SUBSCRIPT = 3
OWN_UNARY = 1
OWN_LEN = 1
OWN_LIST = 2
OWN_APPEND = 2
OWN_ASSIGN = 1
OWN_IF_TEST = 2

# Suffixes for generated branch labels. Handed out by _next_label, which
# counts up from 1 per generate() call. Module-global rather than threaded
# through every emitter: generation is single-threaded, one program at a
# time, and the reset in generate() keeps programs independent.
_label_seq = 0


def _next_label() -> int:
    """Hand out a fresh numeric suffix for generated branch labels.

    Returns:
        A positive integer unique within the current program.
    """
    global _label_seq
    _label_seq += 1
    return _label_seq

# Runtime helpers: arithmetic, all borrowed in, new owned reference out.
RUNTIME_INT_NEW = "int_new"
RUNTIME_INT_ADD = "int_add"
RUNTIME_INT_SUB = "int_sub"
RUNTIME_INT_MUL = "int_mul"
RUNTIME_INT_FLOORDIV = "int_floordiv"
RUNTIME_INT_MOD = "int_mod"
RUNTIME_INT_NEG = "int_neg"
RUNTIME_NOT = "aython_not"
# Runtime helpers: comparisons, same ownership convention.
RUNTIME_CMP_LT = "obj_lt"
RUNTIME_CMP_LE = "obj_le"
RUNTIME_CMP_EQ = "obj_eq"
RUNTIME_CMP_NE = "obj_ne"
RUNTIME_CMP_GT = "obj_gt"
RUNTIME_CMP_GE = "obj_ge"
# Runtime helpers: objects and output.
RUNTIME_INCREF = "aython_incref"
RUNTIME_DECREF = "aython_decref"
RUNTIME_LIST_NEW = "list_new"
RUNTIME_LIST_APPEND = "list_append"
RUNTIME_LIST_LOAD = "list_load"
RUNTIME_LIST_STORE = "list_store"
RUNTIME_OBJ_LEN = "obj_len"
RUNTIME_PRINT_OBJ = "aython_print_obj"
RUNTIME_PRINT_SPACE = "aython_print_space"
RUNTIME_PRINT_NEWLINE = "aython_print_newline"
# Immortal singletons owned by the runtime; incref/decref are no-ops.
SINGLETON_NONE = "aython_none"
SINGLETON_TRUE = "aython_true"
SINGLETON_FALSE = "aython_false"

_BINOP_HELPERS = {
    ast.Add: RUNTIME_INT_ADD,
    ast.Sub: RUNTIME_INT_SUB,
    ast.Mult: RUNTIME_INT_MUL,
    ast.FloorDiv: RUNTIME_INT_FLOORDIV,
    ast.Mod: RUNTIME_INT_MOD,
}
_CMP_HELPERS = {
    ast.Lt: RUNTIME_CMP_LT,
    ast.LtE: RUNTIME_CMP_LE,
    ast.Eq: RUNTIME_CMP_EQ,
    ast.NotEq: RUNTIME_CMP_NE,
    ast.Gt: RUNTIME_CMP_GT,
    ast.GtE: RUNTIME_CMP_GE,
}
_AUG_HELPERS = {
    ast.Add: RUNTIME_INT_ADD,
    ast.Sub: RUNTIME_INT_SUB,
    ast.Mult: RUNTIME_INT_MUL,
}


class CodegenError(Exception):
    """Raised when a validated tree cannot be emitted (internal error)."""


@dataclass(frozen=True)
class Frame:
    """Read-only frame layout for one program.

    Args:
        var_index: Mapping of variable name to 0-based slot number.
        nvars: Number of variable slots in the frame.
    """

    var_index: dict[str, int]
    nvars: int


def generate(tree: ast.Module, variables: list[str]) -> str:
    """Emit complete assembly text for a validated program.

    Args:
        tree: Validated module; every node passed ``frontend`` checks.
        variables: Variable names in first-appearance order.

    Returns:
        Full Intel-syntax GAS source defining global ``main_main``.

    Raises:
        CodegenError: If an unexpected node reaches the emitter.
    """
    frame = Frame(var_index={name: i for i, name in enumerate(variables)}, nvars=len(variables))
    global _label_seq
    _label_seq = 0  # branch labels start over for each program
    total_nodes = sum(1 for _ in ast.walk(tree))
    temp_slots = SLOTS_PER_NODE * total_nodes + SPARE_SLOTS
    frame_bytes = _align_up((frame.nvars + temp_slots) * WORD_SIZE, FRAME_ALIGN)
    log.debug("codegen: nvars=%d nodes=%d frame=%d", frame.nvars, total_nodes, frame_bytes)
    lines = _header_lines()
    lines += _prologue_lines(frame, frame_bytes)
    for node in tree.body:
        lines += _emit_stmt(node, frame, 0)
    lines += _epilogue_lines(frame)
    lines += _footer_lines()
    return "\n".join(lines) + "\n"


def _align_up(value: int, align: int) -> int:
    """Round ``value`` up to a multiple of ``align``.

    Args:
        value: Byte count to round up.
        align: Power-of-two alignment in bytes.

    Returns:
        The smallest multiple of ``align`` not less than ``value``.
    """
    return ((value + align - 1) // align) * align


def _slot(frame: Frame, name: str) -> str:
    """Render the memory operand for a variable slot.

    Args:
        frame: Frame layout holding the variable index.
        name: Variable whose slot to address.

    Returns:
        A string like ``[rbp-16]`` addressing the 8-byte slot.
    """
    return f"[rbp-{WORD_SIZE * (frame.var_index[name] + 1)}]"


def _temp(frame: Frame, depth: int) -> str:
    """Render the memory operand for temporary ``depth``.

    Args:
        frame: Frame layout giving the variable area size.
        depth: 0-based temporary index above the variable slots.

    Returns:
        A string like ``[rbp-40]`` addressing the 8-byte temp slot.
    """
    return f"[rbp-{WORD_SIZE * (frame.nvars + depth + 1)}]"


def _header_lines() -> list[str]:
    """Emit the file header and ``main_main`` declaration.

    Returns:
        Assembly lines up to and including the function label.
    """
    return [
        ".intel_syntax noprefix  # numbers/names need no % or $ prefixes below",
        ".text  # following symbols live in the executable code section",
        ".globl main_main  # the runtime's _start calls into this symbol",
        ".type main_main, @function  # marks it as code (not data) for the linker",
        ".p2align 4  # align the entry to 16 bytes for efficient fetching",
        "main_main:  # runtime calls here with no args; we own the frame below",
    ]


def _prologue_lines(frame: Frame, frame_bytes: int) -> list[str]:
    """Emit the single frame setup and slot initialization.

    Every variable slot starts as a borrowed reference to the immortal
    ``None`` singleton, so use-before-assign reads ``None`` instead of
    dereferencing null. Straight-line corpus programs never do this.

    Args:
        frame: Frame layout with the variable slots to initialize.
        frame_bytes: Total bytes to subtract from ``rsp`` (16-aligned).

    Returns:
        Assembly lines for ``push rbp`` through slot initialization.
    """
    lines = [
        "# prologue: single flat frame, rsp stays fixed below",
        "push rbp  # save the caller's frame base on the stack",
        "mov rbp, rsp  # our frame base = current stack top",
        f"sub rsp, {frame_bytes}  # carve all variable + temp slots at once (fixed size)",
    ]
    if frame.nvars:
        lines.append(f"lea rax, {SINGLETON_NONE}[rip]  # rax = immortal None (borrowed, never freed)")
        for name in frame.var_index:
            lines.append(f"mov {_slot(frame, name)}, rax  # init {name} = None (borrowed ref, no incref needed)")
    return lines


def _epilogue_lines(frame: Frame) -> list[str]:
    """Emit local cleanup and return.

    Args:
        frame: Frame layout whose slots are released in order.

    Returns:
        Assembly lines releasing every slot, tearing down the frame,
        and returning to the runtime ``_start`` caller.
    """
    lines = ["# epilogue: release every local (no-op on singletons)"]
    for name in frame.var_index:
        lines.append(f"mov rdi, {_slot(frame, name)}  # rdi = {name}'s final object (borrowed for the call)")
        lines.append(f"call {RUNTIME_DECREF}  # release our ownership of {name}")
    lines += [
        "mov rsp, rbp  # drop the whole frame in one step (temps die with it)",
        "pop rbp  # restore the caller's frame base",
        "ret  # back to _start, which exits the process",
    ]
    return lines


def _footer_lines() -> list[str]:
    """Emit the required GNU-stack note.

    Returns:
        The single section line marking the stack non-executable.
    """
    return ['.section .note.GNU-stack,"",@progbits  # tell ld this code needs no executable stack']


def _line_no(node: ast.AST) -> int:
    """Fetch a node's source line for debug comments.

    Args:
        node: Any AST node, possibly without position info.

    Returns:
        The 1-based line number, or 0 when unavailable.
    """
    return getattr(node, "lineno", 0)


def _emit_stmt(node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit code for one validated statement.

    Args:
        node: ``Assign``, ``AugAssign``, or ``Expr``-of-call.
        frame: Frame layout for slots and temps.
        depth: Temp base; statement emission always starts at 0.

    Returns:
        Assembly lines executing the statement.

    Raises:
        CodegenError: On any other statement kind (frontend bug).
    """
    if isinstance(node, ast.Assign):
        target = node.targets[0]
        if isinstance(target, ast.Name):
            return _emit_assign_name(target.id, node.value, node, frame, depth)
        if isinstance(target, ast.Subscript):
            return _emit_assign_subscript(target, node.value, node, frame, depth)
    elif isinstance(node, ast.AugAssign):
        return _emit_augassign(node, frame, depth)
    elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
        return _emit_call_stmt(node.value, node, frame, depth)
    elif isinstance(node, ast.If):
        return _emit_if(node, frame, depth)
    elif isinstance(node, ast.While):
        return _emit_while(node, frame, depth)
    raise CodegenError(f"unexpected statement {type(node).__name__}")


def _emit_assign_name(name: str, value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``name = value`` with release-old/compute/store ordering.

    The new value is fully computed (and spilled) before the old slot
    is released, so self-assignment ``x = x`` stays alive.

    Args:
        name: Assignment target variable.
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines performing the assignment.
    """
    spill = _temp(frame, depth)
    lines = [f"# line {_line_no(node)}: {name} = <expr> (release old, compute new, store)"]
    lines += _emit_expr(value, frame, depth + OWN_ASSIGN)
    lines += [
        f"mov {spill}, rax  # park the new owned value where calls cannot clobber it",
        f"mov rdi, {_slot(frame, name)}  # rdi = old {name} (borrowed for the call)",
        f"call {RUNTIME_DECREF}  # release old {name}; may free it right here",
        f"mov rax, {spill}  # rax = new value again (survived the call in memory)",
        f"mov {_slot(frame, name)}, rax  # {name} now owns the new value",
    ]
    return lines


def _emit_assign_subscript(target: ast.Subscript, value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[i] = value`` via the ``list_store`` helper.

    Args:
        target: Validated store-context subscript with a ``Name`` base.
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines performing the element store.
    """
    base = target.value
    assert isinstance(base, ast.Name)
    t_base, t_idx, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    lines = [f"# line {_line_no(node)}: {base.id}[i] = <expr> (eval base, index, value, then store)"]
    lines += _emit_expr(base, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the borrowed-then-owned list pointer")
    lines += _emit_expr(target.slice, frame, sub)
    lines.append(f"mov {t_idx}, rax  # park the owned index object")
    lines += _emit_expr(value, frame, sub)
    lines.append(f"mov {t_val}, rax  # park the owned new element")
    lines += [
        f"mov rdi, {t_base}  # arg1 = list (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"mov rdx, {t_val}  # arg3 = new element (helper takes its own incref)",
        f"call {RUNTIME_LIST_STORE}  # items[i] = value; old element released inside",
        f"mov rdi, {t_base}  # release our reference to the list",
        f"call {RUNTIME_DECREF}  # (list itself is untouched; only our temp ref dies)",
        f"mov rdi, {t_idx}  # release our reference to the index object",
        f"call {RUNTIME_DECREF}  # index was single-use; usually freed here",
        f"mov rdi, {t_val}  # release our reference to the stored value",
        f"call {RUNTIME_DECREF}  # the list still holds its own incref from the store",
    ]
    return lines


def _emit_augassign(node: ast.AugAssign, frame: Frame, depth: int) -> list[str]:
    """Emit ``x +=/-=/*= e`` as ``x = x OP e``.

    Args:
        node: Validated ``AugAssign`` with a ``Name`` target.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines performing the read-modify-write.
    """
    assert isinstance(node.target, ast.Name)
    helper = _AUG_HELPERS[type(node.op)]
    name = node.target.id
    loader = ast.Name(id=name, ctx=ast.Load())
    lines = [f"# line {_line_no(node)}: {name} {type(node.op).__name__}= <expr> (read {name}, apply op, store back)"]
    lines += _emit_binary(helper, loader, node.value, frame, depth + OWN_ASSIGN)
    spill = _temp(frame, depth)
    lines += [
        f"mov {spill}, rax  # park the recomputed owned value across the decref call",
        f"mov rdi, {_slot(frame, name)}  # rdi = old {name}",
        f"call {RUNTIME_DECREF}  # release old {name}",
        f"mov rax, {spill}  # rax = recomputed value again",
        f"mov {_slot(frame, name)}, rax  # {name} now owns it",
    ]
    return lines


def _emit_if(node: ast.If, frame: Frame, depth: int) -> list[str]:
    """Emit ``if``/``elif``/``else`` with normalized truthiness.

    The test can be any supported expression, not just a comparison, so
    it is normalized first: one ``aython_not`` call turns any value into
    an immortal bool, and comparing that against immortal ``False``
    decides the branch. ``elif`` needs no special case: the parser nests
    it as an ``If`` inside ``orelse``, and recursion emits it. Joining
    needs no merge logic: variables live in memory slots, and every
    statement releases-then-stores atomically, so both paths agree on
    ownership by construction. Temps are dead by branch time (each
    statement releases its own), so bodies reuse the same slots.

    The one rule the layout obeys: no call sits between the final ``cmp``
    and its conditional jump (calls clobber flags), so the test value is
    parked, released, reloaded, compared, and jumped in that order.

    Args:
        node: Validated ``If`` with test, body, and orelse branches.
        frame: Frame layout for slots and temps.
        depth: Temp base for the test (two slots: value, normalized).

    Returns:
        Assembly lines executing exactly one branch.
    """
    n = _next_label()
    t_val, t_norm = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_IF_TEST
    lines = [f"# line {_line_no(node)}: if <test>: (normalize truthiness, run one branch)"]
    lines += _emit_expr(node.test, frame, sub)
    lines += [
        f"mov {t_val}, rax  # park the owned test value",
        f"mov rdi, {t_val}  # arg = test value (helper borrows it)",
        f"call {RUNTIME_NOT}  # rax = owned immortal (!test): False means truthy",
        f"mov {t_norm}, rax  # park the normalized negation",
        f"mov rdi, {t_val}  # release the original test value",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_norm}  # release the normalized bool too",
        f"call {RUNTIME_DECREF}  # no-op for immortals, kept uniform",
        f"mov rax, {t_norm}  # reload (!test): calls above clobbered rax AND flags",
        f"lea rcx, {SINGLETON_FALSE}[rip]  # rcx = immortal False address",
        f"cmp rax, rcx  # !test == False means the test was truthy; the jump reads these flags",
    ]
    if node.orelse:
        lines += [f"je .Lif_then_{n}  # truthy test runs first; else-branch falls through"]
        for stmt in node.orelse:
            lines += _emit_stmt(stmt, frame, depth)
        lines += [
            f"jmp .Lif_end_{n}  # else ran; skip the then-branch",
            f".Lif_then_{n}:  # truthy tests land here",
        ]
        for stmt in node.body:
            lines += _emit_stmt(stmt, frame, depth)
        lines.append(f".Lif_end_{n}:  # both paths rejoin; slots agree by construction")
    else:
        lines += [f"jne .Lif_end_{n}  # falsy test skips the body"]
        for stmt in node.body:
            lines += _emit_stmt(stmt, frame, depth)
        lines.append(f".Lif_end_{n}:  # rejoin; nothing was assigned on the skipped path")
    return lines


def _emit_while(node: ast.While, frame: Frame, depth: int) -> list[str]:
    """Emit a ``while`` loop with normalized truthiness per iteration.

    Same test machinery as ``if``: one ``aython_not`` plus a
    False-identity compare, with no call between the compare and its
    jump. Loop-carried values need no special handling: assignments
    inside the body release-then-store into the same slots the test
    reads, so every iteration sees the previous one's results, exactly
    like straight-line reassignment. Temps are dead at every label
    boundary (each statement releases its own), so the test and the body
    safely reuse the same slots on every pass.

    Args:
        node: Validated ``While`` with test and body (no ``else``).
        frame: Frame layout for slots and temps.
        depth: Temp base for the test (two slots: value, normalized).

    Returns:
        Assembly lines looping while the test is truthy.
    """
    n = _next_label()
    t_val, t_norm = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_IF_TEST
    lines = [f"# line {_line_no(node)}: while <test>: (normalize, run body, repeat)"]
    lines.append(f".Lwhile_top_{n}:  # every iteration starts here, reading current slots")
    lines += _emit_expr(node.test, frame, sub)
    lines += [
        f"mov {t_val}, rax  # park the owned test value",
        f"mov rdi, {t_val}  # arg = test value (helper borrows it)",
        f"call {RUNTIME_NOT}  # rax = owned immortal (!test)",
        f"mov {t_norm}, rax  # park the normalized negation",
        f"mov rdi, {t_val}  # release the original test value",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_norm}  # release the normalized bool too",
        f"call {RUNTIME_DECREF}  # no-op for immortals, kept uniform",
        f"mov rax, {t_norm}  # reload (!test): calls clobbered rax AND flags",
        f"lea rcx, {SINGLETON_FALSE}[rip]  # rcx = immortal False address",
        f"cmp rax, rcx  # !test == False means truthy; the jump reads these flags",
        f"jne .Lwhile_end_{n}  # falsy test exits the loop",
    ]
    for stmt in node.body:
        lines += _emit_stmt(stmt, frame, depth)
    lines += [
        f"jmp .Lwhile_top_{n}  # body ran; re-test with the updated slots",
        f".Lwhile_end_{n}:  # exited; slots hold whatever the last pass left",
    ]
    return lines


def _emit_call_stmt(call: ast.Call, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit a call used as a statement, dropping any ``None`` result.

    Args:
        call: Validated ``print``/``len``/``append`` call.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines executing the call and releasing temporaries.
    """
    func = call.func
    if isinstance(func, ast.Name) and func.id == "print":
        return _emit_print(call.args, node, frame, depth)
    lines = [f"# line {_line_no(node)}: <call stmt> (result is None; release it)"]
    lines += _emit_call_expr(call, frame, depth)
    lines += [
        "mov rdi, rax  # rdi = the call's owned None result",
        f"call {RUNTIME_DECREF}  # drop it (releasing None is a no-op, kept for uniformity)",
    ]
    return lines


def _emit_print(args: list[ast.expr], node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``print(a, b, ...)`` as per-object writes plus newline.

    Args:
        args: Already-validated argument expressions.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base; one spill slot, reused sequentially per arg.

    Returns:
        Assembly lines printing space-separated values and a newline.
    """
    spill = _temp(frame, depth)
    sub = depth + 1
    lines = [f"# line {_line_no(node)}: print(...) (one write per value, spaces between, newline after)"]
    for i, argument in enumerate(args):
        if i:
            lines.append(f"call {RUNTIME_PRINT_SPACE}  # separator between values (no args, no result)")
        lines += _emit_expr(argument, frame, sub)
        lines += [
            f"mov {spill}, rax  # park the owned argument across the print call",
            f"mov rdi, {spill}  # arg = value to spell out (helper borrows it)",
            f"call {RUNTIME_PRINT_OBJ}  # write the repr bytes to stdout",
            f"mov rdi, {spill}  # arg = same value, now to release",
            f"call {RUNTIME_DECREF}  # argument was single-use; usually freed here",
        ]
    lines.append(f"call {RUNTIME_PRINT_NEWLINE}  # end the line (no args, no result)")
    return lines


def _emit_expr(node: ast.expr, frame: Frame, depth: int) -> list[str]:
    """Emit an expression, leaving a new owned reference in rax.

    Args:
        node: Validated expression node.
        frame: Frame layout for slots and temps.
        depth: First free temp index at this nesting level.

    Returns:
        Assembly lines leaving the owned result pointer in rax.

    Raises:
        CodegenError: On any node the frontend should have rejected.
    """
    if isinstance(node, ast.Constant):
        return _emit_constant(node)
    if isinstance(node, ast.Name):
        return [
            f"mov rax, {_slot(frame, node.id)}  # rax = {node.id}'s object (still owned by the slot)",
            "mov rdi, rax  # arg = same pointer (helper borrows it)",
            f"call {RUNTIME_INCREF}  # take our own shared ownership; rax = same pointer",
        ]
    if isinstance(node, ast.BinOp):
        helper = _BINOP_HELPERS.get(type(node.op))
        if helper is None:
            raise CodegenError(f"unexpected BinOp {type(node).__name__}")
        return _emit_binary(helper, node.left, node.right, frame, depth)
    if isinstance(node, ast.UnaryOp):
        return _emit_unary(node, frame, depth)
    if isinstance(node, ast.Compare):
        return _emit_compare(node, frame, depth)
    if isinstance(node, ast.List):
        return _emit_list(node, frame, depth)
    if isinstance(node, ast.Subscript):
        return _emit_subscript_load(node, frame, depth)
    if isinstance(node, ast.Call):
        return _emit_call_expr(node, frame, depth)
    raise CodegenError(f"unexpected expression {type(node).__name__}")


def _emit_constant(node: ast.Constant) -> list[str]:
    """Emit an int/bool/None literal as a new owned reference.

    Integer immediates use ``movabs`` so the full i64 range encodes correctly.

    Args:
        node: Validated constant holding int, bool, or None.

    Returns:
        Assembly lines leaving the owned literal in rax.

    Raises:
        CodegenError: On any other constant payload.
    """
    value = node.value
    if value is None:
        singleton = SINGLETON_NONE
    elif value is True:
        singleton = SINGLETON_TRUE
    elif value is False:
        singleton = SINGLETON_FALSE
    elif isinstance(value, int):
        return [
            "# int literal: box it fresh (movabs covers the full i64 range)",
            f"movabs rdi, {value}  # arg = raw integer value (not a pointer yet)",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int box (refcnt 1)",
        ]
    else:
        raise CodegenError(f"unexpected constant {value!r}")
    return [
        f"lea rax, {singleton}[rip]  # rax = immortal singleton address",
        "mov rdi, rax  # arg = same singleton (helper borrows it)",
        f"call {RUNTIME_INCREF}  # own a shared ref; no-op inside, kept for uniformity",
    ]


def _emit_binary(helper: str, left: ast.expr, right: ast.expr, frame: Frame, depth: int) -> list[str]:
    """Emit a two-operand helper call with explicit operand cleanup.

    Operands are evaluated to owned temporaries, borrowed by the helper,
    then released; the helper's new owned result ends in rax.

    Args:
        helper: Runtime symbol, e.g. ``int_add`` or ``obj_lt``.
        left: Left operand expression.
        right: Right operand expression.
        frame: Frame layout for slots and temps.
        depth: Three spill slots are used at this level.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    t_left, t_right, t_result = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_BINOP
    lines = _emit_expr(left, frame, sub)
    lines.append(f"mov {t_left}, rax  # park owned left operand (calls below would clobber rax)")
    lines += _emit_expr(right, frame, sub)
    lines += [
        f"mov {t_right}, rax  # park owned right operand",
        f"mov rdi, {t_left}  # arg1 = left (helper borrows it)",
        f"mov rsi, {t_right}  # arg2 = right (helper borrows it)",
        f"call {helper}  # rax = new owned result (or aborts TypeError/OverflowError/...)",
        f"mov {t_result}, rax  # park the result across the cleanup calls",
        f"mov rdi, {t_left}  # release left operand",
        f"call {RUNTIME_DECREF}  # (single-use temporaries usually freed here)",
        f"mov rdi, {t_right}  # release right operand",
        f"call {RUNTIME_DECREF}  # (same)",
        f"mov rax, {t_result}  # rax = owned result for our caller",
    ]
    return lines


def _emit_unary(node: ast.UnaryOp, frame: Frame, depth: int) -> list[str]:
    """Emit ``-x`` via ``int_neg`` or ``not x`` via ``aython_not``.

    Args:
        node: Validated unary node (``USub`` or ``Not``).
        frame: Frame layout for slots and temps.
        depth: One spill slot is used at this level.

    Returns:
        Assembly lines leaving the owned result in rax.

    Raises:
        CodegenError: On any other unary operator.
    """
    if isinstance(node.op, ast.USub):
        helper = RUNTIME_INT_NEG
    elif isinstance(node.op, ast.Not):
        helper = RUNTIME_NOT
    else:
        raise CodegenError(f"unexpected unary {type(node.op).__name__}")
    operand, result = _temp(frame, depth), _temp(frame, depth + 1)
    lines = _emit_expr(node.operand, frame, depth + OWN_UNARY + 1)
    lines += [
        f"mov {operand}, rax  # park the owned operand",
        f"mov rdi, {operand}  # arg = operand (helper borrows it)",
        f"call {helper}  # rax = new owned result (negated int, or immortal bool)",
        f"mov {result}, rax  # park the result across the cleanup call",
        f"mov rdi, {operand}  # release the operand",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {result}  # rax = owned result for our caller",
    ]
    return lines


def _emit_compare(node: ast.Compare, frame: Frame, depth: int) -> list[str]:
    """Emit a single comparison via the matching ``obj_*`` helper.

    Equality delegates to the generic recursive helper; ordering
    helpers support int/bool operands and abort ``TypeError`` otherwise.

    Args:
        node: Validated single-operator comparison.
        frame: Frame layout for slots and temps.
        depth: Temp base for operand spills.

    Returns:
        Assembly lines leaving the owned bool result in rax.
    """
    helper = _CMP_HELPERS[type(node.ops[0])]
    return _emit_binary(helper, node.left, node.comparators[0], frame, depth)


def _emit_list(node: ast.List, frame: Frame, depth: int) -> list[str]:
    """Emit a list display via ``list_new`` plus per-element appends.

    Args:
        node: Validated ``List`` node with checked elements.
        frame: Frame layout for slots and temps.
        depth: Two spill slots (list pointer, current element).

    Returns:
        Assembly lines leaving the owned new list in rax.
    """
    t_list, t_elem = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_LIST
    lines = [
        f"call {RUNTIME_LIST_NEW}  # rax = new owned empty list (len 0)",
        f"mov {t_list}, rax  # the growing list lives here for the whole display",
    ]
    for element in node.elts:
        lines += _emit_expr(element, frame, sub)
        lines += [
            f"mov {t_elem}, rax  # park the owned new element",
            f"mov rdi, {t_list}  # arg1 = list (helper borrows it)",
            f"mov rsi, {t_elem}  # arg2 = element (helper takes its own incref)",
            f"call {RUNTIME_LIST_APPEND}  # items[len] = element; len += 1 (returns None)",
            f"mov rdi, {t_elem}  # release our reference to the element",
            f"call {RUNTIME_DECREF}  # (the list keeps its own incref from the append)",
        ]
    lines.append(f"mov rax, {t_list}  # rax = the finished owned list")
    return lines


def _emit_subscript_load(node: ast.Subscript, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[i]`` via ``list_load`` (negative index aborts).

    Args:
        node: Validated load-context subscript.
        frame: Frame layout for slots and temps.
        depth: Three spill slots (base, index, result).

    Returns:
        Assembly lines leaving the owned element in rax.
    """
    t_base, t_idx, t_result = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    lines = _emit_expr(node.value, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the owned list pointer")
    lines += _emit_expr(node.slice, frame, sub)
    lines += [
        f"mov {t_idx}, rax  # park the owned index object",
        f"mov rdi, {t_base}  # arg1 = list (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_LIST_LOAD}  # rax = element, increfed (or aborts IndexError/TypeError)",
        f"mov {t_result}, rax  # park the owned element across the cleanup calls",
        f"mov rdi, {t_base}  # release the list",
        f"call {RUNTIME_DECREF}  # (container temps die; the list itself lives in its slot)",
        f"mov rdi, {t_idx}  # release the index object",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned element for our caller",
    ]
    return lines


def _emit_call_expr(node: ast.Call, frame: Frame, depth: int) -> list[str]:
    """Emit a call used in value position.

    ``print``/``append`` in value position evaluate their effects and
    then produce an owned ``None``, matching CPython's return value.

    Args:
        node: Validated ``print``/``len``/``append`` call.
        frame: Frame layout for slots and temps.
        depth: Temp base for argument spills.

    Returns:
        Assembly lines leaving the owned result in rax.

    Raises:
        CodegenError: On any other callee (frontend bug).
    """
    func = node.func
    if isinstance(func, ast.Name) and func.id == "print":
        lines = _emit_print(node.args, node, frame, depth)
        lines += [
            f"lea rax, {SINGLETON_NONE}[rip]  # print returns None in CPython too",
            "mov rdi, rax  # arg = None singleton (helper borrows it)",
            f"call {RUNTIME_INCREF}  # own the returned None; rax = None for our caller",
        ]
        return lines
    if isinstance(func, ast.Name) and func.id == "len":
        operand, result = _temp(frame, depth), _temp(frame, depth + 1)
        lines = _emit_expr(node.args[0], frame, depth + OWN_LEN + 1)
        lines += [
            f"mov {operand}, rax  # park the owned container",
            f"mov rdi, {operand}  # arg = container (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = new owned int length (or aborts TypeError)",
            f"mov {result}, rax  # park the length across the cleanup call",
            f"mov rdi, {operand}  # release the container",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
            f"mov rax, {result}  # rax = owned length for our caller",
        ]
        return lines
    if isinstance(func, ast.Attribute) and func.attr == "append":
        t_list, t_val = _temp(frame, depth), _temp(frame, depth + 1)
        sub = depth + OWN_APPEND
        lines = _emit_expr(func.value, frame, sub)
        lines.append(f"mov {t_list}, rax  # park the owned list")
        lines += _emit_expr(node.args[0], frame, sub)
        lines += [
            f"mov {t_val}, rax  # park the owned value to store",
            f"mov rdi, {t_list}  # arg1 = list (helper borrows it)",
            f"mov rsi, {t_val}  # arg2 = value (helper takes its own incref)",
            f"call {RUNTIME_LIST_APPEND}  # items[len] = value; len += 1 (returns None)",
            f"mov rdi, {t_list}  # release the list",
            f"call {RUNTIME_DECREF}  # (the list itself lives on in its slot)",
            f"mov rdi, {t_val}  # release the stored value",
            f"call {RUNTIME_DECREF}  # (the list keeps its own incref from the append)",
            f"lea rax, {SINGLETON_NONE}[rip]  # append returns None in CPython too",
            "mov rdi, rax  # arg = None singleton",
            f"call {RUNTIME_INCREF}  # own the returned None for our caller",
        ]
        return lines
    raise CodegenError("unexpected call in codegen")

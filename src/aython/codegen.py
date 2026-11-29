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
import struct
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
# A chained comparison parks the left operand, the current right
# operand, and the latest leg's immortal bool while each operand
# expression evaluates deeper (same three-slot discipline as BINOP).
OWN_CMP_CHAIN = 3
# The minimum boxed integer. ``-(2 ** 63)`` and ``-9223372036854775808``
# both denote it; negating the magnitude would overflow, so the emitter
# boxes it directly (mirrors the frontend's ``ABS_LITERAL_MAX`` rule).
INT64_MIN = -(2**63)
OWN_SUBSCRIPT = 3
OWN_UNARY = 1
OWN_LEN = 1
OWN_LIST = 2
OWN_TUPLE = 2
OWN_SET = 2
OWN_UNPACK = 4
OWN_APPEND = 2
OWN_METHOD_1 = 2
OWN_METHOD_2 = 3
OWN_METHOD_3 = 4
OWN_METHOD_4 = 5
OWN_ASSIGN = 1
OWN_IF_TEST = 2

# Argument-passing registers for user-function calls, in SysV order.
# A call with this many arguments or fewer carries every argument in
# these registers (the count still travels in ``r10d``); wider calls
# keep the legacy stack layout. Both sides branch on the same length
# test against the same tuple, and the callee checks arity before
# adopting, so a mismatched call aborts before touching either layout.
# Flexible calls (any keyword, ``*``/``**`` unpacking, or a flexible
# callee) use the general mode instead: the caller builds an owned
# positional list plus an owned keyword dict, passes them in
# ``rdi``/``rsi`` with ``r10d = -1``, and the callee binds them to its
# params (adopting both containers). ``-1`` never collides with a real
# argc, which is always non-negative.
REG_ARG_ORDER = ("rdi", "rsi", "rdx", "rcx", "r8", "r9")
GENERAL_ARGC = -1

# Suffixes for generated branch labels. Handed out by _next_label, which
# counts up from 1 per generate() call. Module-global rather than threaded
# through every emitter: generation is single-threaded, one program at a
# time, and the reset in generate() keeps programs independent.
_label_seq = 0

# String literal pool: source text -> rodata label, filled by
# _emit_constant and flushed once at the end of generate(). Dedup keeps
# repeated literals to a single copy in the executable.
_str_pool: dict[str, str] = {}
_str_seq = 0

# Current function table (name -> full slot list, params first) and the
# function being emitted (None for the top-level main). Same deal as the
# label counter: set once per generate(), read by the emitters that need
# arity and slot layout without threading another parameter everywhere.
# _func_flexible records which callees need the general mode (defaults,
# *args, keyword-only, or **kwargs), so call emission can choose the
# mode without threading the tree through every emitter.
_func_params: dict[str, list[str]] = {}
_func_flexible: dict[str, bool] = {}
# Current class table (class -> flattened ``__init__`` name or None) and
# the method resolver (short method name -> flattened function name).
# Rebuilt once per generate() by walking the validated tree (methods
# arrive already renamed to ``<Class>__<method>`` by the frontend, so
# the short name strips that prefix; a subclass inherits the nearest
# base ``__init__`` in C3 MRO order through the validated ``bases``).
# Method names are unique program-wide (the frontend refuses duplicates
# and overrides), so a ``c.m(...)`` call resolves with no receiver
# tracking. Class values (``NAME = const`` in the body) resolve along
# the reversed MRO with the subclass winning (copy-down, no dispatch):
# construction boxes each resolved constant and setitems it into the
# fresh dict before ``__init__`` runs.
_cls_init: dict[str, str | None] = {}
_cls_method_flat: dict[str, str] = {}
_cls_values: dict[str, list[tuple[str, ast.expr]]] = {}
_current_fn: str | None = None
# Lexical try-nesting depth of the statement being emitted. _emit_try
# bumps it around the body so _emit_return can pop every active handler
# before jumping to the shared epilogue; handlers themselves emit at the
# outer depth because unwinding already popped the inner entry.
_try_depth = 0
# Lexical stack of enclosing trys, outer first. Each entry is the
# ``finalbody`` statement list, or None when the try has no ``finally``.
# _emit_try pushes before the body and pops after the whole statement, so
# handler bodies still see their own entry (for return unwinding) while
# _try_depth already counts only the still-active handlers.
_try_stack: list[list[ast.stmt] | None] = []
# Lexical stack of enclosing except handlers, outer first. Each entry is
# the save-slot level (index into the reserved exc-save area) holding that
# handler's in-flight kind. _emit_try pushes around each handler body so a
# bare ``raise`` re-raises the innermost handler's kind.
_except_stack: list[int] = []
# Base temp index of the reserved exc-save area (statement temps live
# below it). Set once per generate() from the node count; save slot for
# nesting level k is _temp(frame, _exc_base + k).
_exc_base = 0
# Reserved temp slots at the top of every frame for saved in-flight kinds,
# one per possible handler nesting level (matches the runtime's 64-entry
# handler stack).
EXC_SAVE_SLOTS = 64


def _next_label() -> int:
    """Hand out a fresh numeric suffix for generated branch labels.

    Returns:
        A positive integer unique within the current program.
    """
    global _label_seq
    _label_seq += 1
    return _label_seq


def _str_label(value: str) -> str:
    """Intern a string literal, returning its rodata label.

    Args:
        value: ASCII-only literal text (validated by the frontend).

    Returns:
        A label like ``.Lstr_3`` unique within the current program.
    """
    global _str_seq
    if value not in _str_pool:
        _str_seq += 1
        _str_pool[value] = f".Lstr_{_str_seq}"
    return _str_pool[value]


def _rodata_lines() -> list[str]:
    """Emit the pooled string literals as one read-only section.

    Non-printable bytes use ``\\xNN`` escapes in their own quoted
    chunk: GAS ``\\x`` escapes swallow every following hex digit, so an
    escape glued to a literal ``b`` (as in ``"\\x09b"``) would decode
    to one wrong byte (``0x9b``). Adjacent quoted chunks concatenate,
    keeping every escape exactly two digits.

    Returns:
        The ``.section .rodata`` lines, or nothing when unused.
    """
    if not _str_pool:
        return []
    lines = [".section .rodata  # pooled string literal bytes"]
    for value, label in sorted(_str_pool.items(), key=lambda kv: kv[1]):
        raw = value.encode("utf-8")
        chunks: list[str] = []
        cur: list[str] = []
        for byte in raw:
            if 32 <= byte < 127 and chr(byte) not in '"\\':
                cur.append(chr(byte))
            else:
                if cur:
                    chunks.append('"' + "".join(cur) + '"')
                    cur = []
                chunks.append(f'"\\x{byte:02x}"')
        if cur:
            chunks.append('"' + "".join(cur) + '"')
        data = " ".join(chunks) if chunks else '""'
        lines.append(f"{label}:  # {len(raw)}-byte literal {value!r}")
        lines.append(f'    .ascii {data}  # exact bytes, no terminator')
    return lines

# Runtime helpers: arithmetic, all borrowed in, new owned reference out.
RUNTIME_INT_NEW = "int_new"
RUNTIME_FLOAT_NEW = "float_new"
RUNTIME_INT_ADD = "int_add"
RUNTIME_INT_SUB = "int_sub"
RUNTIME_INT_MUL = "int_mul"
RUNTIME_FLOAT_DIV = "float_div"
RUNTIME_INT_FLOORDIV = "int_floordiv"
RUNTIME_INT_MOD = "int_mod"
RUNTIME_INT_POW = "int_pow"
RUNTIME_INT_NEG = "int_neg"
RUNTIME_NOT = "aython_not"
# Runtime helpers: comparisons, same ownership convention.
RUNTIME_CMP_LT = "obj_lt"
RUNTIME_CMP_LE = "obj_le"
RUNTIME_CMP_EQ = "obj_eq"
RUNTIME_CMP_NE = "obj_ne"
RUNTIME_CMP_GT = "obj_gt"
RUNTIME_CMP_GE = "obj_ge"
RUNTIME_CMP_IS = "obj_is"
RUNTIME_CMP_ISNOT = "obj_isnot"
RUNTIME_CMP_IN = "obj_contains"
RUNTIME_CMP_NOTIN = "obj_ncontains"
# Ordering-against-raw-int helpers: same result as the matching ``obj_*``
# with a boxed int right side, minus the box (bound travels in ``rsi``).
RUNTIME_CMP_LT_IMM = "obj_lt_imm"
RUNTIME_CMP_LE_IMM = "obj_le_imm"
RUNTIME_CMP_GT_IMM = "obj_gt_imm"
RUNTIME_CMP_GE_IMM = "obj_ge_imm"
RUNTIME_ABORT_VALUE = "abort_value"
# Runtime helpers: objects and output.
RUNTIME_INCREF = "aython_incref"
RUNTIME_DECREF = "aython_decref"
RUNTIME_LIST_NEW = "list_new"
RUNTIME_LIST_APPEND = "list_append"
RUNTIME_TUPLE_NEW = "tuple_new"
RUNTIME_TUPLE_APPEND = "tuple_append"
RUNTIME_LIST_EXTEND = "list_extend"
RUNTIME_LIST_POP_LAST = "list_pop_last"
RUNTIME_LIST_REMOVE = "list_remove"
RUNTIME_OBJ_POP = "obj_pop"
RUNTIME_DICT_POP_DEFAULT = "dict_pop_default"
RUNTIME_DICT_GET = "dict_get"
RUNTIME_DICT_KEYS = "dict_keys"
RUNTIME_DICT_VALUES = "dict_values"
RUNTIME_DICT_ITEMS = "dict_items"
RUNTIME_DICT_UPDATE = "dict_update"
RUNTIME_DICT_SETDEFAULT = "dict_setdefault"
RUNTIME_STR_SPLIT = "str_split"
RUNTIME_STR_JOIN = "str_join"
RUNTIME_STR_FIND = "str_find"
RUNTIME_STR_REPLACE = "str_replace"
RUNTIME_STR_STRIP = "str_strip"
RUNTIME_STR_LSTRIP = "str_lstrip"
RUNTIME_STR_RSTRIP = "str_rstrip"
RUNTIME_STR_UPPER = "str_upper"
RUNTIME_STR_LOWER = "str_lower"
RUNTIME_STR_STARTSWITH = "str_startswith"
RUNTIME_STR_ENDSWITH = "str_endswith"
RUNTIME_STR_SPLITLINES = "str_splitlines"
RUNTIME_STR_COUNT = "str_count"
RUNTIME_SORTED = "sorted_new"
RUNTIME_MIN = "min_of"
RUNTIME_MAX = "max_of"
RUNTIME_SUM = "sum_of"
RUNTIME_ABS = "int_abs"
RUNTIME_ENUMERATE = "enumerate_new"
RUNTIME_ZIP = "zip_new"
RUNTIME_REVERSED = "reversed_new"
RUNTIME_CHR = "chr_new"
RUNTIME_ORD = "ord_of"
RUNTIME_ISINSTANCE = "isinstance_of"
RUNTIME_REPR = "repr_of"
RUNTIME_STR_OF_VALUE = "str_of_value"
RUNTIME_OBJ_DELITEM = "obj_delitem"
RUNTIME_OBJ_GETITEM = "obj_getitem"
RUNTIME_UNPACK_GETITEM = "unpack_getitem"
RUNTIME_OBJ_SETITEM = "obj_setitem"
RUNTIME_OBJ_SLICE = "obj_slice"
RUNTIME_OBJ_SLICE_STEP = "obj_slice_step"
RUNTIME_LIST_SLICE_STORE = "list_slice_store"
RUNTIME_OBJ_LEN = "obj_len"
RUNTIME_DICT_NEW = "dict_new"
RUNTIME_STR_NEW = "str_new"
RUNTIME_STR_CONCAT = "str_concat"
RUNTIME_RANGE_NEW = "range_new"
RUNTIME_DICT_KEY_AT = "dict_key_at"
RUNTIME_PRINT_OBJ = "aython_print_obj"
RUNTIME_PRINT_SPACE = "aython_print_space"
RUNTIME_PRINT_NEWLINE = "aython_print_newline"
RUNTIME_FILE_READ = "file_read_all"
RUNTIME_FILE_WRITE = "file_write_all"
RUNTIME_FILE_APPEND = "file_append_all"
RUNTIME_ARGV_LIST = "argv_list"
RUNTIME_EXIT = "aython_exit"
RUNTIME_SET_NEW = "set_new"
RUNTIME_SET_ADD = "set_add"
RUNTIME_SET_DISCARD = "set_discard"
RUNTIME_SET_AT = "set_at"
RUNTIME_SET_UNION = "set_union"
RUNTIME_SET_INTERSECT = "set_intersect"
RUNTIME_SET_SYMDIFF = "set_symdiff"
RUNTIME_INT_OR = "int_or"
RUNTIME_INT_AND = "int_and"
RUNTIME_INT_XOR = "int_xor"
RUNTIME_INT_SHL = "int_shl"
RUNTIME_INT_SHR = "int_shr"
RUNTIME_INT_INVERT = "int_invert"
RUNTIME_SET_UPDATE = "set_update"
RUNTIME_SET_CLEAR = "set_clear"
RUNTIME_SET_COPY = "set_copy"
RUNTIME_SET_UNION_ITER = "set_union_iter"
RUNTIME_SET_INTERSECTION_ITER = "set_intersection_iter"
RUNTIME_SET_DIFFERENCE_ITER = "set_difference_iter"
RUNTIME_SET_SYMDIFF_ITER = "set_symdiff_iter"
RUNTIME_SET_ISSUBSET_ITER = "set_issubset_iter"
RUNTIME_SET_ISSUPERSET_ITER = "set_issuperset_iter"
RUNTIME_SET_ISDISJOINT_ITER = "set_isdisjoint_iter"
RUNTIME_SET_DIFFERENCE_UPDATE = "set_difference_update"
RUNTIME_SET_INTERSECTION_UPDATE = "set_intersection_update"
RUNTIME_SET_SYMDIFF_UPDATE = "set_symmetric_difference_update"
RUNTIME_OBJ_UPDATE = "obj_update"
# Immortal singletons owned by the runtime; incref/decref are no-ops.
SINGLETON_NONE = "aython_none"
SINGLETON_TRUE = "aython_true"
SINGLETON_FALSE = "aython_false"
SINGLETON_EMPTY_TUPLE = "empty_tuple"
# Type markers referenced by generated dispatch code.
TYPE_DICT = "type_dict"
TYPE_SET = "type_set"
TYPE_STR = "type_str"
# Exception machinery: handler stack push/pop, explicit raise, and
# propagate-to-outer for unmatched handlers. Keep kind ids in sync with
# frontend.EXC_KINDS and the exc_check table in runtime.s.
RUNTIME_EXC_PUSH = "exc_push"
RUNTIME_EXC_POP = "exc_pop"
RUNTIME_EXC_RAISE = "exc_raise"
RUNTIME_EXC_PROPAGATE = "exc_propagate"
RUNTIME_EXC_KIND = "exc_kind"
EXC_KIND_IDS: dict[str, int] = {
    "Exception": 0,
    "TypeError": 1,
    "IndexError": 2,
    "KeyError": 3,
    "ValueError": 4,
    "RuntimeError": 5,
    "ZeroDivisionError": 6,
    "OverflowError": 7,
    "MemoryError": 8,
    "RecursionError": 9,
    "FileNotFoundError": 10,
    "NotImplementedError": 11,
}

_BINOP_HELPERS = {
    ast.Add: RUNTIME_INT_ADD,
    ast.Sub: RUNTIME_INT_SUB,
    ast.Mult: RUNTIME_INT_MUL,
    ast.Div: RUNTIME_FLOAT_DIV,
    ast.FloorDiv: RUNTIME_INT_FLOORDIV,
    ast.Mod: RUNTIME_INT_MOD,
    ast.Pow: RUNTIME_INT_POW,
    ast.BitOr: RUNTIME_INT_OR,
    ast.BitAnd: RUNTIME_INT_AND,
    ast.BitXor: RUNTIME_INT_XOR,
    ast.LShift: RUNTIME_INT_SHL,
    ast.RShift: RUNTIME_INT_SHR,
}
_CMP_HELPERS = {
    ast.Lt: RUNTIME_CMP_LT,
    ast.LtE: RUNTIME_CMP_LE,
    ast.Eq: RUNTIME_CMP_EQ,
    ast.NotEq: RUNTIME_CMP_NE,
    ast.Gt: RUNTIME_CMP_GT,
    ast.GtE: RUNTIME_CMP_GE,
    ast.Is: RUNTIME_CMP_IS,
    ast.IsNot: RUNTIME_CMP_ISNOT,
    ast.In: RUNTIME_CMP_IN,
    ast.NotIn: RUNTIME_CMP_NOTIN,
}
# Ordering helpers taking a raw-i64 bound (no right-side box). Fires
# only for exact-``int`` constants: ``bool`` is a subclass, so an
# ``isinstance`` test would admit ``True``; the raw bound must be a
# genuine int for the helper's payload compare to match ``obj_*``.
_CMP_IMM_HELPERS = {
    ast.Lt: RUNTIME_CMP_LT_IMM,
    ast.LtE: RUNTIME_CMP_LE_IMM,
    ast.Gt: RUNTIME_CMP_GT_IMM,
    ast.GtE: RUNTIME_CMP_GE_IMM,
}
# Augmented-assignment helpers: each ``x OP= e`` emits exactly
# ``x = x OP e`` through the same runtime helper as the matching
# binop, so value and error-kind semantics (floor division, truediv
# promotion, bitop set paths, shift ValueError/OverflowError) are
# identical to the ``x = x OP e`` form by construction.
_AUG_HELPERS = {
    ast.Add: RUNTIME_INT_ADD,
    ast.Sub: RUNTIME_INT_SUB,
    ast.Mult: RUNTIME_INT_MUL,
    ast.Div: RUNTIME_FLOAT_DIV,
    ast.FloorDiv: RUNTIME_INT_FLOORDIV,
    ast.Mod: RUNTIME_INT_MOD,
    ast.BitOr: RUNTIME_INT_OR,
    ast.BitXor: RUNTIME_INT_XOR,
    ast.BitAnd: RUNTIME_INT_AND,
    ast.LShift: RUNTIME_INT_SHL,
    ast.RShift: RUNTIME_INT_SHR,
    ast.Pow: RUNTIME_INT_POW,
}


class CodegenError(Exception):
    """Raised when a validated tree cannot be emitted (internal error)."""


@dataclass(frozen=True)
class Frame:
    """Read-only frame layout for one program or function.

    Args:
        var_index: Mapping of variable name to 0-based slot number.
        nvars: Number of variable slots in the frame.
        reserved: Extra hidden slots above the variables (the function
            return-value slot); expression temps start above those.
    """

    var_index: dict[str, int]
    nvars: int
    reserved: int = 0


def generate(tree: ast.Module, variables: list[str], funcs: dict[str, list[str]]) -> str:
    """Emit complete assembly text for a validated program.

    The top-level statements become ``main_main``; each user function
    becomes its own ``fn_<name>`` with params in the lowest slots.

    Args:
        tree: Validated module; every node passed ``frontend`` checks.
        variables: Top-level variable names in first-appearance order.
        funcs: Function table: name to full slot list (params first).

    Returns:
        Full Intel-syntax GAS source defining the entry points.

    Raises:
        CodegenError: If an unexpected node reaches the emitter.
    """
    global _label_seq, _func_params, _func_flexible, _current_fn, _str_pool, _str_seq, _try_depth
    global _try_stack, _except_stack, _exc_base
    global _cls_init, _cls_method_flat, _cls_values
    _label_seq = 0  # branch labels start over for each program
    _str_pool = {}
    _str_seq = 0  # literal pool likewise starts empty
    _try_depth = 0  # no active try at the top of the program
    _try_stack = []  # no enclosing try at the top of the program
    _except_stack = []  # no enclosing handler at the top of the program
    total_nodes = sum(1 for _ in ast.walk(tree))
    _exc_base = SLOTS_PER_NODE * total_nodes + SPARE_SLOTS  # save area starts above statement temps
    _func_params = funcs
    _func_flexible = {name: _is_flexible(tree, name) for name in funcs}
    _cls_init, _cls_method_flat, _cls_values = _class_tables(tree)
    frame = Frame(var_index={name: i for i, name in enumerate(variables)}, nvars=len(variables))
    log.debug("codegen: nvars=%d funcs=%d", frame.nvars, len(funcs))
    lines = _file_header_lines()
    lines += _header_lines("main_main")
    lines += _prologue_lines(frame, _frame_bytes(tree, frame))
    _current_fn = None
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            lines += _emit_def_defaults(node, frame)
            continue  # declarations emit as fn_<name> below, not inline
        if isinstance(node, ast.ClassDef):
            lines += _emit_class_defaults(node, frame)
            continue  # methods emit as fn_<Class>__<method> below, not inline
        lines += _emit_stmt(node, frame, 0)
    lines += _epilogue_lines(frame)
    for name in funcs:
        lines += _emit_function(tree, name)
    lines += _defaults_bss_lines(tree)
    lines += _rodata_lines()
    lines += _footer_lines()
    return "\n".join(lines) + "\n"


def _frame_bytes(tree: ast.Module, frame: Frame) -> int:
    """Compute the fixed frame size for a body of statements.

    Args:
        tree: Module whose nodes size the temp area (a safe upper bound
            shared by main and every function frame).
        frame: Frame layout with variable and reserved slots.

    Returns:
        16-aligned byte count to subtract from ``rsp`` once.
    """
    total_nodes = sum(1 for _ in ast.walk(tree))
    temp_slots = SLOTS_PER_NODE * total_nodes + SPARE_SLOTS + EXC_SAVE_SLOTS
    return _align_up((frame.nvars + frame.reserved + temp_slots) * WORD_SIZE, FRAME_ALIGN)


def _exc_save_temp(frame: Frame, level: int) -> str:
    """Render the save slot holding one handler's in-flight kind.

    Args:
        frame: Frame layout for slots and temps.
        level: Nesting level of the try (0-based, outer first); must be
            below ``EXC_SAVE_SLOTS``.

    Returns:
        A string like ``[rbp-...]`` addressing the reserved save slot.
    """
    return _temp(frame, _exc_base + level)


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
        depth: 0-based temporary index above the variable (and reserved) slots.

    Returns:
        A string like ``[rbp-40]`` addressing the 8-byte temp slot.
    """
    return f"[rbp-{WORD_SIZE * (frame.nvars + frame.reserved + depth + 1)}]"


def _ret_slot(frame: Frame) -> str:
    """Render the memory operand for the function return-value slot.

    Only meaningful for function frames (``reserved`` is 1 there); the
    epilogue reads it after releasing every local.

    Args:
        frame: Function frame layout with one reserved slot.

    Returns:
        A string like ``[rbp-24]`` addressing the 8-byte return slot.
    """
    return f"[rbp-{WORD_SIZE * (frame.nvars + 1)}]"


def _fn_sym(name: str) -> str:
    """Map a Python function name to its assembly symbol.

    Args:
        name: Validated ``def`` name (identifier characters only).

    Returns:
        The ``fn_<name>`` symbol emitted and called.
    """
    return f"fn_{name}"


def _file_header_lines() -> list[str]:
    """Emit the once-per-file assembler directives.

    Returns:
        The syntax and section setup lines.
    """
    return [
        ".intel_syntax noprefix  # numbers/names need no % or $ prefixes below",
        ".text  # following symbols live in the executable code section",
    ]


def _header_lines(sym: str) -> list[str]:
    """Emit one function declaration (export, type, label).

    Args:
        sym: Symbol to export (``main_main`` or ``fn_<name>``).

    Returns:
        Assembly lines up to and including the function label.
    """
    caller = "the runtime's main" if sym == "main_main" else "generated callers"
    return [
        f".globl {sym}  # {caller} link against this symbol",
        f".type {sym}, @function  # marks it as code (not data) for the linker",
        ".p2align 4  # align the entry to 16 bytes for efficient fetching",
        f"{sym}:  # entry; user args (if any) arrive in the arg registers or on the stack",
    ]


def _prologue_lines(frame: Frame, frame_bytes: int, adopted: int = 0) -> list[str]:
    """Emit the single frame setup and slot initialization.

    Every variable slot starts as a borrowed reference to the immortal
    ``None`` singleton. Reads of never-assigned names are refused by the
    frontend, so ``None`` here only surfaces for maybe-assigned slots
    (e.g. a name bound on just one side of an ``if`` whose other side
    ran) — CPython would raise ``NameError`` there, a documented gap.

    Args:
        frame: Frame layout with the variable slots to initialize.
        frame_bytes: Total bytes to subtract from ``rsp`` (16-aligned).
        adopted: Leading slot count the caller already filled (function
            params adopted from registers on entry). Those slots skip
            the ``None`` init because adoption overwrites them before
            any read; the arity check aborts first on a wrong count, so
            no path can observe the skipped init.

    Returns:
        Assembly lines for ``push rbp`` through slot initialization.
    """
    lines = [
        "# prologue: single flat frame, rsp stays fixed below",
        "push rbp  # save the caller's frame base on the stack",
        "mov rbp, rsp  # our frame base = current stack top",
        f"sub rsp, {frame_bytes}  # carve all variable + temp slots at once (fixed size)",
    ]
    # Slots live params-first, so the adopted prefix is the param list.
    names = list(frame.var_index)[adopted:]
    if names:
        lines.append(f"lea rax, {SINGLETON_NONE}[rip]  # rax = immortal None (borrowed, never freed)")
        for name in names:
            lines.append(f"mov {_slot(frame, name)}, rax  # init {name} = None (borrowed ref, no incref needed)")
    return lines


def _epilogue_lines(frame: Frame) -> list[str]:
    """Emit local cleanup and return.

    Args:
        frame: Frame layout whose slots are released in order.

    Returns:
        Assembly lines releasing every slot, tearing down the frame,
        and returning to the runtime ``main`` caller.
    """
    lines = ["# epilogue: release every local (no-op on singletons)"]
    for name in frame.var_index:
        lines.append(f"mov rdi, {_slot(frame, name)}  # rdi = {name}'s final object (borrowed for the call)")
        lines.append(f"call {RUNTIME_DECREF}  # release our ownership of {name}")
    lines += [
        "mov rsp, rbp  # drop the whole frame in one step (temps die with it)",
        "pop rbp  # restore the caller's frame base",
        "ret  # back to main, which returns 0 to libc",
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
        node: ``Assign``, ``AnnAssign`` (valued only), ``AugAssign``, ``Expr``-of-call, bare-``str``
            docstring (skipped silently), ``If``,
            ``While``, ``For``, ``Try``, ``Raise``, or ``Return``.
        frame: Frame layout for slots and temps.
        depth: Temp base; statement emission always starts at 0.

    Returns:
        Assembly lines executing the statement (a lone comment for a
        docstring, which emits no code).

    Raises:
        CodegenError: On any other statement kind (frontend bug).
    """
    if isinstance(node, ast.Assign):
        if len(node.targets) != 1:
            names = [t.id for t in node.targets]
            assert all(isinstance(t, ast.Name) for t in node.targets)
            return _emit_assign_multi(names, node.value, node, frame, depth)
        target = node.targets[0]
        if isinstance(target, ast.Name):
            return _emit_assign_name(target.id, node.value, node, frame, depth)
        if isinstance(target, ast.Attribute):
            return _emit_assign_attr(target, node.value, node, frame, depth)
        if isinstance(target, ast.Tuple):
            names = [e.id for e in target.elts]
            assert all(isinstance(e, ast.Name) for e in target.elts)
            return _emit_assign_unpack(names, node.value, node, frame, depth)
        if isinstance(target, ast.Subscript):
            return _emit_assign_subscript(target, node.value, node, frame, depth)
    elif isinstance(node, ast.AnnAssign):
        return _emit_annassign(node, frame, depth)
    elif isinstance(node, ast.Delete):
        return _emit_delete(node, frame, depth)
    elif isinstance(node, ast.AugAssign):
        return _emit_augassign(node, frame, depth)
    elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Call):
        return _emit_call_stmt(node.value, node, frame, depth)
    elif isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
        return [f"# line {_line_no(node)}: docstring (skipped, no code emitted)"]
    elif isinstance(node, ast.If):
        return _emit_if(node, frame, depth)
    elif isinstance(node, ast.While):
        return _emit_while(node, frame, depth)
    elif isinstance(node, ast.Return):
        return _emit_return(node, frame, depth)
    elif isinstance(node, ast.For):
        return _emit_for(node, frame, depth)
    elif isinstance(node, ast.Try):
        return _emit_try(node, frame, depth)
    elif isinstance(node, ast.Raise):
        return _emit_raise(node, frame, depth)
    elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
        if _current_fn is not None:
            raise CodegenError("nested def (frontend refuses these)")
        return _emit_def_defaults(node, frame)
    elif isinstance(node, ast.ClassDef):
        return _emit_class_defaults(node, frame)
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


def _emit_assign_multi(names: list[str], value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``a = b = value`` with one evaluation and shared ownership.

    The value is computed exactly once and parked in a temp that takes
    its own shared reference, so every store below is uniform (release
    the old slot, incref the parked value, store it) and names may
    repeat freely (``x = x = v`` binds twice, like CPython). Every
    target ends up holding the same object, so ``x = y = []`` aliases
    one list like CPython. The park's reference is released at the end,
    so each target holds exactly one ownership.

    Args:
        names: Assignment target variables, left to right (two or
            more plain names; the frontend refused every other shape).
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines binding every name to the one shared value.
    """
    spill = _temp(frame, depth)
    lines = [f"# line {_line_no(node)}: {' = '.join(names)} = <expr> (eval once, park owns a ref, each store increfs)"]
    lines += _emit_expr(value, frame, depth + OWN_ASSIGN)
    lines += [
        f"mov {spill}, rax  # park the new owned value where calls cannot clobber it",
        f"mov rdi, {spill}  # rdi = parked value (borrowed for the incref)",
        f"call {RUNTIME_INCREF}  # the park takes its own shared ownership",
        f"mov rdi, rax  # rdi = the expression's original reference (now redundant)",
        f"call {RUNTIME_DECREF}  # drop it; the parked reference keeps the object alive",
    ]
    for name in names:
        lines += [
            f"mov rdi, {_slot(frame, name)}  # rdi = old {name} (borrowed for the call)",
            f"call {RUNTIME_DECREF}  # release old {name}; the parked reference keeps the value alive",
            f"mov rdi, {spill}  # rdi = shared value (borrowed for the incref)",
            f"call {RUNTIME_INCREF}  # take one more shared ownership; rax = same pointer",
            f"mov {_slot(frame, name)}, rax  # {name} now shares the one value",
        ]
    lines += [
        f"mov rdi, {spill}  # rdi = parked value (borrowed for the final call)",
        f"call {RUNTIME_DECREF}  # release the park; each target holds exactly one ownership",
    ]
    return lines


def _emit_assign_subscript(target: ast.Subscript, value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[i] = value`` via the ``obj_setitem`` helper.

    Lists bounds-check, dicts hash and insert-or-replace; strings abort
    ``TypeError`` (immutable, like CPython). Slice targets (``a[lo:hi]``)
    go through the slice-store path instead.

    Args:
        target: Validated store-context subscript with a ``Name`` or
            attribute base.
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines performing the element store.
    """
    if isinstance(target.slice, ast.Slice):
        return _emit_assign_slice_store(target, value, node, frame, depth)
    base = target.value
    assert isinstance(base, (ast.Name, ast.Attribute))
    if isinstance(base, ast.Name):
        base_desc = f"{base.id}[i]"
    else:
        base_desc = f"<recv>.{base.attr}[i]"
    t_base, t_idx, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    lines = [f"# line {_line_no(node)}: {base_desc} = <expr> (eval base, index, value, then store)"]
    lines += _emit_expr(base, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the borrowed-then-owned container pointer")
    lines += _emit_expr(target.slice, frame, sub)
    lines.append(f"mov {t_idx}, rax  # park the owned index/key object")
    lines += _emit_expr(value, frame, sub)
    lines.append(f"mov {t_val}, rax  # park the owned new element")
    lines += [
        f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index/key (helper borrows it)",
        f"mov rdx, {t_val}  # arg3 = new element (helper takes its own incref)",
        f"call {RUNTIME_OBJ_SETITEM}  # store it; old element released inside",
        f"mov rdi, {t_base}  # release our reference to the container",
        f"call {RUNTIME_DECREF}  # (list itself is untouched; only our temp ref dies)",
        f"mov rdi, {t_idx}  # release our reference to the index object",
        f"call {RUNTIME_DECREF}  # index was single-use; usually freed here",
        f"mov rdi, {t_val}  # release our reference to the stored value",
        f"call {RUNTIME_DECREF}  # the list still holds its own incref from the store",
    ]
    return lines


def _emit_slice_store_call(t_base: str, t_lo: str, t_hi: str, t_val: str) -> list[str]:
    """Emit the ``list_slice_store`` call plus temp releases.

    The helper borrows all four inputs and takes its own increfs of the
    spliced elements, so every parked temp is released after the call;
    the list itself lives on in its slot.

    Args:
        t_base: Temp slot holding the owned container.
        t_lo: Temp slot holding the owned lower bound.
        t_hi: Temp slot holding the owned upper bound.
        t_val: Temp slot holding the owned right-hand-side value.

    Returns:
        Assembly lines performing the store and releasing the temps.
    """
    return [
        f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_lo}  # arg2 = lo (helper borrows it)",
        f"mov rdx, {t_hi}  # arg3 = hi (helper borrows it)",
        f"mov rcx, {t_val}  # arg4 = iterable (helper borrows it)",
        f"call {RUNTIME_LIST_SLICE_STORE}  # splice it in; bounds clamped inside",
        f"mov rdi, {t_base}  # release our reference to the container",
        f"call {RUNTIME_DECREF}  # (list itself is untouched; only our temp ref dies)",
        f"mov rdi, {t_lo}  # release our reference to the lo bound",
        f"call {RUNTIME_DECREF}  # lo was single-use; usually freed here",
        f"mov rdi, {t_hi}  # release our reference to the hi bound",
        f"call {RUNTIME_DECREF}  # hi was single-use; usually freed here",
        f"mov rdi, {t_val}  # release our reference to the stored value",
        f"call {RUNTIME_DECREF}  # (the list still holds its own increfs from the store)",
    ]


def _emit_assign_slice_store(target: ast.Subscript, value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[lo:hi] = iterable`` via the ``list_slice_store`` helper.

    Bounds clamp exactly like slice loads (negatives shift by the
    length, out-of-range clamps, ``lo >= hi`` means a pure insertion);
    the helper materializes any iterable (list, tuple, str, dict keys,
    range, set) before splicing, so aliasing stores (``a[:] = a``) are
    safe. Storing into a non-list aborts ``TypeError`` inside the
    helper, like CPython. Stepped stores never reach here: the frontend
    refuses them.

    Args:
        target: Validated store-context subscript with a ``Slice``
            (step None) and a ``Name`` or attribute base.
        value: Right-hand-side iterable expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement (four slots: base, lo, hi, value).

    Returns:
        Assembly lines performing the slice store.
    """
    base = target.value
    assert isinstance(base, (ast.Name, ast.Attribute))
    bound = target.slice
    assert isinstance(bound, ast.Slice) and bound.step is None
    if isinstance(base, ast.Name):
        base_desc = f"{base.id}[lo:hi]"
    else:
        base_desc = f"<recv>.{base.attr}[lo:hi]"
    t_base, t_lo, t_hi, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2), _temp(frame, depth + 3)
    sub = depth + OWN_SUBSCRIPT + 1
    lines = [f"# line {_line_no(node)}: {base_desc} = <expr> (eval base, bounds, value, then splice)"]
    lines += _emit_expr(base, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the borrowed-then-owned container pointer")
    if bound.lower is not None:
        lines += _emit_expr(bound.lower, frame, sub)
    else:
        lines += [
            "# omitted lo means 0: box a fresh zero",
            "movabs rdi, 0  # arg = raw 0 (not a pointer yet)",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int box",
        ]
    lines.append(f"mov {t_lo}, rax  # park the owned lo bound")
    if bound.upper is not None:
        lines += _emit_expr(bound.upper, frame, sub)
    else:
        lines += [
            f"mov rdi, {t_base}  # arg = container (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = new owned length: omitted hi means len(a)",
        ]
    lines.append(f"mov {t_hi}, rax  # park the owned hi bound")
    lines += _emit_expr(value, frame, sub)
    lines.append(f"mov {t_val}, rax  # park the owned new iterable")
    lines += _emit_slice_store_call(t_base, t_lo, t_hi, t_val)
    return lines


def _emit_key_lines(name: str, frame: Frame, depth: int) -> list[str]:
    """Emit code boxing an attribute name into a fresh owned ``str``.

    Attribute keys travel as ordinary strings (``c.x`` reads and
    writes ``inst["x"]``), so the pooled literal is copied into a
    fresh box exactly like a string constant.

    Args:
        name: Attribute name (an ASCII identifier).
        frame: Frame layout for slots and temps.
        depth: Temp base (unused: the key lands directly in rax).

    Returns:
        Assembly lines leaving the owned key in rax.
    """
    _ = frame
    _ = depth
    label = _str_label(name)
    raw = name.encode("utf-8")
    return [
        f"# attr key {name!r}: copy pooled bytes into a fresh box",
        f"lea rdi, {label}[rip]  # key bytes (helper borrows them)",
        f"mov rsi, {len(raw)}  # key length",
        f"call {RUNTIME_STR_NEW}  # rax = new owned str key (refcnt 1)",
    ]


def _emit_attr_load(receiver: ast.expr, attr: str, frame: Frame, depth: int) -> list[str]:
    """Emit ``c.x`` as a dict lookup on the instance dict.

    The receiver evaluates to an owned object (normally an instance
    dict), the key boxes fresh, and ``obj_getitem`` borrows both. A
    missing attribute aborts ``KeyError`` (CPython raises
    ``AttributeError`` there: a known kind divergence, since instances
    are plain dicts with no attribute protocol).

    Args:
        receiver: Object holding the attribute.
        attr: Attribute name (never a method: the frontend refuses
            method values, so this only reads plain attributes).
        frame: Frame layout for slots and temps.
        depth: Three spill slots (receiver, key, result).

    Returns:
        Assembly lines leaving the owned attribute value in rax.
    """
    t_recv, t_key, t_res = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    lines = _emit_expr(receiver, frame, sub)
    lines.append(f"mov {t_recv}, rax  # park the owned receiver")
    lines += _emit_key_lines(attr, frame, sub)
    lines += [
        f"mov {t_key}, rax  # park the owned key",
        f"mov rdi, {t_recv}  # arg1 = receiver (helper borrows it)",
        f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
        f"call {RUNTIME_OBJ_GETITEM}  # rax = owned value (missing aborts KeyError)",
        f"mov {t_res}, rax  # park the owned value across the cleanup calls",
        f"mov rdi, {t_recv}  # release the receiver",
        f"call {RUNTIME_DECREF}  # (single-use temporary; the slot lives on)",
        f"mov rdi, {t_key}  # release the key",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_res}  # rax = owned attribute value for our caller",
    ]
    return lines


def _emit_assign_attr(target: ast.Attribute, value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``c.x = value`` as a dict store on the instance dict.

    The receiver evaluates first, then the key boxes and the value
    evaluates; ``obj_setitem`` borrows all three and takes its own
    incref of the stored value, so the old entry (if any) is released
    inside while every temporary is released after.

    Args:
        target: Validated store-context attribute (never a method).
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Three spill slots (receiver, key, value).

    Returns:
        Assembly lines performing the attribute store.
    """
    t_recv, t_key, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    lines = [f"# line {_line_no(node)}: <recv>.{target.attr} = <expr> (eval receiver, key, value, then store)"]
    lines += _emit_expr(target.value, frame, sub)
    lines.append(f"mov {t_recv}, rax  # park the owned receiver")
    lines += _emit_key_lines(target.attr, frame, sub)
    lines.append(f"mov {t_key}, rax  # park the owned key")
    lines += _emit_expr(value, frame, sub)
    lines += [
        f"mov {t_val}, rax  # park the owned new value",
        f"mov rdi, {t_recv}  # arg1 = receiver (helper borrows it)",
        f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
        f"mov rdx, {t_val}  # arg3 = new value (helper takes its own incref)",
        f"call {RUNTIME_OBJ_SETITEM}  # store it; old value released inside",
        f"mov rdi, {t_recv}  # release our reference to the receiver",
        f"call {RUNTIME_DECREF}  # (the instance itself lives on in its slot)",
        f"mov rdi, {t_key}  # release our reference to the key",
        f"call {RUNTIME_DECREF}  # key was single-use; usually freed here",
        f"mov rdi, {t_val}  # release our reference to the stored value",
        f"call {RUNTIME_DECREF}  # (the dict still holds its own incref from the store)",
    ]
    return lines


def _emit_assign_unpack(names: list[str], value: ast.expr, node: ast.stmt, frame: Frame, depth: int) -> list[str]:
    """Emit ``a, b = rhs`` by evaluating the right side once, then storing.

    The right side may be any sized object (list, tuple, string, range,
    dict — dicts unpack their keys by position, like CPython iteration);
    only its length must match the target count, checked with ``obj_len``
    (a non-sized right side aborts ``TypeError`` there, like CPython,
    while a wrong count aborts ``ValueError``). Because the whole right
    side is parked first and each element is freshly increfed by
    ``unpack_getitem``, swaps like ``a, b = b, a`` are safe: no target is
    released before every element is owned by the parked container.

    Args:
        names: Flat target names in order.
        value: Right-hand-side expression, leaving rax owned.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement (rhs, length, index, element).

    Returns:
        Assembly lines performing the unpacking assignment.
    """
    count = len(names)
    t_rhs, t_len, t_idx, t_elem = (
        _temp(frame, depth),
        _temp(frame, depth + 1),
        _temp(frame, depth + 2),
        _temp(frame, depth + 3),
    )
    sub = depth + OWN_UNPACK
    lines = [f"# line {_line_no(node)}: {', '.join(names)} = <expr> (eval once, check arity, store each)"]
    lines += _emit_expr(value, frame, sub)
    lines += [
        f"mov {t_rhs}, rax  # park the owned right side for the whole unpack",
        f"mov rdi, {t_rhs}  # arg = right side (helper borrows it)",
        f"call {RUNTIME_OBJ_LEN}  # rax = new owned length (aborts TypeError when unsized)",
        f"mov {t_len}, rax  # park the owned length",
        f"mov rax, {t_len}  # rax = length object (calls clobbered nothing yet, but be explicit)",
        f"cmp qword ptr [rax + 16], {count}  # arity check: CPython raises ValueError here",
        f"jne {RUNTIME_ABORT_VALUE}  # wrong count aborts ValueError (like CPython)",
        f"mov rdi, {t_len}  # release the length (single-use)",
        f"call {RUNTIME_DECREF}  # (the arity test already consumed it)",
    ]
    for i, name in enumerate(names):
        lines += [
            f"movabs rdi, {i}  # arg = raw element position {i}",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int index",
            f"mov {t_idx}, rax  # park the owned index",
            f"mov rdi, {t_rhs}  # arg1 = right side (helper borrows it)",
            f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
            f"call {RUNTIME_UNPACK_GETITEM}  # rax = new owned element {i}",
            f"mov {t_elem}, rax  # park the owned element across the slot release",
            f"mov rdi, {t_idx}  # release the index (single-use)",
            f"call {RUNTIME_DECREF}  # (element lives on in its temp)",
            f"mov rdi, {_slot(frame, name)}  # rdi = old {name} (borrowed for the call)",
            f"call {RUNTIME_DECREF}  # release old {name}; the parked element survives in memory",
            f"mov rax, {t_elem}  # rax = new element again",
            f"mov {_slot(frame, name)}, rax  # {name} now owns element {i}",
        ]
    lines += [
        f"mov rdi, {t_rhs}  # release the parked right side",
        f"call {RUNTIME_DECREF}  # (every element was increfed out of it already)",
    ]
    return lines


def _emit_annassign(node: ast.AnnAssign, frame: Frame, depth: int) -> list[str]:
    """Emit an annotated assignment, ignoring the annotation.

    A valued ``x: T = v`` lowers exactly like ``x = v`` (the frontend
    validated the target and the value; the annotation was never
    evaluated). A bare ``x: T`` binds nothing, so it emits no code at
    all — not even a slot init, which the prologue already covers.

    Args:
        node: Validated ``AnnAssign`` with a plain-``Name`` target.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement.

    Returns:
        Assembly lines performing the assignment, or nothing for a
        bare annotation.
    """
    if node.value is None:
        return []
    assert isinstance(node.target, ast.Name)
    return _emit_assign_name(node.target.id, node.value, node, frame, depth)


def _emit_delete(node: ast.Delete, frame: Frame, depth: int) -> list[str]:
    """Emit ``del a[i]`` / ``del d[k]`` via ``obj_delitem``.

    Lists bounds-check and shift the tail down, dicts hash and remove
    the entry (missing aborts ``KeyError``); anything else aborts
    ``TypeError``, like CPython deleting from an immutable. Slice
    deletion (``del a[lo:hi]``) lowers to a slice store of ``[]``,
    clamping bounds like a slice load.

    Args:
        node: Validated ``Delete`` with a ``Name``- or attribute-based subscript.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement (two slots for a plain
            index: base, index; four for a slice: base, lo, hi, empty).

    Returns:
        Assembly lines performing the element removal.
    """
    target = node.targets[0]
    assert isinstance(target, ast.Subscript)
    if isinstance(target.slice, ast.Slice):
        return _emit_delete_slice(target, node, frame, depth)
    base = target.value
    assert isinstance(base, (ast.Name, ast.Attribute))
    if isinstance(base, ast.Name):
        base_desc = f"{base.id}[i]"
    else:
        base_desc = f"<recv>.{base.attr}[i]"
    t_base, t_idx = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_SUBSCRIPT
    lines = [f"# line {_line_no(node)}: del {base_desc} (eval base, index, then remove)"]
    lines += _emit_expr(base, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the borrowed-then-owned container pointer")
    lines += _emit_expr(target.slice, frame, sub)
    lines.append(f"mov {t_idx}, rax  # park the owned index/key object")
    lines += [
        f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index/key (helper borrows it)",
        f"call {RUNTIME_OBJ_DELITEM}  # remove it; missing aborts KeyError/IndexError",
        f"mov rdi, {t_base}  # release our reference to the container",
        f"call {RUNTIME_DECREF}  # (list itself is untouched; only our temp ref dies)",
        f"mov rdi, {t_idx}  # release our reference to the index object",
        f"call {RUNTIME_DECREF}  # index was single-use; usually freed here",
    ]
    return lines


def _emit_delete_slice(target: ast.Subscript, node: ast.Delete, frame: Frame, depth: int) -> list[str]:
    """Emit ``del a[lo:hi]`` as a slice store of an empty list.

    The bounds clamp exactly like a slice load (negatives shift by the
    length, out-of-range clamps), so deleting past the ends removes
    whatever overlaps and never aborts. Stepped deletions never reach
    here: the frontend refuses them like stepped stores.

    Args:
        target: Validated ``Delete`` target with a ``Slice`` (step None)
            and a ``Name`` or attribute base.
        node: Statement node for the debug comment line number.
        frame: Frame layout for slots and temps.
        depth: Temp base for this statement (four slots: base, lo, hi, empty).

    Returns:
        Assembly lines performing the slice removal.
    """
    base = target.value
    assert isinstance(base, (ast.Name, ast.Attribute))
    bound = target.slice
    assert isinstance(bound, ast.Slice) and bound.step is None
    if isinstance(base, ast.Name):
        base_desc = f"{base.id}[lo:hi]"
    else:
        base_desc = f"<recv>.{base.attr}[lo:hi]"
    t_base, t_lo, t_hi, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2), _temp(frame, depth + 3)
    sub = depth + OWN_SUBSCRIPT + 1
    lines = [f"# line {_line_no(node)}: del {base_desc} (eval base, bounds, then splice [])"]
    lines += _emit_expr(base, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the borrowed-then-owned container pointer")
    if bound.lower is not None:
        lines += _emit_expr(bound.lower, frame, sub)
    else:
        lines += [
            "# omitted lo means 0: box a fresh zero",
            "movabs rdi, 0  # arg = raw 0 (not a pointer yet)",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int box",
        ]
    lines.append(f"mov {t_lo}, rax  # park the owned lo bound")
    if bound.upper is not None:
        lines += _emit_expr(bound.upper, frame, sub)
    else:
        lines += [
            f"mov rdi, {t_base}  # arg = container (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = new owned length: omitted hi means len(a)",
        ]
    lines.append(f"mov {t_hi}, rax  # park the owned hi bound")
    lines += [
        f"call {RUNTIME_LIST_NEW}  # rax = new owned empty list: del splices []",
        f"mov {t_val}, rax  # park the owned empty iterable",
    ]
    lines += _emit_slice_store_call(t_base, t_lo, t_hi, t_val)
    return lines


def _emit_augassign(node: ast.AugAssign, frame: Frame, depth: int) -> list[str]:
    """Emit ``x OP= e`` as ``x = x OP e``.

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


def _test_yields_immortal(test: ast.expr) -> bool:
    """Decide whether a branch test value is provably immortal.

    Comparison results (``obj_eq``/``obj_lt``/``obj_contains``/``obj_is``
    and siblings) and ``not`` results (``aython_not``) are always the
    ``True``/``False`` singletons, so releasing them is a provable no-op
    call the emitter can skip. Every other expression may hand back heap.

    Args:
        test: The ``if``/``while`` test expression.

    Returns:
        True when the evaluated test value needs no decref.
    """
    if isinstance(test, ast.Compare):
        return True
    return isinstance(test, ast.UnaryOp) and isinstance(test.op, ast.Not)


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
        f"call {RUNTIME_NOT}  # rax = immortal (!test): False means truthy",
        f"mov {t_norm}, rax  # park the immortal negation (no decref: immortal)",
    ]
    if _test_yields_immortal(node.test):
        lines.append("# test value is immortal (comparison or `not`): no decref call")
    else:
        lines += [
            f"mov rdi, {t_val}  # release the original test value",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        ]
    lines += [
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
        f"call {RUNTIME_NOT}  # rax = immortal (!test)",
        f"mov {t_norm}, rax  # park the immortal negation (no decref: immortal)",
    ]
    if _test_yields_immortal(node.test):
        lines.append("# test value is immortal (comparison or `not`): no decref call")
    else:
        lines += [
            f"mov rdi, {t_val}  # release the original test value",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        ]
    lines += [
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


def _emit_function(tree: ast.Module, name: str) -> list[str]:
    """Emit one user function as ``fn_<name>`` with its own frame.

    Exact-positional defs keep the register/stack fast path: params
    arrive in ``REG_ARG_ORDER`` (or the legacy stack layout past six)
    with the count in ``r10d``; the callee checks arity and adopts.
    Flexible defs (defaults, ``*args``, keyword-only, ``**kwargs``) take
    the general mode only: the caller builds an owned positional list
    plus an owned keyword dict (``rdi``/``rsi``, ``r10d = -1``) and the
    callee binds them below. Simple defs accept both modes, branching
    on ``r10d`` first. Defaults live in ``.bss`` statics evaluated once
    at each ``def`` execution (see ``_emit_def_defaults``); the prologue
    increfs them into params, so mutable defaults stay shared like
    CPython. Falling off the end returns ``None``. Native stack depth
    is the recursion limit; deep recursion faults instead of aborting
    cleanly (documented, not guarded).

    Args:
        tree: Module sizing the shared temp-area upper bound.
        name: Validated function name; slots come from the global table.

    Returns:
        Assembly lines for the whole function including its epilogue.
    """
    global _current_fn
    _current_fn = name
    slots = _func_params[name]
    body_node = _find_def(tree, name)
    assert body_node is not None
    pos, defaults, vararg, kwonly, kw_defaults, kwarg = _sig_info(tree, name)
    nparams = len(pos)
    flexible = _is_flexible(tree, name)
    frame = Frame(
        var_index={s: i for i, s in enumerate(slots)},
        nvars=len(slots),
        reserved=1,
    )
    sym = _fn_sym(name)
    lines = _header_lines(sym)
    if flexible:
        lines += _prologue_lines(frame, _frame_bytes(tree, frame), 0)
        lines += [
            f"# general-mode entry: rdi = owned pos list, rsi = owned kw dict, r10d = -1",
            f"cmp r10d, {GENERAL_ARGC}  # flexible callees only take the general mode",
            f"jne abort_type  # a fast-mode call here is a caller bug; TypeError surfaces it",
        ]
        lines += _emit_general_bind(tree, name, frame)
    else:
        # Init every slot to None: the fast path below overwrites the
        # params (forgetting immortal None is safe), while the general
        # path releases each None before storing (a no-op either way).
        lines += _prologue_lines(frame, _frame_bytes(tree, frame), 0)
        lines += [
            f"cmp r10d, {GENERAL_ARGC}  # general mode (pos list + kw dict)?",
            f"je .Lgeneral_{sym}  # yes: bind below, then join the body",
        ]
        if nparams <= len(REG_ARG_ORDER):
            lines += [
                f"# adopt params: caller passed arg0..arg{nparams - 1 if nparams else 0} in registers, count in r10d",
                f"cmp r10d, {nparams}  # arity check first: CPython raises TypeError here",
                f"jne abort_type  # shared runtime stub: one stderr line, exit 1",
            ]
            for i in range(nparams):
                lines.append(f"mov {_slot(frame, slots[i])}, {REG_ARG_ORDER[i]}  # arg{i}: caller's owned ref, adopted not increfed")
        else:
            lines += [
                f"# adopt params: wide call, caller pushed arg0..arg{nparams - 1} on the stack, count in r10d",
                f"cmp r10d, {nparams}  # arity check first: CPython raises TypeError here",
                f"jne abort_type  # shared runtime stub: one stderr line, exit 1",
            ]
            for i in range(nparams):
                lines.append(f"mov rax, [rbp+{16 + 8 * i}]  # arg{i}: caller's owned ref on the stack, adopted not increfed")
                lines.append(f"mov {_slot(frame, slots[i])}, rax  # param slot takes ownership; caller forgets it")
        lines.append(f"jmp .Lbody_{sym}  # fast path bound: join the body")
        lines.append(f".Lgeneral_{sym}:  # general-mode binding for an exact-positional def")
        lines += _emit_general_bind(tree, name, frame)
        lines.append(f".Lbody_{sym}:  # both modes join here with params owned")
    lines.append(f"# body of {name} (every return jumps forward to .Lret_{sym}):")
    # Body statements are emitted into a buffer so the shared epilogue
    # can be appended once, after them, under the return label.
    body: list[str] = []
    for stmt in body_node.body:
        body += _emit_stmt(stmt, frame, 0)
    # Falling off the end returns None, like CPython.
    body += [
        f"lea rax, {SINGLETON_NONE}[rip]  # fell off the end: the answer is None",
        "mov rdi, rax  # arg = None singleton",
        f"call {RUNTIME_INCREF}  # own the returned None",
        f"mov {_ret_slot(frame)}, rax  # park it for the shared epilogue",
        f"jmp .Lret_{sym}  # join the normal return path",
    ]
    lines += body
    lines += [
        f".Lret_{sym}:  # every return lands here with the value parked in the return slot",
        f"# shared epilogue for {name}: release every local, return the parked value",
    ]
    for s in slots:
        lines.append(f"mov rdi, {_slot(frame, s)}  # release local {s}")
        lines.append(f"call {RUNTIME_DECREF}  # (params die here too; ownership was ours)")
    lines += [
        f"mov rax, {_ret_slot(frame)}  # rax = owned return value for the caller",
        "mov rsp, rbp  # drop the whole frame",
        "pop rbp  # restore the caller's frame base",
        "ret  # back to the caller; stack args were already cleaned by them",
    ]
    _current_fn = None
    return lines


def _c3_merge(seqs: list[list[str]]) -> list[str]:
    """Merge linearization sequences into one C3 order.

    Twin of ``frontend._c3_merge`` (kept separate so codegen never
    reads the frontend's tables): repeatedly takes the first head that
    appears in no other sequence's tail (leftmost wins), dropping it
    from every head it leads. A hierarchy with no qualifying head is
    inconsistent — the frontend refuses it before codegen ever runs,
    so the fallback here keeps the direct bases in order rather than
    hanging.

    Args:
        seqs: Linearizations to merge (each base's MRO plus the
            direct base list, leftmost first).

    Returns:
        The merged tail order, without the class itself.
    """
    pending = [list(seq) for seq in seqs if seq]
    merged: list[str] = []
    while pending:
        pending = [seq for seq in pending if seq]
        if not pending:
            return merged
        for seq in pending:
            head = seq[0]
            if not any(head in other[1:] for other in pending):
                merged.append(head)
                for other in pending:
                    if other and other[0] == head:
                        del other[0]
                break
        else:
            merged.extend(seq[0] for seq in pending if seq)
            return merged
    return merged


def _class_tables(
    tree: ast.Module,
) -> tuple[dict[str, str | None], dict[str, str], dict[str, list[tuple[str, ast.expr]]]]:
    """Collect the class table, method resolver, base chains, and values from a validated tree.

    Methods arrive already renamed to ``<Class>__<method>`` by the
    frontend, so the short name strips that prefix. Conditional
    classes (inside top-level compounds) count exactly like plain
    ones; the frontend refused every other shape before this runs. A
    subclass inherits the nearest ``__init__`` in C3 MRO order (the
    nearest DEFINING class, never a sibling branch that merely
    resolved to a farther one — the frontend resolved the same order
    into its own table at registration, which is what makes ``C(...)``
    with subclass-omitted ``__init__`` validate); this walk repeats
    that resolution from the validated ``bases`` so codegen never reads
    the frontend's tables. Class values (``NAME = const`` and valued ``NAME: T = const`` with
    int/float/str/bool/None or tuples thereof) collect per class and
    resolve along the reversed MRO with the subclass winning, like
    ``__init__`` but by copy-down (no dispatch involved, so value
    overrides stay allowed where method overrides refuse).
    ``__slots__`` declarations are skipped here (never collected),
    matching the frontend: no instance key is ever copied for them.

    Args:
        tree: Validated module to walk.

    Returns:
        An ``(init, flat, values)`` triple: class name to flattened
        ``__init__`` name (None when neither the class nor any ancestor
        defines one), method short name to flattened function name, and
        class name to its resolved ``[(name, const)]`` pairs along the
        reversed MRO (subclass wins on repeats).
    """
    init: dict[str, str | None] = {}
    flat: dict[str, str] = {}
    base_of: dict[str, list[str]] = {}
    direct_values: dict[str, dict[str, ast.expr]] = {}

    def _walk(stmts: list[ast.stmt]) -> None:
        """Collect class entries from one statement list, descending into compounds."""
        for stmt in stmts:
            if isinstance(stmt, ast.ClassDef):
                found: str | None = None
                own_vals: dict[str, ast.expr] = {}
                for sub in stmt.body:
                    if isinstance(sub, ast.Assign):
                        if len(sub.targets) == 1 and isinstance(sub.targets[0], ast.Name):
                            # ``__slots__`` declarations are skipped, never
                            # stored: the frontend admits only tuples of str
                            # constants and ignores them, so no instance key
                            # is ever copied (instances stay plain dicts).
                            if sub.targets[0].id == "__slots__":
                                continue
                            own_vals[sub.targets[0].id] = sub.value
                        continue
                    if isinstance(sub, ast.AnnAssign):
                        if sub.value is not None and isinstance(sub.target, ast.Name):
                            if sub.target.id == "__slots__":
                                continue
                            own_vals[sub.target.id] = sub.value
                        continue
                    if not isinstance(sub, ast.FunctionDef):
                        continue
                    short = sub.name[len(stmt.name) + 2:]
                    if short.startswith("__"):
                        # Dunder methods live per-class (see the
                        # frontend): only ``__init__`` resolves, at
                        # construction through ``init`` below.
                        if short == "__init__":
                            found = sub.name
                        continue
                    flat[short] = sub.name
                init[stmt.name] = found
                direct_values[stmt.name] = own_vals
                # The frontend admitted only plain-``Name`` bases; each
                # names a registered user class, ``object``, or an
                # erased builtin-exception base. Only registered classes
                # appear in ``init``, so ``object`` and erased bases end
                # every walk below at once — anything else cannot
                # survive validation.
                if stmt.bases and all(isinstance(item, ast.Name) for item in stmt.bases):
                    base_of[stmt.name] = [item.id for item in stmt.bases]
                else:
                    base_of[stmt.name] = []
            elif isinstance(stmt, ast.If):
                _walk(stmt.body)
                _walk(stmt.orelse)
            elif isinstance(stmt, (ast.While, ast.For)):
                _walk(stmt.body)
            elif isinstance(stmt, ast.Try):
                _walk(stmt.body)
                for handler in stmt.handlers:
                    _walk(handler.body)
                _walk(stmt.orelse)
                _walk(stmt.finalbody)

    _walk(tree.body)
    # C3 linearizations in source order (a base always registers
    # before its subclasses, so every direct base already linearizes;
    # the ``in mro_of`` guards only defend against a hand-built tree).
    # Erased bases (``object``, builtin exceptions) never registered,
    # so they contribute nothing and terminate their branch.
    mro_of: dict[str, list[str]] = {}
    for cls in init:
        direct = [item for item in base_of.get(cls, []) if item in mro_of]
        seqs = [mro_of[item] for item in direct]
        seqs.append([item for item in base_of.get(cls, []) if item in init])
        mro_of[cls] = [cls] + _c3_merge(seqs)
    # ``init`` still holds each class's OWN ``__init__`` (or None) from
    # the walk above: resolve inheritance along the MRO, taking the
    # nearest DEFINING class — never a sibling branch that merely
    # resolved to a farther one (the diamond: D(B, C) with C defining
    # ``__init__`` takes C's, not B's inherited A one).
    own_init = dict(init)
    for cls, own in list(own_init.items()):
        if own is not None:
            continue
        mro = mro_of.get(cls, [cls])
        seen = {cls}
        for ancestor in mro[1:]:
            if ancestor in seen or ancestor not in own_init:
                # ``object`` and erased bases never register, so they
                # end the walk with the bare dict, exactly like a
                # baseless class.
                continue
            seen.add(ancestor)
            if own_init[ancestor] is not None:
                init[cls] = own_init[ancestor]
                break
    resolved: dict[str, list[tuple[str, ast.expr]]] = {}
    for cls in init:
        merged: dict[str, ast.expr] = {}
        # Reversed MRO (farthest first, the subclass last): nearer
        # scopes overwrite farther ones, so the subclass wins and, on
        # repeats across bases, the leftmost base wins — exactly the
        # C3 order CPython observes.
        for link in reversed(mro_of.get(cls, [cls])):
            merged.update(direct_values.get(link, {}))
        resolved[cls] = list(merged.items())
    return init, flat, resolved


def _find_def(tree: ast.Module, name: str) -> ast.FunctionDef | None:
    """Locate a function definition by name, however nested in compounds.

    Conditional defs (inside top-level ``if``/``while``/``for``/``try``)
    register like module-level ones; this searches both.

    Args:
        tree: Validated module to search.
        name: Function name from the global table.

    Returns:
        The ``FunctionDef`` node, or None if it is not top-level
        (which the frontend forbids, so None means a frontend bug).
    """
    def _scan(stmts: list[ast.stmt]) -> ast.FunctionDef | None:
        for stmt in stmts:
            if isinstance(stmt, ast.FunctionDef) and stmt.name == name:
                return stmt
            if isinstance(stmt, ast.ClassDef):
                for method in stmt.body:
                    if isinstance(method, ast.FunctionDef) and method.name == name:
                        return method
            if isinstance(stmt, ast.If):
                found = _scan(stmt.body) or _scan(stmt.orelse)
                if found is not None:
                    return found
            elif isinstance(stmt, ast.While):
                found = _scan(stmt.body)
                if found is not None:
                    return found
            elif isinstance(stmt, ast.For):
                found = _scan(stmt.body)
                if found is not None:
                    return found
            elif isinstance(stmt, ast.Try):
                found = _scan(stmt.body)
                if found is not None:
                    return found
                for handler in stmt.handlers:
                    found = _scan(handler.body)
                    if found is not None:
                        return found
                found = _scan(stmt.orelse)
                if found is not None:
                    return found
                found = _scan(stmt.finalbody)
                if found is not None:
                    return found
        return None
    return _scan(tree.body)


def _sig_info(tree: ast.Module, name: str) -> tuple[list[str], list[ast.expr], str | None, list[str], list[ast.expr | None], str | None]:
    """Unpack a validated ``def`` signature for binding decisions.

    Args:
        tree: Validated module holding the definition.
        name: Function name from the global table.

    Returns:
        ``(pos, defaults, vararg, kwonly, kw_defaults, kwarg)`` where
        ``pos`` holds positional names, ``defaults`` the trailing
        positional default exprs, ``vararg`` the ``*args`` name or None,
        ``kwonly`` the keyword-only names, ``kw_defaults`` their
        defaults (None where required), and ``kwarg`` the ``**kwargs``
        name or None.

    Raises:
        CodegenError: If the definition is missing (frontend bug).
    """
    node = _find_def(tree, name)
    if node is None:
        raise CodegenError(f"missing def {name}")
    pos = [arg.arg for arg in node.args.args]
    defaults = list(node.args.defaults)
    vararg = node.args.vararg.arg if node.args.vararg is not None else None
    kwonly = [arg.arg for arg in node.args.kwonlyargs]
    kw_defaults = list(node.args.kw_defaults)
    kwarg = node.args.kwarg.arg if node.args.kwarg is not None else None
    return pos, defaults, vararg, kwonly, kw_defaults, kwarg


def _is_flexible(tree: ast.Module, name: str) -> bool:
    """Decide whether a function needs general-mode binding.

    Args:
        tree: Validated module holding the definition.
        name: Function name from the global table.

    Returns:
        True when the signature carries defaults, ``*args`` (or a bare
        ``*`` with keyword-only params), keyword-only params, or
        ``**kwargs``; only exact-positional defs stay on the fast path.
    """
    pos, defaults, vararg, kwonly, kw_defaults, kwarg = _sig_info(tree, name)
    _ = pos
    return bool(defaults) or vararg is not None or bool(kwonly) or kwarg is not None


def _is_general_call(node: ast.Call) -> bool:
    """Decide whether a call site needs general-mode building.

    Args:
        node: Validated call to a user function.

    Returns:
        True when any argument is starred or any keyword is present
        (plain ``name=value`` or ``**`` unpacking).
    """
    for argument in node.args:
        if isinstance(argument, ast.Starred):
            return True
    return bool(node.keywords)


def _default_label(name: str, index: int) -> str:
    """Render the static slot holding one default value.

    Args:
        name: Function whose default this is.
        index: Zero-based default number (positionals first, then
            keyword-only with defaults, in source order).

    Returns:
        A symbol like ``fn_f__default_0`` in the ``.bss`` section.
    """
    return f"fn_{name}__default_{index}"


def _default_count(tree: ast.Module, name: str) -> int:
    """Count the default statics one function needs.

    Args:
        tree: Validated module holding the definition.
        name: Function name from the global table.

    Returns:
        The number of positional defaults plus keyword-only defaults.
    """
    _, defaults, _, _, kw_defaults, _ = _sig_info(tree, name)
    return len(defaults) + sum(1 for default in kw_defaults if default is not None)


def _emit_for(node: ast.For, frame: Frame, depth: int) -> list[str]:
    """Emit ``for x in ...`` over lists, tuples, strings, dicts, and ranges.

    The iterable is evaluated once and parked; a raw (unboxed) counter
    slot walks ``0 .. len-1`` with the length re-read every pass, so a
    growing list is iterated live, exactly like CPython. Dicts and sets record
    their length up front and abort ``RuntimeError`` if it changes
    mid-loop, because CPython raises there instead of iterating garbage.
    Elements come from ``obj_getitem`` (dicts use ``dict_key_at`` for
    positional access), and the target slot takes ownership exactly like
    an assignment. A tuple target (``for k, v in pairs:``) unpacks each
    element the same way a tuple assignment does (dict elements unpack to
    their keys by position, like CPython iteration): the element length
    must match, else ``ValueError`` aborts. The counter is a plain integer,
    never an object, so only the iterable, index, and length temps join
    the ownership discipline.

    Args:
        node: Validated ``For`` with a plain-``Name`` or flat-tuple target.
        frame: Frame layout for slots and temps.
        depth: Temp base (iterable, raw counter, length, index, plus two
            more for tuple-target unpacking).

    Returns:
        Assembly lines looping over every element in order.
    """
    n = _next_label()
    target = node.target
    unpack: list[str] | None = None
    if isinstance(target, ast.Tuple):
        unpack = [e.id for e in target.elts]
        assert all(isinstance(e, ast.Name) for e in target.elts)
        name = ",".join(unpack)
    else:
        assert isinstance(target, ast.Name)
        name = target.id
    t_iter, t_ctr, t_len, t_idx, t_unp, t_unl = (
        _temp(frame, depth),
        _temp(frame, depth + 1),
        _temp(frame, depth + 2),
        _temp(frame, depth + 3),
        _temp(frame, depth + 4),
        _temp(frame, depth + 5),
    )
    sub = depth + 6
    lines = [f"# line {_line_no(node)}: for {name} in <iter>: (park iterable, walk 0..len-1)"]
    lines += _emit_expr(node.iter, frame, sub)
    lines += [
        f"mov {t_iter}, rax  # park the owned iterable for the whole loop",
        f"mov qword ptr {t_ctr}, 0  # raw counter = 0 (plain integer, never an object)",
        f"mov rdi, {t_iter}  # arg = iterable (helper borrows it)",
        f"call {RUNTIME_OBJ_LEN}  # rax = owned length snapshot for dict/set-change checks",
        f"mov {t_len}, rax  # park the snapshot (an owned int object)",
    ]
    lines.append(f".Lfor_top_{n}:  # every pass re-reads the live length")
    lines += [
        f"mov rdi, {t_iter}  # arg = iterable (helper borrows it)",
        f"call {RUNTIME_OBJ_LEN}  # rax = owned live length",
        f"mov r8, rax  # r8 = live length object (caller-saved: consumed before any call)",
        f"mov rax, [r8 + 16]  # rax = live length value",
        f"mov r9, {t_len}  # r9 = snapshot length object (borrowed read)",
        f"cmp rax, [r9 + 16]  # same size as loop entry?",
        f"je .Lfor_bound_{n}  # unchanged: skip the change check",
        f"mov rcx, {t_iter}  # rcx = iterable pointer (borrowed read)",
        f"mov rcx, [rcx + 8]  # rcx = iterable type tag",
        f"lea rdx, [rip + {TYPE_DICT}]  # rdx = dict tag address",
        f"cmp rcx, rdx  # is the iterable a dict?",
        f"je .Lfor_abort_{n}  # dicts abort on resize, like CPython",
        f"lea rdx, [rip + {TYPE_SET}]  # rdx = set tag address",
        f"cmp rcx, rdx  # is the iterable a set?",
        f"jne .Lfor_bound_{n}  # neither: live iteration stays correct",
        f".Lfor_abort_{n}:  # dict/set resized mid-loop",
        f"mov rdi, r8  # arg = live length (release before aborting)",
        f"call {RUNTIME_DECREF}  # drop it; abort paths still clean up",
        f"jmp abort_runtime  # CPython raises RuntimeError on resize mid-loop",
        f".Lfor_bound_{n}:  # size ok: test the counter against the length",
        f"mov rax, [r8 + 16]  # rax reloads live length value (uniform on all paths here)",
        f"mov rcx, {t_ctr}  # rcx = raw counter value",
        f"cmp rcx, rax  # counter reached length?",
        f"jae .Lfor_end_{n}  # done: exit with locals and target owned",
        f"mov rdi, r8  # arg = live length (re-read next pass)",
        f"call {RUNTIME_DECREF}  # released; the bound test already consumed it",
    ]
    if unpack is None:
        lines += [
            f"mov rdi, {_slot(frame, name)}  # arg = old target value",
            f"call {RUNTIME_DECREF}  # release it before the new element arrives",
            f"lea rax, {SINGLETON_NONE}[rip]  # slot must always hold a valid pointer",
            f"mov {_slot(frame, name)}, rax  # park immortal None until the new element lands",
        ]
    else:
        for uname in unpack:
            lines += [
                f"mov rdi, {_slot(frame, uname)}  # arg = old {uname} value",
                f"call {RUNTIME_DECREF}  # release it before the new element arrives",
                f"lea rax, {SINGLETON_NONE}[rip]  # every slot must hold a valid pointer",
                f"mov {_slot(frame, uname)}, rax  # park immortal None until unpacking lands",
            ]
    lines += [
        f"mov rdi, {t_ctr}  # arg = raw counter value (reloaded: calls clobbered rcx)",
        f"call {RUNTIME_INT_NEW}  # rax = new owned int index",
        f"mov {t_idx}, rax  # park the owned index",
        f"mov rcx, {t_iter}  # rcx = iterable pointer (borrowed read)",
        f"mov rcx, [rcx + 8]  # rcx = iterable type tag",
        f"lea rdx, [rip + {TYPE_DICT}]  # rdx = dict tag address",
        f"cmp rcx, rdx  # dicts need positional key access",
        f"je .Lfor_dict_{n}  # dict path uses dict_key_at",
        f"lea rdx, [rip + {TYPE_SET}]  # rdx = set tag address",
        f"cmp rcx, rdx  # sets need positional table access",
        f"je .Lfor_set_{n}  # set path uses set_at",
        f"mov rdi, {t_iter}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_OBJ_GETITEM}  # rax = owned element (lists/strs/ranges)",
        f"jmp .Lfor_store_{n}  # join the shared store",
        f".Lfor_dict_{n}:  # dict path: positional key lookup",
        f"mov rdi, {t_iter}  # arg1 = dict (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_DICT_KEY_AT}  # rax = owned key at position i",
        f"jmp .Lfor_store_{n}  # join the shared store",
        f".Lfor_set_{n}:  # set path: positional table lookup",
        f"mov rdi, {t_iter}  # arg1 = set (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_SET_AT}  # rax = owned element at table position i",
        f".Lfor_store_{n}:  # rax = owned element; the slot already waits as None",
    ]
    if unpack is None:
        lines += [
            f"mov {_slot(frame, name)}, rax  # target takes ownership (old value already gone)",
            f"mov rdi, {t_idx}  # release the index (single-use)",
            f"call {RUNTIME_DECREF}  # freed here; the element lives on in its slot",
        ]
    else:
        count = len(unpack)
        lines += [
            f"mov {t_unp}, rax  # park the owned element for the unpack",
            f"mov rdi, {t_idx}  # release the position index (single-use)",
            f"call {RUNTIME_DECREF}  # freed here; the element lives on in its temp",
            f"mov rdi, {t_unp}  # arg = element (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = new owned element length",
            f"mov {t_unl}, rax  # park the owned element length",
            f"mov rax, {t_unl}  # rax = element length object",
            f"cmp qword ptr [rax + 16], {count}  # arity check: CPython raises ValueError here",
            f"jne {RUNTIME_ABORT_VALUE}  # wrong element size aborts ValueError",
            f"mov rdi, {t_unl}  # release the element length (single-use)",
            f"call {RUNTIME_DECREF}  # (the arity test already consumed it)",
        ]
        for i, uname in enumerate(unpack):
            lines += [
                f"movabs rdi, {i}  # arg = raw position {i} inside the element",
                f"call {RUNTIME_INT_NEW}  # rax = new owned int index",
                f"mov {t_idx}, rax  # park the owned position index",
                f"mov rdi, {t_unp}  # arg1 = element (helper borrows it)",
                f"mov rsi, {t_idx}  # arg2 = position (helper borrows it)",
                f"call {RUNTIME_UNPACK_GETITEM}  # rax = new owned part {i}",
                f"mov {_slot(frame, uname)}, rax  # {uname} takes ownership (slot waited as None)",
                f"mov rdi, {t_idx}  # release the position index (single-use)",
                f"call {RUNTIME_DECREF}  # freed here; the part lives on in its slot",
            ]
        lines += [
            f"mov rdi, {t_unp}  # release the parked element",
            f"call {RUNTIME_DECREF}  # (every part was increfed out of it already)",
        ]
    for stmt in node.body:
        lines += _emit_stmt(stmt, frame, depth + 6)  # body temps start above the loop's own
    lines += [
        f"inc qword ptr {t_ctr}  # advance the raw counter",
        f"jmp .Lfor_top_{n}  # re-read the (possibly grown) length",
        f".Lfor_end_{n}:  # exhausted: release what the loop held",
        f"mov rdi, {t_iter}  # release the parked iterable",
        f"call {RUNTIME_DECREF}  # (the loop is done with it)",
        f"mov rdi, {t_len}  # release the length snapshot",
        f"call {RUNTIME_DECREF}  # (the index died each pass already)",
    ]
    return lines


def _handler_kinds(handler: ast.ExceptHandler) -> list[str] | None:
    """Resolve one validated handler to its dispatch kinds.

    A bare handler (or one naming ``Exception``, alone or inside a
    tuple) catches everything and resolves to None; an empty tuple
    never matches and resolves to ``[]``; anything else resolves to
    the deduplicated kind names in listed order. The frontend
    guarantees every listed name is supported.

    Args:
        handler: Validated handler with a None, Name, or Tuple type.

    Returns:
        None for catch-all, otherwise the kind names to compare.
    """
    if handler.type is None:
        return None
    if isinstance(handler.type, ast.Name):
        if handler.type.id == "Exception":
            return None
        return [handler.type.id]
    kinds: list[str] = []
    for elt in handler.type.elts:
        assert isinstance(elt, ast.Name)
        if elt.id == "Exception":
            return None
        if elt.id not in kinds:
            kinds.append(elt.id)
    return kinds


def _emit_try(node: ast.Try, frame: Frame, depth: int) -> list[str]:
    """Emit ``try``/``except``/``else``/``finally`` with kind-tagged unwinding.

    The entry pushes the handler address (plus current ``rbp``/``rsp``)
    onto the runtime handler stack; the normal path pops it, runs the
    ``else`` body when present and the body completed cleanly, then
    runs the ``finally`` body when present, and skips the handlers. An
    abort anywhere inside (including inside a callee) restores the
    entry's ``rbp``/``rsp`` and lands on the handler label with the
    kind id in ``exc_kind``. The handler entry first spills that kind
    to a reserved frame slot (so nested trys cannot overwrite it),
    then dispatches: each handler compares in order — a bare handler,
    ``except Exception``, or a tuple containing ``Exception`` matches
    everything; a tuple otherwise matches when the in-flight kind id
    equals any listed kind (``except (RuntimeError, ...)`` also matches
    ``RecursionError`` and ``NotImplementedError``, mirroring CPython's
    subclass rule — the only such pairs among supported kinds); an empty
    tuple never
    matches, falling through to the miss path like CPython. With
    ``finally`` a total miss runs the finally body and re-raises the
    saved kind; without it a miss jumps to ``exc_propagate`` to keep
    unwinding outward. Each handler
    body runs the finally body afterwards when present. A ``raise`` (or
    abort) inside a finally body replaces the in-flight exception: the
    trailing re-raise is unreachable there. Locals abandoned
    mid-expression on the throw path leak by design (the frame is
    discarded whole).

    The ``else`` body runs only on the clean path: body completed with
    no unwind, so no handler ran and no ``return`` left the body early
    (each of those skips it, like CPython). On that path it runs before
    the ``finally`` body (``body``, ``else``, ``finally``). An abort,
    ``raise``, or ``return`` inside the ``else`` body still runs the
    ``finally`` cleanup when present: the else body is wrapped in a
    synthetic finally-only guard exactly like each handler body, so the
    normal-path ``finally`` below is skipped once the guard ran it.

    Args:
        node: Validated ``Try`` with body, zero or more handlers, an
            optional else body (only with at least one handler), and an
            optional finally body. At least one handler or a finally
            body is present.
        frame: Frame layout for slots and temps.
        depth: Temp base (unused here: no expression spills cross the
            push, so handlers share the statement base).

    Returns:
        Assembly lines running the body, exactly one handler or the
        else body, and the finally body on every path that needs it.
    """
    global _try_depth
    n = _next_label()
    has_finally = bool(node.finalbody)
    has_handlers = bool(node.handlers)
    level = len(_try_stack)
    save = _exc_save_temp(frame, level)
    lines = [f"# line {_line_no(node)}: try: (push handler, run body)"]
    lines += [
        f"lea rdi, [rip + .Ltry_handler_{n}]  # handler address for unwinding",
        f"call {RUNTIME_EXC_PUSH}  # record rbp/rsp/handler (unwind target)",
    ]
    _try_stack.append(node.finalbody if has_finally else None)
    _try_depth += 1
    for stmt in node.body:
        lines += _emit_stmt(stmt, frame, depth)
    _try_depth -= 1
    lines.append(f"call {RUNTIME_EXC_POP}  # body ran clean: forget the handler")
    has_else = bool(node.orelse)
    if has_else and has_finally:
        # The else body runs on the clean path only, but a raise, an
        # abort, or a return inside it must still run the finally
        # cleanup before propagating (it would otherwise skip the
        # handler-after copies, which only cover fallthrough and
        # handler paths). Wrap the else body in a synthetic
        # finally-only try exactly like each handler body below: pop
        # the current entry first so a return inside does not run the
        # same finally twice (once as the synthetic cleanup, once as
        # the still-stacked current). The guard runs the finally on
        # its own normal path, so the plain copy below is skipped.
        cur = _try_stack.pop()
        synth = ast.Try(body=node.orelse, handlers=[], orelse=[], finalbody=node.finalbody)
        synth.lineno = _line_no(node)
        lines += _emit_try(synth, frame, depth)
        _try_stack.append(cur)
    elif has_else:
        for stmt in node.orelse:
            lines += _emit_stmt(stmt, frame, depth)
    if has_finally and not has_else:
        cur = _try_stack.pop()
        for stmt in node.finalbody:
            lines += _emit_stmt(stmt, frame, depth)
        _try_stack.append(cur)
    lines += [
        f"jmp .Ltry_end_{n}  # skip the handlers on the normal path",
        f".Ltry_handler_{n}:  # entered by exc_check with exc_kind set",
        f"mov rax, [rip + {RUNTIME_EXC_KIND}]  # spill the in-flight kind before nested trys overwrite it",
        f"mov {save}, rax  # park it in this try's reserved slot",
    ]
    if has_handlers:
        for i, handler in enumerate(node.handlers):
            kinds = _handler_kinds(handler)
            if kinds is None:
                lines.append(f"jmp .Ltry_h{n}_{i}  # catch-all handler {i}: no compare needed")
                continue
            for kind in kinds:
                if kind == "RuntimeError":
                    # CPython hierarchy within our kinds: RecursionError and
                    # NotImplementedError both subclass RuntimeError, so
                    # `except RuntimeError` catches all three (also
                    # inside tuples). No other supported kind has a
                    # supported parent (Overflow/ZeroDivision derive from
                    # ArithmeticError, Index/Key from LookupError, and
                    # neither parent is expressible here), so these are
                    # the only pairs.
                    lines += [
                        f"mov rax, [rip + {RUNTIME_EXC_KIND}]  # in-flight kind for handler {i}",
                        f"cmp rax, {EXC_KIND_IDS['RuntimeError']}  # is it RuntimeError?",
                        f"je .Ltry_h{n}_{i}  # match: run handler {i}",
                        f"cmp rax, {EXC_KIND_IDS['RecursionError']}  # ...or its subclass RecursionError?",
                        f"je .Ltry_h{n}_{i}  # match: run handler {i}",
                        f"cmp rax, {EXC_KIND_IDS['NotImplementedError']}  # ...or its subclass NotImplementedError?",
                        f"je .Ltry_h{n}_{i}  # match: run handler {i}",
                    ]
                else:
                    kind_id = EXC_KIND_IDS[kind]
                    lines += [
                        f"mov rax, [rip + {RUNTIME_EXC_KIND}]  # in-flight kind for handler {i}",
                        f"cmp rax, {kind_id}  # is it {kind}?",
                        f"je .Ltry_h{n}_{i}  # match: run handler {i}",
                    ]
            # An empty tuple emits no compares and never matches, like CPython.
        if has_finally:
            lines.append(f"jmp .Ltry_fin_unwind_{n}  # no handler matched: finally, then re-raise")
        else:
            lines.append(f"jmp {RUNTIME_EXC_PROPAGATE}  # no handler matched: keep unwinding")
    else:
        lines.append(f"jmp .Ltry_fin_unwind_{n}  # finally-only: run the cleanup, then re-raise")
    for i, handler in enumerate(node.handlers):
        lines.append(f".Ltry_h{n}_{i}:  # handler {i} body (outer trys still active)")
        _except_stack.append(level)
        if has_finally:
            # A raise/abort inside this handler must still run the
            # finally body before propagating (it would otherwise skip
            # the handler-after copy below, which only covers
            # fallthrough). Wrap the handler body in a synthetic
            # finally-only try so every unwind path runs the cleanup
            # exactly once: pop the current entry first so a return
            # inside does not run the same finally twice (once as the
            # synthetic cleanup, once as the still-stacked current).
            cur = _try_stack.pop()
            synth = ast.Try(body=handler.body, handlers=[], orelse=[], finalbody=node.finalbody)
            synth.lineno = _line_no(node)
            lines += _emit_try(synth, frame, depth)
            _try_stack.append(cur)
        else:
            for stmt in handler.body:
                lines += _emit_stmt(stmt, frame, depth)
        _except_stack.pop()
        lines.append(f"jmp .Ltry_end_{n}  # handler done (+finally): join the normal path")
    if has_finally:
        lines.append(f".Ltry_fin_unwind_{n}:  # unwind path: cleanup, then continue unwinding")
        cur = _try_stack.pop()
        for stmt in node.finalbody:
            lines += _emit_stmt(stmt, frame, depth)
        _try_stack.append(cur)
        lines += [
            f"mov rdi, {save}  # reload the saved in-flight kind (finally may have overwritten exc_kind)",
            f"call {RUNTIME_EXC_RAISE}  # continue unwinding; never falls through",
        ]
    _try_stack.pop()
    lines.append(f".Ltry_end_{n}:  # try complete: body or one handler ran (+finally)")
    return lines


def _emit_raise(node: ast.Raise, frame: Frame, depth: int) -> list[str]:
    """Emit an explicit ``raise`` as a tagged unwind.

    ``raise <Kind>`` (or ``Kind(...)``) unwinds with that kind;
    constructor arguments were validated by the frontend and are ignored
    here. Any other validated operand (a ``Name`` not naming a
    supported kind, or a call through a plain ``Name`` — the shapes
    ``.Praise`` spells) evaluates first — so ``raise f(1 // 0)``
    unwinds ``ZeroDivisionError`` from the argument, never
    ``TypeError`` — is released, and unwinds ``TypeError`` via the
    shared ``abort_type`` stub (which consults the handler stack like
    every other ``TypeError`` path and spells the exact ``aython:
    TypeError`` line when uncaught). This matches CPython because the
    frontend admits only operands that are never ``BaseException``
    instances (see ``_check_raise``). A bare ``raise`` re-raises the
    innermost enclosing handler's saved kind (spilled at handler entry,
    so nested trys cannot corrupt it); the frontend guarantees one
    exists.

    Args:
        node: Validated ``Raise`` naming one supported error kind, a
            bare re-raise inside an ``except`` body, or any other
            validated operand expression.
        frame: Frame layout for the handler save slots (bare raise only)
            and expression temps (operand path only).
        depth: Temp base for the operand evaluation (operand path only).

    Returns:
        Assembly lines that never fall through (unwind or exit).

    Raises:
        CodegenError: On an unexpected raise shape, or a bare raise with
            no enclosing handler (frontend bug).
    """
    exc = node.exc
    if exc is None:
        if not _except_stack:
            raise CodegenError("bare raise outside except handler")
        save = _exc_save_temp(frame, _except_stack[-1])
        return [
            f"# line {_line_no(node)}: raise (bare re-raise of the handler's kind)",
            f"mov rdi, {save}  # reload the handler's saved kind",
            f"call {RUNTIME_EXC_RAISE}  # unwind or exit; never falls through",
        ]
    kind: str | None = None
    if isinstance(exc, ast.Name) and exc.id in EXC_KIND_IDS and EXC_KIND_IDS[exc.id] != 0:
        kind = exc.id
    elif (
        isinstance(exc, ast.Call)
        and isinstance(exc.func, ast.Name)
        and exc.func.id in EXC_KIND_IDS
        and EXC_KIND_IDS[exc.func.id] != 0
    ):
        kind = exc.func.id
    if kind is not None:
        kind_id = EXC_KIND_IDS[kind]
        return [
            f"# line {_line_no(node)}: raise {kind} (unwind to the nearest matching handler)",
            f"mov rdi, {kind_id}  # kind id for {kind}",
            f"call {RUNTIME_EXC_RAISE}  # unwind or exit; never falls through",
        ]
    callee = exc.id if isinstance(exc, ast.Name) else None
    if callee is None and isinstance(exc, ast.Call) and isinstance(exc.func, ast.Name):
        callee = exc.func.id
    if callee is not None and callee in EXC_KIND_IDS:
        raise CodegenError(f"unexpected raise {ast.dump(exc)} (frontend bug: kind id 0)")
    lines = [f"# line {_line_no(node)}: raise <expr> (evaluate, release, unwind TypeError)"]
    lines += _emit_expr(exc, frame, depth)
    lines += [
        "mov rdi, rax  # rdi = evaluated operand (owned; the abort carries only the kind)",
        f"call {RUNTIME_DECREF}  # release the operand so the abort path stays tidy",
        "jmp abort_type  # a non-exception operand is a TypeError, like CPython",
    ]
    return lines


def _emit_return(node: ast.Return, frame: Frame, depth: int) -> list[str]:
    """Emit ``return`` (or bare ``return`` meaning ``None``).

    The value is parked in the reserved return slot and control jumps to
    the function's shared epilogue, which releases every local first so
    no path leaks. Must only run inside a function body. Leaving a
    ``try`` pops its handler first; when the try has a ``finally`` the
    cleanup runs after each pop, innermost first, so ``return`` inside a
    try body still runs every enclosing finally (a ``return`` inside a
    finally body itself overrides, like CPython, because its jump skips
    the rest). Pops run before their finally body so cleanup that raises
    cannot re-enter its own handler.

    One ownership shortcut keeps the hot path lean: ``return <local>``
    moves the slot's reference instead of incref/decrefing the same
    pointer (the slot waits as borrowed ``None``).

    Args:
        node: Validated ``Return``; value may be None.
        frame: Function frame layout with one reserved slot.
        depth: Temp base for the returned expression.

    Returns:
        Assembly lines that never fall through to the next statement.

    Raises:
        CodegenError: If emitted outside a function (frontend bug).
    """
    global _try_depth
    if _current_fn is None:
        raise CodegenError("return outside function")
    sym = _fn_sym(_current_fn)

    def _unwind_lines() -> list[str]:
        """Pop active handlers, running each finally innermost first.

        Trims the global try stack as it goes so a ``return`` inside an
        emitted finally body sees only the outer trys (no double-run).
        Never falls through: the caller appends the value parking before
        it and the epilogue jump after it.

        Returns:
            Assembly lines popping handlers and running finally bodies.
        """
        global _try_depth
        out: list[str] = []
        snapshot = list(_try_stack)
        snap_depth = _try_depth
        saved_stack = list(_try_stack)
        saved_depth = _try_depth
        try:
            for idx in range(len(snapshot) - 1, -1, -1):
                finalbody = snapshot[idx]
                active = idx < snap_depth
                if active:
                    out.append(f"call {RUNTIME_EXC_POP}  # pop one active try: return leaves every handler")
                _try_stack[:] = snapshot[:idx]
                _try_depth = min(snap_depth, idx)
                if finalbody is not None:
                    for stmt in finalbody:
                        out += _emit_stmt(stmt, frame, depth)
        finally:
            _try_stack[:] = saved_stack
            _try_depth = saved_depth
        return out

    lines = [f"# line {_line_no(node)}: return <expr> (park value, release locals, leave)"]
    if node.value is not None and isinstance(node.value, ast.Name):
        # Return-local forwarding: move the slot's owned reference to the
        # return slot FIRST (CPython evaluates the value before running
        # finally), then unwind. Parking first keeps the value safe while
        # finally bodies clobber rax, and a finally assignment to the same
        # name cannot change the already-moved result.
        name = node.value.id
        lines += [
            f"mov rax, {_slot(frame, name)}  # take over {name}'s owned ref (no incref: ownership moves)",
            f"lea rcx, {SINGLETON_NONE}[rip]  # rcx = immortal None (borrowed, never freed)",
            f"mov {_slot(frame, name)}, rcx  # slot waits as None; its epilogue decref is a no-op",
            f"mov {_ret_slot(frame)}, rax  # park the moved value before finally bodies clobber rax",
        ]
        lines += _unwind_lines()
        lines += [
            f"jmp .Lret_{sym}  # shared epilogue releases locals, returns the parked value",
        ]
        return lines
    if node.value is not None:
        lines += _emit_expr(node.value, frame, depth)
    else:
        lines += [
            f"lea rax, {SINGLETON_NONE}[rip]  # bare return means None",
            "mov rdi, rax  # arg = None singleton",
            f"call {RUNTIME_INCREF}  # own the returned None",
        ]
    lines += [
        f"mov {_ret_slot(frame)}, rax  # park the owned value before finally bodies clobber rax",
    ]
    lines += _unwind_lines()
    lines += [
        f"jmp .Lret_{sym}  # shared epilogue releases locals, returns the parked value",
    ]
    return lines


def _emit_user_call(name: str, node: ast.Call, frame: Frame, depth: int) -> list[str]:
    """Emit a call to a user-defined function, fast or general mode.

    Exact-positional calls to exact-positional defs keep the register
    (or stack-spill past six) fast path with the count in ``r10d``.
    Anything else — a flexible callee, a keyword, or a ``*``/``**``
    unpacking — builds an owned positional list plus an owned keyword
    dict and calls with ``r10d = -1``; the callee binds them (see
    ``_emit_general_bind``) and adopts both containers. The caller owns
    the returned ``rax`` either way.

    Args:
        name: Validated function name in the global table.
        node: Validated call to that function.
        frame: Caller frame layout for slots and temps.
        depth: Temp base for the call.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    if not _func_flexible.get(name, False) and not _is_general_call(node):
        return _emit_fast_call(name, node.args, frame, depth)
    return _emit_general_call(name, node, frame, depth)


def _emit_method_user_call(attr: str, receiver: ast.expr, node: ast.Call, frame: Frame, depth: int) -> list[str]:
    """Emit a ``c.m(...)`` user-method call with the instance first.

    The receiver expression becomes the call's explicit first argument
    (``self`` is an ordinary adopted parameter), so the flattened
    ``<Class>__<method>`` function sees the instance exactly where a
    hand-written first argument would sit. Fast and general modes,
    flexible-signature binding, and ownership all reuse the user-call
    machinery unchanged: only the argument list gains one element.

    Args:
        attr: Validated method short name (unique program-wide).
        receiver: Object the method is called on, evaluated once.
        node: Validated call with any keyword/star shape.
        frame: Caller frame layout for slots and temps.
        depth: Temp base for the call.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    flat = _cls_method_flat[attr]
    synth = ast.Call(
        func=ast.Name(id=flat, ctx=ast.Load()),
        args=[receiver] + list(node.args),
        keywords=node.keywords,
    )
    ast.copy_location(synth, node)
    ast.copy_location(synth.func, node.func)
    lines = [f"# method call {attr}(...) resolves to {flat} (instance travels as arg0)"]
    lines += _emit_user_call(flat, synth, frame, depth)
    return lines


def _emit_class_values(cls: str, frame: Frame, depth: int) -> list[str]:
    """Emit the copy-down of one class's resolved constants into the instance.

    Each ``(name, const)`` pair boxes fresh (ints, floats, strs, tuples
    via the shared emitters; bools/None/empty tuple via the immortal
    singletons) and setitems into the parked instance dict with a
    pooled key string, releasing both temps after. Pairs arrive
    base-first from :func:`_class_tables`, so a subclass overwrites its
    base, and ``__init__`` (emitted after) may overwrite them again —
    the same order CPython observes (class dict, then instance dict).

    Args:
        cls: Validated class name being instantiated.
        frame: Caller frame layout for slots and temps.
        depth: Temp base (the instance parks at ``depth``; this uses
            ``depth + 1``/``depth + 2`` for key/value with constants
            built above).

    Returns:
        Assembly lines populating the instance dict, or nothing when
        neither the class nor any ancestor defines a value.
    """
    pairs = _cls_values.get(cls, [])
    if not pairs:
        return []
    t_inst = _temp(frame, depth)
    t_key = _temp(frame, depth + 1)
    t_val = _temp(frame, depth + 2)
    sub = depth + 3
    lines = [f"# class {cls}: copy {len(pairs)} constant(s) into the instance (base-first)"]
    for name, const in pairs:
        lines += _emit_expr(const, frame, sub)
        lines += [
            f"mov {t_val}, rax  # park the owned const for {name!r}",
        ]
        lines += _emit_key_lines(name, frame, sub)
        lines += [
            f"mov {t_key}, rax  # park the owned key for {name!r}",
            f"mov rdi, {t_inst}  # arg1 = instance (helper borrows it)",
            f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
            f"mov rdx, {t_val}  # arg3 = value (helper takes its own incref)",
            f"call {RUNTIME_OBJ_SETITEM}  # inst[{name!r}] = const; old entry released inside",
            f"mov rdi, {t_key}  # release our reference to the key",
            f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the store)",
            f"mov rdi, {t_val}  # release our reference to the const",
            f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the store)",
        ]
    return lines


def _emit_class_inst(cls: str, node: ast.Call, frame: Frame, depth: int) -> list[str]:
    """Emit a ``C(...)`` instantiation: a fresh dict plus values plus ``__init__``.

    Instances are plain dicts: ``dict_new`` allocates one, class-level
    constants copy in next (base-first, so a subclass wins, reusing the
    pooled key strings and the constant boxers with no new heap kind),
    then an extra incref splits ownership (one ref for the ``__init__``
    call, one for the result), and the flattened
    ``<Class>____init__`` runs with the instance as explicit first
    argument through the same fast or general path a hand-written call
    would take. The ``__init__`` runs after the values, so it may
    overwrite the same name (like CPython, where the instance dict
    shadows the class dict). The ``__init__`` result is dropped
    (CPython ignores it too); the surviving instance ref is the value.
    A class with no ``__init__`` anywhere in its base chain skips the
    call: the populated dict is the value (the frontend refused
    arguments there, so no arity check is needed). All admitted values
    are immutable, so sharing across instances is unobservable.

    Args:
        cls: Validated class name being instantiated.
        node: Validated call with any keyword/star shape.
        frame: Caller frame layout for slots and temps.
        depth: Temp base (the instance parks at ``depth``; values and
            the call build above it).

    Returns:
        Assembly lines leaving the owned instance dict in rax.
    """
    t_inst = _temp(frame, depth)
    sub = depth + 1
    lines = [f"# line {_line_no(node)}: {cls}(...) (fresh instance dict, values, init when defined)"]
    lines += [
        f"call {RUNTIME_DICT_NEW}  # rax = new owned empty dict: the instance namespace",
        f"mov {t_inst}, rax  # park the owned instance",
    ]
    lines += _emit_class_values(cls, frame, depth)
    init = _cls_init.get(cls)
    if init is None:
        lines.append(f"mov rax, {t_inst}  # no __init__: the populated dict is the value")
        return lines
    lines += [
        f"mov rdi, {t_inst}  # arg = instance (helper borrows it)",
        f"call {RUNTIME_INCREF}  # split ownership: one ref for the call, one for the result",
    ]
    if not _func_flexible.get(init, False) and not _is_general_call(node):
        lines += _emit_fast_call(init, node.args, frame, sub, leading=(t_inst,))
    else:
        lines += _emit_general_call(init, node, frame, sub, leading=(t_inst,))
    t_res = _temp(frame, sub)
    lines += [
        f"mov {t_res}, rax  # park the __init__ result (its temp slot died with the call)",
        f"lea rcx, {SINGLETON_NONE}[rip]  # the only acceptable __init__ answer",
        "cmp rax, rcx  # returned None?",
        "jne abort_type  # no: CPython raises TypeError, like any wrong kind",
        f"mov rdi, {t_res}  # release the __init__ return (None: a no-op)",
        f"call {RUNTIME_DECREF}  # (the instance survives in memory, not in a temp)",
        # NOTE: t_inst's pointer still addresses the instance (one ref
        # remains: the call adopted its copy and released it at return).
        # Reloading the temp is safe: no call sits between the decref
        # above and the move below, and the instance cannot have been
        # freed (its last ref travels to our caller next).
        f"mov rax, {t_inst}  # rax = owned instance for our caller (surviving ref)",
    ]
    return lines


def _emit_fast_call(
    name: str,
    args: list[ast.expr],
    frame: Frame,
    depth: int,
    leading: tuple[str, ...] = (),
) -> list[str]:
    """Emit the register/stack fast path for a positional-only call.

    Args:
        name: Validated function name in the global table.
        args: Already-validated positional argument expressions.
        frame: Caller frame layout for slots and temps.
        depth: Temp base; one slot per argument above it.
        leading: Already-parked owned operands travelling first (the
            instance for an ``__init__`` call); they sit outside
            ``[depth, ...)`` and move straight into registers or stack
            slots ahead of the evaluated arguments.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    n_site = len(args)
    n = n_site + len(leading)
    lines = [f"# call {name}(...) ({n} args in registers, count in r10d)"]
    sub = depth + n + 1
    for i, arg in enumerate(args):
        assert not isinstance(arg, ast.Starred)
        lines += _emit_expr(arg, frame, sub)
        lines.append(f"mov {_temp(frame, depth + i)}, rax  # park owned arg{i}")
    operands = list(leading) + [_temp(frame, depth + i) for i in range(n_site)]
    if n <= len(REG_ARG_ORDER):
        # Registers are caller-saved and no call sits between these
        # moves and the call, so the args survive intact. rsp never
        # moves, so no pad and no cleanup: alignment holds by itself.
        for i in range(n):
            lines.append(f"mov {REG_ARG_ORDER[i]}, {operands[i]}  # arg{i} -> register (owned ref travels with it)")
        lines += [
            f"mov r10d, {n}  # argc for the callee's arity check",
            f"call {_fn_sym(name)}  # rax = owned result; args adopted, not borrowed",
        ]
        return lines
    lines[0] = f"# call {name}(...) ({n} args on the stack, count in r10d)"
    lines += [
        "# wide call: register file exhausted, falling back to the stack layout",
    ]
    # Pad FIRST so the args always sit directly above the return address:
    # [rbp+16+8*i] is arg i regardless of parity. Padding after the pushes
    # would wedge a dead slot between the return address and arg0.
    if n % 2 == 1:
        lines.append("sub rsp, 8  # pad: odd arg count would misalign rsp at call")
    for i in range(n - 1, -1, -1):
        lines.append(f"push qword ptr {operands[i]}  # arg{i} (reverse: arg0 deepest)")
    lines += [
        f"mov r10d, {n}  # argc for the callee's arity check",
        f"call {_fn_sym(name)}  # rax = owned result; args adopted, not borrowed",
    ]
    cleanup = 8 * (n + n % 2)
    if cleanup:
        lines.append(f"add rsp, {cleanup}  # drop our arg slots (ownership already transferred)")
    return lines


def _box_name_lines(name_str: str, frame: Frame, temp: str) -> list[str]:
    """Emit code boxing a keyword name into a fresh owned ``str``.

    Args:
        name_str: Parameter name (ASCII identifier).
        frame: Frame layout (unused; kept for symmetry).
        temp: Memory operand parking the owned name.

    Returns:
        Assembly lines leaving the owned name in ``temp``.
    """
    _ = frame
    label = _str_label(name_str)
    raw = name_str.encode("utf-8")
    return [
        f"lea rdi, {label}[rip]  # keyword name {name_str!r} bytes",
        f"mov rsi, {len(raw)}  # name length",
        f"call {RUNTIME_STR_NEW}  # rax = new owned str for the lookup",
        f"mov {temp}, rax  # park the owned name",
    ]


def _emit_def_defaults(node: ast.FunctionDef, frame: Frame) -> list[str]:
    """Emit def-time evaluation of one function's default values.

    Each default expression runs in the defining scope (the current
    frame) in source order; the owned result moves into its
    ``.bss`` static (releasing any previous value first, so a
    re-executed ``def`` — e.g. inside an ``if`` or loop — replaces
    rather than leaks). Mutable defaults therefore keep identity
    across calls, matching CPython observably.

    Args:
        node: The ``def`` node whose defaults to evaluate.
        frame: Defining-scope frame for slots and temps.

    Returns:
        Assembly lines evaluating and storing every default.
    """
    pos = [arg.arg for arg in node.args.args]
    npos_defaults = len(node.args.defaults)
    kwonly = [arg.arg for arg in node.args.kwonlyargs]
    kw_defaults = list(node.args.kw_defaults)
    pairs: list[tuple[str, ast.expr, int]] = []
    index = 0
    for default in node.args.defaults:
        pairs.append((pos[len(pos) - npos_defaults + (index)], default, index))
        index += 1
    for name, default in zip(kwonly, kw_defaults):
        if default is not None:
            pairs.append((name, default, index))
            index += 1
    if not pairs:
        return [f"# def {node.name}: no defaults to evaluate"]
    lines = [f"# def {node.name}: evaluate {len(pairs)} default(s) into hidden statics"]
    spill = _temp(frame, 0)
    sub = 1
    for param, default, static_index in pairs:
        label = _default_label(node.name, static_index)
        lines.append(f"# default for {param} -> {label}")
        lines += _emit_expr(default, frame, sub)
        lines += [
            f"mov {spill}, rax  # park the owned default across the release call",
            f"mov rdi, [rip + {label}]  # rdi = previous default (0 on first execution)",
            "test rdi, rdi  # first execution?",
            f"jz .Ldef{static_index}_{node.name}_first  # yes: nothing to release",
            f"call {RUNTIME_DECREF}  # release the previous default object",
            f".Ldef{static_index}_{node.name}_first:  # store the fresh default",
            f"mov rax, {spill}  # rax = fresh owned default again",
            f"mov [rip + {label}], rax  # static owns it; calls incref it out",
        ]
    return lines


def _emit_class_defaults(node: ast.ClassDef, frame: Frame) -> list[str]:
    """Emit a class statement's one runtime effect: method defaults.

    A class body executes once at its statement, exactly like the
    ``def`` it resembles: each method's defaults evaluate in the
    defining scope into hidden ``.bss`` statics (see
    :func:`_emit_def_defaults`). There is no class object to build and
    no namespace dict to fill: methods already flattened to
    ``<Class>__<method>`` functions at registration, so defaults are
    the whole effect.

    Args:
        node: The validated ``ClassDef`` node with renamed methods.
        frame: Defining-scope frame for slots and temps.

    Returns:
        Assembly lines evaluating every method's defaults in order.
    """
    lines = [f"# line {_line_no(node)}: class {node.name}: evaluate method defaults in order"]
    for stmt in node.body:
        if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
            lines += _emit_def_defaults(stmt, frame)
    return lines


def _defaults_bss_lines(tree: ast.Module) -> list[str]:
    """Emit the ``.bss`` statics holding per-function default values.

    Walks top-level compounds as well as the module body, since
    conditional defs carry defaults too.

    Args:
        tree: Validated module to scan for flexible defs.

    Returns:
        ``.bss`` lines reserving one quad per default, or nothing when
        no function carries defaults.
    """

    def _scan(stmts: list[ast.stmt], out: list[str]) -> None:
        """Collect one label pair per default in source order.

        Args:
            stmts: Statements to walk for defs.
            out: Accumulator for the label lines.
        """
        for stmt in stmts:
            if isinstance(stmt, ast.FunctionDef):
                for index in range(_default_count(tree, stmt.name)):
                    out.append(f"{_default_label(stmt.name, index)}:  # hidden default {index} for {stmt.name}")
                    out.append("    .skip 8  # one owned PyObject* (0 until the def executes)")
            elif isinstance(stmt, ast.ClassDef):
                for method in stmt.body:
                    if isinstance(method, ast.FunctionDef):
                        for index in range(_default_count(tree, method.name)):
                            out.append(f"{_default_label(method.name, index)}:  # hidden default {index} for {method.name}")
                            out.append("    .skip 8  # one owned PyObject* (0 until the def executes)")
            elif isinstance(stmt, ast.If):
                _scan(stmt.body, out)
                _scan(stmt.orelse, out)
            elif isinstance(stmt, ast.While):
                _scan(stmt.body, out)
            elif isinstance(stmt, ast.For):
                _scan(stmt.body, out)
            elif isinstance(stmt, ast.Try):
                _scan(stmt.body, out)
                for handler in stmt.handlers:
                    _scan(handler.body, out)
                _scan(stmt.orelse, out)
                _scan(stmt.finalbody, out)

    entries: list[str] = []
    _scan(tree.body, entries)
    if not entries:
        return []
    return [".section .bss  # hidden per-function default slots (never heap objects)"] + entries


def _emit_general_bind(tree: ast.Module, name: str, frame: Frame) -> list[str]:
    """Emit general-mode binding of a pos list + kw dict to params.

    On entry ``rdi`` holds the owned positional list and ``rsi`` the
    owned keyword dict (both adopted from the caller). A fresh sentinel
    list distinguishes present from missing keys through pointer
    identity (``dict_get``/``dict_pop_default`` return the sentinel
    itself on a miss, so no value can collide with it). Positional
    params fill from the list first (a keyword for the same name is a
    duplicate ``TypeError``), then from the dict, then from the static
    default, else ``TypeError``. Excess positionals collect into a fresh
    tuple for ``*args`` (or abort when there is none); keyword-only
    params pop from the dict (or take defaults, else ``TypeError``);
    leftovers move into ``**kwargs`` (or abort as unknown). The list,
    the dict (unless moved into ``**kwargs``), and the sentinel are
    released; params own their bound values.

    Args:
        tree: Validated module holding the signature.
        name: Function being entered.
        frame: Callee frame for slots and temps.

    Returns:
        Assembly lines binding every param or aborting ``TypeError``.
    """
    pos, defaults, vararg, kwonly, kw_defaults, kwarg = _sig_info(tree, name)
    npos = len(pos)
    npos_required = npos - len(defaults)
    sym = _fn_sym(name)
    t_pos = _temp(frame, 0)
    t_kw = _temp(frame, 1)
    t_sent = _temp(frame, 2)
    t_len = _temp(frame, 3)
    t_idx = _temp(frame, 4)
    t_key = _temp(frame, 5)
    t_val = _temp(frame, 6)
    t_tmp = _temp(frame, 7)
    t_tup = _temp(frame, 8)
    t_raw_len = _temp(frame, 9)
    t_raw_i = _temp(frame, 10)
    static_base = 0
    kw_static_base = len(defaults)
    lines = [
        f"# general bind for {name}: rdi = pos list, rsi = kw dict (both adopted)",
        f"mov {t_pos}, rdi  # park the owned positional list",
        f"mov {t_kw}, rsi  # park the owned keyword dict",
        f"call {RUNTIME_LIST_NEW}  # rax = fresh empty list as the missing-key sentinel",
        f"mov {t_sent}, rax  # park the sentinel (unique pointer: never a real value)",
    ]
    if vararg is None:
        lines += [
            f"mov rdi, {t_pos}  # arg = pos list (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = owned length",
            f"mov {t_len}, rax  # park it",
            f"mov rax, {t_len}  # rax = length object",
            f"cmp qword ptr [rax + 16], {npos}  # more positionals than params?",
            f"ja .Ltoomany_{sym}  # yes: TypeError (jump BEFORE the release: calls clobber flags)",
            f"mov rdi, {t_len}  # release the length (fitting case)",
            f"call {RUNTIME_DECREF}  # (the compare already consumed it)",
            f"jmp .Lokcount_{sym}  # fitting: continue binding",
            f".Ltoomany_{sym}:  # too many positionals",
            f"mov rdi, {t_len}  # release the length (overflow case)",
            f"call {RUNTIME_DECREF}  # (still owned here; abort discards the frame)",
            f"jmp abort_type  # too many positional args: TypeError, like CPython",
            f".Lokcount_{sym}:  # positional count fits",
        ]
    for i, pname in enumerate(pos):
        n = _next_label()
        lines += _box_name_lines(pname, frame, t_key)
        has_default = i >= npos_required
        static_index = static_base + (i - npos_required) if has_default else -1
        lines += [
            f"mov rdi, {t_pos}  # arg = pos list (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = owned length",
            f"mov {t_len}, rax  # park it",
            f"mov rax, {t_len}  # rax = length object",
            f"cmp qword ptr [rax + 16], {i + 1}  # positional {i} present?",
            f"jae .Lpos{i}_{n}_{sym}  # present: take it (jump BEFORE the release: calls clobber flags)",
            f"mov rdi, {t_len}  # release the length (absent case)",
            f"call {RUNTIME_DECREF}  # (the compare already consumed it)",
            f"mov rdi, {t_kw}  # arg1 = kw dict (helper borrows it)",
            f"mov rsi, {t_key}  # arg2 = name (helper borrows it)",
            f"mov rdx, {t_sent}  # arg3 = sentinel for a miss",
            f"call {RUNTIME_DICT_POP_DEFAULT}  # rax = owned value or sentinel (entry popped on hit)",
            f"mov {t_tmp}, rax  # park the probe",
            f"mov rax, {t_tmp}  # rax = probe pointer",
            f"mov rcx, {t_sent}  # rcx = sentinel pointer",
            f"cmp rax, rcx  # keyword present?",
            f"jne .Lposkw{i}_{n}_{sym}  # yes: use the popped value",
            f"mov rdi, {t_tmp}  # release the sentinel copy",
            f"call {RUNTIME_DECREF}  # (the missing path keeps the sentinel alive)",
        ]
        if has_default:
            label = _default_label(name, static_index)
            lines += [
                f"mov rax, [rip + {label}]  # rax = borrowed default for {pname}",
                "mov rdi, rax  # arg = default (helper borrows it)",
                f"call {RUNTIME_INCREF}  # own a copy for the param",
                f"mov {t_val}, rax  # park the copy: the release call below clobbers rax",
                f"mov rdi, {_slot(frame, pname)}  # release the None init",
                f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
                f"mov rax, {t_val}  # rax = default copy again",
                f"mov {_slot(frame, pname)}, rax  # {pname} owns the default copy",
            ]
        else:
            lines += [f"jmp abort_type  # missing required arg {pname}: TypeError, like CPython"]
        lines += [
            f"jmp .Lposdone{i}_{n}_{sym}  # bound from keyword/default: skip the positional path",
            f".Lposkw{i}_{n}_{sym}:  # keyword filled positional {i}",
            f"mov rdi, {_slot(frame, pname)}  # release the None init",
            f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
            f"mov rax, {t_tmp}  # rax = popped owned value",
            f"mov {_slot(frame, pname)}, rax  # {pname} owns it",
            f"jmp .Lposdone{i}_{n}_{sym}  # bound: skip the positional path",
            f".Lpos{i}_{n}_{sym}:  # positional {i} present in the list",
            f"mov rdi, {t_len}  # release the length (present case)",
            f"call {RUNTIME_DECREF}  # (the compare already consumed it)",
            f"movabs rdi, {i}  # raw index {i}",
            f"call {RUNTIME_INT_NEW}  # rax = owned index box",
            f"mov {t_idx}, rax  # park it",
            f"mov rdi, {t_pos}  # arg1 = pos list (helper borrows it)",
            f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
            f"call {RUNTIME_OBJ_GETITEM}  # rax = new owned element",
            f"mov {t_val}, rax  # park it across the cleanup calls",
            f"mov rdi, {t_idx}  # release the index",
            f"call {RUNTIME_DECREF}  # (single-use)",
            f"mov rdi, {t_kw}  # arg1 = kw dict (helper borrows it)",
            f"mov rsi, {t_key}  # arg2 = name (helper borrows it)",
            f"mov rdx, {t_sent}  # arg3 = sentinel for a miss",
            f"call {RUNTIME_DICT_GET}  # rax = owned value or sentinel (dict untouched)",
            f"mov {t_tmp}, rax  # park the probe",
            f"mov rax, {t_tmp}  # rax = probe pointer",
            f"mov rcx, {t_sent}  # rcx = sentinel pointer",
            f"cmp rax, rcx  # keyword also present?",
            f"je .Lposok{i}_{n}_{sym}  # no: the only value wins",
            f"jmp abort_type  # got multiple values for {pname}: TypeError, like CPython",
            f".Lposok{i}_{n}_{sym}:  # positional {i} is unique",
            f"mov rdi, {t_tmp}  # release the sentinel copy",
            f"call {RUNTIME_DECREF}  # (the missing path keeps the sentinel alive)",
            f"mov rdi, {_slot(frame, pname)}  # release the None init",
            f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
            f"mov rax, {t_val}  # rax = owned positional element",
            f"mov {_slot(frame, pname)}, rax  # {pname} owns it",
            f".Lposdone{i}_{n}_{sym}:  # positional {i} bound",
            f"mov rdi, {t_key}  # release the name (single-use)",
            f"call {RUNTIME_DECREF}  # (names are rebuilt per param)",
        ]
    if vararg is not None:
        n = _next_label()
        lines += [
            f"call {RUNTIME_TUPLE_NEW}  # rax = fresh empty tuple for *{vararg}",
            f"mov {t_tup}, rax  # park it across the loop",
            f"mov rdi, {t_pos}  # arg = pos list (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = owned length",
            f"mov {t_len}, rax  # park it",
            f"mov rax, {t_len}  # rax = length object",
            f"mov rax, [rax + 16]  # rax = raw length value",
            f"mov {t_raw_len}, rax  # raw length (plain integer, not an object)",
            f"mov rdi, {t_len}  # release the length object",
            f"call {RUNTIME_DECREF}  # (the count lives on raw)",
            f"mov qword ptr {t_raw_i}, {npos}  # raw index starts past the positionals",
            f".Lvarloop_{n}_{sym}:  # collect one excess positional per pass",
            f"mov rax, {t_raw_i}  # rax = raw index",
            f"cmp rax, {t_raw_len}  # exhausted?",
            f"jae .Lvardone_{n}_{sym}  # yes: the tuple is complete",
            f"mov rdi, rax  # arg = raw index value",
            f"call {RUNTIME_INT_NEW}  # rax = owned index box",
            f"mov {t_idx}, rax  # park it",
            f"mov rdi, {t_pos}  # arg1 = pos list (helper borrows it)",
            f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
            f"call {RUNTIME_OBJ_GETITEM}  # rax = new owned element",
            f"mov {t_val}, rax  # park it",
            f"mov rdi, {t_idx}  # release the index",
            f"call {RUNTIME_DECREF}  # (single-use)",
            f"mov rdi, {t_tup}  # arg1 = tuple (helper borrows it)",
            f"mov rsi, {t_val}  # arg2 = element (helper takes its own incref)",
            f"call {RUNTIME_TUPLE_APPEND}  # tuple grows by one",
            f"mov rdi, {t_val}  # release our element ref",
            f"call {RUNTIME_DECREF}  # (the tuple keeps its own incref)",
            f"inc qword ptr {t_raw_i}  # next excess positional",
            f"jmp .Lvarloop_{n}_{sym}  # collect it",
            f".Lvardone_{n}_{sym}:  # *{vararg} complete",
            f"mov rdi, {_slot(frame, vararg)}  # release the None init",
            f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
            f"mov rax, {t_tup}  # rax = owned excess tuple",
            f"mov {_slot(frame, vararg)}, rax  # *{vararg} owns it",
        ]
    for j, kname in enumerate(kwonly):
        n = _next_label()
        kdefault = kw_defaults[j]
        lines += _box_name_lines(kname, frame, t_key)
        lines += [
            f"mov rdi, {t_kw}  # arg1 = kw dict (helper borrows it)",
            f"mov rsi, {t_key}  # arg2 = name (helper borrows it)",
            f"mov rdx, {t_sent}  # arg3 = sentinel for a miss",
            f"call {RUNTIME_DICT_POP_DEFAULT}  # rax = owned value or sentinel (entry popped on hit)",
            f"mov {t_tmp}, rax  # park the probe",
            f"mov rax, {t_tmp}  # rax = probe pointer",
            f"mov rcx, {t_sent}  # rcx = sentinel pointer",
            f"cmp rax, rcx  # keyword present?",
            f"jne .Lkwonly{j}_{n}_{sym}  # yes: use the popped value",
            f"mov rdi, {t_tmp}  # release the sentinel copy",
            f"call {RUNTIME_DECREF}  # (the missing path keeps the sentinel alive)",
        ]
        if kdefault is not None:
            static_index = kw_static_base + sum(1 for d in kw_defaults[:j] if d is not None)
            label = _default_label(name, static_index)
            lines += [
                f"mov rax, [rip + {label}]  # rax = borrowed default for {kname}",
                "mov rdi, rax  # arg = default (helper borrows it)",
                f"call {RUNTIME_INCREF}  # own a copy for the param",
                f"mov {t_val}, rax  # park the copy: the release call below clobbers rax",
                f"mov rdi, {_slot(frame, kname)}  # release the None init",
                f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
                f"mov rax, {t_val}  # rax = default copy again",
                f"mov {_slot(frame, kname)}, rax  # {kname} owns the default copy",
            ]
        else:
            lines += [f"jmp abort_type  # missing keyword-only {kname}: TypeError, like CPython"]
        lines += [
            f"jmp .Lkwdone{j}_{n}_{sym}  # bound from default: skip the popped path",
            f".Lkwonly{j}_{n}_{sym}:  # keyword supplied {kname}",
            f"mov rdi, {_slot(frame, kname)}  # release the None init",
            f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
            f"mov rax, {t_tmp}  # rax = popped owned value",
            f"mov {_slot(frame, kname)}, rax  # {kname} owns it",
            f".Lkwdone{j}_{n}_{sym}:  # keyword-only {kname} bound",
            f"mov rdi, {t_key}  # release the name (single-use)",
            f"call {RUNTIME_DECREF}  # (names are rebuilt per param)",
        ]
    if kwarg is not None:
        lines += [
            f"# **{kwarg} takes the leftover keywords (ownership moves, no copy)",
            f"mov rdi, {_slot(frame, kwarg)}  # release the None init",
            f"call {RUNTIME_DECREF}  # (no-op on the immortal None)",
            f"mov rax, {t_kw}  # rax = owned leftover dict",
            f"mov {_slot(frame, kwarg)}, rax  # **{kwarg} owns it outright",
            f"mov rdi, {t_pos}  # release the pos list",
            f"call {RUNTIME_DECREF}  # (elements were increfed out already)",
            f"mov rdi, {t_sent}  # release the sentinel",
            f"call {RUNTIME_DECREF}  # (unique: freed here)",
        ]
    else:
        lines += [
            "# no **kwargs: leftovers are unknown keywords",
            f"mov rdi, {t_kw}  # arg = kw dict (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = owned leftover count",
            f"mov {t_len}, rax  # park it",
            f"mov rax, {t_len}  # rax = length object",
            f"cmp qword ptr [rax + 16], 0  # any keyword left?",
            f"je .Lknown_{sym}  # none: clean (jump BEFORE the release: calls clobber flags)",
            f"mov rdi, {t_len}  # release the length (unknown case)",
            f"call {RUNTIME_DECREF}  # (still owned here; abort discards the frame)",
            f"jmp abort_type  # unknown keyword: TypeError, like CPython",
            f".Lknown_{sym}:  # no leftovers",
            f"mov rdi, {t_len}  # release the length (clean case)",
            f"call {RUNTIME_DECREF}  # (the compare already consumed it)",
            f"mov rdi, {t_kw}  # release the empty dict",
            f"call {RUNTIME_DECREF}  # (freed here)",
            f"mov rdi, {t_pos}  # release the pos list",
            f"call {RUNTIME_DECREF}  # (elements were increfed out already)",
            f"mov rdi, {t_sent}  # release the sentinel",
            f"call {RUNTIME_DECREF}  # (unique: freed here)",
        ]
    return lines


def _emit_general_call(name: str, node: ast.Call, frame: Frame, depth: int, leading: tuple[str, ...] = ()) -> list[str]:
    """Emit a general-mode call building a pos list plus a kw dict.

    Positional arguments append in order; ``*xs`` extends via
    ``list_extend`` (any iterable, ``TypeError`` otherwise, like
    CPython). Plain ``k=v`` checks for duplicates with a sentinel
    ``dict_get`` (overwriting would hide ``f(a=1, **{'a': 2})``);
    ``**d`` requires a dict of string keys and merges with the same
    duplicate check. Both containers transfer to the callee
    (``r10d = -1``); the caller forgets them.

    Args:
        name: Validated function name in the global table.
        node: Validated call with any keyword/star shape.
        frame: Caller frame layout for slots and temps.
        depth: Temp base for the two containers plus scratches.
        leading: Already-parked owned operands appended first (the
            instance for an ``__init__`` call); they sit outside
            ``[depth, ...)`` and are released after their append, like
            evaluated positionals.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    t_list = _temp(frame, depth)
    t_dict = _temp(frame, depth + 1)
    t_sent = _temp(frame, depth + 2)
    t_elem = _temp(frame, depth + 3)
    t_key = _temp(frame, depth + 4)
    t_tmp = _temp(frame, depth + 5)
    t_src = _temp(frame, depth + 6)
    t_len = _temp(frame, depth + 7)
    t_idx = _temp(frame, depth + 8)
    t_raw_len = _temp(frame, depth + 9)
    t_raw_i = _temp(frame, depth + 10)
    sub = depth + 11
    lines = [f"# general call {name}(...): build pos list + kw dict, r10d = -1"]
    lines += [
        f"call {RUNTIME_LIST_NEW}  # rax = fresh empty positional list",
        f"mov {t_list}, rax  # park it across argument evaluation",
        f"call {RUNTIME_DICT_NEW}  # rax = fresh empty keyword dict",
        f"mov {t_dict}, rax  # park it across argument evaluation",
        f"call {RUNTIME_LIST_NEW}  # rax = fresh empty list as the duplicate sentinel",
        f"mov {t_sent}, rax  # park it (unique pointer: never a real value)",
    ]
    for lead in leading:
        lines += [
            f"mov rdi, {t_list}  # arg1 = pos list (helper borrows it)",
            f"mov rsi, {lead}  # arg2 = leading value (helper takes its own incref)",
            f"call {RUNTIME_LIST_APPEND}  # leading operand lands first, like an explicit arg0",
            f"mov rdi, {lead}  # release our leading ref",
            f"call {RUNTIME_DECREF}  # (the list keeps its own incref)",
        ]
    for argument in node.args:
        if isinstance(argument, ast.Starred):
            lines += _emit_expr(argument.value, frame, sub)
            lines += [
                f"mov {t_elem}, rax  # park the owned iterable",
                f"mov rdi, {t_list}  # arg1 = pos list (helper borrows it)",
                f"mov rsi, {t_elem}  # arg2 = iterable (helper borrows it)",
                f"call {RUNTIME_LIST_EXTEND}  # append every element (TypeError when not iterable)",
                f"mov rdi, {t_elem}  # release the iterable",
                f"call {RUNTIME_DECREF}  # (elements were increfed out already)",
            ]
        else:
            lines += _emit_expr(argument, frame, sub)
            lines += [
                f"mov {t_elem}, rax  # park the owned positional",
                f"mov rdi, {t_list}  # arg1 = pos list (helper borrows it)",
                f"mov rsi, {t_elem}  # arg2 = value (helper takes its own incref)",
                f"call {RUNTIME_LIST_APPEND}  # list grows by one",
                f"mov rdi, {t_elem}  # release our positional ref",
                f"call {RUNTIME_DECREF}  # (the list keeps its own incref)",
            ]
    for keyword in node.keywords:
        if keyword.arg is None:
            n = _next_label()
            lines += _emit_expr(keyword.value, frame, sub)
            lines += [
                f"mov {t_src}, rax  # park the owned ** source",
                f"mov rax, {t_src}  # rax = source pointer",
                f"mov rax, [rax + 8]  # rax = source type tag",
                f"lea rcx, [rip + {TYPE_DICT}]  # rcx = dict tag address",
                f"cmp rax, rcx  # is the ** source a dict?",
                f"jne abort_type  # no: TypeError, like CPython",
                f"mov rdi, {t_src}  # arg = src dict (helper borrows it)",
                f"call {RUNTIME_OBJ_LEN}  # rax = owned entry count",
                f"mov {t_len}, rax  # park it",
                f"mov rax, {t_len}  # rax = length object",
                f"mov rax, [rax + 16]  # rax = raw count value",
                f"mov {t_raw_len}, rax  # raw count (plain integer, not an object)",
                f"mov rdi, {t_len}  # release the length object",
                f"call {RUNTIME_DECREF}  # (the count lives on raw)",
                f"mov qword ptr {t_raw_i}, 0  # raw entry cursor starts at zero",
                f".Lmerge_{n}:  # merge one ** entry per pass",
                f"mov rax, {t_raw_i}  # rax = raw cursor",
                f"cmp rax, {t_raw_len}  # exhausted?",
                f"jae .Lmerged_{n}  # yes: the dict is merged",
                f"mov rdi, rax  # arg = raw cursor value",
                f"call {RUNTIME_INT_NEW}  # rax = owned index box",
                f"mov {t_idx}, rax  # park it",
                f"mov rdi, {t_src}  # arg1 = src dict (helper borrows it)",
                f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
                f"call {RUNTIME_DICT_KEY_AT}  # rax = new owned key at position i",
                f"mov {t_key}, rax  # park it",
                f"mov rdi, {t_idx}  # release the index",
                f"call {RUNTIME_DECREF}  # (single-use)",
                f"mov rax, {t_key}  # rax = key pointer",
                f"mov rax, [rax + 8]  # rax = key type tag",
                f"lea rcx, [rip + {TYPE_STR}]  # rcx = str tag address",
                f"cmp rax, rcx  # is the ** key a string?",
                f"jne abort_type  # no: keywords must be strings, like CPython",
                f"mov rdi, {t_src}  # arg1 = src dict (helper borrows it)",
                f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
                f"call {RUNTIME_OBJ_GETITEM}  # rax = new owned value",
                f"mov {t_elem}, rax  # park it",
                f"mov rdi, {t_dict}  # arg1 = kw dict (helper borrows it)",
                f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
                f"mov rdx, {t_sent}  # arg3 = sentinel for a miss",
                f"call {RUNTIME_DICT_GET}  # rax = owned value or sentinel (dict untouched)",
                f"mov {t_tmp}, rax  # park the probe",
                f"mov rax, {t_tmp}  # rax = probe pointer",
                f"mov rcx, {t_sent}  # rcx = sentinel pointer",
                f"cmp rax, rcx  # duplicate keyword?",
                f"je .Lmergeok_{n}  # no: the key is fresh",
                f"jmp abort_type  # got multiple values: TypeError, like CPython",
                f".Lmergeok_{n}:  # fresh ** key",
                f"mov rdi, {t_tmp}  # release the sentinel copy",
                f"call {RUNTIME_DECREF}  # (the missing path keeps the sentinel alive)",
                f"mov rdi, {t_dict}  # arg1 = kw dict (helper borrows it)",
                f"mov rsi, {t_key}  # arg2 = key (helper borrows it)",
                f"mov rdx, {t_elem}  # arg3 = value (helper takes its own incref)",
                f"call {RUNTIME_OBJ_SETITEM}  # dict[k] = v",
                f"mov rdi, {t_key}  # release our key ref",
                f"call {RUNTIME_DECREF}  # (the dict keeps its own incref)",
                f"mov rdi, {t_elem}  # release our value ref",
                f"call {RUNTIME_DECREF}  # (the dict keeps its own incref)",
                f"inc qword ptr {t_raw_i}  # next ** entry",
                f"jmp .Lmerge_{n}  # merge it",
                f".Lmerged_{n}:  # ** source merged",
                f"mov rdi, {t_src}  # release the source dict",
                f"call {RUNTIME_DECREF}  # (entries were increfed out already)",
            ]
        else:
            n = _next_label()
            lines += _emit_expr(keyword.value, frame, sub)
            lines += [
                f"mov {t_elem}, rax  # park the owned keyword value",
            ]
            lines += _box_name_lines(keyword.arg, frame, t_key)
            lines += [
                f"mov rdi, {t_dict}  # arg1 = kw dict (helper borrows it)",
                f"mov rsi, {t_key}  # arg2 = name (helper borrows it)",
                f"mov rdx, {t_sent}  # arg3 = sentinel for a miss",
                f"call {RUNTIME_DICT_GET}  # rax = owned value or sentinel (dict untouched)",
                f"mov {t_tmp}, rax  # park the probe",
                f"mov rax, {t_tmp}  # rax = probe pointer",
                f"mov rcx, {t_sent}  # rcx = sentinel pointer",
                f"cmp rax, rcx  # duplicate keyword?",
                f"je .Lkwok_{n}  # no: the key is fresh",
                f"jmp abort_type  # got multiple values: TypeError, like CPython",
                f".Lkwok_{n}:  # fresh keyword {keyword.arg}",
                f"mov rdi, {t_tmp}  # release the sentinel copy",
                f"call {RUNTIME_DECREF}  # (the missing path keeps the sentinel alive)",
                f"mov rdi, {t_dict}  # arg1 = kw dict (helper borrows it)",
                f"mov rsi, {t_key}  # arg2 = name (helper borrows it)",
                f"mov rdx, {t_elem}  # arg3 = value (helper takes its own incref)",
                f"call {RUNTIME_OBJ_SETITEM}  # dict[k] = v",
                f"mov rdi, {t_key}  # release our name ref",
                f"call {RUNTIME_DECREF}  # (the dict keeps its own incref)",
                f"mov rdi, {t_elem}  # release our value ref",
                f"call {RUNTIME_DECREF}  # (the dict keeps its own incref)",
            ]
    lines += [
        f"mov rdi, {t_list}  # arg1 = pos list (adopted by the callee)",
        f"mov rsi, {t_dict}  # arg2 = kw dict (adopted by the callee)",
        f"mov r10d, {GENERAL_ARGC}  # general mode for the callee's bind prologue",
        f"call {_fn_sym(name)}  # rax = owned result; containers adopted, not borrowed",
        f"mov {t_elem}, rax  # park the result: the sentinel release below clobbers rax",
        f"mov rdi, {t_sent}  # release the sentinel (callers keep no refs)",
        f"call {RUNTIME_DECREF}  # (unique: freed here)",
        f"mov rax, {t_elem}  # rax = owned result again for our caller",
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
    if isinstance(func, ast.Name) and func.id == "exit":
        lines = [f"# line {_line_no(node)}: exit(...) (never returns; no result to release)"]
        lines += _emit_call_expr(call, frame, depth)
        return lines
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
    if isinstance(node, ast.BoolOp):
        return _emit_boolop(node, frame, depth)
    if isinstance(node, ast.Compare):
        return _emit_compare(node, frame, depth)
    if isinstance(node, ast.List):
        return _emit_list(node, frame, depth)
    if isinstance(node, ast.Tuple):
        return _emit_tuple(node, frame, depth)
    if isinstance(node, ast.Dict):
        return _emit_dict(node, frame, depth)
    if isinstance(node, ast.Attribute):
        return _emit_attr_load(node.value, node.attr, frame, depth)
    if isinstance(node, ast.Set):
        return _emit_set(node, frame, depth)
    if isinstance(node, ast.Subscript):
        return _emit_subscript_load(node, frame, depth)
    if isinstance(node, ast.Call):
        return _emit_call_expr(node, frame, depth)
    if isinstance(node, ast.ListComp):
        return _emit_listcomp(node, frame, depth)
    if isinstance(node, ast.DictComp):
        return _emit_dictcomp(node, frame, depth)
    if isinstance(node, ast.SetComp):
        return _emit_setcomp(node, frame, depth)
    if isinstance(node, ast.JoinedStr):
        return _emit_joinedstr(node, frame, depth)
    raise CodegenError(f"unexpected expression {type(node).__name__}")


def _emit_constant(node: ast.Constant) -> list[str]:
    """Emit an int/float/bool/None literal as a new owned reference.

    Integer immediates use ``movabs`` so the full i64 range encodes correctly.
    Floats box the exact double bits (``struct`` packs the parsed value, so
    ``0.1`` keeps its real binary value); infinities from overflowed literals
    like ``1e400`` box the same way.

    Args:
        node: Validated constant holding int, float, bool, or None.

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
            "# int literal: box it (movabs covers the full i64 range; small values hit the cache)",
            f"movabs rdi, {value}  # arg = raw integer value (not a pointer yet)",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int box (refcnt 1)",
        ]
    elif isinstance(value, float):
        bits = struct.unpack("<q", struct.pack("<d", value))[0]
        return [
            f"# float literal {value!r}: box the exact double bits (no rounding here)",
            f"movabs rdi, {bits}  # arg = raw f64 bits (not a pointer yet)",
            f"call {RUNTIME_FLOAT_NEW}  # rax = new owned float box (refcnt 1)",
        ]
    elif isinstance(value, str):
        label = _str_label(value)
        raw = value.encode("utf-8")
        return [
            f"# str literal {value!r}: copy pooled bytes into a fresh box",
            f"lea rdi, {label}[rip]  # arg1 = pooled literal bytes",
            f"mov rsi, {len(raw)}  # arg2 = byte length (chars == bytes: ASCII only)",
            f"call {RUNTIME_STR_NEW}  # rax = new owned str (own buffer copy)",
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


def _is_int64_min_operand(node: ast.expr) -> bool:
    """Whether ``node`` is a ``2 ** 63`` magnitude spelling ``INT64_MIN``.

    Both the decimal literal (``ast`` folds the digits to one constant)
    and the ``2 ** 63`` power shape denote the same magnitude; under
    unary minus either spells the minimum, which negation cannot produce.

    Args:
        node: The operand expression to test.

    Returns:
        True for the constant ``2 ** 63`` or the power ``2 ** 63``.
    """
    if isinstance(node, ast.Constant):
        return type(node.value) is int and node.value == -(INT64_MIN)
    return (
        isinstance(node, ast.BinOp)
        and isinstance(node.op, ast.Pow)
        and isinstance(node.left, ast.Constant)
        and type(node.left.value) is int
        and node.left.value == 2
        and isinstance(node.right, ast.Constant)
        and type(node.right.value) is int
        and node.right.value == 63
    )


def _emit_unary(node: ast.UnaryOp, frame: Frame, depth: int) -> list[str]:
    """Emit ``-x`` via ``int_neg``, ``~x`` via ``int_invert``, or ``not x`` via ``aython_not``.

    The ``INT64_MIN`` spellings ``-9223372036854775808`` and ``-(2 ** 63)``
    bypass ``int_neg`` (negating the magnitude overflows) and box the
    minimum directly, matching the frontend's admission of both shapes.

    Args:
        node: Validated unary node (``USub`` or ``Not``).
        frame: Frame layout for slots and temps.
        depth: One spill slot is used at this level.

    Returns:
        Assembly lines leaving the owned result in rax.

    Raises:
        CodegenError: On any other unary operator.
    """
    if isinstance(node.op, ast.USub) and _is_int64_min_operand(node.operand):
        return [
            "# INT64_MIN spelling: box the minimum directly (negation would overflow)",
            f"movabs rdi, {INT64_MIN}  # arg = raw INT64_MIN value (not a pointer yet)",
            f"call {RUNTIME_INT_NEW}  # rax = new owned int box (refcnt 1)",
        ]
    if isinstance(node.op, ast.USub):
        helper = RUNTIME_INT_NEG
    elif isinstance(node.op, ast.Invert):
        helper = RUNTIME_INT_INVERT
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


def _emit_boolop(node: ast.BoolOp, frame: Frame, depth: int) -> list[str]:
    """Emit ``and``/``or`` chains with left-to-right short-circuiting.

    CPython returns the deciding operand itself, not a bool: ``a and b``
    yields ``a`` when ``a`` is falsy (``b`` never evaluated), else ``b``;
    ``or`` mirrors with truthy. The first operand is evaluated and
    parked; each step normalizes the parked candidate with ``aython_not``
    and compares against immortal ``False`` — equal means the candidate
    was truthy, like the ``if`` emitter. ``and`` continues on truthy and
    keeps a falsy candidate as the answer; ``or`` keeps a truthy
    candidate and continues on falsy. Continuing releases the old
    candidate before evaluating the next operand; the surviving
    candidate is owned by our caller.

    Args:
        node: Validated ``BoolOp`` with two or more operands.
        frame: Frame layout for slots and temps.
        depth: Temp base (accumulator, normalized negation).

    Returns:
        Assembly lines leaving the owned deciding operand in rax.
    """
    n = _next_label()
    is_and = isinstance(node.op, ast.And)
    op_name = "and" if is_and else "or"
    t_acc, t_norm = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + 2
    lines = [f"# line {_line_no(node)}: <{op_name}> chain ({len(node.values)} operands, short-circuit left to right)"]
    lines += _emit_expr(node.values[0], frame, sub)
    lines.append(f"mov {t_acc}, rax  # park the owned candidate")
    for i, value in enumerate(node.values[1:], start=1):
        lines += [
            f"mov rdi, {t_acc}  # arg = candidate (helper borrows it)",
            f"call {RUNTIME_NOT}  # rax = immortal (!candidate)",
            f"mov {t_norm}, rax  # park the immortal negation (no decref: immortal)",
            f"mov rax, {t_norm}  # reload (!candidate): the call clobbered rax AND flags",
            f"lea rcx, {SINGLETON_FALSE}[rip]  # rcx = immortal False address",
            f"cmp rax, rcx  # !candidate == False means the candidate was truthy",
        ]
        if is_and:
            lines += [
                f"je .Lbool_cont_{n}_{i}  # truthy: drop the candidate, try the next",
                f"jmp .Lbool_end_{n}  # falsy: the candidate is the answer",
                f".Lbool_cont_{n}_{i}:  # truthy candidate discarded here",
            ]
        else:
            lines.append(f"je .Lbool_end_{n}  # truthy: the candidate is the answer")
        lines += [
            f"mov rdi, {t_acc}  # release the superseded candidate",
            f"call {RUNTIME_DECREF}  # (the next operand takes its place)",
        ]
        lines += _emit_expr(value, frame, sub)
        lines.append(f"mov {t_acc}, rax  # park the new owned candidate")
    lines += [
        f".Lbool_end_{n}:  # candidate decided",
        f"mov rax, {t_acc}  # rax = owned answer for our caller",
    ]
    return lines


def _emit_compare(node: ast.Compare, frame: Frame, depth: int) -> list[str]:
    """Emit a single comparison via the matching ``obj_*`` helper.

    Equality delegates to the generic recursive helper; ordering
    helpers support ints/bools by value and lists/tuples lexicographically
    (via ``seq_compare``), aborting ``TypeError`` otherwise. Identity
    (``is``/``is not``) compares pointers; membership (``in``/``not in``)
    scans lists/tuples, substrings strings, hashes dict keys, and walks
    ranges arithmetically. Chains of two or more operators lower
    through :func:`_emit_compare_chain`.

    Args:
        node: Validated comparison (single-operator, or a chain
            delegating to :func:`_emit_compare_chain`).
        frame: Frame layout for slots and temps.
        depth: Temp base for operand spills.

    Returns:
        Assembly lines leaving the owned bool result in rax.
    """
    if len(node.ops) != 1:
        return _emit_compare_chain(node, frame, depth)
    helper = _CMP_IMM_HELPERS.get(type(node.ops[0]))
    right = node.comparators[0]
    if (
        helper is not None
        and isinstance(node.left, ast.Name)
        and isinstance(right, ast.Constant)
        and type(right.value) is int
    ):
        return _emit_compare_imm(helper, node.left.id, right.value, frame)
    helper = _CMP_HELPERS[type(node.ops[0])]
    return _emit_binary(helper, node.left, node.comparators[0], frame, depth)


def _emit_compare_chain(node: ast.Compare, frame: Frame, depth: int) -> list[str]:
    """Emit ``a < b < c ...`` with single evaluation and short-circuiting.

    CPython evaluates the operands left to right, each exactly once,
    anding the pairwise legs with ``and``: ``a < b < c`` means
    ``(a < b) and (b < c)`` with ``b`` evaluated once, and ``c`` never
    evaluated when the first leg fails. Each leg keeps exactly the
    single-comparison semantics (same ``obj_*`` helper, same result
    and error kinds); the chain result is always a real bool, unlike
    ``and``/``or`` chains which return an operand.

    The left operand parks in one temp; each following operand parks
    in a second temp while the matching helper borrows both. A failed
    leg releases both parked operands and answers immortal ``False``;
    a passed non-last leg releases the left operand while the right
    one moves into the left temp with no refcount change (ownership
    transfers); the last leg releases both and answers its own
    verdict. Later operands are simply never emitted on the false
    path, so they never evaluate.

    Args:
        node: Validated comparison with two or more operators.
        frame: Frame layout for slots and temps.
        depth: Temp base (left operand, right operand, leg verdict).

    Returns:
        Assembly lines leaving the owned bool verdict in rax.
    """
    nops = len(node.ops)
    operands = [node.left, *node.comparators]
    helpers = [_CMP_HELPERS[type(op)] for op in node.ops]
    t_left, t_right, t_leg = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_CMP_CHAIN
    n = _next_label()
    lines = [
        f"# line {_line_no(node)}: <compare chain> ({nops + 1} operands, {nops} legs, middle evaluated once)"
    ]
    lines += _emit_expr(operands[0], frame, sub)
    lines.append(f"mov {t_left}, rax  # park the owned left operand")
    for i, helper in enumerate(helpers):
        lines += _emit_expr(operands[i + 1], frame, sub)
        lines += [
            f"mov {t_right}, rax  # park the owned right operand",
            f"mov rdi, {t_left}  # arg1 = left (helper borrows it)",
            f"mov rsi, {t_right}  # arg2 = right (helper borrows it)",
            f"call {helper}  # rax = new owned immortal bool (or aborts like the single form)",
            f"mov {t_leg}, rax  # park the leg verdict across the cleanup calls",
            f"mov rax, {t_leg}  # reload the verdict: the call clobbered rax AND flags",
            f"lea rcx, {SINGLETON_FALSE}[rip]  # rcx = immortal False address",
            f"cmp rax, rcx  # equal means this leg failed",
            f"je .Lcmp_false_{n}  # failed: drop both operands, answer False",
        ]
        if i < nops - 1:
            lines += [
                f"mov rdi, {t_left}  # release the consumed left operand",
                f"call {RUNTIME_DECREF}  # (the right operand survives as the next left)",
                f"mov rax, {t_right}  # reload the surviving right operand",
                f"mov {t_left}, rax  # it becomes the next leg's left (ownership moves, no refcount change)",
            ]
        else:
            lines += [
                f"mov rdi, {t_left}  # release the left operand",
                f"call {RUNTIME_DECREF}  # (single-use temporaries usually freed here)",
                f"mov rdi, {t_right}  # release the right operand",
                f"call {RUNTIME_DECREF}  # (same)",
                f"mov rax, {t_leg}  # rax = owned verdict of the last leg",
                f"jmp .Lcmp_end_{n}  # done: every temporary released",
            ]
    lines += [
        f".Lcmp_false_{n}:  # a leg failed: later operands never evaluated",
        f"mov rdi, {t_left}  # release the left operand",
        f"call {RUNTIME_DECREF}  # (dead here on every path into this label)",
        f"mov rdi, {t_right}  # release the right operand",
        f"call {RUNTIME_DECREF}  # (same)",
        f"lea rax, {SINGLETON_FALSE}[rip]  # rax = immortal False (borrowed like the imm fast path)",
        f".Lcmp_end_{n}:  # rax = owned bool verdict for our caller",
    ]
    return lines


def _emit_compare_imm(helper: str, name: str, bound: int, frame: Frame) -> list[str]:
    """Emit ``<local> <op> <int>`` via a raw-bound helper, borrowing the slot.

    The bound travels in ``rsi`` as a raw i64 (no ``int_new`` box, no
    right-operand decref), and the helper borrows the slot pointer
    without consuming it, so the usual eval-incref/decref pair around a
    ``Name`` operand is pure overhead too: the slot keeps its reference
    the whole time. Sound because the helper never stores, frees, or
    otherwise retains its input (it only reads the tag and payload, or
    aborts the process), and no slot access can interleave with the
    call. Every loop-bound test in the bench corpus (``n < 2``,
    ``i < 5000000``) takes this path.

    Args:
        helper: Raw-bound runtime symbol, e.g. ``obj_lt_imm``.
        name: Local slot name holding the left operand.
        bound: Exact-``int`` constant bound, already range-checked to i64
            by the frontend (``movabs`` covers the full range).
        frame: Frame layout for the slot address.

    Returns:
        Assembly lines leaving the immortal bool result in rax.
    """
    return [
        f"mov rdi, {_slot(frame, name)}  # borrow {name} directly (helper never consumes it; slot keeps ownership)",
        f"movabs rsi, {bound}  # raw bound in rsi: no box, no right-side cleanup",
        f"call {helper}  # rax = immortal bool (or aborts TypeError, like the boxed form)",
    ]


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


def _emit_tuple(node: ast.Tuple, frame: Frame, depth: int) -> list[str]:
    """Emit a tuple display via ``tuple_new`` plus per-element appends.

    The tuple is assembled with the same append-during-construction trick
    as lists (unobservable: it never escapes before it is complete), and
    user-visible stores abort ``TypeError`` in ``obj_setitem``, so the
    value is immutable from the program's point of view. ``()`` and
    ``(x,)`` need no special case: zero or one appends run.

    Args:
        node: Validated ``Tuple`` node with checked elements.
        frame: Frame layout for slots and temps.
        depth: Two spill slots (tuple pointer, current element).

    Returns:
        Assembly lines leaving the owned new tuple in rax.
    """
    t_tuple, t_elem = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_TUPLE
    if not node.elts:
        # `()` is the shared empty-tuple singleton, like CPython: every
        # empty result (`()`, `(1,) * 0`, `t[3:3]`) is the same object.
        return [
            f"lea rax, [rip + {SINGLETON_EMPTY_TUPLE}]  # rax = shared empty tuple (immortal)",
            "mov rdi, rax  # arg = same singleton (helper borrows it)",
            f"call {RUNTIME_INCREF}  # own a shared ref; rax = empty tuple for our caller",
        ]
    lines = [
        f"call {RUNTIME_TUPLE_NEW}  # rax = new owned empty tuple (len 0)",
        f"mov {t_tuple}, rax  # the growing tuple lives here for the whole display",
    ]
    for element in node.elts:
        lines += _emit_expr(element, frame, sub)
        lines += [
            f"mov {t_elem}, rax  # park the owned new element",
            f"mov rdi, {t_tuple}  # arg1 = tuple (helper borrows it)",
            f"mov rsi, {t_elem}  # arg2 = element (helper takes its own incref)",
            f"call {RUNTIME_TUPLE_APPEND}  # items[len] = element; len += 1 (returns None)",
            f"mov rdi, {t_elem}  # release our reference to the element",
            f"call {RUNTIME_DECREF}  # (the tuple keeps its own incref from the append)",
        ]
    lines.append(f"mov rax, {t_tuple}  # rax = the finished owned tuple")
    return lines


def _emit_dict(node: ast.Dict, frame: Frame, depth: int) -> list[str]:
    """Emit a dict display via ``dict_new`` plus per-pair inserts.

    Keys may be any supported expression; unhashable ones (lists,
    dicts) abort ``TypeError`` inside the insert, like CPython.

    Args:
        node: Validated ``Dict`` node with checked keys and values.
        frame: Frame layout for slots and temps.
        depth: Two spill slots (dict pointer, current key/value).

    Returns:
        Assembly lines leaving the owned new dict in rax.
    """
    t_dict, t_key, t_val = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_LIST + 1
    lines = [
        f"call {RUNTIME_DICT_NEW}  # rax = new owned empty dict",
        f"mov {t_dict}, rax  # the growing dict lives here for the whole display",
    ]
    for key_node, value_node in zip(node.keys, node.values):
        assert key_node is not None  # unpacking refused by the frontend
        lines += _emit_expr(key_node, frame, sub)
        lines.append(f"mov {t_key}, rax  # park the owned key")
        lines += _emit_expr(value_node, frame, sub)
        lines += [
            f"mov {t_val}, rax  # park the owned value",
            f"mov rdi, {t_dict}  # arg1 = dict (helper borrows it)",
            f"mov rsi, {t_key}  # arg2 = key (helper takes its own incref)",
            f"mov rdx, {t_val}  # arg3 = value (helper takes its own incref)",
            f"call {RUNTIME_OBJ_SETITEM}  # d[k] = v; unhashable keys abort TypeError",
            f"mov rdi, {t_key}  # release our reference to the key",
            f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the insert)",
            f"mov rdi, {t_val}  # release our reference to the value",
            f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the insert)",
        ]
    lines.append(f"mov rax, {t_dict}  # rax = the finished owned dict")
    return lines


def _emit_set(node: ast.Set, frame: Frame, depth: int) -> list[str]:
    """Emit a set display via ``set_new`` plus per-element adds.

    Duplicates collapse silently (the table keeps the first insert),
    like CPython; unhashable elements (lists, dicts, sets) abort
    ``TypeError`` inside the add, like CPython.

    Args:
        node: Validated ``Set`` node with checked elements.
        frame: Frame layout for slots and temps.
        depth: Two spill slots (set pointer, current element).

    Returns:
        Assembly lines leaving the owned new set in rax.
    """
    t_set, t_elem = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + OWN_SET
    lines = [
        f"call {RUNTIME_SET_NEW}  # rax = new owned empty set (mask 7)",
        f"mov {t_set}, rax  # the growing set lives here for the whole display",
    ]
    for element in node.elts:
        lines += _emit_expr(element, frame, sub)
        lines += [
            f"mov {t_elem}, rax  # park the owned new element",
            f"mov rdi, {t_set}  # arg1 = set (helper borrows it)",
            f"mov rsi, {t_elem}  # arg2 = element (helper takes its own incref)",
            f"call {RUNTIME_SET_ADD}  # insert; dupes return quietly (returns None)",
            f"mov rdi, {t_elem}  # release our reference to the element",
            f"call {RUNTIME_DECREF}  # (the set keeps its own incref from the add)",
        ]
    lines.append(f"mov rax, {t_set}  # rax = the finished owned set")
    return lines


# Comprehension loop temps per generator level: the parked iterable, the
# raw counter, the length snapshot, the per-pass index, the unpack
# element, the unpack length, the filter value, and the filter negation
# (8 slots). The result pointer lives below all levels.
COMP_LEVEL_TEMPS = 8
# Body temps above every level: element (list/set) or key plus value
# (dict), with spares so nested displays inside elt/key/value never
# touch a parked loop temp.
COMP_BODY_TEMPS = 4


def _comp_target_names(target: ast.expr) -> list[str]:
    """Return the bound names of one comprehension generator target.

    Args:
        target: Validated flat target: a plain ``Name`` or a flat tuple
            of ``Name`` nodes, like the ``for`` target.

    Returns:
        The target names in order.

    Raises:
        CodegenError: On any other shape (a frontend bug: validation
            admits flat targets only).
    """
    if isinstance(target, ast.Name):
        return [target.id]
    if isinstance(target, ast.Tuple):
        names: list[str] = []
        for element in target.elts:
            assert isinstance(element, ast.Name)
            names.append(element.id)
        return names
    raise CodegenError("unexpected comprehension target")


def _emit_comp_header(
    gen: ast.comprehension, names: list[str], n: int, frame: Frame, base: int, sub: int
) -> list[str]:
    """Emit one comprehension loop level through its target store.

    Evaluates this level's iterable (re-run on every pass of the level
    above, like CPython re-evaluating inner iterables), parks it with a
    raw counter and a length snapshot, then emits the top label with
    the live-length check (dicts and sets abort ``RuntimeError`` on
    resize, like CPython), the bound test, the positional element fetch
    (``dict_key_at``/``set_at`` dispatch, like ``for``), and the target
    store with tuple-target unpacking.

    Args:
        gen: This level's ``for`` clause with iterable and filters.
        names: Validated flat target names for this level.
        n: Label suffix unique to this level.
        frame: Frame layout for slots and temps.
        base: Temp base for this level's eight loop temps.
        sub: Temp base for sub-expressions, above every parked temp.

    Returns:
        Assembly lines ending with the element stored in its slots.
    """
    t_iter = _temp(frame, base)
    t_ctr = _temp(frame, base + 1)
    t_len = _temp(frame, base + 2)
    t_idx = _temp(frame, base + 3)
    t_unp = _temp(frame, base + 4)
    t_unl = _temp(frame, base + 5)
    lines = [f"# level: for {','.join(names)} in <iter> (park iterable, walk 0..len-1)"]
    lines += _emit_expr(gen.iter, frame, sub)
    lines += [
        f"mov {t_iter}, rax  # park the owned iterable for the whole loop",
        f"mov qword ptr {t_ctr}, 0  # raw counter = 0 (plain integer, never an object)",
        f"mov rdi, {t_iter}  # arg = iterable (helper borrows it)",
        f"call {RUNTIME_OBJ_LEN}  # rax = owned length snapshot for dict/set-change checks",
        f"mov {t_len}, rax  # park the snapshot (an owned int object)",
    ]
    lines.append(f".Lcomp_top_{n}:  # every pass re-reads the live length")
    lines += [
        f"mov rdi, {t_iter}  # arg = iterable (helper borrows it)",
        f"call {RUNTIME_OBJ_LEN}  # rax = owned live length",
        f"mov r8, rax  # r8 = live length object (caller-saved: consumed before any call)",
        f"mov rax, [r8 + 16]  # rax = live length value",
        f"mov r9, {t_len}  # r9 = snapshot length object (borrowed read)",
        f"cmp rax, [r9 + 16]  # same size as loop entry?",
        f"je .Lcomp_bound_{n}  # unchanged: skip the change check",
        f"mov rcx, {t_iter}  # rcx = iterable pointer (borrowed read)",
        f"mov rcx, [rcx + 8]  # rcx = iterable type tag",
        f"lea rdx, [rip + {TYPE_DICT}]  # rdx = dict tag address",
        f"cmp rcx, rdx  # is the iterable a dict?",
        f"je .Lcomp_abort_{n}  # dicts abort on resize, like CPython",
        f"lea rdx, [rip + {TYPE_SET}]  # rdx = set tag address",
        f"cmp rcx, rdx  # is the iterable a set?",
        f"jne .Lcomp_bound_{n}  # neither: live iteration stays correct",
        f".Lcomp_abort_{n}:  # dict/set resized mid-loop",
        f"mov rdi, r8  # arg = live length (release before aborting)",
        f"call {RUNTIME_DECREF}  # drop it; abort paths still clean up",
        f"jmp abort_runtime  # CPython raises RuntimeError on resize mid-loop",
        f".Lcomp_bound_{n}:  # size ok: test the counter against the length",
        f"mov rax, [r8 + 16]  # rax reloads live length value (uniform on all paths here)",
        f"mov rcx, {t_ctr}  # rcx = raw counter value",
        f"cmp rcx, rax  # counter reached length?",
        f"jae .Lcomp_end_{n}  # done: exit with locals and target owned",
        f"mov rdi, r8  # arg = live length (re-read next pass)",
        f"call {RUNTIME_DECREF}  # released; the bound test already consumed it",
    ]
    for uname in names:
        lines += [
            f"mov rdi, {_slot(frame, uname)}  # arg = old {uname} value",
            f"call {RUNTIME_DECREF}  # release it before the new element arrives",
            f"lea rax, {SINGLETON_NONE}[rip]  # every slot must hold a valid pointer",
            f"mov {_slot(frame, uname)}, rax  # park immortal None until the new element lands",
        ]
    lines += [
        f"mov rdi, {t_ctr}  # arg = raw counter value (reloaded: calls clobbered rcx)",
        f"call {RUNTIME_INT_NEW}  # rax = new owned int index",
        f"mov {t_idx}, rax  # park the owned index",
        f"mov rcx, {t_iter}  # rcx = iterable pointer (borrowed read)",
        f"mov rcx, [rcx + 8]  # rcx = iterable type tag",
        f"lea rdx, [rip + {TYPE_DICT}]  # rdx = dict tag address",
        f"cmp rcx, rdx  # dicts need positional key access",
        f"je .Lcomp_dict_{n}  # dict path uses dict_key_at",
        f"lea rdx, [rip + {TYPE_SET}]  # rdx = set tag address",
        f"cmp rcx, rdx  # sets need positional table access",
        f"je .Lcomp_set_{n}  # set path uses set_at",
        f"mov rdi, {t_iter}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_OBJ_GETITEM}  # rax = owned element (lists/strs/ranges)",
        f"jmp .Lcomp_store_{n}  # join the shared store",
        f".Lcomp_dict_{n}:  # dict path: positional key lookup",
        f"mov rdi, {t_iter}  # arg1 = dict (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_DICT_KEY_AT}  # rax = owned key at position i",
        f"jmp .Lcomp_store_{n}  # join the shared store",
        f".Lcomp_set_{n}:  # set path: positional table lookup",
        f"mov rdi, {t_iter}  # arg1 = set (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index (helper borrows it)",
        f"call {RUNTIME_SET_AT}  # rax = owned element at table position i",
        f".Lcomp_store_{n}:  # rax = owned element; the slot already waits as None",
    ]
    if len(names) == 1 and not isinstance(gen.target, ast.Tuple):
        lines += [
            f"mov {_slot(frame, names[0])}, rax  # target takes ownership (old value already gone)",
            f"mov rdi, {t_idx}  # release the index (single-use)",
            f"call {RUNTIME_DECREF}  # freed here; the element lives on in its slot",
        ]
    else:
        count = len(names)
        lines += [
            f"mov {t_unp}, rax  # park the owned element for the unpack",
            f"mov rdi, {t_idx}  # release the position index (single-use)",
            f"call {RUNTIME_DECREF}  # freed here; the element lives on in its temp",
            f"mov rdi, {t_unp}  # arg = element (helper borrows it)",
            f"call {RUNTIME_OBJ_LEN}  # rax = new owned element length",
            f"mov {t_unl}, rax  # park the owned element length",
            f"mov rax, {t_unl}  # rax = element length object",
            f"cmp qword ptr [rax + 16], {count}  # arity check: CPython raises ValueError here",
            f"jne {RUNTIME_ABORT_VALUE}  # wrong element size aborts ValueError",
            f"mov rdi, {t_unl}  # release the element length (single-use)",
            f"call {RUNTIME_DECREF}  # (the arity test already consumed it)",
        ]
        for i, uname in enumerate(names):
            lines += [
                f"movabs rdi, {i}  # arg = raw position {i} inside the element",
                f"call {RUNTIME_INT_NEW}  # rax = new owned int index",
                f"mov {t_idx}, rax  # park the owned position index",
                f"mov rdi, {t_unp}  # arg1 = element (helper borrows it)",
                f"mov rsi, {t_idx}  # arg2 = position (helper borrows it)",
                f"call {RUNTIME_UNPACK_GETITEM}  # rax = new owned part {i}",
                f"mov {_slot(frame, uname)}, rax  # {uname} takes ownership (slot waited as None)",
                f"mov rdi, {t_idx}  # release the position index (single-use)",
                f"call {RUNTIME_DECREF}  # freed here; the part lives on in its slot",
            ]
        lines += [
            f"mov rdi, {t_unp}  # release the parked element",
            f"call {RUNTIME_DECREF}  # (every part was increfed out of it already)",
        ]
    return lines


def _emit_comp_filters(gen: ast.comprehension, n: int, frame: Frame, base: int, sub: int) -> list[str]:
    """Emit one level's ``if`` filters, each skipping to the level's continue label.

    Every condition evaluates to an owned value, negates through the
    immortal ``not`` helper, and jumps to ``.Lcomp_cont_<n>`` when falsy,
    so a failed filter skips the inner levels and the insert but still
    advances this level's counter.

    Args:
        gen: This level's ``for`` clause holding the ``if`` conditions.
        n: Label suffix unique to this level.
        frame: Frame layout for slots and temps.
        base: Temp base for this level's eight loop temps (the last two
            park the filter value and its negation).
        sub: Temp base for sub-expressions, above every parked temp.

    Returns:
        Assembly lines running each filter in order.
    """
    t_cval = _temp(frame, base + 6)
    t_cnorm = _temp(frame, base + 7)
    lines: list[str] = []
    for cond in gen.ifs:
        lines += _emit_expr(cond, frame, sub)
        lines += [
            f"mov {t_cval}, rax  # park the owned filter value",
            f"mov rdi, {t_cval}  # arg = filter value (helper borrows it)",
            f"call {RUNTIME_NOT}  # rax = immortal (!filter)",
            f"mov {t_cnorm}, rax  # park the immortal negation (no decref: immortal)",
            f"mov rdi, {t_cval}  # release the filter value",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
            f"mov rax, {t_cnorm}  # reload (!filter): calls clobbered rax AND flags",
            f"lea rcx, {SINGLETON_FALSE}[rip]  # rcx = immortal False address",
            f"cmp rax, rcx  # !filter == False means the filter passed",
            f"jne .Lcomp_cont_{n}  # falsy filter skips the element",
        ]
    return lines


def _emit_comp_footer(n: int, frame: Frame, base: int) -> list[str]:
    """Emit one level's continue/end labels: advance, loop back, release.

    The continue label sits after the inner levels and the insert, so
    filtered-out elements still advance the counter; the end label
    releases the parked iterable and length snapshot, then falls
    through to the level above (or to the result move for level zero).

    Args:
        n: Label suffix unique to this level.
        frame: Frame layout for slots and temps.
        base: Temp base for this level's eight loop temps.

    Returns:
        Assembly lines closing this level's loop.
    """
    t_iter = _temp(frame, base)
    t_ctr = _temp(frame, base + 1)
    t_len = _temp(frame, base + 2)
    return [
        f".Lcomp_cont_{n}:  # filters or body done here; advance to the next position",
        f"inc qword ptr {t_ctr}  # advance the raw counter",
        f"jmp .Lcomp_top_{n}  # re-read the (possibly grown) length",
        f".Lcomp_end_{n}:  # exhausted: release what the loop held",
        f"mov rdi, {t_iter}  # release the parked iterable",
        f"call {RUNTIME_DECREF}  # (the loop is done with it)",
        f"mov rdi, {t_len}  # release the length snapshot",
        f"call {RUNTIME_DECREF}  # (the index died each pass already)",
    ]


def _emit_comp_insert(
    kind: str, payloads: list[ast.expr], t_res: str, t_held: list[str], frame: Frame, sub: int
) -> list[str]:
    """Emit the innermost comprehension body: append, setitem, or add.

    Runs only when every level's filters passed. List bodies append the
    element, dict bodies insert the key/value pair (unhashable keys
    abort ``TypeError``, like a dict display), and set bodies add the
    element (duplicates collapse silently, like a set display).

    Args:
        kind: ``"list"``, ``"dict"``, or ``"set"``.
        payloads: ``[elt]`` for list/set, ``[key, value]`` for dict.
        t_res: Temp operand holding the growing result collection.
        t_held: Body temps above every loop level (element, or key plus
            value).
        frame: Frame layout for slots and temps.
        sub: Temp base for sub-expressions, above every parked temp.

    Returns:
        Assembly lines inserting one element into the result.
    """
    if kind in ("list", "set"):
        (elt,) = payloads
        t_elem = t_held[0]
        lines = _emit_expr(elt, frame, sub)
        if kind == "list":
            lines += [
                f"mov {t_elem}, rax  # park the owned new element",
                f"mov rdi, {t_res}  # arg1 = result list (helper borrows it)",
                f"mov rsi, {t_elem}  # arg2 = element (helper takes its own incref)",
                f"call {RUNTIME_LIST_APPEND}  # result grows by one",
                f"mov rdi, {t_elem}  # release our reference to the element",
                f"call {RUNTIME_DECREF}  # (the result keeps its own incref from the append)",
            ]
        else:
            lines += [
                f"mov {t_elem}, rax  # park the owned new element",
                f"mov rdi, {t_res}  # arg1 = result set (helper borrows it)",
                f"mov rsi, {t_elem}  # arg2 = element (helper takes its own incref)",
                f"call {RUNTIME_SET_ADD}  # insert; dupes return quietly (returns None)",
                f"mov rdi, {t_elem}  # release our reference to the element",
                f"call {RUNTIME_DECREF}  # (the set keeps its own incref from the add)",
            ]
        return lines
    key, value = payloads
    t_key, t_val = t_held[0], t_held[1]
    lines = _emit_expr(key, frame, sub)
    lines.append(f"mov {t_key}, rax  # park the owned key")
    lines += _emit_expr(value, frame, sub)
    lines += [
        f"mov {t_val}, rax  # park the owned value",
        f"mov rdi, {t_res}  # arg1 = result dict (helper borrows it)",
        f"mov rsi, {t_key}  # arg2 = key (helper takes its own incref)",
        f"mov rdx, {t_val}  # arg3 = value (helper takes its own incref)",
        f"call {RUNTIME_OBJ_SETITEM}  # result[k] = v; unhashable keys abort TypeError",
        f"mov rdi, {t_key}  # release our reference to the key",
        f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the insert)",
        f"mov rdi, {t_val}  # release our reference to the value",
        f"call {RUNTIME_DECREF}  # (the dict keeps its own incref from the insert)",
    ]
    return lines


def _emit_comp_level(
    generators: list[ast.comprehension],
    names_per_level: list[list[str]],
    level: int,
    ns: list[int],
    kind: str,
    payloads: list[ast.expr],
    frame: Frame,
    depth: int,
    t_res: str,
    t_held: list[str],
    sub: int,
) -> list[str]:
    """Emit one nesting level of a comprehension: header, filters, inner, footer.

    The header parks this level's iterable and stores its target, the
    filters skip to this level's continue label when falsy, and the
    inner part is either the next level's whole loop (which exhausts
    and releases itself on every pass of this level) or, at the deepest
    level, the single insert into the result.

    Args:
        generators: Every ``for`` clause of the comprehension.
        names_per_level: Validated flat target names per clause.
        level: Index of the clause to emit here.
        ns: Label suffixes, one unique id per clause.
        kind: ``"list"``, ``"dict"``, or ``"set"``.
        payloads: ``[elt]`` for list/set, ``[key, value]`` for dict.
        frame: Frame layout for slots and temps.
        depth: Temp base of the whole comprehension.
        t_res: Temp operand holding the growing result collection.
        t_held: Body temps above every loop level.
        sub: Temp base for sub-expressions, above every parked temp.

    Returns:
        Assembly lines for this level wrapped around the inner levels.
    """
    gen = generators[level]
    names = names_per_level[level]
    n = ns[level]
    base = depth + 1 + level * COMP_LEVEL_TEMPS
    lines = _emit_comp_header(gen, names, n, frame, base, sub)
    lines += _emit_comp_filters(gen, n, frame, base, sub)
    if level + 1 < len(generators):
        lines += _emit_comp_level(
            generators, names_per_level, level + 1, ns, kind, payloads, frame, depth, t_res, t_held, sub
        )
    else:
        lines += _emit_comp_insert(kind, payloads, t_res, t_held, frame, sub)
    lines += _emit_comp_footer(n, frame, base)
    return lines


def _emit_comprehension(
    generators: list[ast.comprehension], payloads: list[ast.expr], kind: str, node: ast.expr, frame: Frame, depth: int
) -> list[str]:
    """Emit a list/dict/set comprehension via nested live ``for`` loops.

    Every generator becomes one loop level: the iterable evaluates once
    per pass of the level above (inner iterables re-evaluate, like
    CPython), each level runs its own ``if`` filters, and only the
    innermost level inserts (``list_append``/``obj_setitem``/``set_add``).
    Each level carries the same parked-iterable/raw-counter/guard
    machinery as :func:`_emit_for`. Targets share the enclosing scope
    and leak afterwards, like ``for`` targets, unlike CPython. All
    sub-expressions evaluate above every parked temp, so nested
    comprehensions inside any iterable, filter, or payload never
    clobber a live loop temp.

    Args:
        generators: The comprehension's ``for`` clauses, at least one.
        payloads: ``[elt]`` for list/set, ``[key, value]`` for dict.
        kind: ``"list"``, ``"dict"``, or ``"set"``.
        node: The comprehension node, for the line comment only.
        frame: Frame layout for slots and temps.
        depth: Temp base; the result lives at ``depth``, each level
            owns ``COMP_LEVEL_TEMPS`` slots above it, and body temps
            sit above every level.

    Returns:
        Assembly lines leaving the owned new collection in rax.

    Raises:
        CodegenError: On an empty generator list, an unknown kind, or
            a payload arity mismatch (all frontend bugs).
    """
    if not generators:
        raise CodegenError("unexpected comprehension without generators")
    if kind == "list":
        new_helper = RUNTIME_LIST_NEW
        want = 1
        article = "new list"
        tail = "nested for + filters + append"
    elif kind == "dict":
        new_helper = RUNTIME_DICT_NEW
        want = 2
        article = "new dict"
        tail = "nested for + filters + setitem"
    elif kind == "set":
        new_helper = RUNTIME_SET_NEW
        want = 1
        article = "new set"
        tail = "nested for + filters + add"
    else:
        raise CodegenError(f"unexpected comprehension kind {kind}")
    if len(payloads) != want:
        raise CodegenError("unexpected comprehension payload arity")
    names_per_level = [_comp_target_names(gen.target) for gen in generators]
    summary = " for ".join(",".join(names) for names in names_per_level)
    ns = [_next_label() for _ in generators]
    count = len(generators)
    t_res = _temp(frame, depth)
    body_base = depth + 1 + count * COMP_LEVEL_TEMPS
    t_held = [_temp(frame, body_base + i) for i in range(COMP_BODY_TEMPS)]
    sub = body_base + COMP_BODY_TEMPS
    lines = [f"# line {_line_no(node)}: comprehension for {summary} ({article}, {tail})"]
    lines += [
        f"call {new_helper}  # rax = new owned empty result",
        f"mov {t_res}, rax  # the growing result lives here for the whole comprehension",
    ]
    lines += _emit_comp_level(generators, names_per_level, 0, ns, kind, payloads, frame, depth, t_res, t_held, sub)
    lines.append(f"mov rax, {t_res}  # rax = owned result for our caller")
    return lines


def _emit_listcomp(node: ast.ListComp, frame: Frame, depth: int) -> list[str]:
    """Emit a list comprehension via nested live ``for`` loops plus ``append``.

    Every generator desugars to one loop level in
    :func:`_emit_comprehension`; each level's ``if`` filters skip the
    inner levels and the append, which runs only when every filter
    passes. Targets share the enclosing scope and leak afterwards, like
    ``for`` targets, unlike CPython.

    Args:
        node: Validated ``ListComp`` with elt and one or more generators.
        frame: Frame layout for slots and temps.
        depth: Temp base; the result plus per-level loop temps above it.

    Returns:
        Assembly lines leaving the owned new list in rax.
    """
    return _emit_comprehension(node.generators, [node.elt], "list", node, frame, depth)


def _emit_dictcomp(node: ast.DictComp, frame: Frame, depth: int) -> list[str]:
    """Emit a dict comprehension via nested live ``for`` loops plus setitem.

    The generators desugar in :func:`_emit_comprehension` exactly like
    list comprehensions, except the innermost body inserts the key/value
    pair with ``obj_setitem`` (unhashable keys abort ``TypeError``, like
    a dict display). Targets share the enclosing scope.

    Args:
        node: Validated ``DictComp`` with key, value, and generators.
        frame: Frame layout for slots and temps.
        depth: Temp base; the result plus per-level loop temps above it.

    Returns:
        Assembly lines leaving the owned new dict in rax.
    """
    return _emit_comprehension(node.generators, [node.key, node.value], "dict", node, frame, depth)


def _emit_setcomp(node: ast.SetComp, frame: Frame, depth: int) -> list[str]:
    """Emit a set comprehension via nested live ``for`` loops plus ``add``.

    The generators desugar in :func:`_emit_comprehension` exactly like
    list comprehensions, except the innermost body inserts the element
    with ``set_add`` (duplicates collapse silently and unhashable
    elements abort ``TypeError``, like a set display). Targets share
    the enclosing scope.

    Args:
        node: Validated ``SetComp`` with elt and one or more generators.
        frame: Frame layout for slots and temps.
        depth: Temp base; the result plus per-level loop temps above it.

    Returns:
        Assembly lines leaving the owned new set in rax.
    """
    return _emit_comprehension(node.generators, [node.elt], "set", node, frame, depth)


def _emit_joinedstr(node: ast.JoinedStr, frame: Frame, depth: int) -> list[str]:
    """Emit an ``f"..."`` string via ``str_concat`` plus value spelling.

    The accumulator starts as an empty string; each literal chunk and
    each ``{expr}`` (spelled with ``str_of_value`` for int/str/bool/None,
    aborting ``TypeError`` otherwise) concatenates onto it. Conversions
    and format specs were refused by the frontend.

    Args:
        node: Validated ``JoinedStr`` with literal and placeholder parts.
        frame: Frame layout for slots and temps.
        depth: Temp base; accumulator, part, converted, and result slots.

    Returns:
        Assembly lines leaving the owned new string in rax.
    """
    t_acc, t_part, t_conv, t_new = (
        _temp(frame, depth),
        _temp(frame, depth + 1),
        _temp(frame, depth + 2),
        _temp(frame, depth + 3),
    )
    sub = depth + 4
    lines = [f"# line {_line_no(node)}: f-string (empty accumulator, concat each chunk)"]
    lines += [
        "xor edi, edi  # arg1 = NULL data pointer (unused at length 0)",
        "xor esi, esi  # arg2 = length 0",
        f"call {RUNTIME_STR_NEW}  # rax = new owned empty accumulator",
        f"mov {t_acc}, rax  # the growing string lives here",
    ]
    for part in node.values:
        if isinstance(part, ast.Constant) and isinstance(part.value, str):
            lines += _emit_constant(part)
            lines += [
                f"mov {t_part}, rax  # park the owned literal chunk",
                f"mov rdi, {t_acc}  # arg1 = accumulator (helper borrows it)",
                f"mov rsi, {t_part}  # arg2 = chunk (helper borrows it)",
                f"call {RUNTIME_STR_CONCAT}  # rax = new owned concatenation",
                f"mov {t_new}, rax  # park the new accumulator across cleanup",
                f"mov rdi, {t_acc}  # release the old accumulator",
                f"call {RUNTIME_DECREF}  # (single-use; the new one survives)",
                f"mov rdi, {t_part}  # release the chunk",
                f"call {RUNTIME_DECREF}  # (the concat copied its bytes)",
                f"mov rax, {t_new}  # rax = new accumulator",
                f"mov {t_acc}, rax  # accumulator advances",
            ]
        elif isinstance(part, ast.FormattedValue):
            lines += _emit_expr(part.value, frame, sub)
            lines += [
                f"mov {t_part}, rax  # park the owned interpolated value",
                f"mov rdi, {t_part}  # arg = value (helper borrows it)",
                f"call {RUNTIME_STR_OF_VALUE}  # rax = new owned spelling (or TypeError)",
                f"mov {t_conv}, rax  # park the owned spelling",
                f"mov rdi, {t_part}  # release the original value",
                f"call {RUNTIME_DECREF}  # (single-use; the spelling survives)",
                f"mov rdi, {t_acc}  # arg1 = accumulator (helper borrows it)",
                f"mov rsi, {t_conv}  # arg2 = spelling (helper borrows it)",
                f"call {RUNTIME_STR_CONCAT}  # rax = new owned concatenation",
                f"mov {t_new}, rax  # park the new accumulator across cleanup",
                f"mov rdi, {t_acc}  # release the old accumulator",
                f"call {RUNTIME_DECREF}  # (single-use; the new one survives)",
                f"mov rdi, {t_conv}  # release the spelling",
                f"call {RUNTIME_DECREF}  # (the concat copied its bytes)",
                f"mov rax, {t_new}  # rax = new accumulator",
                f"mov {t_acc}, rax  # accumulator advances",
            ]
        else:
            raise CodegenError(f"unexpected f-string part {type(part).__name__}")
    lines.append(f"mov rax, {t_acc}  # rax = owned interpolated string for our caller")
    return lines


def _emit_subscript_load(node: ast.Subscript, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[i]`` / ``d[k]`` / ``s[i]`` via ``obj_getitem``.

    Lists, strings, and ranges adjust negative indices by the length
    (``idx += len``) and abort ``IndexError`` only if still out of
    range; dicts hash and look up (missing aborts ``KeyError``), and
    strings return the one-char slice.

    Args:
        node: Validated load-context subscript.
        frame: Frame layout for slots and temps.
        depth: Three spill slots (base, index, result).

    Returns:
        Assembly lines leaving the owned element in rax.
    """
    t_base, t_idx, t_result = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_SUBSCRIPT
    if isinstance(node.slice, ast.Slice):
        return _emit_subscript_slice(node, frame, depth)
    lines = _emit_expr(node.value, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the owned container")
    lines += _emit_expr(node.slice, frame, sub)
    lines += [
        f"mov {t_idx}, rax  # park the owned index/key object",
        f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_idx}  # arg2 = index/key (helper borrows it)",
        f"call {RUNTIME_OBJ_GETITEM}  # lists index, dicts look up, strs slice one char",
        f"mov {t_result}, rax  # park the owned element across the cleanup calls",
        f"mov rdi, {t_base}  # release the container",
        f"call {RUNTIME_DECREF}  # (container temps die; the list itself lives in its slot)",
        f"mov rdi, {t_idx}  # release the index object",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned element for our caller",
    ]
    return lines


def _emit_subscript_slice(node: ast.Subscript, frame: Frame, depth: int) -> list[str]:
    """Emit ``a[lo:hi:step]`` via ``obj_slice`` or ``obj_slice_step``.

    Without a step, omitted bounds fill in as 0 and ``len(a)``
    (computed at runtime, so they track the actual object). With a
    step, omitted bounds are passed as ``None`` so the runtime can
    apply CPython's direction-dependent defaults (``0``/``len`` for a
    positive stride, ``len-1``/``-1`` for a negative one). Negative
    bounds shift by the length and clamp, exactly like CPython; a
    zero step aborts ``ValueError`` in the helper, and an
    empty-direction slice (``lo >= hi`` with positive step, or
    ``lo <= hi`` with negative step) yields an empty of the same kind.
    Dicts abort ``TypeError`` in the helper.

    Args:
        node: Validated load-context subscript with a ``Slice``.
        frame: Frame layout for slots and temps.
        depth: Four spill slots without a step (base, lo, hi,
            result); five with a step (plus the step itself).

    Returns:
        Assembly lines leaving the owned slice in rax.
    """
    assert isinstance(node.slice, ast.Slice)
    if node.slice.step is None:
        t_base, t_lo, t_hi, t_result = (
            _temp(frame, depth),
            _temp(frame, depth + 1),
            _temp(frame, depth + 2),
            _temp(frame, depth + 3),
        )
        sub = depth + OWN_SUBSCRIPT + 1
        lines = [f"# line {_line_no(node)}: a[lo:hi] (defaults 0/len, clamped like CPython)"]
        lines += _emit_expr(node.value, frame, sub)
        lines.append(f"mov {t_base}, rax  # park the owned container")
        if node.slice.lower is not None:
            lines += _emit_expr(node.slice.lower, frame, sub)
        else:
            lines += [
                "# omitted lo means 0: box a fresh zero",
                "movabs rdi, 0  # arg = raw 0 (not a pointer yet)",
                f"call {RUNTIME_INT_NEW}  # rax = new owned int box",
            ]
        lines.append(f"mov {t_lo}, rax  # park the owned lo bound")
        if node.slice.upper is not None:
            lines += _emit_expr(node.slice.upper, frame, sub)
        else:
            lines += [
                f"mov rdi, {t_base}  # arg = container (helper borrows it)",
                f"call {RUNTIME_OBJ_LEN}  # rax = new owned length: omitted hi means len(a)",
            ]
        lines += [
            f"mov {t_hi}, rax  # park the owned hi bound",
            f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
            f"mov rsi, {t_lo}  # arg2 = lo (helper borrows it)",
            f"mov rdx, {t_hi}  # arg3 = hi (helper borrows it)",
            f"call {RUNTIME_OBJ_SLICE}  # new owned slice; bounds clamped inside",
            f"mov {t_result}, rax  # park the owned result across the cleanup calls",
            f"mov rdi, {t_base}  # release the container",
            f"call {RUNTIME_DECREF}  # (container temps die; the original lives in its slot)",
            f"mov rdi, {t_lo}  # release the lo bound",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
            f"mov rdi, {t_hi}  # release the hi bound",
            f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
            f"mov rax, {t_result}  # rax = owned slice for our caller",
        ]
        return lines
    t_base, t_lo, t_hi, t_step, t_result = (
        _temp(frame, depth),
        _temp(frame, depth + 1),
        _temp(frame, depth + 2),
        _temp(frame, depth + 3),
        _temp(frame, depth + 4),
    )
    sub = depth + OWN_SUBSCRIPT + 2
    lines = [f"# line {_line_no(node)}: a[lo:hi:step] (None defaults, stride loop like CPython)"]
    lines += _emit_expr(node.value, frame, sub)
    lines.append(f"mov {t_base}, rax  # park the owned container")
    if node.slice.lower is not None:
        lines += _emit_expr(node.slice.lower, frame, sub)
    else:
        lines += [
            f"lea rax, {SINGLETON_NONE}[rip]  # omitted lo with a step means None (runtime picks the default)",
            "mov rdi, rax  # arg = None singleton (helper borrows it)",
            f"call {RUNTIME_INCREF}  # own a shared ref; no-op inside, kept for uniformity",
        ]
    lines.append(f"mov {t_lo}, rax  # park the owned lo bound (or None)")
    if node.slice.upper is not None:
        lines += _emit_expr(node.slice.upper, frame, sub)
    else:
        lines += [
            f"lea rax, {SINGLETON_NONE}[rip]  # omitted hi with a step means None (runtime picks the default)",
            "mov rdi, rax  # arg = None singleton (helper borrows it)",
            f"call {RUNTIME_INCREF}  # own a shared ref; no-op inside, kept for uniformity",
        ]
    lines.append(f"mov {t_hi}, rax  # park the owned hi bound (or None)")
    lines += _emit_expr(node.slice.step, frame, sub)
    lines += [
        f"mov {t_step}, rax  # park the owned step",
        f"mov rdi, {t_base}  # arg1 = container (helper borrows it)",
        f"mov rsi, {t_lo}  # arg2 = lo or None (helper borrows it)",
        f"mov rdx, {t_hi}  # arg3 = hi or None (helper borrows it)",
        f"mov rcx, {t_step}  # arg4 = step (helper borrows it)",
        f"call {RUNTIME_OBJ_SLICE_STEP}  # new owned slice; stride loop with CPython clamping",
        f"mov {t_result}, rax  # park the owned result across the cleanup calls",
        f"mov rdi, {t_base}  # release the container",
        f"call {RUNTIME_DECREF}  # (container temps die; the original lives in its slot)",
        f"mov rdi, {t_lo}  # release the lo bound",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_hi}  # release the hi bound",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_step}  # release the step",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned slice for our caller",
    ]
    return lines


def _emit_range_call(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``range(...)`` with 1-3 arguments as a range object.

    Missing bounds default like CPython: ``range(n)`` means
    ``range(0, n, 1)``, ``range(a, b)`` means ``range(a, b, 1)``.
    A zero step aborts ``ValueError`` inside the helper.

    Args:
        args: One to three validated bound expressions.
        frame: Frame layout for slots and temps.
        depth: Temp base for argument spills.

    Returns:
        Assembly lines leaving the owned range in rax.
    """
    t_start, t_stop, t_step, t_result = (
        _temp(frame, depth),
        _temp(frame, depth + 1),
        _temp(frame, depth + 2),
        _temp(frame, depth + 3),
    )
    sub = depth + 4
    lines = [f"# range(...) call ({len(args)} given, rest default like CPython)"]
    bound_names = ("start", "stop", "step")
    bound_temps = (t_start, t_stop, t_step)
    # Align right like CPython: range(n) -> (0, n, 1), range(a, b) -> (a, b, 1).
    bound_exprs: list = [None, None, None]
    if len(args) == 1:
        bound_exprs[1] = args[0]
    elif len(args) == 2:
        bound_exprs[0], bound_exprs[1] = args
    else:
        bound_exprs = list(args)
    # Defaults are (0, stop, 1): position 0 defaults to 0, position 2 to 1.
    defaults = {0: 0, 2: 1}
    for i, expr in enumerate(bound_exprs):
        if expr is None:
            lines += [
                f"movabs rdi, {defaults[i]}  # default {bound_names[i]} = {defaults[i]}",
                f"call {RUNTIME_INT_NEW}  # box the default bound",
            ]
        else:
            lines += _emit_expr(expr, frame, sub)
        lines.append(f"mov {bound_temps[i]}, rax  # park owned {bound_names[i]}")
    lines += [
        f"mov rdi, {t_start}  # arg1 = start (helper borrows it)",
        f"mov rsi, {t_stop}  # arg2 = stop (helper borrows it)",
        f"mov rdx, {t_step}  # arg3 = step (helper borrows it)",
        f"call {RUNTIME_RANGE_NEW}  # rax = new owned range (aborts ValueError/TypeError)",
        f"mov {t_result}, rax  # park the owned range (bounds still own their slots)",
        f"mov rdi, {t_start}  # release the start bound",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_stop}  # release the stop bound",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_step}  # release the step bound",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned range for our caller",
    ]
    return lines


def _emit_read_file(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``read_file(path)`` via the ``file_read_all`` helper.

    The path may be any supported expression; a non-str aborts
    ``TypeError``, a missing file aborts ``FileNotFoundError``, and
    non-ASCII bytes abort ``ValueError`` inside the helper.

    Args:
        args: Single validated path expression.
        frame: Frame layout for slots and temps.
        depth: Temp base for the argument spill.

    Returns:
        Assembly lines leaving the owned file contents in rax.
    """
    operand, result = _temp(frame, depth), _temp(frame, depth + 1)
    lines = _emit_expr(args[0], frame, depth + OWN_LEN + 1)
    lines += [
        f"mov {operand}, rax  # park the owned path",
        f"mov rdi, {operand}  # arg = path (helper borrows it)",
        f"call {RUNTIME_FILE_READ}  # rax = new owned contents (or aborts FileNotFoundError/...)",
        f"mov {result}, rax  # park the contents across the cleanup call",
        f"mov rdi, {operand}  # release the path",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {result}  # rax = owned contents for our caller",
    ]
    return lines


def _emit_write_file(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``write_file(path, data)`` via the ``file_write_all`` helper.

    Both operands may be any supported expressions; the path must be a
    str (``TypeError``) and name an openable file (``FileNotFoundError``
    when the open fails, e.g. a missing parent directory). The data must
    be a str (``TypeError``) of ASCII bytes (``ValueError``); both are
    checked after the open, so the file is already created or truncated
    when they fire, like CPython failing the write after the open. The
    helper returns the byte count as a new owned int; operands are
    released after the call, like the read path.

    Args:
        args: Two validated expressions (path, data).
        frame: Frame layout for slots and temps.
        depth: Temp base for the argument spills.

    Returns:
        Assembly lines leaving the owned byte count in rax.
    """
    t_path, t_data, t_result = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_BINOP  # three spill slots below, operands above
    lines = _emit_expr(args[0], frame, sub)
    lines.append(f"mov {t_path}, rax  # park the owned path")
    lines += _emit_expr(args[1], frame, sub)
    lines += [
        f"mov {t_data}, rax  # park the owned data",
        f"mov rdi, {t_path}  # arg1 = path (helper borrows it)",
        f"mov rsi, {t_data}  # arg2 = data (helper borrows it)",
        f"call {RUNTIME_FILE_WRITE}  # rax = new owned byte count (or aborts ...)",
        f"mov {t_result}, rax  # park the count across the cleanup calls",
        f"mov rdi, {t_path}  # release the path",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_data}  # release the data",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned byte count for our caller",
    ]
    return lines


def _emit_append_file(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``append_file(path, data)`` via the ``file_append_all`` helper.

    Same contract as ``write_file`` except the open uses ``O_APPEND``
    instead of ``O_TRUNC``: bytes land after any existing content, and a
    missing file is created the same way. Error folding matches
    ``write_file`` exactly (``TypeError`` for non-str operands checked
    after the open, ``ValueError`` for non-ASCII data, ``FileNotFoundError``
    when the open fails, ``RuntimeError`` on a failed write).

    Args:
        args: Two validated expressions (path, data).
        frame: Frame layout for slots and temps.
        depth: Temp base for the argument spills.

    Returns:
        Assembly lines leaving the owned byte count in rax.
    """
    t_path, t_data, t_result = _temp(frame, depth), _temp(frame, depth + 1), _temp(frame, depth + 2)
    sub = depth + OWN_BINOP  # three spill slots below, operands above
    lines = _emit_expr(args[0], frame, sub)
    lines.append(f"mov {t_path}, rax  # park the owned path")
    lines += _emit_expr(args[1], frame, sub)
    lines += [
        f"mov {t_data}, rax  # park the owned data",
        f"mov rdi, {t_path}  # arg1 = path (helper borrows it)",
        f"mov rsi, {t_data}  # arg2 = data (helper borrows it)",
        f"call {RUNTIME_FILE_APPEND}  # rax = new owned byte count (or aborts ...)",
        f"mov {t_result}, rax  # park the count across the cleanup calls",
        f"mov rdi, {t_path}  # release the path",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rdi, {t_data}  # release the data",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {t_result}  # rax = owned byte count for our caller",
    ]
    return lines


def _emit_argv_list(frame: Frame, depth: int) -> list[str]:
    """Emit ``argv()`` via the ``argv_list`` helper.

    The helper reads the argc/argv ``main`` stashed on entry
    from crt, so the call takes no arguments and needs no spill slots.

    Args:
        frame: Frame layout (unused: no operands to spill).
        depth: Temp base (unused: the helper takes no arguments).

    Returns:
        Assembly lines leaving the owned argument list in rax.
    """
    _ = frame
    _ = depth
    return [
        "# argv() call (no args: main stashed argc/argv in globals)",
        f"call {RUNTIME_ARGV_LIST}  # rax = new owned argv list, argv[0] first",
    ]


def _emit_exit(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``exit([n])`` via the ``aython_exit`` helper.

    A missing status means 0; a present one is evaluated to an owned
    temp and borrowed by the helper, which masks it to the low byte and
    exits. The helper never returns, so no cleanup is emitted — the
    process is gone, and no handler runs either. In value position the
    lines after the call are dead but harmless.

    Args:
        args: Zero or one validated status expressions.
        frame: Frame layout for slots and temps.
        depth: Temp base for the status expression.

    Returns:
        Assembly lines that never fall through (the process exits).
    """
    lines = ["# exit(...) call (never returns: exits the process, no unwind)"]
    if not args:
        lines += [
            "movabs rdi, 0  # bare exit() means status 0",
            f"call {RUNTIME_INT_NEW}  # box it (small-int cache: no arena, immortal)",
        ]
    else:
        lines += _emit_expr(args[0], frame, depth + 1)
    lines += [
        f"mov rdi, rax  # arg = status (helper borrows it; never released: the process exits)",
        f"call {RUNTIME_EXIT}  # exit(status & 255); returns only if the kernel does",
    ]
    return lines


def _emit_call_expr(node: ast.Call, frame: Frame, depth: int) -> list[str]:
    """Emit a call used in value position.

    ``print``/``append``/``extend``/``remove``/``update`` in value
    position evaluate their effects and then produce an owned ``None``,
    matching CPython's return value. ``exit`` never returns (the process
    is gone), so the lines after its call are dead but harmless.
    User functions return whatever they parked in the return slot.

    Args:
        node: Validated ``print``/``len``/``append``/user-function call.
        frame: Frame layout for slots and temps.
        depth: Temp base for argument spills.

    Returns:
        Assembly lines leaving the owned result in rax.

    Raises:
        CodegenError: On any other callee (frontend bug).
    """
    func = node.func
    if isinstance(func, ast.Name) and func.id in _func_params:
        return _emit_user_call(func.id, node, frame, depth)
    if isinstance(func, ast.Name) and func.id in _cls_init:
        return _emit_class_inst(func.id, node, frame, depth)
    if isinstance(func, ast.Attribute) and func.attr in _cls_method_flat:
        return _emit_method_user_call(func.attr, func.value, node, frame, depth)
    if isinstance(func, ast.Name) and func.id == "range":
        return _emit_range_call(node.args, frame, depth)
    if isinstance(func, ast.Name) and func.id == "read_file":
        return _emit_read_file(node.args, frame, depth)
    if isinstance(func, ast.Name) and func.id == "write_file":
        return _emit_write_file(node.args, frame, depth)
    if isinstance(func, ast.Name) and func.id == "append_file":
        return _emit_append_file(node.args, frame, depth)
    if isinstance(func, ast.Name) and func.id == "argv":
        return _emit_argv_list(frame, depth)
    if isinstance(func, ast.Name) and func.id == "exit":
        return _emit_exit(node.args, frame, depth)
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
    if isinstance(func, ast.Attribute):
        return _emit_method_call(func.attr, func.value, node.args, frame, depth)
    if isinstance(func, ast.Name) and func.id == "sorted":
        return _emit_method_value(RUNTIME_SORTED, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "min":
        return _emit_method_value(RUNTIME_MIN, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "max":
        return _emit_method_value(RUNTIME_MAX, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "abs":
        return _emit_method_value(RUNTIME_ABS, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "reversed":
        return _emit_method_value(RUNTIME_REVERSED, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "sum":
        if len(node.args) == 1:
            return _emit_method_value(RUNTIME_SUM, [node.args[0], _owned_int_lines(0)], frame, depth)
        return _emit_method_value(RUNTIME_SUM, [node.args[0], node.args[1]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "enumerate":
        if len(node.args) == 1:
            return _emit_method_value(RUNTIME_ENUMERATE, [node.args[0], _owned_int_lines(0)], frame, depth)
        return _emit_method_value(RUNTIME_ENUMERATE, [node.args[0], node.args[1]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "zip":
        return _emit_method_value(RUNTIME_ZIP, [node.args[0], node.args[1]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "set":
        if not node.args:
            return _emit_method_value(RUNTIME_SET_NEW, [], frame, depth)
        return _emit_set_ctor(node.args[0], frame, depth)
    if isinstance(func, ast.Name) and func.id == "chr":
        return _emit_method_value(RUNTIME_CHR, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "ord":
        return _emit_method_value(RUNTIME_ORD, [node.args[0]], frame, depth)
    if isinstance(func, ast.Name) and func.id == "isinstance":
        return _emit_method_value(RUNTIME_ISINSTANCE, [node.args[0], _owned_int_lines(_isinstance_mask(node.args[1]))], frame, depth)
    if isinstance(func, ast.Name) and func.id == "repr":
        return _emit_repr_call(node.args, frame, depth)
    raise CodegenError("unexpected call in codegen")


# Admitted isinstance type names to mask bits (twin of
# frontend.ISINSTANCE_BITS: the frontend validates the spelling, the code
# below synthesizes the same integer, and the runtime helper tests it, so
# all three sides must change together). ``dict`` is absent on purpose:
# class instances share the dict tag, so no test could separate them.
ISINSTANCE_BITS: dict[str, int] = {
    "int": 1,
    "bool": 2,
    "float": 4,
    "str": 8,
    "list": 16,
    "tuple": 32,
    "set": 64,
}


def _isinstance_mask(node: ast.expr) -> int:
    """Compute the admitted-type bitmask for an ``isinstance`` second argument.

    The frontend already validated the shape (a bare admitted ``Name`` or
    a flat tuple thereof, empty admitted), so each name ors in its bit and
    the runtime helper tests one int instead of walking a tuple object. An
    empty tuple yields zero, which never matches, like CPython.

    Args:
        node: Validated second argument of an ``isinstance`` call.

    Returns:
        Bitmask with one bit per named type.

    Raises:
        CodegenError: On any shape the frontend should have refused.
    """
    if isinstance(node, ast.Name):
        try:
            return ISINSTANCE_BITS[node.id]
        except KeyError:
            raise CodegenError(f"unexpected isinstance type {node.id!r}") from None
    if isinstance(node, ast.Tuple):
        mask = 0
        for element in node.elts:
            if not isinstance(element, ast.Name) or element.id not in ISINSTANCE_BITS:
                raise CodegenError("unexpected isinstance tuple element")
            mask |= ISINSTANCE_BITS[element.id]
        return mask
    raise CodegenError(f"unexpected isinstance type {type(node).__name__}")


def _emit_repr_call(args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit ``repr(...)`` with runtime arity enforcement.

    Every argument evaluates in order first (so a failing argument
    aborts with its own error, like CPython evaluating before the
    arity check), then a count other than one aborts ``TypeError``
    through the shared stub — catchable by ``try``/``except``, like
    CPython's own arity ``TypeError``. The 1-arg path borrows the
    parked operand into ``repr_of`` and releases it after.

    Args:
        args: Already-validated positional argument expressions.
        frame: Frame layout for slots and temps.
        depth: Temp base; one spill slot per argument plus one result.

    Returns:
        Assembly lines leaving the owned repr spelling in rax.
    """
    count = len(args)
    sub = depth + count + 1
    lines = ["# repr(...) (args evaluate first; arity aborts TypeError at runtime)"]
    for i, argument in enumerate(args):
        lines += _emit_expr(argument, frame, sub)
        lines.append(f"mov {_temp(frame, depth + i)}, rax  # park owned repr arg {i}")
    if count != 1:
        for i in range(count):
            lines += [
                f"mov rdi, {_temp(frame, depth + i)}  # release arg {i} before the arity abort",
                f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
            ]
        lines.append("jmp abort_type  # wrong count aborts TypeError, like CPython")
        return lines
    lines += [
        f"mov rdi, {_temp(frame, depth)}  # arg = value (helper borrows it)",
        f"call {RUNTIME_REPR}  # rax = new owned repr spelling",
        f"mov {_temp(frame, depth + 1)}, rax  # park the spelling across the cleanup call",
        f"mov rdi, {_temp(frame, depth)}  # release the value",
        f"call {RUNTIME_DECREF}  # (single-use; usually freed here)",
        f"mov rax, {_temp(frame, depth + 1)}  # rax = owned spelling for our caller",
    ]
    return lines


def _emit_set_ctor(arg: ast.expr, frame: Frame, depth: int) -> list[str]:
    """Emit ``set(iterable)`` via ``set_new`` plus ``set_update``.

    A fresh empty set is allocated first, then the iterable's elements
    are added with the shared update path (set fast paths or the generic
    positional loop), so table order and error kinds match the
    ``update`` method exactly. The iterable temp is released afterwards;
    the new set is the owned result.

    Args:
        arg: Already-validated iterable expression.
        frame: Frame layout for slots and temps.
        depth: Temp base; two spill slots plus evaluation depth.

    Returns:
        Assembly lines leaving the owned new set in rax.
    """
    src, dst = _temp(frame, depth), _temp(frame, depth + 1)
    sub = depth + 2
    lines = _emit_expr(arg, frame, sub)
    lines += [
        f"mov {src}, rax  # park the owned iterable",
        f"call {RUNTIME_SET_NEW}  # rax = new owned empty set",
        f"mov {dst}, rax  # park the new set across the update",
        f"mov rdi, {dst}  # arg1 = new set (helper borrows it)",
        f"mov rsi, {src}  # arg2 = iterable (helper borrows it)",
        f"call {RUNTIME_SET_UPDATE}  # add every element (aborts TypeError if bad)",
        f"mov rdi, {src}  # release the iterable",
        f"call {RUNTIME_DECREF}  # (the new set keeps its own element increfs)",
        f"mov rax, {dst}  # rax = owned new set for our caller",
    ]
    return lines


def _owned_none_lines() -> list[str]:
    """Emit code leaving a new owned reference to ``None`` in rax.

    Used for omitted optional arguments whose default is ``None``
    (``split``/``strip`` separator, ``get``/``setdefault`` fallback).

    Returns:
        Assembly lines leaving the owned ``None`` in rax.
    """
    return [
        f"lea rax, {SINGLETON_NONE}[rip]  # omitted argument defaults to None",
        "mov rdi, rax  # arg = None singleton (helper borrows it)",
        f"call {RUNTIME_INCREF}  # own the default None",
    ]


def _owned_int_lines(value: int) -> list[str]:
    """Emit code leaving a new owned int box for ``value`` in rax.

    Used for omitted numeric defaults (``find`` start 0, ``replace``
    count -1 meaning all).

    Args:
        value: Raw integer to box.

    Returns:
        Assembly lines leaving the owned int in rax.
    """
    return [
        f"movabs rdi, {value}  # default bound value (not a pointer yet)",
        f"call {RUNTIME_INT_NEW}  # rax = new owned int box",
    ]


def _emit_method_value(helper: str, operands: list, frame: Frame, depth: int) -> list[str]:
    """Emit a value-returning method call with explicit operand cleanup.

    Each operand (receiver first, then arguments left to right) is
    evaluated to an owned temporary and borrowed by the helper; the
    helper's new owned result ends in rax. Operands are either
    expressions or prebuilt line fragments that leave rax owned
    (boxed defaults), evaluated in order.

    Args:
        helper: Runtime symbol, e.g. ``str_find``.
        operands: Receiver plus arguments, each an ``ast.expr`` or a
            list of lines leaving rax owned.
        frame: Frame layout for slots and temps.
        depth: Temp base; one spill slot per operand plus one result.

    Returns:
        Assembly lines leaving the owned result in rax.
    """
    count = len(operands)
    sub = depth + count + 1
    arg_regs = ("rdi", "rsi", "rdx", "rcx", "r8", "r9")
    lines: list[str] = []
    for i, operand in enumerate(operands):
        if isinstance(operand, list):
            lines += operand
        else:
            lines += _emit_expr(operand, frame, sub)
        lines.append(f"mov {_temp(frame, depth + i)}, rax  # park owned operand {i}")
    for i in range(count):
        lines.append(f"mov {arg_regs[i]}, {_temp(frame, depth + i)}  # arg{i} (helper borrows it)")
    lines += [
        f"call {helper}  # rax = new owned result (or aborts TypeError/...)",
        f"mov {_temp(frame, depth + count)}, rax  # park the result across the cleanup calls",
    ]
    for i in range(count):
        lines += [
            f"mov rdi, {_temp(frame, depth + i)}  # release operand {i}",
            f"call {RUNTIME_DECREF}  # (single-use temporaries usually freed here)",
        ]
    lines.append(f"mov rax, {_temp(frame, depth + count)}  # rax = owned result for our caller")
    return lines


def _emit_method_void(helper: str, operands: list, frame: Frame, depth: int) -> list[str]:
    """Emit a mutating method call returning ``None``, like ``append``.

    Operand handling matches ``_emit_method_value``; the helper itself
    returns nothing, so an owned ``None`` is boxed afterwards (CPython
    returns ``None`` from ``extend``/``remove``/``update`` too).

    Args:
        helper: Runtime symbol, e.g. ``list_extend``.
        operands: Receiver plus arguments, as in ``_emit_method_value``.
        frame: Frame layout for slots and temps.
        depth: Temp base; one spill slot per operand.

    Returns:
        Assembly lines leaving an owned ``None`` in rax.
    """
    count = len(operands)
    sub = depth + count + 1
    arg_regs = ("rdi", "rsi", "rdx", "rcx", "r8", "r9")
    lines: list[str] = []
    for i, operand in enumerate(operands):
        if isinstance(operand, list):
            lines += operand
        else:
            lines += _emit_expr(operand, frame, sub)
        lines.append(f"mov {_temp(frame, depth + i)}, rax  # park owned operand {i}")
    for i in range(count):
        lines.append(f"mov {arg_regs[i]}, {_temp(frame, depth + i)}  # arg{i} (helper borrows it)")
    lines.append(f"call {helper}  # perform the mutation (no result)")
    for i in range(count):
        lines += [
            f"mov rdi, {_temp(frame, depth + i)}  # release operand {i}",
            f"call {RUNTIME_DECREF}  # (the container lives on in its slot)",
        ]
    lines += [
        f"lea rax, {SINGLETON_NONE}[rip]  # mutation methods return None in CPython too",
        "mov rdi, rax  # arg = None singleton",
        f"call {RUNTIME_INCREF}  # own the returned None for our caller",
    ]
    return lines


def _emit_method_call(attr: str, receiver: ast.expr, args: list[ast.expr], frame: Frame, depth: int) -> list[str]:
    """Emit one validated method call in value position.

    Arity was checked by the frontend; optional arguments the caller
    omitted are filled with their CPython defaults here (``None`` for
    ``split``/``strip``/``lstrip``/``rstrip``/``get``/``setdefault``, ``0``/``len`` for
    ``find`` bounds, ``-1`` for ``replace`` count). ``pop`` dispatches
    on arity: no argument pops the last list element (or an arbitrary
    set element, like CPython), one argument pops a list index or dict
    key (a TypeError on a set, like CPython), two arguments pop a dict
    key with a fallback. Set ``add``/``discard``/``update``/
    ``difference_update``/``intersection_update``/
    ``symmetric_difference_update``/``clear`` mutate and
    return ``None``; ``remove`` shares the list helper, which branches on
    the receiver tag (missing set members abort ``KeyError``, like
    CPython); ``update`` shares the ``obj_update`` dispatcher, which
    branches to dict or set logic on the receiver tag. The set
    builders/queries (``union`` etc. plus ``copy``/``isdisjoint``) take
    one iterable-or-set argument (none for ``copy``) and return fresh
    sets or bools; a non-set receiver aborts ``TypeError``, like CPython.
    ``set(iterable)`` builds via ``set_new`` plus ``set_update``, so the
    constructor shares the update table order and error kinds.

    Args:
        attr: Validated method name.
        receiver: Object the method is called on.
        args: Already-validated positional argument expressions.
        frame: Frame layout for slots and temps.
        depth: Temp base for operand spills.

    Returns:
        Assembly lines leaving the owned result in rax.

    Raises:
        CodegenError: On any other method name (frontend bug).
    """
    if attr == "extend":
        return _emit_method_void(RUNTIME_LIST_EXTEND, [receiver, args[0]], frame, depth)
    if attr == "remove":
        return _emit_method_void(RUNTIME_LIST_REMOVE, [receiver, args[0]], frame, depth)
    if attr == "add":
        return _emit_method_void(RUNTIME_SET_ADD, [receiver, args[0]], frame, depth)
    if attr == "discard":
        return _emit_method_void(RUNTIME_SET_DISCARD, [receiver, args[0]], frame, depth)
    if attr == "update":
        return _emit_method_void(RUNTIME_OBJ_UPDATE, [receiver, args[0]], frame, depth)
    if attr == "clear":
        return _emit_method_void(RUNTIME_SET_CLEAR, [receiver], frame, depth)
    if attr == "copy":
        return _emit_method_value(RUNTIME_SET_COPY, [receiver], frame, depth)
    if attr == "isdisjoint":
        return _emit_method_value(RUNTIME_SET_ISDISJOINT_ITER, [receiver, args[0]], frame, depth)
    if attr == "difference_update":
        return _emit_method_void(RUNTIME_SET_DIFFERENCE_UPDATE, [receiver, args[0]], frame, depth)
    if attr == "intersection_update":
        return _emit_method_void(RUNTIME_SET_INTERSECTION_UPDATE, [receiver, args[0]], frame, depth)
    if attr == "symmetric_difference_update":
        return _emit_method_void(RUNTIME_SET_SYMDIFF_UPDATE, [receiver, args[0]], frame, depth)
    if attr == "intersection":
        return _emit_method_value(RUNTIME_SET_INTERSECTION_ITER, [receiver, args[0]], frame, depth)
    if attr == "union":
        return _emit_method_value(RUNTIME_SET_UNION_ITER, [receiver, args[0]], frame, depth)
    if attr == "difference":
        return _emit_method_value(RUNTIME_SET_DIFFERENCE_ITER, [receiver, args[0]], frame, depth)
    if attr == "symmetric_difference":
        return _emit_method_value(RUNTIME_SET_SYMDIFF_ITER, [receiver, args[0]], frame, depth)
    if attr == "issubset":
        return _emit_method_value(RUNTIME_SET_ISSUBSET_ITER, [receiver, args[0]], frame, depth)
    if attr == "issuperset":
        return _emit_method_value(RUNTIME_SET_ISSUPERSET_ITER, [receiver, args[0]], frame, depth)
    if attr == "pop":
        if len(args) == 0:
            return _emit_method_value(RUNTIME_LIST_POP_LAST, [receiver], frame, depth)
        if len(args) == 1:
            return _emit_method_value(RUNTIME_OBJ_POP, [receiver, args[0]], frame, depth)
        return _emit_method_value(RUNTIME_DICT_POP_DEFAULT, [receiver, args[0], args[1]], frame, depth)
    if attr == "split":
        sep: list | ast.expr = args[0] if args else _owned_none_lines()
        return _emit_method_value(RUNTIME_STR_SPLIT, [receiver, sep], frame, depth)
    if attr == "join":
        return _emit_method_value(RUNTIME_STR_JOIN, [receiver, args[0]], frame, depth)
    if attr == "find":
        start: list | ast.expr = args[1] if len(args) > 1 else _owned_int_lines(0)
        if len(args) > 2:
            end: list | ast.expr = args[2]
        else:
            end = [
                f"mov rdi, {_temp(frame, depth)}  # arg = receiver (helper borrows it)",
                f"call {RUNTIME_OBJ_LEN}  # rax = new owned length: omitted end means len(s)",
            ]
        return _emit_method_value(RUNTIME_STR_FIND, [receiver, args[0], start, end], frame, depth)
    if attr == "replace":
        count: list | ast.expr = args[2] if len(args) > 2 else _owned_int_lines(-1)
        return _emit_method_value(RUNTIME_STR_REPLACE, [receiver, args[0], args[1], count], frame, depth)
    if attr == "strip":
        chars: list | ast.expr = args[0] if args else _owned_none_lines()
        return _emit_method_value(RUNTIME_STR_STRIP, [receiver, chars], frame, depth)
    if attr == "lstrip":
        lchars: list | ast.expr = args[0] if args else _owned_none_lines()
        return _emit_method_value(RUNTIME_STR_LSTRIP, [receiver, lchars], frame, depth)
    if attr == "rstrip":
        rchars: list | ast.expr = args[0] if args else _owned_none_lines()
        return _emit_method_value(RUNTIME_STR_RSTRIP, [receiver, rchars], frame, depth)
    if attr == "upper":
        return _emit_method_value(RUNTIME_STR_UPPER, [receiver], frame, depth)
    if attr == "lower":
        return _emit_method_value(RUNTIME_STR_LOWER, [receiver], frame, depth)
    if attr == "startswith":
        return _emit_method_value(RUNTIME_STR_STARTSWITH, [receiver, args[0]], frame, depth)
    if attr == "endswith":
        return _emit_method_value(RUNTIME_STR_ENDSWITH, [receiver, args[0]], frame, depth)
    if attr == "splitlines":
        return _emit_method_value(RUNTIME_STR_SPLITLINES, [receiver], frame, depth)
    if attr == "count":
        return _emit_method_value(RUNTIME_STR_COUNT, [receiver, args[0]], frame, depth)
    if attr == "get":
        default: list | ast.expr = args[1] if len(args) > 1 else _owned_none_lines()
        return _emit_method_value(RUNTIME_DICT_GET, [receiver, args[0], default], frame, depth)
    if attr == "setdefault":
        default = args[1] if len(args) > 1 else _owned_none_lines()
        return _emit_method_value(RUNTIME_DICT_SETDEFAULT, [receiver, args[0], default], frame, depth)
    if attr == "keys":
        return _emit_method_value(RUNTIME_DICT_KEYS, [receiver], frame, depth)
    if attr == "values":
        return _emit_method_value(RUNTIME_DICT_VALUES, [receiver], frame, depth)
    if attr == "items":
        return _emit_method_value(RUNTIME_DICT_ITEMS, [receiver], frame, depth)
    raise CodegenError(f"unexpected method {attr}")

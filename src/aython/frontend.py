"""Subset validation for aython programs.

Parses a source file with :mod:`ast` and rejects anything outside the
subset with ``aython: unsupported: <feature>``. On success returns the
variable names in order of first appearance plus the function table.

Supported statements: ``Assign`` (``Name``, flat tuple-of-``Name``
unpacking, or ``a[i]`` target, single target only), ``AugAssign``
(``+=``/``-=``/``*=``/``**=`` on a ``Name``), ``If``/``elif``/``else`` with any
supported test expression, ``while`` loops (no ``else`` clause),
``for`` loops over lists, tuples, strings, dicts, sets, and ranges (no
``else`` clause; the target may be a plain name or a flat
tuple-of-names unpacked per element), ``try``/``except``/``finally`` (no
``else``, no ``as`` bindings; handlers name one kind, a tuple of kinds,
or nothing; bare ``raise`` only re-raising inside an
``except`` body), ``raise <Kind>`` (or ``Kind(...)``),
``del d[k]`` / ``del a[i]`` (single index only), top-level ``def``
with positional args, defaults, ``*args`` (or bare ``*``), keyword-only
args, ``**kwargs`` (parameter, return, and variable annotations are
parsed and ignored — never evaluated, never stored), and ``Expr``
holding a ``Call`` (or a bare ``str`` literal, which is a docstring
and is skipped silently). Supported expressions:
int/float/bool/None constants, ASCII-only ``str`` literals, ``List``,
``Tuple``, ``Dict``, and ``Set`` displays, list/dict/set comprehensions
with one or more ``for`` clauses plus optional ``if`` filters (desugared
to nested ``for`` loops plus ``append``/setitem/``add``; generator
expressions refused; every target is flat and shares the enclosing
scope), ``f"..."`` strings with plain ``{expr}``
interpolation over int/str/bool/None (no conversions or format specs),
``BinOp`` (``+ - * / // % **``; ``-`` on two sets is the difference,
``|``/``&``/``^`` on two sets are union/intersection/symmetric difference
and bitwise on two ints/bools; ``<<``/``>>`` shift two ints/bools),
``UnaryOp``
(``-``, ``~``, ``not``), ``BoolOp`` (``and``/``or`` chains, short-circuiting),
single-operator comparisons (ordering, equality, ``is``/``is not``,
``in``/``not in``; set ordering is the subset test), ``Subscript`` loads and slices,
``Name`` loads, and calls to ``print``/``len``/``range``/``read_file``/
``write_file``/``append_file``/``argv``/``exit``/``sorted``/``min``/``max``/``sum``/``abs``/``enumerate``/
``zip``/``reversed``, ``set`` (no argument for an empty set, one iterable
like CPython ``set([1, 2])``), methods
(``str``: ``split``/``join``/``find``/``replace``/``strip``/``lstrip``/
``rstrip``/``upper``/``lower``/``startswith``/``endswith``/``splitlines``/
``count``;
``list``: ``append``/``extend``/``pop``/``remove``;
``set``: ``add``/``remove``/``discard``/``pop``/``update``/
``intersection``/``union``/``difference``/``symmetric_difference``/
``issubset``/``issuperset``/``clear``/``copy``/``isdisjoint``/
``difference_update``/``intersection_update``/
``symmetric_difference_update``; ``dict``:
``get``/``pop``/``keys``/``values``/``items``/``update``/
``setdefault``) or to a user-defined function.
"""

import ast
import logging

log = logging.getLogger(__name__)

# Prefix every refusal message carries, so the judge can match on it.
UNSUPPORTED_PREFIX = "aython: unsupported:"

# Bounds of the boxed signed 64-bit integer model from core-design.md.
INT64_MIN = -(2**63)
INT64_MAX = 2**63 - 1
# Magnitude allowed for a bare literal; 2**63 itself is only legal
# directly under unary minus (it spells INT64_MIN).
ABS_LITERAL_MAX = 2**63


class FrontendError(Exception):
    """Raised when a program uses anything outside the MVP subset."""


def _unsupported(feature: str) -> FrontendError:
    """Build a refusal error naming the offending feature.

    Args:
        feature: Human-readable feature name, e.g. ``"if statement"``.

    Returns:
        A ``FrontendError`` prefixed with ``UNSUPPORTED_PREFIX``.
    """
    return FrontendError(f"{UNSUPPORTED_PREFIX} {feature}")


def parse_source(source: str, filename: str) -> ast.Module:
    """Parse source text into an AST module.

    Args:
        source: Full text of the candidate program.
        filename: Name used in syntax-error messages only.

    Returns:
        The parsed ``ast.Module``.

    Raises:
        FrontendError: If the text does not parse as Python.
    """
    try:
        return ast.parse(source, filename=filename)
    except SyntaxError as exc:
        raise FrontendError(f"aython: syntax error: {exc}") from exc


def compile_source(source: str, filename: str) -> tuple[ast.Module, list[str], dict[str, list[str]]]:
    """Parse and validate source, collecting frame variables and functions.

    Args:
        source: Full text of the candidate program.
        filename: Name used in syntax-error messages only.

    Returns:
        The validated tree, top-level variable names in first-appearance
        order, and a mapping of function name to full slot list (params
        first, then assigned locals in first-appearance order).

    Raises:
        FrontendError: On syntax errors or subset violations.
    """
    tree = parse_source(source, filename)
    variables, funcs = check_program(tree)
    return tree, variables, funcs


def check_program(tree: ast.Module) -> tuple[list[str], dict[str, list[str]]]:
    """Validate every statement and collect assigned names and functions.

    Definitions are registered in a first pass so that mutual recursion
    and forward references resolve; bodies are validated in a second
    pass with each function's own scope.

    Args:
        tree: Parsed module, already known to be an ``ast.Module``.

    Returns:
        Top-level variable names in first-appearance order, plus the
        function table described under ``compile_source``.

    Raises:
        FrontendError: If any statement or expression is unsupported.
    """
    global _in_handler_depth
    _in_handler_depth = 0
    variables: list[str] = []
    funcs: dict[str, list[str]] = {}
    for node in tree.body:
        _register_top_defs(node, funcs)
    for node in tree.body:
        check_statement(node, variables, funcs, None)
    return variables, funcs


def _register_top_defs(node: ast.stmt, funcs: dict[str, list[str]]) -> None:
    """Register every scope-None ``def`` in a first pass, however nested.

    Top-level compounds (``if``/``while``/``for``/``try`` bodies) may
    hold conditional defs; their defaults evaluate when the branch runs
    (see codegen's statement-level ``def`` case), but their names must
    still resolve for forward references and mutual recursion, exactly
    like module-level defs. Defs inside a function body stay refused by
    ``check_statement``; this walk never descends into one.

    Args:
        node: Statement to scan for definitions.
        funcs: Function table, extended in source order.

    Raises:
        FrontendError: On bad signatures (via ``_register_def``).
    """
    if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
        _register_def(node, funcs)
        return
    if isinstance(node, ast.If):
        for stmt in node.body:
            _register_top_defs(stmt, funcs)
        for stmt in node.orelse:
            _register_top_defs(stmt, funcs)
    elif isinstance(node, ast.While):
        for stmt in node.body:
            _register_top_defs(stmt, funcs)
    elif isinstance(node, (ast.For, ast.AsyncFor)):
        for stmt in node.body:
            _register_top_defs(stmt, funcs)
    elif isinstance(node, ast.Try):
        for stmt in node.body:
            _register_top_defs(stmt, funcs)
        for handler in node.handlers:
            for stmt in handler.body:
                _register_top_defs(stmt, funcs)
        for stmt in node.finalbody:
            _register_top_defs(stmt, funcs)


def check_statement(node: ast.stmt, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate one statement, recording any newly defined name.

    Args:
        node: The statement node to validate.
        variables: Ordered accumulator of variable names; at top level
            the module slots, inside a function that function's slots.
            Extended in place with names first defined by this statement.
        funcs: Function table for call resolution and arity checks.
        scope: None at module top level (reads are unchecked legacy
            behavior); the function's slot list inside a body, where
            every read must resolve to a slot.

    Raises:
        FrontendError: If the statement form is outside the subset.
    """
    if isinstance(node, ast.Assign):
        _check_assign(node, variables, funcs, scope)
    elif isinstance(node, ast.AnnAssign):
        _check_annassign(node, variables, funcs, scope)
    elif isinstance(node, ast.AugAssign):
        _check_augassign(node, variables, funcs, scope)
    elif isinstance(node, ast.Expr):
        _check_expr_statement(node, variables, funcs, scope)
    elif isinstance(node, ast.If):
        _check_if(node, variables, funcs, scope)
    elif isinstance(node, ast.While):
        _check_while(node, variables, funcs, scope)
    elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
        if scope is not None:
            raise _unsupported("nested def (define functions at top level only)")
        _check_def(node, funcs, variables, scope)
    elif isinstance(node, ast.Return):
        _check_return(node, variables, funcs, scope)
    elif isinstance(node, (ast.For, ast.AsyncFor)):
        _check_for(node, variables, funcs, scope)
    elif isinstance(node, ast.Delete):
        _check_delete(node, variables, funcs, scope)
    elif isinstance(node, ast.Try):
        _check_try(node, variables, funcs, scope)
    elif isinstance(node, ast.Raise):
        _check_raise(node, variables, funcs, scope)
    elif isinstance(node, (ast.Import, ast.ImportFrom)):
        raise _unsupported("import statement")
    elif isinstance(node, ast.Assert):
        raise _unsupported("assert statement")
    elif isinstance(node, ast.ClassDef):
        raise _unsupported("class definition")
    else:
        raise _unsupported(f"statement {type(node).__name__}")


def _remember(variables: list[str], name: str) -> None:
    """Record a variable name on first appearance.

    Args:
        variables: Ordered accumulator of variable names.
        name: Candidate name to record.

    Returns:
        Nothing; appends to ``variables`` only if ``name`` is new.
    """
    if name not in variables:
        variables.append(name)


def _check_assign(node: ast.Assign, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a plain assignment statement.

    Args:
        node: The ``Assign`` node; must have exactly one target.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating the value expression.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On multiple targets or unsupported target kinds.
    """
    if len(node.targets) != 1:
        raise _unsupported("multiple assignment targets")
    target = node.targets[0]
    if isinstance(target, ast.Name) and isinstance(target.ctx, ast.Store):
        # Check the value FIRST so `x = x + 1` cannot read the slot the
        # target is about to create; CPython raises NameError there.
        check_expr(node.value, variables, funcs, scope)
        _remember(variables, target.id)
        return
    elif isinstance(target, ast.Subscript) and isinstance(target.ctx, ast.Store):
        _check_subscript_store_target(target, variables, funcs, scope)
    elif isinstance(target, ast.Tuple) and isinstance(target.ctx, ast.Store):
        names = _check_unpack_target(target)
        check_expr(node.value, variables, funcs, scope)
        for name in names:
            _remember(variables, name)
        return
    else:
        raise _unsupported(f"assignment target {type(target).__name__}")
    check_expr(node.value, variables, funcs, scope)


def _check_annassign(node: ast.AnnAssign, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an annotated assignment (``x: T`` or ``x: T = v``).

    Annotations are parsed and ignored: the annotation expression is
    never evaluated and never validated, so even names or shapes the
    subset would otherwise refuse may appear there. (CPython evaluates
    module-level and ``def``-time annotations, but the subset has no
    annotation semantics — ignoring them is leniency, not divergence,
    since annotations never affect runtime behavior.) A bare ``x: T``
    is a no-op: it binds nothing and reserves no slot, so a later read
    still reports use-before-assignment. A valued ``x: T = v`` behaves
    exactly like ``x = v``.

    Args:
        node: The ``AnnAssign`` node; only a plain-``Name`` target is
            admitted.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating the value expression.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On any non-name target (annotated tuple,
            subscript, and attribute targets stay refused).
    """
    target = node.target
    if not isinstance(target, ast.Name) or not isinstance(target.ctx, ast.Store):
        raise _unsupported("annotated assignment target (plain name only)")
    if node.value is None:
        return
    check_expr(node.value, variables, funcs, scope)
    _remember(variables, target.id)


def _check_unpack_target(node: ast.Tuple) -> list[str]:
    """Validate a flat tuple unpacking target, returning its names.

    Only one level of plain ``Name`` elements is admitted (``a, b = ...``,
    including the parenthesized spelling, which parses identically);
    nested tuples, subscripts, and starred elements are refused.

    Args:
        node: The ``Tuple`` node in ``Store`` context.

    Returns:
        The target names in order.

    Raises:
        FrontendError: On any non-name or nested element.
    """
    names: list[str] = []
    for element in node.elts:
        if not isinstance(element, ast.Name) or not isinstance(element.ctx, ast.Store):
            raise _unsupported("unpacking target (flat tuple of names only)")
        names.append(element.id)
    return names


def _check_subscript_store_target(node: ast.Subscript, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate the ``a[i]`` target of a subscript store.

    Args:
        node: The ``Subscript`` node in ``Store`` context.
        variables: Ordered accumulator; the base name gets a slot even
            if never otherwise assigned.
        funcs: Function table for validating the index expression.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On slices, multi-indices, or non-name bases.
    """
    _check_index(node.slice, variables, funcs, scope)
    base = node.value
    if not isinstance(base, ast.Name):
        raise _unsupported("subscript store on non-name")
    _remember(variables, base.id)


def _check_if(node: ast.If, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an ``if``/``elif``/``else`` statement.

    The test is any supported expression; truthiness is decided by the
    generated code (single ``not`` plus a False-identity compare), so no
    branch needs the test to be a comparison. ``elif`` arrives as a
    nested ``If`` in ``orelse`` and is handled by recursion.

    Args:
        node: The ``If`` node with test, body, and orelse branches.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: Never for the ``If`` shape itself; inner
            statements and the test are validated recursively.
    """
    check_expr(node.test, variables, funcs, scope)
    for stmt in node.body:
        check_statement(stmt, variables, funcs, scope)
    for stmt in node.orelse:
        check_statement(stmt, variables, funcs, scope)


def _check_while(node: ast.While, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a ``while`` loop with any supported test expression.

    Truthiness is decided by the generated code, exactly like ``if``.
    The ``while``-``else`` clause is refused: it runs only when the loop
    exits normally, which needs completion tracking the MVP does not
    have yet.

    Args:
        node: The ``While`` node with test and body.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On a non-empty ``else`` clause; inner statements
            and the test are validated recursively.
    """
    if node.orelse:
        raise _unsupported("while-else clause")
    check_expr(node.test, variables, funcs, scope)
    for stmt in node.body:
        check_statement(stmt, variables, funcs, scope)


def _check_augassign(node: ast.AugAssign, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an augmented assignment (``+=``/``-=``/``*=``/``**=``).

    Args:
        node: The ``AugAssign`` node; target must be a ``Name``.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating the value expression.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On other operators or non-name targets.
    """
    if not isinstance(node.op, (ast.Add, ast.Sub, ast.Mult, ast.Pow)):
        raise _unsupported(f"augmented assignment {type(node.op).__name__}")
    if not isinstance(node.target, ast.Name):
        raise _unsupported("augmented assignment to non-name")
    _remember(variables, node.target.id)
    check_expr(node.value, variables, funcs, scope)


def _check_expr_statement(node: ast.Expr, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a bare-expression statement (calls and docstrings).

    A bare string literal is a docstring (module, function, or stray):
    it is skipped silently and contributes no names. Anything else
    must be a call.

    Args:
        node: The ``Expr`` statement node.
        variables: Module-level assigned names for top-level reads.
        funcs: Function table for validating the call.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: If the expression is neither a call nor a plain
            ``str`` literal.
    """
    if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
        if not node.value.value.isascii():
            raise _unsupported("non-ascii str literal (bytes == chars only)")
        return
    if not isinstance(node.value, ast.Call):
        raise _unsupported("bare expression (only calls allowed)")
    check_expr(node.value, variables, funcs, scope)


def check_expr(node: ast.expr, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Recursively validate one expression node.

    Args:
        node: The expression to validate.
        funcs: Function table for validating calls.
        scope: None at module top level (reads unchecked); the
            function's slot list inside a body, where every read must
            resolve to a slot (no globals or closures in the MVP).

    Raises:
        FrontendError: If the expression uses anything unsupported.
    """
    if isinstance(node, ast.Constant):
        _check_constant(node)
    elif isinstance(node, ast.Name):
        _check_name_load(node, variables, scope)
    elif isinstance(node, ast.List):
        for element in node.elts:
            check_expr(element, variables, funcs, scope)
    elif isinstance(node, ast.Dict):
        for key in node.keys:
            if key is None:
                raise _unsupported("dict unpacking (no ** in displays)")
            check_expr(key, variables, funcs, scope)
        for value in node.values:
            check_expr(value, variables, funcs, scope)
    elif isinstance(node, ast.BinOp):
        _check_binop(node, variables, funcs, scope)
    elif isinstance(node, ast.UnaryOp):
        _check_unaryop(node, variables, funcs, scope)
    elif isinstance(node, ast.Compare):
        _check_compare(node, variables, funcs, scope)
    elif isinstance(node, ast.Subscript):
        _check_subscript_load(node, variables, funcs, scope)
    elif isinstance(node, ast.Call):
        _check_call(node, variables, funcs, scope)
    elif isinstance(node, ast.BoolOp):
        _check_boolop(node, variables, funcs, scope)
    elif isinstance(node, ast.ListComp):
        _check_listcomp(node, variables, funcs, scope)
    elif isinstance(node, ast.DictComp):
        _check_dictcomp(node, variables, funcs, scope)
    elif isinstance(node, ast.JoinedStr):
        _check_joinedstr(node, variables, funcs, scope)
    elif isinstance(node, ast.FormattedValue):
        raise _unsupported("f-string placeholder outside f-string")
    elif isinstance(node, ast.Set):
        for element in node.elts:
            check_expr(element, variables, funcs, scope)
    elif isinstance(node, ast.Tuple):
        for element in node.elts:
            check_expr(element, variables, funcs, scope)
    elif isinstance(node, ast.Starred):
        raise _unsupported("starred expression")
    elif isinstance(node, ast.IfExp):
        raise _unsupported("if expression")
    elif isinstance(node, ast.GeneratorExp):
        raise _unsupported("generator expression (lazy iterator out of scope; use a list/set/dict comprehension)")
    elif isinstance(node, ast.SetComp):
        _check_setcomp(node, variables, funcs, scope)
    elif isinstance(node, ast.Attribute):
        raise _unsupported("attribute access (only a.append(v) calls allowed)")
    elif isinstance(node, ast.NamedExpr):
        raise _unsupported("walrus assignment")
    else:
        raise _unsupported(f"expression {type(node).__name__}")


def _check_constant(node: ast.Constant) -> None:
    """Validate a literal constant.

    Args:
        node: The ``Constant`` node; int/bool/None/float/str are admitted.
            Ints must fit the boxed i64 model; floats are boxed as IEEE-754
            doubles exactly as parsed (``1e400`` parses to inf, which the
            runtime prints and computes with, like CPython).

    Raises:
        FrontendError: On bytes literals or out-of-range ints.
    """
    value = node.value
    if value is None or isinstance(value, bool):
        return
    if isinstance(value, int):
        if not INT64_MIN <= value <= INT64_MAX:
            raise _unsupported("int literal out of range (no bigint in MVP)")
        return
    if isinstance(value, str):
        if not value.isascii():
            raise _unsupported("non-ascii str literal (bytes == chars only)")
        return
    if isinstance(value, float):
        return
    raise _unsupported(f"literal {type(value).__name__}")


def _check_name_load(node: ast.Name, variables: list[str], scope: list[str] | None) -> None:
    """Validate a variable read.

    Args:
        node: The ``Name`` node, which must be in ``Load`` context.
        variables: Module-level assigned names; a top-level read must
            resolve to one assigned by an earlier statement.
        scope: None at module top level; the function's slot list
            inside a body, where every read must resolve to a slot.

    Raises:
        FrontendError: On reads of names with no slot (use before
            assignment, or a global/closure from inside a function).
    """
    if not isinstance(node.ctx, ast.Load):
        raise _unsupported(f"name context {type(node.ctx).__name__}")
    if scope is not None:
        if node.id not in scope:
            raise _unsupported(f"name {node.id!r} is not assigned in this function (no globals or closures in MVP)")
    elif node.id not in variables:
        # Function names have no value slots either (calls resolve
        # through _check_call, never here), so this covers them too.
        raise _unsupported(f"use of unassigned name {node.id!r} (assign before use)")


def _check_binop(node: ast.BinOp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a binary operation (``+ - * / // %`` plus power ``**``, set ``| & ^``, and shifts).

    True division (``/``) always yields a float, like CPython (``7 / 2``
    is ``3.5``); the runtime promotes mixed int/float operands and aborts
    ``ZeroDivisionError`` on a zero divisor. Power (``**``) binds tighter
    than unary and is right-associative (``-2**2`` is ``-4``); int bases
    with non-negative int exponents stay ints (overflow aborts
    ``OverflowError``), negative int exponents promote to float, and any
    float side uses libc ``pow`` (zero to a negative power aborts
    ``ZeroDivisionError``; a finite negative base with a fractional
    exponent aborts ``ValueError`` where CPython yields a complex).
    Set ``-``/``|``/``&``/``^``
    dispatch in the runtime (bitwise on two ints/bools, ``TypeError``
    on other mixes, like CPython). Shifts (``<<``/``>>``) take two
    ints/bools with CPython precedence (tighter than ``&``, looser than
    ``+``); a negative count aborts ``ValueError`` and an overflowing
    left shift aborts ``OverflowError`` at runtime, like the other
    int-only operators.

    Args:
        node: The ``BinOp`` node whose operands are checked recursively.
        funcs: Function table for validating the operands.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On power, shifts, or other operators.
    """
    if not isinstance(node.op, (ast.Add, ast.Sub, ast.Mult, ast.Div, ast.FloorDiv, ast.Mod, ast.Pow, ast.BitOr, ast.BitAnd, ast.BitXor, ast.LShift, ast.RShift)):
        raise _unsupported(f"binary operator {type(node.op).__name__}")
    check_expr(node.left, variables, funcs, scope)
    check_expr(node.right, variables, funcs, scope)


def _check_unaryop(node: ast.UnaryOp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a unary operation (``-x``, ``~x``, and ``not x`` only).

    Args:
        node: The ``UnaryOp`` node. A literal ``-(2**63)`` spelling
            ``INT64_MIN`` is admitted even though the bare magnitude
            overflows ``INT64_MAX``. ``~x`` is exactly ``-x-1`` at
            runtime, total over int-like operands.
        funcs: Function table for validating the operand.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On ``+x`` or bad operands.
    """
    if isinstance(node.op, ast.Not):
        check_expr(node.operand, variables, funcs, scope)
        return
    if isinstance(node.op, ast.Invert):
        check_expr(node.operand, variables, funcs, scope)
        return
    if not isinstance(node.op, ast.USub):
        raise _unsupported(f"unary operator {type(node.op).__name__}")
    operand = node.operand
    if (
        isinstance(operand, ast.Constant)
        and isinstance(operand.value, int)
        and not isinstance(operand.value, bool)
        and operand.value == ABS_LITERAL_MAX
    ):
        return
    check_expr(operand, variables, funcs, scope)


def _check_boolop(node: ast.BoolOp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an ``and``/``or`` chain of two or more operands.

    Every operand may be any supported expression; the chain
    short-circuits left to right at runtime, returning the deciding
    operand itself (not a bool), like CPython.

    Args:
        node: The ``BoolOp`` node with its operator and operands.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On non-``and``/``or`` operators or short chains.
    """
    if not isinstance(node.op, (ast.And, ast.Or)):
        raise _unsupported(f"boolean operator {type(node.op).__name__}")
    if len(node.values) < 2:
        raise _unsupported("boolean operator arity (two or more operands)")
    for value in node.values:
        check_expr(value, variables, funcs, scope)


def _check_compare(node: ast.Compare, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a comparison (exactly one operator).

    Ordering, equality, identity (``is``/``is not``, a pointer compare),
    and membership (``in``/``not in`` over lists, tuples, strings, dicts,
    and ranges) are admitted.

    Args:
        node: The ``Compare`` node; chained comparisons are rejected
            because each leg would need its own branch-free lowering.
        funcs: Function table for validating the operands.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On chained comparisons or other operators.
    """
    if len(node.ops) != 1 or len(node.comparators) != 1:
        raise _unsupported("chained comparison")
    if not isinstance(
        node.ops[0], (ast.Lt, ast.LtE, ast.Eq, ast.NotEq, ast.Gt, ast.GtE, ast.Is, ast.IsNot, ast.In, ast.NotIn)
    ):
        raise _unsupported(f"comparison {type(node.ops[0]).__name__}")
    check_expr(node.left, variables, funcs, scope)
    check_expr(node.comparators[0], variables, funcs, scope)


def _check_index(node: ast.expr, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None, allow_slice: bool = False) -> None:
    """Validate a subscript index expression.

    Args:
        node: The index expression. Any supported integer expression is
            admitted, including negative ones; negativity adjusts by the
            length at runtime (``idx += len``) and aborts ``IndexError``
            only if still out of range. Slices admit optional bounds and
            an optional step on loads (``a[lo:hi:step]`` with any part
            omitted, including negative strides like ``a[::-1]``).
        variables: Module-level assigned names for top-level reads.
        funcs: Function table for validating the index expression.
        scope: Enclosing function slots, or None at module top level.
        allow_slice: Whether ``a:b`` slices are admitted (loads only;
            stores and multi-indices never allow them).

    Raises:
        FrontendError: On slices (loads only), or
            multi-dimensional indices.
    """
    if isinstance(node, ast.Slice):
        if not allow_slice:
            raise _unsupported("slices")
        if node.lower is not None:
            check_expr(node.lower, variables, funcs, scope)
        if node.upper is not None:
            check_expr(node.upper, variables, funcs, scope)
        if node.step is not None:
            check_expr(node.step, variables, funcs, scope)
        return
    if isinstance(node, ast.Tuple):
        # A comma-separated subscript is a tuple key (``d[1, 2]`` means
        # ``d[(1, 2)]``, like CPython); non-dict containers abort
        # TypeError at runtime when the helper checks the key type.
        check_expr(node, variables, funcs, scope)
        return
    check_expr(node, variables, funcs, scope)


def _check_subscript_load(node: ast.Subscript, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a subscript read (``a[i]``).

    Args:
        node: The ``Subscript`` node, which must be in ``Load`` context.
        funcs: Function table for validating base and index.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On store-context subscripts outside assignment
            targets, or on bad base/index expressions.
    """
    if not isinstance(node.ctx, ast.Load):
        raise _unsupported("subscript store outside assignment")
    check_expr(node.value, variables, funcs, scope)
    _check_index(node.slice, variables, funcs, scope, allow_slice=True)


def _check_call(node: ast.Call, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a call to print/len/range/read_file/write_file/append_file/argv/exit, everyday builtins, methods, or a user function.

    Arity is checked at runtime (the callee compares the passed count
    and aborts ``TypeError``), so this only validates that every
    argument is a supported expression. Method calls accept any
    receiver type here; a method on the wrong kind of object aborts
    ``TypeError`` at runtime, like calling ``"s".append`` would.
    Set operators ``|``/``&``/``^`` never reach this check: they parse
    as ``BinOp`` with ``BitOr``/``BitAnd``/``BitXor``, which
    ``_check_binop`` admits and the runtime dispatches (non-set operands
    abort ``TypeError``, like CPython). Set difference reuses ``-``,
    which ``_check_binop`` already admits and the runtime dispatches.
    User-function calls admit keyword arguments (``f(a=1)``), ``*``
    unpacking of any iterable, and ``**`` unpacking of a dict; builtins
    and methods stay positional-only.

    Args:
        node: The ``Call`` node; keywords and stars only on user functions.
        funcs: Function table; a bare-name call must resolve here or to
            a builtin.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On unknown functions or keywords.
    """
    func = node.func
    if isinstance(func, ast.Name) and func.id in funcs:
        for argument in node.args:
            if isinstance(argument, ast.Starred):
                check_expr(argument.value, variables, funcs, scope)
            else:
                check_expr(argument, variables, funcs, scope)
        for keyword in node.keywords:
            check_expr(keyword.value, variables, funcs, scope)
        return
    if node.keywords:
        raise _unsupported("keyword arguments")
    for argument in node.args:
        if isinstance(argument, ast.Starred):
            raise _unsupported("starred call arguments")
    if isinstance(func, ast.Name) and func.id == "print":
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "len":
        if len(node.args) != 1:
            raise _unsupported("len arity (exactly one argument)")
        check_expr(node.args[0], variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "range":
        if not 1 <= len(node.args) <= 3:
            raise _unsupported("range arity (one to three arguments)")
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "read_file":
        if len(node.args) != 1:
            raise _unsupported("read_file arity (exactly one argument)")
        check_expr(node.args[0], variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "write_file":
        if len(node.args) != 2:
            raise _unsupported("write_file arity (exactly two arguments)")
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "append_file":
        if len(node.args) != 2:
            raise _unsupported("append_file arity (exactly two arguments)")
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id == "argv":
        if node.args:
            raise _unsupported("argv arity (no arguments)")
        return
    if isinstance(func, ast.Name) and func.id == "exit":
        if len(node.args) > 1:
            raise _unsupported("exit arity (at most one argument)")
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Name) and func.id in BUILTIN_ARITIES:
        low, high = BUILTIN_ARITIES[func.id]
        if not low <= len(node.args) <= high:
            if low == high:
                wanted = f"exactly {low} argument{'s' if low != 1 else ''}"
            else:
                wanted = f"{low} to {high} arguments"
            raise _unsupported(f"{func.id} arity ({wanted})")
        for argument in node.args:
            check_expr(argument, variables, funcs, scope)
        return
    if isinstance(func, ast.Attribute):
        _check_method_call(node, func, variables, funcs, scope)
        return
    if isinstance(func, ast.Name):
        raise _unsupported(f"call {func.id}")
    raise _unsupported(f"call {type(func).__name__}")


# Everyday builtins with their admitted positional-argument counts, as
# (minimum, maximum) pairs. sorted/min/max/abs/reversed take exactly one
# iterable; sum/enumerate take an optional second (start); zip takes
# exactly two iterables (multi-arg min/max, sorted key/reverse, zip 0/1/3+
# and enumerate/reversed extra args are refused, documented). ``set``
# takes no argument (empty set) or one iterable, like CPython.
BUILTIN_ARITIES: dict[str, tuple[int, int]] = {
    "set": (0, 1),
    "sorted": (1, 1),
    "min": (1, 1),
    "max": (1, 1),
    "sum": (1, 2),
    "abs": (1, 1),
    "enumerate": (1, 2),
    "zip": (2, 2),
    "reversed": (1, 1),
}


# Method names with their admitted positional-argument counts, as
# (minimum, maximum) pairs. Receivers are untyped here (any object may
# carry any method name); the runtime aborts ``TypeError`` on a wrong
# receiver, matching the existing ``append`` behavior. Set ``pop`` takes
# no arguments while list/dict ``pop`` takes up to two: the frontend
# admits the union (0-2) and the runtime aborts a set pop with arguments,
# like CPython. ``update`` covers both dicts (one dict arg) and sets (one
# iterable arg); the runtime dispatches on the receiver tag. The set
# query/builders below all take exactly one iterable-or-set argument.
# ``clear``/``copy`` take none; ``isdisjoint`` and the in-place updates
# (``difference_update``/``intersection_update``/
# ``symmetric_difference_update``) each take one iterable, like CPython
# (CPython's multi-arg update forms stay refused: exactly one argument).
METHOD_ARITIES: dict[str, tuple[int, int]] = {
    "append": (1, 1),
    "extend": (1, 1),
    "pop": (0, 2),
    "remove": (1, 1),
    "add": (1, 1),
    "discard": (1, 1),
    "intersection": (1, 1),
    "union": (1, 1),
    "difference": (1, 1),
    "symmetric_difference": (1, 1),
    "issubset": (1, 1),
    "issuperset": (1, 1),
    "clear": (0, 0),
    "copy": (0, 0),
    "isdisjoint": (1, 1),
    "difference_update": (1, 1),
    "intersection_update": (1, 1),
    "symmetric_difference_update": (1, 1),
    "split": (0, 1),
    "join": (1, 1),
    "find": (1, 3),
    "replace": (2, 3),
    "strip": (0, 1),
    "lstrip": (0, 1),
    "rstrip": (0, 1),
    "upper": (0, 0),
    "lower": (0, 0),
    "startswith": (1, 1),
    "endswith": (1, 1),
    "splitlines": (0, 0),
    "count": (1, 1),
    "get": (1, 2),
    "keys": (0, 0),
    "values": (0, 0),
    "items": (0, 0),
    "update": (1, 1),
    "setdefault": (1, 2),
}


def _check_method_call(
    node: ast.Call,
    func: ast.Attribute,
    variables: list[str],
    funcs: dict[str, list[str]],
    scope: list[str] | None,
) -> None:
    """Validate one method call (receiver plus positional arguments).

    Args:
        node: The ``Call`` node; keyword arguments are never admitted.
        func: The ``Attribute`` callee holding the method name.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating receiver and arguments.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On unknown method names or wrong argument counts.
    """
    arity = METHOD_ARITIES.get(func.attr)
    if arity is None:
        raise _unsupported(f"method {func.attr}")
    low, high = arity
    if not low <= len(node.args) <= high:
        if low == high:
            wanted = f"exactly {low} argument{'s' if low != 1 else ''}"
        else:
            wanted = f"{low} to {high} arguments"
        raise _unsupported(f"{func.attr} arity ({wanted})")
    check_expr(func.value, variables, funcs, scope)
    for argument in node.args:
        check_expr(argument, variables, funcs, scope)


def _check_comp_generators(
    generators: list[ast.comprehension],
    variables: list[str],
    funcs: dict[str, list[str]],
    scope: list[str] | None,
) -> None:
    """Validate the ``for``/``if`` clauses of a comprehension, in order.

    Each generator is checked before its target is bound, so the first
    iterable cannot read the first target while every later iterable
    and filter may read every earlier target (``[y for x in a for y in
    x]``). Targets are flat (a plain ``Name`` or a flat tuple of
    ``Name`` nodes, like the ``for`` target) and share the enclosing
    scope: each one is remembered in ``variables`` exactly like a loop
    target, leaking afterwards unlike CPython's isolated comprehension
    scope. Nested comprehensions inside any iterable, filter, or element
    expression are admitted: they validate recursively through
    :func:`check_expr`.

    Args:
        generators: The comprehension's ``for`` clauses, at least one.
        variables: Ordered accumulator of variable names; extended with
            each generator target in order.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On an empty clause list, an async generator, or
            a non-flat target.
    """
    if not generators:
        raise _unsupported("comprehension without for (at least one for clause)")
    for gen in generators:
        if gen.is_async:
            raise _unsupported("async comprehension")
        check_expr(gen.iter, variables, funcs, scope)
        _check_comp_target(gen.target, variables)
        for cond in gen.ifs:
            check_expr(cond, variables, funcs, scope)


def _check_listcomp(node: ast.ListComp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a list comprehension with ``for`` clauses plus ``if`` filters.

    Every generator desugars to one nested ``for`` loop in codegen, with
    each ``if`` filtering its own level; the element appends only when
    every filter passes. Targets share the enclosing scope (they leak,
    like ``for`` targets), unlike CPython.

    Args:
        node: The ``ListComp`` node with elt and one or more generators.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On async loops or bad targets.
    """
    _check_comp_generators(node.generators, variables, funcs, scope)
    check_expr(node.elt, variables, funcs, scope)


def _check_dictcomp(node: ast.DictComp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a dict comprehension with ``for`` clauses plus ``if`` filters.

    The generators desugar to nested ``for`` loops plus setitem in
    codegen, under the same multi-``for``, nesting, and shared-scope
    rules as list comprehensions.

    Args:
        node: The ``DictComp`` node with key, value, and generators.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On async loops or bad targets.
    """
    _check_comp_generators(node.generators, variables, funcs, scope)
    check_expr(node.key, variables, funcs, scope)
    check_expr(node.value, variables, funcs, scope)


def _check_setcomp(node: ast.SetComp, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a set comprehension with ``for`` clauses plus ``if`` filters.

    The generators desugar to nested ``for`` loops plus ``set_add`` in
    codegen, under the same multi-``for``, nesting, and shared-scope
    rules as list comprehensions. Any hashable element is admitted at
    runtime (unhashable ones abort ``TypeError``, like a set display);
    ``str`` members are legal but order-observable output over them
    (printing or iterating the result) is excluded from the corpus and
    the fuzzer, because CPython randomizes string hashes per run and
    disagrees with itself there — the same rule set displays follow.

    Args:
        node: The ``SetComp`` node with elt and one or more generators.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On async loops or bad targets.
    """
    _check_comp_generators(node.generators, variables, funcs, scope)
    check_expr(node.elt, variables, funcs, scope)


def _check_comp_target(target: ast.expr, variables: list[str]) -> list[str]:
    """Validate a comprehension target, returning its bound names.

    Args:
        target: The ``for`` target; a plain ``Name`` or a flat tuple of
            plain ``Name`` nodes, like the ``for`` statement target.
        variables: Ordered accumulator of variable names; extended with
            any new target names.

    Returns:
        The target names in order.

    Raises:
        FrontendError: On non-name or nested targets.
    """
    if isinstance(target, ast.Name) and isinstance(target.ctx, ast.Store):
        _remember(variables, target.id)
        return [target.id]
    if isinstance(target, ast.Tuple) and isinstance(target.ctx, ast.Store):
        names = _check_unpack_target(target)
        for name in names:
            _remember(variables, name)
        return names
    raise _unsupported("comprehension target (plain name or tuple of names only)")


def _check_joinedstr(node: ast.JoinedStr, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an ``f"..."`` string with plain ``{expr}`` interpolation.

    Literal chunks must be ASCII-only, like all string literals.
    Placeholders admit no conversion (``!r``/``!s``/``!a``) and no format
    spec (``:.2f``); both are refused. The inner expression may be any
    supported expression; at runtime only int/str/bool/None spell to a
    string (other types abort ``TypeError``, a documented divergence
    from CPython ``str()``).

    Args:
        node: The ``JoinedStr`` node with literal and placeholder parts.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On conversions, format specs, or bad parts.
    """
    for part in node.values:
        if isinstance(part, ast.Constant) and isinstance(part.value, str):
            _check_constant(part)
        elif isinstance(part, ast.FormattedValue):
            if part.conversion != -1:
                raise _unsupported("f-string conversion (no !r/!s/!a)")
            if part.format_spec is not None:
                raise _unsupported("f-string format spec (no :...)")
            check_expr(part.value, variables, funcs, scope)
        else:
            raise _unsupported(f"f-string part {type(part).__name__}")


def _check_delete(node: ast.Delete, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate ``del d[k]`` / ``del a[i]`` (single index only).

    The base is read like any other load (no slot is created), so
    deleting from a never-assigned name is refused as a use-before-
    assignment, matching a load. Slice deletion is refused; negative
    indices abort ``IndexError`` at runtime, like loads.

    Args:
        node: The ``Delete`` node; must hold exactly one subscript.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating base and index.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On multiple targets, non-subscript targets,
            slices, or non-name bases.
    """
    if len(node.targets) != 1:
        raise _unsupported("multiple delete targets")
    target = node.targets[0]
    if not isinstance(target, ast.Subscript):
        raise _unsupported("del target (only del d[k] / del a[i] supported)")
    if isinstance(target.slice, ast.Slice):
        raise _unsupported("del slice (single index only)")
    if isinstance(target.slice, ast.Tuple):
        raise _unsupported("multiple indices")
    if not isinstance(target.value, ast.Name):
        raise _unsupported("del target on non-name")
    check_expr(target.value, variables, funcs, scope)
    check_expr(target.slice, variables, funcs, scope)


def _register_def(node: ast.FunctionDef | ast.AsyncFunctionDef, funcs: dict[str, list[str]]) -> None:
    """Register one top-level function signature without its body.

    Registration runs as a first pass over the module so that mutual
    recursion and forward references resolve while bodies validate.
    Flexible signatures are admitted: positional defaults, ``*args``
    (or a bare ``*`` separating keyword-only params), keyword-only
    params with or without defaults, and ``**kwargs``.

    Args:
        node: The ``def`` node with a flexible (but unannotated) signature.
        funcs: Function table, extended with name plus a slot list
            holding the parameter names in binding order (positionals,
            then ``*args`` when named, then keyword-only, then
            ``**kwargs`` when named; bodies append locals later).

    Raises:
        FrontendError: On async defs, decorators, positional-only params,
            or duplicate definitions. Parameter and return annotations
            are parsed and ignored (never evaluated).
    """
    if isinstance(node, ast.AsyncFunctionDef):
        raise _unsupported("async def")
    if node.decorator_list:
        raise _unsupported("decorated def")
    if node.args.posonlyargs:
        raise _unsupported("positional-only def arguments")
    seen: set[str] = set()
    for arg in list(node.args.args) + list(node.args.kwonlyargs):
        if arg.arg in seen:
            raise _unsupported(f"duplicate argument {arg.arg!r}")
        seen.add(arg.arg)
    if node.args.vararg is not None:
        if node.args.vararg.arg in seen:
            raise _unsupported(f"duplicate argument {node.args.vararg.arg!r}")
        seen.add(node.args.vararg.arg)
    if node.args.kwarg is not None:
        if node.args.kwarg.arg in seen:
            raise _unsupported(f"duplicate argument {node.args.kwarg.arg!r}")
        seen.add(node.args.kwarg.arg)
    if node.name in funcs:
        raise _unsupported(f"duplicate def {node.name}")
    if node.name in ("print", "len", "range", "read_file", "write_file", "append_file", "argv", "exit", "sorted", "min", "max", "sum", "abs", "enumerate", "zip", "reversed"):
        raise _unsupported(f"def {node.name} (builtin name)")
    slots: list[str] = [arg.arg for arg in node.args.args]
    if node.args.vararg is not None:
        slots.append(node.args.vararg.arg)
    slots.extend(arg.arg for arg in node.args.kwonlyargs)
    if node.args.kwarg is not None:
        slots.append(node.args.kwarg.arg)
    funcs[node.name] = slots


def _check_def(node: ast.FunctionDef | ast.AsyncFunctionDef, funcs: dict[str, list[str]], variables: list[str], scope: list[str] | None) -> None:
    """Validate one top-level function body plus its default expressions.

    Default values run at ``def`` execution time in the defining scope
    (like CPython), so they validate against the outer variables, not
    the function slots; the body validates against the slots.

    Args:
        node: The ``def`` node, already registered by ``_register_def``.
        funcs: Function table; the body's assignments append locals to
            this function's slot list.
        variables: Outer accumulator for reads inside defaults.
        scope: Outer scope for reads inside defaults (None at top level).

    Raises:
        FrontendError: On nested defs; inner statements are validated
            with the function's own scope (params plus assigned names).
    """
    assert isinstance(node, ast.FunctionDef)
    for default in list(node.args.defaults) + [d for d in node.args.kw_defaults if d is not None]:
        check_expr(default, variables, funcs, scope)
    global _in_handler_depth
    saved = _in_handler_depth
    _in_handler_depth = 0
    try:
        slots = funcs[node.name]
        for stmt in node.body:
            if isinstance(stmt, (ast.FunctionDef, ast.AsyncFunctionDef)):
                raise _unsupported("nested def (define functions at top level only)")
            check_statement(stmt, slots, funcs, slots)
    finally:
        _in_handler_depth = saved


def _check_for(node: ast.For | ast.AsyncFor, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a ``for x in ...`` loop over a list, tuple, str, dict, or range.

    The target is a plain name (rebound every iteration) or a flat
    tuple of plain names unpacked from each element (``for k, v in
    pairs:``); an element of the wrong arity aborts ``ValueError`` at
    runtime, like CPython. The iterable may be any supported expression;
    un-iterables abort ``TypeError`` at runtime, like CPython. ``for``-``else``
    is refused, like ``while``-``else``: it runs only when the loop
    exhausts, which needs completion tracking the MVP does not have.

    Args:
        node: The ``For`` node with target, iterable, and body.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On non-name targets, ``else`` clauses, async loops.
    """
    if isinstance(node, ast.AsyncFor):
        raise _unsupported("async for")
    if node.orelse:
        raise _unsupported("for-else clause")
    target = node.target
    if isinstance(target, ast.Name) and isinstance(target.ctx, ast.Store):
        check_expr(node.iter, variables, funcs, scope)
        _remember(variables, target.id)
    elif isinstance(target, ast.Tuple) and isinstance(target.ctx, ast.Store):
        names = _check_unpack_target(target)
        check_expr(node.iter, variables, funcs, scope)
        for name in names:
            _remember(variables, name)
    else:
        raise _unsupported("for target (plain name or tuple of names only)")
    for stmt in node.body:
        check_statement(stmt, variables, funcs, scope)


def _check_return(node: ast.Return, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a ``return`` statement.

    Args:
        node: The ``Return`` node; the value may be absent (``None``).
        variables: Module-level assigned names for top-level reads.
        funcs: Function table for validating the returned expression.
        scope: The function's slot list; None means module top level,
            where returning is refused.

    Raises:
        FrontendError: On ``return`` outside a function.
    """
    if scope is None:
        raise _unsupported("return outside function")
    if node.value is not None:
        check_expr(node.value, variables, funcs, scope)


# Exception kinds the runtime can unwind, mirroring CPython names. Zero
# means catch-all (bare ``except:`` or ``except Exception:``); 1..10 are
# the ``exc_check`` kind ids in runtime.s, in the same order.
EXC_KINDS: dict[str, int] = {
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
}

# Lexical except-handler nesting depth for bare-``raise`` validation.
# Incremented around each ``except`` body so a bare ``raise`` is admitted
# only when lexically inside a handler (re-raising that handler's kind);
# function bodies reset it to zero because a ``def`` is a lexical
# boundary (a bare raise there cannot name its handler at compile time).
_in_handler_depth = 0


def _check_try(node: ast.Try, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate a ``try``/``except``/``finally`` block without ``else``.

    Each handler catches one named kind, a tuple of named kinds (an
    empty tuple never matches, like CPython), or everything for a bare
    ``except:`` or ``except Exception:``; ``as`` bindings are refused
    because the runtime carries only a kind id, never an object. Bodies
    may use every supported statement, including nested ``try``. A
    ``finally`` body runs on normal completion and on every unwind path
    (then the exception continues), and after each handler body.

    Args:
        node: The ``Try`` node with body, handler list, and optional
            finally body. At least one handler or a finally body is
            required.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating nested expressions.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On ``else``, on ``as`` bindings, on handler kinds
            outside the supported set (a tuple element that is not a
            supported Name names it), or on a bare ``try`` with neither
            ``except`` nor ``finally``.
    """
    global _in_handler_depth
    if node.orelse:
        raise _unsupported("try-else clause")
    if not node.handlers and not node.finalbody:
        raise _unsupported("try without except or finally")
    for handler in node.handlers:
        if handler.name is not None:
            raise _unsupported("except-as binding (plain except only)")
        if handler.type is None:
            pass
        elif isinstance(handler.type, ast.Name) and handler.type.id in EXC_KINDS:
            pass
        elif isinstance(handler.type, ast.Tuple):
            for elt in handler.type.elts:
                if not (isinstance(elt, ast.Name) and elt.id in EXC_KINDS):
                    bad = elt.id if isinstance(elt, ast.Name) else ast.dump(elt)
                    raise _unsupported(f"except kind {bad!r} (tuple of supported Names only)")
        else:
            raise _unsupported("except kind (one supported Name, tuple of Names, or bare)")
    for stmt in node.body:
        check_statement(stmt, variables, funcs, scope)
    for handler in node.handlers:
        _in_handler_depth += 1
        try:
            for stmt in handler.body:
                check_statement(stmt, variables, funcs, scope)
        finally:
            _in_handler_depth -= 1
    for stmt in node.finalbody:
        check_statement(stmt, variables, funcs, scope)


def _check_raise(node: ast.Raise, variables: list[str], funcs: dict[str, list[str]], scope: list[str] | None) -> None:
    """Validate an explicit ``raise`` of a supported exception kind.

    ``raise <Kind>`` and ``raise <Kind>(...)`` both unwind with that
    kind; constructor arguments are validated but ignored at runtime,
    because the judge only compares the kind word. A bare ``raise`` is
    admitted only lexically inside an ``except`` body, where it
    re-raises that handler's kind; outside any handler it is refused
    (CPython would raise ``RuntimeError`` at runtime, but refusing at
    compile time matches the existing refusal style and names the
    feature). ``raise ... from ...`` is refused.

    Args:
        node: The ``Raise`` node with the raised expression.
        variables: Ordered accumulator of variable names.
        funcs: Function table for validating constructor arguments.
        scope: Enclosing function slots, or None at module top level.

    Raises:
        FrontendError: On causes, on unsupported kinds, or on a bare
            raise outside an ``except`` handler.
    """
    if node.exc is None:
        if _in_handler_depth > 0:
            return
        raise _unsupported("bare raise outside except handler (only re-raise inside except allowed)")
    if node.cause is not None:
        raise _unsupported("raise-from cause (plain raise only)")
    exc = node.exc
    if isinstance(exc, ast.Name):
        if exc.id not in EXC_KINDS or EXC_KINDS[exc.id] == 0:
            raise _unsupported(f"raise kind {exc.id!r} (one supported error kind)")
        return
    if isinstance(exc, ast.Call) and isinstance(exc.func, ast.Name):
        if exc.func.id not in EXC_KINDS or EXC_KINDS[exc.func.id] == 0:
            raise _unsupported(f"raise kind {exc.func.id!r} (one supported error kind)")
        if exc.keywords:
            raise _unsupported("raise keyword arguments")
        for argument in exc.args:
            check_expr(argument, variables, funcs, scope)
        return
    raise _unsupported("raise expression (Kind or Kind(... ) only)")

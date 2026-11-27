"""Subset validation for straight-line MVP programs.

Parses a source file with :mod:`ast` and rejects anything outside the
MVP subset with ``aython: unsupported: <feature>``. On success returns
the variable names in order of first appearance for frame layout.

Supported statements: ``Assign`` (``Name`` or ``a[i]`` target, single
target only), ``AugAssign`` (``+=``/``-=``/``*=`` on a ``Name``),
``If``/``elif``/``else`` with any supported test expression,
``while`` loops (no ``else`` clause), and ``Expr`` holding a ``Call``. Supported expressions: int/bool/None
constants, ``List``, ``BinOp`` (``+ - * // %``), ``UnaryOp`` (``-``,
``not``), single-operator comparisons, ``Subscript`` loads (no slices),
``Name`` loads, and calls to ``print``/``len``/``*.append``.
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


def compile_source(source: str, filename: str) -> tuple[ast.Module, list[str]]:
    """Parse and validate source, collecting frame variables.

    Args:
        source: Full text of the candidate program.
        filename: Name used in syntax-error messages only.

    Returns:
        The validated tree and variable names in first-appearance order.

    Raises:
        FrontendError: On syntax errors or subset violations.
    """
    tree = parse_source(source, filename)
    variables = check_program(tree)
    return tree, variables


def check_program(tree: ast.Module) -> list[str]:
    """Validate every statement and collect assigned names.

    Args:
        tree: Parsed module, already known to be an ``ast.Module``.

    Returns:
        Variable names in order of first appearance. Names used only
        as a subscript-store base (``a[i] = v``) also get slots.

    Raises:
        FrontendError: If any statement or expression is unsupported.
    """
    variables: list[str] = []
    for node in tree.body:
        check_statement(node, variables)
    return variables


def check_statement(node: ast.stmt, variables: list[str]) -> None:
    """Validate one statement, recording any newly defined name.

    Args:
        node: The statement node to validate.
        variables: Ordered accumulator of variable names; extended in
            place with names first defined by this statement.

    Raises:
        FrontendError: If the statement form is outside the subset.
    """
    if isinstance(node, ast.Assign):
        _check_assign(node, variables)
    elif isinstance(node, ast.AugAssign):
        _check_augassign(node, variables)
    elif isinstance(node, ast.Expr):
        _check_expr_statement(node)
    elif isinstance(node, ast.If):
        _check_if(node, variables)
    elif isinstance(node, ast.While):
        _check_while(node, variables)
    elif isinstance(node, (ast.For, ast.AsyncFor)):
        raise _unsupported("for statement")
    elif isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
        raise _unsupported("def statement")
    elif isinstance(node, ast.Return):
        raise _unsupported("return statement")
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


def _check_assign(node: ast.Assign, variables: list[str]) -> None:
    """Validate a plain assignment statement.

    Args:
        node: The ``Assign`` node; must have exactly one target.
        variables: Ordered accumulator of variable names.

    Raises:
        FrontendError: On multiple targets or unsupported target kinds.
    """
    if len(node.targets) != 1:
        raise _unsupported("multiple assignment targets")
    target = node.targets[0]
    if isinstance(target, ast.Name) and isinstance(target.ctx, ast.Store):
        _remember(variables, target.id)
    elif isinstance(target, ast.Subscript) and isinstance(target.ctx, ast.Store):
        _check_subscript_store_target(target, variables)
    else:
        raise _unsupported(f"assignment target {type(target).__name__}")
    check_expr(node.value)


def _check_subscript_store_target(node: ast.Subscript, variables: list[str]) -> None:
    """Validate the ``a[i]`` target of a subscript store.

    Args:
        node: The ``Subscript`` node in ``Store`` context.
        variables: Ordered accumulator; the base name gets a slot even
            if never otherwise assigned.

    Raises:
        FrontendError: On slices, multi-indices, or non-name bases.
    """
    _check_index(node.slice)
    base = node.value
    if not isinstance(base, ast.Name):
        raise _unsupported("subscript store on non-name")
    _remember(variables, base.id)


def _check_if(node: ast.If, variables: list[str]) -> None:
    """Validate an ``if``/``elif``/``else`` statement.

    The test is any supported expression; truthiness is decided by the
    generated code (single ``not`` plus a False-identity compare), so no
    branch needs the test to be a comparison. ``elif`` arrives as a
    nested ``If`` in ``orelse`` and is handled by recursion.

    Args:
        node: The ``If`` node with test, body, and orelse branches.
        variables: Ordered accumulator of variable names.

    Raises:
        FrontendError: Never for the ``If`` shape itself; inner
            statements and the test are validated recursively.
    """
    check_expr(node.test)
    for stmt in node.body:
        check_statement(stmt, variables)
    for stmt in node.orelse:
        check_statement(stmt, variables)


def _check_while(node: ast.While, variables: list[str]) -> None:
    """Validate a ``while`` loop with any supported test expression.

    Truthiness is decided by the generated code, exactly like ``if``.
    The ``while``-``else`` clause is refused: it runs only when the loop
    exits normally, which needs completion tracking the MVP does not
    have yet.

    Args:
        node: The ``While`` node with test and body.
        variables: Ordered accumulator of variable names.

    Raises:
        FrontendError: On a non-empty ``else`` clause; inner statements
            and the test are validated recursively.
    """
    if node.orelse:
        raise _unsupported("while-else clause")
    check_expr(node.test)
    for stmt in node.body:
        check_statement(stmt, variables)


def _check_augassign(node: ast.AugAssign, variables: list[str]) -> None:
    """Validate an augmented assignment (``+=``/``-=``/``*=``).
        node: The ``AugAssign`` node; target must be a ``Name``.
        variables: Ordered accumulator of variable names.

    Raises:
        FrontendError: On other operators or non-name targets.
    """
    if not isinstance(node.op, (ast.Add, ast.Sub, ast.Mult)):
        raise _unsupported(f"augmented assignment {type(node.op).__name__}")
    if not isinstance(node.target, ast.Name):
        raise _unsupported("augmented assignment to non-name")
    _remember(variables, node.target.id)
    check_expr(node.value)


def _check_expr_statement(node: ast.Expr) -> None:
    """Validate a bare-expression statement (calls only).

    Args:
        node: The ``Expr`` statement node.

    Raises:
        FrontendError: If the expression is not a call.
    """
    if not isinstance(node.value, ast.Call):
        raise _unsupported("bare expression (only calls allowed)")
    check_expr(node.value)


def check_expr(node: ast.expr) -> None:
    """Recursively validate one expression node.

    Args:
        node: The expression to validate.

    Raises:
        FrontendError: If the expression uses anything unsupported.
    """
    if isinstance(node, ast.Constant):
        _check_constant(node)
    elif isinstance(node, ast.Name):
        _check_name_load(node)
    elif isinstance(node, ast.List):
        for element in node.elts:
            check_expr(element)
    elif isinstance(node, ast.BinOp):
        _check_binop(node)
    elif isinstance(node, ast.UnaryOp):
        _check_unaryop(node)
    elif isinstance(node, ast.Compare):
        _check_compare(node)
    elif isinstance(node, ast.Subscript):
        _check_subscript_load(node)
    elif isinstance(node, ast.Call):
        _check_call(node)
    elif isinstance(node, ast.BoolOp):
        raise _unsupported("and/or (BoolOp)")
    elif isinstance(node, (ast.Dict, ast.DictComp)):
        raise _unsupported("dict literal")
    elif isinstance(node, ast.Set):
        raise _unsupported("set literal")
    elif isinstance(node, ast.Tuple):
        raise _unsupported("tuple literal")
    elif isinstance(node, ast.Starred):
        raise _unsupported("starred expression")
    elif isinstance(node, ast.IfExp):
        raise _unsupported("if expression")
    elif isinstance(node, (ast.ListComp, ast.GeneratorExp, ast.SetComp)):
        raise _unsupported("comprehension")
    elif isinstance(node, ast.Attribute):
        raise _unsupported("attribute access (only a.append(v) calls allowed)")
    elif isinstance(node, ast.NamedExpr):
        raise _unsupported("walrus assignment")
    else:
        raise _unsupported(f"expression {type(node).__name__}")


def _check_constant(node: ast.Constant) -> None:
    """Validate a literal constant.

    Args:
        node: The ``Constant`` node; only int/bool/None are admitted,
            and ints must fit the boxed i64 model.

    Raises:
        FrontendError: On str/float/bytes literals or out-of-range ints.
    """
    value = node.value
    if value is None or isinstance(value, bool):
        return
    if isinstance(value, int):
        if not INT64_MIN <= value <= INT64_MAX:
            raise _unsupported("int literal out of range (no bigint in MVP)")
        return
    if isinstance(value, str):
        raise _unsupported("str literal")
    if isinstance(value, float):
        raise _unsupported("float literal")
    raise _unsupported(f"literal {type(value).__name__}")


def _check_name_load(node: ast.Name) -> None:
    """Validate a variable read.

    Args:
        node: The ``Name`` node, which must be in ``Load`` context.

    Raises:
        FrontendError: On ``Store``/``Del`` contexts leaking into
            expression position.
    """
    if not isinstance(node.ctx, ast.Load):
        raise _unsupported(f"name context {type(node.ctx).__name__}")


def _check_binop(node: ast.BinOp) -> None:
    """Validate a binary operation (``+ - * // %`` only).

    Args:
        node: The ``BinOp`` node whose operands are checked recursively.

    Raises:
        FrontendError: On division, power, bitwise, or other operators.
    """
    if not isinstance(node.op, (ast.Add, ast.Sub, ast.Mult, ast.FloorDiv, ast.Mod)):
        raise _unsupported(f"binary operator {type(node.op).__name__}")
    check_expr(node.left)
    check_expr(node.right)


def _check_unaryop(node: ast.UnaryOp) -> None:
    """Validate a unary operation (``-x`` and ``not x`` only).

    Args:
        node: The ``UnaryOp`` node. A literal ``-(2**63)`` spelling
            ``INT64_MIN`` is admitted even though the bare magnitude
            overflows ``INT64_MAX``.

    Raises:
        FrontendError: On ``+x``/``~x`` or bad operands.
    """
    if isinstance(node.op, ast.Not):
        check_expr(node.operand)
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
    check_expr(operand)


def _check_compare(node: ast.Compare) -> None:
    """Validate a comparison (exactly one operator).

    Args:
        node: The ``Compare`` node; chained comparisons are rejected
            because each leg would need its own branch-free lowering.

    Raises:
        FrontendError: On chained comparisons or ``is``/``in`` tests.
    """
    if len(node.ops) != 1 or len(node.comparators) != 1:
        raise _unsupported("chained comparison")
    if not isinstance(
        node.ops[0], (ast.Lt, ast.LtE, ast.Eq, ast.NotEq, ast.Gt, ast.GtE)
    ):
        raise _unsupported(f"comparison {type(node.ops[0]).__name__}")
    check_expr(node.left)
    check_expr(node.comparators[0])


def _check_index(node: ast.expr) -> None:
    """Validate a subscript index expression.

    Args:
        node: The index expression. Any supported integer expression is
            admitted, including negative ones; negativity aborts at
            runtime with ``IndexError`` instead of being refused here.

    Raises:
        FrontendError: On slices or multi-dimensional indices.
    """
    if isinstance(node, ast.Slice):
        raise _unsupported("slices")
    if isinstance(node, ast.Tuple):
        raise _unsupported("multiple indices")
    check_expr(node)


def _check_subscript_load(node: ast.Subscript) -> None:
    """Validate a subscript read (``a[i]``).

    Args:
        node: The ``Subscript`` node, which must be in ``Load`` context.

    Raises:
        FrontendError: On store-context subscripts outside assignment
            targets, or on bad base/index expressions.
    """
    if not isinstance(node.ctx, ast.Load):
        raise _unsupported("subscript store outside assignment")
    check_expr(node.value)
    _check_index(node.slice)


def _check_call(node: ast.Call) -> None:
    """Validate a call to ``print``/``len``/``*.append``.

    Args:
        node: The ``Call`` node; keyword arguments are never admitted.

    Raises:
        FrontendError: On unknown functions, bad arities, or keywords.
    """
    if node.keywords:
        raise _unsupported("keyword arguments")
    func = node.func
    if isinstance(func, ast.Name) and func.id == "print":
        for argument in node.args:
            check_expr(argument)
        return
    if isinstance(func, ast.Name) and func.id == "len":
        if len(node.args) != 1:
            raise _unsupported("len arity (exactly one argument)")
        check_expr(node.args[0])
        return
    if isinstance(func, ast.Attribute) and func.attr == "append":
        if len(node.args) != 1:
            raise _unsupported("append arity (exactly one argument)")
        check_expr(func.value)
        check_expr(node.args[0])
        return
    if isinstance(func, ast.Name):
        raise _unsupported(f"call {func.id}")
    if isinstance(func, ast.Attribute):
        raise _unsupported(f"method {func.attr}")
    raise _unsupported(f"call {type(func).__name__}")

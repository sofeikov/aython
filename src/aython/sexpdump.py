"""Reference tree printer for the self-hosted parser track (slice 3).

Parses a source file with :mod:`ast` and prints the canonical sexp the
``parser/parse.s`` tree printer must match byte-for-byte: one
s-expression per top-level statement, names and literals spelled out.
The assembly is the implementation under test; this module is the
oracle the ``sexp`` diff in CI compares it against. Any rule change
here must land in ``parse.s`` too, and vice versa.

The sexp is deliberately syntactic: it spells what is written, not
what the host frontend accepts. Semantic checks (unknown calls,
arity, use-before-assignment) stay in ``frontend.py``; both sides
accept that syntactic superset identically, so refusal-parity files
still diff clean. The one intentional over-refusal shared here is
``\\\\u``/``\\\\U``/``\\\\x``/``\\\\N`` escapes in string literals
(the tokenizer keeps contents verbatim, so the assembly cannot tell
whether they decode to ASCII; the reference refuses any literal whose
decoded value is non-ASCII).

Annotations are parsed and discarded: the canonical sexp has no
annotation nodes. A valued ``x: T = v`` spells ``(assign ...)``
exactly like ``x = v``, and ``def`` params/returns spell the bare
names, because the sexp spells the program's runtime behavior and
annotations never affect it. (CPython evaluates module-level and
``def``-time annotations, but the subset defines no annotation
semantics — ignoring them is leniency, not divergence.) A bare
``x: T`` binds nothing, so it spells no line at all; the assembly
printer skips it the same way, keeping both outputs line-aligned.
Only plain-``Name`` targets are admitted; annotated tuple, subscript,
and attribute targets are refused on both sides.

Sexp shapes (``_`` marks an omitted slice bound, ``*`` a bare
``except``)::

    (assign <target> <expr>)      target: (name x) | (index b i) | (tuple ...)
    (assign (name a) (name b) <expr>)   multi-target chain: two or more
        plain names sharing one value, bound left to right
    (augassign <op> (name x) <expr>)   op: one of + - * / // % & | ^ << >> **
    (expr <call>)
    (doc "<escaped>")             a bare str literal (docstring), skipped by codegen
    (pass)                        a bare pass statement (class bodies only in the frontend)
    (class <name> (block ...))    methods spell as plain (def ...) inside
        (class <name> (base <expr>) (block ...))   exactly one base
        (class <name> (bases <expr> ...) (block ...))   two or more bases:
            each a Name (``B``, ``object``) or a dotted chain (``m.B``
            spells as nested (attr ...)); absent/``()`` spells no base
            child, so every pre-multi-base sexp is byte-identical
    (if <test> (block ...) (block ...))
    (while <test> (block ...))
    (for <target> <iter> (block ...))
    (def <name> (<params>) (block ...))
        params: <id> | (default (name <id>) <expr>)
              | (vararg (name <id>)) | (star) | (kwonly (name <id>))
              | (kwdefault (name <id>) <expr>) | (kwarg (name <id>))
    (return)  (return <expr>)
    (del <base> <index>)
    (try (block ...) (handler <kind|*> (block ...)) ... [(else (block ...))])

    A tuple handler spells its kinds as a ``(tuple ...)`` of ``(name
    ...)`` leaves (``(tuple)`` when empty), mirroring expression tuples.
    The ``else`` arm appears last and only when the source has one;
    ``finally`` is still refused (``unsupported``), so the sexp never
    spells it.
    (raise <Kind>)  (raise <Kind> <args>)
    (import <alias> ...)         alias: (name <mod>) | (as <mod> <local>)
    (from <level> (<mod>) <alias> ...)   level: leading-dot count (0 for
        absolute imports); (<mod>) is (name <mod>), or (name ) when the
        module is absent (``from . import m``); alias: (name <f>) | (as <f> <local>)

    Absolute dotted modules (``import a.b``, ``from a.b import x``) spell
    with their dots (``(name a.b)``, ``(as a.b c)``); dotted parts after
    relative dots (``from .pkg.mod import x``) and star imports
    (``from m import *``) are refused on both sides with
    ``unsupported``; parenthesized name lists (``from m import (a, b)``)
    are refused on both sides with ``bad token``. The sexp spells the
    level of plain relative imports (``from .`` is 1, ``from ..`` is 2).

    (num <digits>)  (float <text>)  (str "<escaped>")
    (name <id>)  (bool True|False)  (none)
    (binop <op> <l> <r>)  (unary <op> <x>)  (boolop and|or <v> ...)
    (cmp <op> <l> <r>)    op: < <= == != > >= is is-not in not-in
    (cmp-chain <op> ... <v> ...)   two or more ops, one more operand
        than ops (e.g. ``(cmp-chain < <= (name a) (num 1) (name b))``)
    (call <callee> <args>)  callee: (name f) | (attr <recv> <meth>)
    (kw (name <k>) <v>)  (star <expr>)  (dstar <expr>)
    (list ...)  (tuple ...)  (dict (pair <k> <v>) ...)
    (index <base> <idx>)  (slice <base> <lo> <hi> <step>)
    (listcomp <elt> (comp <t> <iter> <ifs>))
    (dictcomp <k> <v> (comp <t> <iter> <ifs>))
    (fstr (lit "...") (field <expr>) ...)

Errors abort with one ``parser: <what> (line N)`` stderr line and exit
1, matching the assembly's error policy. ``bad token`` covers grammar
mismatches (including :mod:`ast` syntax errors); ``unsupported``
covers recognized-but-refused shapes.
"""

import ast
import logging
import re
from pathlib import Path

log = logging.getLogger(__name__)

# Message CPython raises when ``else`` follows a handler-less ``try``
# (a ``try``/``finally`` takes no ``else``): reshaped into an
# ``unsupported`` refusal at the ``else`` line so the assembly side
# (which refuses the same token) agrees exactly. Matching is on the
# message plus the offending line starting with ``else`` so a bare
# ``try`` (same message, different line) keeps its ``bad token`` path.
TRY_FINALLY_ELSE_MSG = "expected 'except' or 'finally' block"
# Bounds of the boxed signed 64-bit integer model from core-design.md.
INT64_MIN = -(2**63)
INT64_MAX = 2**63 - 1
# Magnitude allowed for a bare literal; 2**63 itself is only legal
# directly under unary minus (it spells INT64_MIN).
ABS_LITERAL_MAX = 2**63
# Binary, unary, and comparison operators admitted, with sexp spellings.
BINOP_SPELLING = {
    ast.Add: "+",
    ast.Sub: "-",
    ast.Mult: "*",
    ast.Div: "/",
    ast.FloorDiv: "//",
    ast.Mod: "%",
    ast.Pow: "**",
    ast.BitOr: "|",
    ast.BitAnd: "&",
    ast.BitXor: "^",
    ast.LShift: "<<",
    ast.RShift: ">>",
}
UNARY_SPELLING = {ast.USub: "-", ast.Invert: "~", ast.Not: "not"}
CMP_SPELLING = {
    ast.Lt: "<",
    ast.LtE: "<=",
    ast.Eq: "==",
    ast.NotEq: "!=",
    ast.Gt: ">",
    ast.GtE: ">=",
    ast.Is: "is",
    ast.IsNot: "is-not",
    ast.In: "in",
    ast.NotIn: "not-in",
}
# Augmented-assignment operators admitted, with sexp spellings. The
# order mirrors the binop table (``/`` after ``*``); ``**`` stays last
# to match the historical aux ids in ``parser/parse.s``.
AUG_SPELLING = {
    ast.Add: "+",
    ast.Sub: "-",
    ast.Mult: "*",
    ast.Div: "/",
    ast.FloorDiv: "//",
    ast.Mod: "%",
    ast.BitOr: "|",
    ast.BitXor: "^",
    ast.BitAnd: "&",
    ast.LShift: "<<",
    ast.RShift: ">>",
    ast.Pow: "**",
}
# Exception handler kinds the runtime can unwind (bare ``*`` included).
EXC_KINDS = {
    "Exception",
    "TypeError",
    "IndexError",
    "KeyError",
    "ValueError",
    "RuntimeError",
    "ZeroDivisionError",
    "OverflowError",
    "MemoryError",
    "RecursionError",
    "FileNotFoundError",
    "NotImplementedError",
}
# String escapes that may decode outside ASCII; both sides refuse
# literals containing a backslash followed by one of these.
RISKY_ESCAPES = ("u", "U", "x", "N")
# Byte values with meaning in the sexp string escaper below.
BYTE_BACKSLASH = 0x5C
BYTE_DOUBLE_QUOTE = 0x22
BYTE_NEWLINE = 0x0A
BYTE_TAB = 0x09
BYTE_CR = 0x0D
BYTE_DEL = 0x7F
BYTE_PRINTABLE_MIN = 0x20


class SexpError(Exception):
    """Tree-printer refusal carrying the exact stderr line (no newline)."""


def _bad_token(line: int) -> SexpError:
    """Build a grammar-mismatch error.

    Args:
        line: 1-based physical line number of the offending construct.

    Returns:
        A ``SexpError`` spelling ``parser: bad token (line <N>)``.
    """
    return SexpError(f"parser: bad token (line {line})")


# A dot with whitespace on either side inside an absolute import
# statement spells spaced dots (``a . b``), which the assembly parser
# refuses (it reassembles dotted modules from adjacent tokens only).
_SPACED_DOT_RE = re.compile(r"\.\s|\s\.")


def _unsupported(line: int) -> SexpError:
    """Build a recognized-but-refused error.

    Args:
        line: 1-based physical line number of the offending construct.

    Returns:
        A ``SexpError`` spelling ``parser: unsupported (line <N>)``.
    """
    return SexpError(f"parser: unsupported (line {line})")


def _escape(text: str) -> str:
    """Escape a literal chunk for ``(str "...")`` / ``(lit "...")``.

    Args:
        text: Decoded string contents.

    Returns:
        The chunk with backslash, quote, and control bytes escaped;
        printable ASCII passes through verbatim.
    """
    out: list[str] = []
    for char in text:
        code = ord(char)
        if code == BYTE_BACKSLASH:
            out.append("\\\\")
        elif code == BYTE_DOUBLE_QUOTE:
            out.append('\\"')
        elif code == BYTE_NEWLINE:
            out.append("\\n")
        elif code == BYTE_TAB:
            out.append("\\t")
        elif code == BYTE_CR:
            out.append("\\r")
        elif code < BYTE_PRINTABLE_MIN or code == BYTE_DEL:
            out.append(f"\\x{code:02x}")
        else:
            out.append(char)
    return "".join(out)


def dump_path(path: Path) -> list[str]:
    """Parse one source file into canonical sexp lines.

    Args:
        path: Program ``.py`` file to parse.

    Returns:
        One sexp string per top-level statement.

    Raises:
        SexpError: With ``parser: cannot open`` when the file cannot
            be read, or the first refusal with its line number.
    """
    try:
        source = path.read_text(encoding="ascii")
    except (OSError, UnicodeDecodeError) as exc:
        raise SexpError("parser: cannot open") from exc
    return dump_source(source, str(path))


def dump_source(source: str, filename: str) -> list[str]:
    """Parse source text into canonical sexp lines.

    Args:
        source: Full text of the candidate program.
        filename: Name used in syntax-error line numbers only.

    Returns:
        One sexp string per top-level statement (bare ``x: T``
        annotations spell no line and are dropped).

    Raises:
        SexpError: On the first refusal with its line number.
    """
    try:
        tree = ast.parse(source, filename=filename)
    except SyntaxError as exc:
        offender = exc.text or ""
        if TRY_FINALLY_ELSE_MSG in (exc.msg or "") and offender.strip().startswith("else"):
            raise _unsupported(exc.lineno or 1) from exc
        raise _bad_token(exc.lineno or 1) from exc
    lines = source.splitlines()
    dumper = _Dumper(lines)
    out: list[str] = []
    for node in tree.body:
        rendered = dumper.statement(node, 0)
        if rendered is not None:
            out.append(rendered)
    return out


class _Dumper:
    """Recursive-descent sexp writer over a :mod:`ast` tree."""

    def __init__(self, lines: list[str]) -> None:
        """Remember the source lines for verbatim literal spellings.

        Args:
            lines: Source text split into physical lines (no newlines).
        """
        self._lines = lines
        self._depth = 0

    def _segment(self, node: ast.AST) -> str:
        """Fetch the verbatim source text of one node.

        Args:
            node: Node whose source slice to return.

        Returns:
            The exact source characters, stripped of surrounding space.
        """
        segment = ast.get_source_segment("\n".join(self._lines), node)
        if segment is None:
            raise _bad_token(getattr(node, "lineno", 1))
        return segment.strip()

    def _clause_line(self, keyword: str, after_lineno: int) -> int:
        """Locate a clause keyword line at or above a body start.

        The assembly parser reports the keyword itself (``else``,
        ``finally``) as the first unsupported token; the ``ast`` tree
        only knows where the clause body starts. Scanning upward from
        the body start for the keyword line reproduces the assembly
        verdict, including same-line suites (``else: print(1)``). Only
        single-line strings exist, so a raw scanned line cannot hide
        inside a multiline literal.

        Args:
            keyword: Clause keyword to find (``else`` or ``finally``).
            after_lineno: 1-based line where the clause body starts.

        Returns:
            1-based line number of the keyword.
        """
        for idx in range(after_lineno - 1, -1, -1):
            stripped = self._lines[idx].strip()
            rest = stripped[len(keyword):]
            if stripped.startswith(keyword) and (not rest or rest[0] in ": \t"):
                return idx + 1
        return after_lineno

    def statement(self, node: ast.stmt, depth: int, in_class: bool = False) -> str | None:
        """Render one statement node as a sexp string.

        A bare ``pass`` spells ``(pass)`` everywhere syntactically
        (like docstrings); the frontend skips it only in class bodies
        and refuses it elsewhere. Class ``Assign`` and valued
        ``AnnAssign`` print as generic block children (no special
        shape), and bare ``x: T`` spells no line.

        Args:
            node: The statement to render.
            depth: Function-nesting depth (``def`` only at zero,
                methods at one inside a class body).
            in_class: True while rendering a class body, where
                ``def`` spells a method (depth one) instead of
                refusing as nested.

        Returns:
            The canonical sexp for the statement, or None for a bare
            ``x: T`` annotation, which binds nothing and spells no line.

        Raises:
            SexpError: On any shape outside the syntactic subset.
        """
        line = getattr(node, "lineno", 1)
        if isinstance(node, ast.Pass):
            return "(pass)"
        if isinstance(node, ast.Assign):
            return self._assign(node)
        if isinstance(node, ast.AnnAssign):
            return self._annassign(node)
        if isinstance(node, ast.AugAssign):
            return self._augassign(node)
        if isinstance(node, ast.Expr):
            return self._expr_statement(node)
        if isinstance(node, ast.If):
            return self._if(node, depth, in_class)
        if isinstance(node, ast.While):
            if node.orelse:
                raise _unsupported(self._clause_line("else", node.orelse[0].lineno))
            test = self.expr(node.test)
            body = self._block(node.body, depth, in_class)
            return f"(while {test} {body})"
        if isinstance(node, (ast.For, ast.AsyncFor)):
            return self._for(node, depth, in_class)
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            return self._def(node, depth, in_class)
        if isinstance(node, ast.ClassDef):
            return self._class(node, depth)
        if isinstance(node, ast.Import):
            return self._import(node)
        if isinstance(node, ast.ImportFrom):
            return self._from(node)
        if isinstance(node, ast.Return):
            if depth == 0:
                raise _unsupported(line)
            if node.value is None:
                return "(return)"
            return f"(return {self.expr(node.value)})"
        if isinstance(node, ast.Delete):
            return self._delete(node)
        if isinstance(node, ast.Try):
            return self._try(node, depth, in_class)
        if isinstance(node, ast.Raise):
            return self._raise(node)
        raise _unsupported(line)

    def _block(self, stmts: list[ast.stmt], depth: int, in_class: bool = False) -> str:
        """Render a statement list as an inline ``(block ...)`` sexp.

        Args:
            stmts: Statements of the block (never empty in the subset).
            depth: Function-nesting depth for the statements.
            in_class: True while rendering a class body (methods
                allowed at depth one).

        Returns:
            The inline block sexp (bare ``x: T`` lines contribute
            nothing; an all-annotation block spells ``(block)``).
        """
        inner = " ".join(s for s in (self.statement(stmt, depth, in_class) for stmt in stmts) if s is not None)
        if inner:
            return f"(block {inner})"
        return "(block)"

    def _assign(self, node: ast.Assign) -> str:
        """Render a plain assignment.

        A single target renders as before; a multi-target chain
        (``a = b = value``) renders every target in order before the
        one shared value. Only plain names chain: subscript,
        attribute, tuple, and starred targets anywhere in a chain are
        refused, as is a repeated name.

        Args:
            node: The ``Assign`` node; one target of any admitted
                shape, or two-plus plain names.

        Returns:
            The ``(assign ...)`` sexp.

        Raises:
            SexpError: On a one-target shape outside the subset, or on
                any non-name (or repeated) target in a chain.
        """
        line = node.lineno
        if len(node.targets) == 1:
            target = self._target(node.targets[0])
            value = self.expr(node.value)
            return f"(assign {target} {value})"
        seen: set[str] = set()
        targets: list[str] = []
        for target_node in node.targets:
            if not isinstance(target_node, ast.Name):
                raise _unsupported(line)
            if target_node.id in seen:
                raise _unsupported(line)
            seen.add(target_node.id)
            targets.append(f"(name {target_node.id})")
        value = self.expr(node.value)
        return f"(assign {' '.join(targets)} {value})"

    def _target(self, node: ast.expr) -> str:
        """Render an assignment target.

        Args:
            node: Target in ``Store`` context: a plain name, an
                instance attribute, a subscript with a name base,
                or a flat tuple of names.

        Returns:
            The target sexp.

        Raises:
            SexpError: On any other target shape.
        """
        line = getattr(node, "lineno", 1)
        if isinstance(node, ast.Name):
            return f"(name {node.id})"
        if isinstance(node, ast.Subscript):
            return self._subscript(node, store=True)
        if isinstance(node, ast.Attribute):
            return f"(attr {self.expr(node.value)} {node.attr})"
        if isinstance(node, ast.Tuple):
            names: list[str] = []
            for element in node.elts:
                if not isinstance(element, ast.Name):
                    raise _unsupported(line)
                names.append(f"(name {element.id})")
            return f"(tuple {' '.join(names)})"
        raise _unsupported(line)

    def _annassign(self, node: ast.AnnAssign) -> str | None:
        """Render an annotated assignment, dropping the annotation.

        A valued ``x: T = v`` spells ``(assign ...)`` exactly like
        ``x = v``; a bare ``x: T`` binds nothing and spells no line.

        Args:
            node: The ``AnnAssign`` node; only a plain-``Name`` target
                is admitted.

        Returns:
            The ``(assign ...)`` sexp, or None for a bare annotation.

        Raises:
            SexpError: On any non-name target.
        """
        line = node.lineno
        target = node.target
        if not isinstance(target, ast.Name):
            raise _unsupported(line)
        if node.value is None:
            return None
        value = self.expr(node.value)
        return f"(assign (name {target.id}) {value})"

    def _augassign(self, node: ast.AugAssign) -> str:
        """Render an augmented assignment.

        Args:
            node: The ``AugAssign`` node; the target must be a name.

        Returns:
            The ``(augassign ...)`` sexp.

        Raises:
            SexpError: On other operators or non-name targets.
        """
        line = node.lineno
        if type(node.op) not in AUG_SPELLING:
            raise _unsupported(line)
        if not isinstance(node.target, ast.Name):
            raise _unsupported(line)
        op = AUG_SPELLING[type(node.op)]
        value = self.expr(node.value)
        return f"(augassign {op} (name {node.target.id}) {value})"

    def _expr_statement(self, node: ast.Expr) -> str:
        """Render a bare-expression statement (calls and docstrings).

        A bare string literal is a docstring: it prints as a ``(doc
        "...")`` node reusing the ``(str ...)`` leaf's checks and
        escapes, so risky escapes and non-ASCII refuse here exactly
        like they do in expression position.

        Args:
            node: The ``Expr`` statement node.

        Returns:
            The ``(expr ...)`` or ``(doc ...)`` sexp.

        Raises:
            SexpError: If the expression is neither a call nor a plain
                ``str`` literal.
        """
        line = node.lineno
        if isinstance(node.value, ast.Call):
            return f"(expr {self.expr(node.value)})"
        if isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
            leaf = self.expr(node.value)
            assert leaf.startswith('(str "') and leaf.endswith('")')
            return "(doc \"" + leaf[len('(str "'):]
        raise _unsupported(line)

    def _if(self, node: ast.If, depth: int, in_class: bool = False) -> str:
        """Render an ``if``/``elif``/``else`` statement.

        Args:
            node: The ``If`` node; ``elif`` arrives nested in orelse.
            depth: Function-nesting depth for the branches.
            in_class: True while rendering a class body.

        Returns:
            The ``(if ...)`` sexp with both branch blocks spelled.
        """
        test = self.expr(node.test)
        then = self._block(node.body, depth, in_class)
        otherwise = self._block(node.orelse, depth, in_class)
        return f"(if {test} {then} {otherwise})"

    def _for(self, node: ast.For | ast.AsyncFor, depth: int, in_class: bool = False) -> str:
        """Render a ``for x in ...`` loop.

        Args:
            node: The ``For`` node; the target is a plain name or a
                flat tuple of names.
            depth: Function-nesting depth for the body.
            in_class: True while rendering a class body.

        Returns:
            The ``(for ...)`` sexp.

        Raises:
            SexpError: On ``else`` clauses, async loops, or bad targets.
        """
        line = node.lineno
        if isinstance(node, ast.AsyncFor):
            raise _unsupported(line)
        if node.orelse:
            raise _unsupported(self._clause_line("else", node.orelse[0].lineno))
        target = node.target
        if isinstance(target, ast.Name):
            rendered_target = f"(name {target.id})"
        elif isinstance(target, ast.Tuple):
            names: list[str] = []
            for element in target.elts:
                if not isinstance(element, ast.Name):
                    raise _unsupported(line)
                names.append(f"(name {element.id})")
            rendered_target = f"(tuple {' '.join(names)})"
        else:
            raise _unsupported(line)
        walked = self.expr(node.iter)
        body = self._block(node.body, depth, in_class)
        return f"(for {rendered_target} {walked} {body})"

    def _def(self, node: ast.FunctionDef | ast.AsyncFunctionDef, depth: int, in_class: bool = False) -> str:
        """Render a top-level function definition with flexible params.

        Plain positionals stay bare names (``(def f (a b) ...)``), so
        every pre-flexsig sexp is byte-identical; new shapes only appear
        for new constructs: ``(default b <expr>)`` for a positional
        default, ``(vararg args)`` for ``*args``, ``(star)`` for a bare
        ``*``, ``(kwonly c)`` for a required keyword-only param,
        ``(kwdefault d <expr>)`` for a defaulted one, and ``(kwarg kw)``
        for ``**kwargs``. Order is source order, so a default after a
        star is unambiguously keyword-only on both sides of the diff.

        Args:
            node: The ``def`` node with a flexible signature.
            depth: Function-nesting depth; definitions only at zero
                (methods at one inside a class body).
            in_class: True while rendering a class body, where
                ``def`` spells a method instead of refusing.

        Returns:
            The ``(def ...)`` sexp.

        Raises:
            SexpError: On nested defs, decorators, positional-only
                params, or duplicate params. Parameter and return
                annotations are parsed and ignored (never evaluated).
        """
        line = node.lineno
        if depth != 0 and not (in_class and depth == 1):
            raise _unsupported(line)
        if isinstance(node, ast.AsyncFunctionDef):
            raise _unsupported(line)
        if node.decorator_list:
            raise _unsupported(line)
        if node.args.posonlyargs:
            raise _unsupported(line)
        seen: set[str] = set()
        for arg in list(node.args.args) + list(node.args.kwonlyargs):
            if arg.arg in seen:
                raise _unsupported(line)
            seen.add(arg.arg)
        if node.args.vararg is not None:
            if node.args.vararg.arg in seen:
                raise _unsupported(line)
            seen.add(node.args.vararg.arg)
        if node.args.kwarg is not None:
            if node.args.kwarg.arg in seen:
                raise _unsupported(line)
            seen.add(node.args.kwarg.arg)
        params: list[str] = []
        npos = len(node.args.args)
        ndefaults = len(node.args.defaults)
        for index, arg in enumerate(node.args.args):
            if index >= npos - ndefaults:
                default = node.args.defaults[index - (npos - ndefaults)]
                params.append(f"(default (name {arg.arg}) {self.expr(default)})")
            else:
                params.append(arg.arg)
        if node.args.vararg is not None:
            params.append(f"(vararg (name {node.args.vararg.arg}))")
        elif node.args.kwonlyargs:
            params.append("(star)")
        for arg, default in zip(node.args.kwonlyargs, node.args.kw_defaults):
            if default is not None:
                params.append(f"(kwdefault (name {arg.arg}) {self.expr(default)})")
            else:
                params.append(f"(kwonly (name {arg.arg}))")
        if node.args.kwarg is not None:
            params.append(f"(kwarg (name {node.args.kwarg.arg}))")
        body = self._block(node.body, depth + 1)
        return f"(def {node.name} ({' '.join(params)}) {body})"

    def _class(self, node: ast.ClassDef, depth: int) -> str:
        """Render a minimal class definition, with an optional base list.

        The sexp is syntactic: any body statement prints (methods as
        plain ``(def ...)`` nodes — the reference never renames them),
        and only the header shape is checked here. Any number of bases
        is admitted: each a ``Name`` (``B``, ``object``) or a dotted
        ``Attribute`` chain (``m.B``, ``a.b.C``, spelled as nested
        ``(attr ...)`` like any other attribute read). Keyword bases
        (``metaclass=...``), star-unpacked bases, and non-name bases are
        recognized-but-refused; nesting (a class inside a function or
        another class) is refused too. Semantic checks (each base naming
        a registered class, methods-only bodies, name uniqueness, no
        overrides) stay in ``frontend.py``.

        Args:
            node: The ``ClassDef`` node with a bare name.
            depth: Nesting depth; classes only at zero.

        Returns:
            The ``(class <name> <body>)`` sexp, ``(class <name> (base
            <expr>) <body>)`` with exactly one base, or ``(class <name>
            (bases <expr> ...) <body>)`` with two or more — so every
            pre-multi-base sexp is byte-identical.

        Raises:
            SexpError: On nested classes, decorators, keyword or
                unpacked bases, or non-name bases.
        """
        line = node.lineno
        if depth != 0:
            raise _unsupported(line)
        if node.decorator_list:
            raise _unsupported(line)
        bases = self._class_bases(node)
        body = self._block(node.body, 1, True)
        if not bases:
            return f"(class {node.name} {body})"
        if len(bases) == 1:
            return f"(class {node.name} (base {bases[0]}) {body})"
        inner = " ".join(bases)
        return f"(class {node.name} (bases {inner}) {body})"

    def _class_bases(self, node: ast.ClassDef) -> list[str]:
        """Render every class base expression, or an empty list when absent.

        A bare ``class D:`` and the empty ``class D():`` spell no base
        child, and exactly one base keeps the old ``(base ...)`` shape,
        keeping every pre-multi-base sexp byte-identical. Each base is
        a plain-``Name`` or dotted-``Attribute`` (``ast`` parses
        ``D(B=1)`` into keywords and ``D(*B)`` into a ``Starred`` base,
        so both shapes are reachable here).

        Args:
            node: The ``ClassDef`` node whose base list to render.

        Returns:
            The base expression sexps (``(name B)``, ``(attr ...)``),
            empty when the header spells no base.

        Raises:
            SexpError: On keyword, unpacked, or non-name bases.
        """
        line = node.lineno
        if node.keywords:
            raise _unsupported(line)
        if not node.bases:
            return []
        rendered: list[str] = []
        for base in node.bases:
            if isinstance(base, ast.Starred):
                raise _unsupported(line)
            if isinstance(base, ast.Name):
                rendered.append(self.expr(base))
            elif isinstance(base, ast.Attribute):
                rendered.append(self._class_attr_base(base))
            else:
                raise _unsupported(line)
        return rendered

    def _class_attr_base(self, node: ast.Attribute) -> str:
        """Render a dotted class base (``m.B``, ``a.b.C``).

        Only pure ``Name``/``Attribute`` chains spell here (every link a
        plain name); anything computed (``f(x).B``, ``d[k].B``) is
        refused, matching the syntactic-only rule above.

        Args:
            node: The outermost ``Attribute`` node of the base.

        Returns:
            The nested ``(attr ...)`` sexp.

        Raises:
            SexpError: On any non-name link in the chain.
        """
        line = node.lineno
        current: ast.expr = node
        while isinstance(current, ast.Attribute):
            if not isinstance(current.value, (ast.Name, ast.Attribute)):
                raise _unsupported(line)
            current = current.value
        if not isinstance(current, ast.Name):
            raise _unsupported(line)
        return self.expr(node)

    def _import(self, node: ast.Import) -> str:
        """Render an ``import m [, n [as l]]`` statement.

        Absolute dotted modules spell with their dots (``import a.b``
        is ``(name a.b)``); the assembly parser reassembles them from
        adjacent tokens by pointer arithmetic, so spaced dots (``a .
        b``) are refused on both sides (like floats, which reassemble
        from adjacent tokens the same way).

        Args:
            node: The ``Import`` node with one or more aliases.

        Returns:
            The ``(import ...)`` sexp with one child per alias.

        Raises:
            SexpError: On dotted aliases or spaced dots.
        """
        line = node.lineno
        if _SPACED_DOT_RE.search(self._segment(node)):
            raise _unsupported(line)
        parts: list[str] = []
        for alias in node.names:
            if alias.asname is not None and "." in alias.asname:
                raise _unsupported(line)
            if alias.asname is not None:
                parts.append(f"(as {alias.name} {alias.asname})")
            else:
                parts.append(f"(name {alias.name})")
        return f"(import {' '.join(parts)})"

    def _from(self, node: ast.ImportFrom) -> str:
        """Render a ``from m import f [as g]`` statement with its level.

        Level 0 is an absolute import; level 1+ counts the leading dots
        (``from .`` is 1, ``from ..`` is 2). A missing module (``from .
        import m``) spells an empty ``(name )`` child, so the module slot
        stays in place and the aliases after it stay unambiguous. An
        absolute dotted module spells with its dots (``from a.b import
        x`` is ``(from 0 (name a.b) ...)``); dotted parts after relative
        dots stay refused.

        Args:
            node: The ``ImportFrom`` node with a module and names.

        Returns:
            The ``(from <level> (<mod>) ...)`` sexp with one child per name.

        Raises:
            SexpError: On dotted modules after relative dots, star
                imports, dotted names (``unsupported``), or parenthesized
                lists (``bad token``).
        """
        line = node.lineno
        level = node.level
        if node.module is not None and "." in node.module and level > 0:
            raise _unsupported(line)
        if level == 0 and _SPACED_DOT_RE.search(self._segment(node)):
            raise _unsupported(line)
        if "(" in self._segment(node):
            raise _bad_token(line)
        if node.module is None:
            parts = ["(name )"]
        else:
            parts = [f"(name {node.module})"]
        for alias in node.names:
            if alias.name == "*":
                raise _unsupported(line)
            if "." in alias.name or (alias.asname is not None and "." in alias.asname):
                raise _unsupported(line)
            if alias.asname is not None:
                parts.append(f"(as {alias.name} {alias.asname})")
            else:
                parts.append(f"(name {alias.name})")
        return f"(from {level} {' '.join(parts)})"

    def _delete(self, node: ast.Delete) -> str:
        """Render ``del d[k]`` / ``del a[i]`` / ``del a[lo:hi]``.

        Args:
            node: The ``Delete`` node holding exactly one subscript.

        Returns:
            The ``(del ...)`` sexp, with a ``(slice ...)`` child for
            slice deletion (stepped slices included: the syntactic
            layer admits them and the frontend refuses stepped stores
            later).

        Raises:
            SexpError: On multiple targets, non-subscripts,
                multi-indices, or non-name bases.
        """
        line = node.lineno
        if len(node.targets) != 1:
            raise _unsupported(line)
        target = node.targets[0]
        if not isinstance(target, ast.Subscript):
            raise _unsupported(line)
        if isinstance(target.slice, ast.Tuple):
            raise _unsupported(line)
        if not isinstance(target.value, ast.Name):
            raise _unsupported(line)
        base = self.expr(target.value)
        if isinstance(target.slice, ast.Slice):
            return f"(del {base} {self._subscript(target, store=True)})"
        return f"(del {base} {self.expr(target.slice)})"

    def _try(self, node: ast.Try, depth: int, in_class: bool = False) -> str:
        """Render a ``try``/``except`` block with an optional ``else`` arm.

        Args:
            node: The ``Try`` node with body, handler list, and an
                optional else body.
            depth: Function-nesting depth for the bodies.
            in_class: True while rendering a class body.

        Returns:
            The ``(try ...)`` sexp, with a trailing ``(else ...)`` arm
            when the source has one (``finally`` is still refused).

        Raises:
            SexpError: On ``finally``, on a handler-less ``try``, on
                ``as`` bindings, or on handler kinds outside the
                supported set (each tuple element must be a supported
                Name).
        """
        line = node.lineno
        if node.finalbody:
            raise _unsupported(self._clause_line("finally", node.finalbody[0].lineno))
        if not node.handlers:
            raise _unsupported(line)
        body = self._block(node.body, depth, in_class)
        handlers: list[str] = []
        for handler in node.handlers:
            if handler.name is not None:
                raise _unsupported(handler.lineno or line)
            if handler.type is None:
                kind = "*"
            elif isinstance(handler.type, ast.Name) and handler.type.id in EXC_KINDS:
                kind = handler.type.id
            elif isinstance(handler.type, ast.Tuple):
                kinds: list[str] = []
                for elt in handler.type.elts:
                    elt_line = getattr(elt, "lineno", None) or handler.lineno or line
                    if not (isinstance(elt, ast.Name) and elt.id in EXC_KINDS):
                        raise _unsupported(elt_line)
                    kinds.append(f"(name {elt.id})")
                kind = "(tuple)" if not kinds else f"(tuple {' '.join(kinds)})"
            else:
                raise _unsupported(handler.lineno or line)
            handlers.append(f"(handler {kind} {self._block(handler.body, depth, in_class)})")
        tail = f" (else {self._block(node.orelse, depth, in_class)})" if node.orelse else ""
        return f"(try {body} {' '.join(handlers)}{tail})"

    def _raise(self, node: ast.Raise) -> str:
        """Render an explicit ``raise`` of a supported kind.

        Args:
            node: The ``Raise`` node; ``raise <Kind>`` or
                ``raise <Kind>(...)`` with any name callee.

        Returns:
            The ``(raise ...)`` sexp.

        Raises:
            SexpError: On bare raise, causes, or non-name shapes.
        """
        line = node.lineno
        if node.exc is None:
            raise _unsupported(line)
        if node.cause is not None:
            raise _unsupported(line)
        exc = node.exc
        if isinstance(exc, ast.Name):
            return f"(raise (name {exc.id}))"
        if isinstance(exc, ast.Call) and isinstance(exc.func, ast.Name):
            args = " ".join([f"(name {exc.func.id})"] + [self.expr(arg) for arg in exc.args])
            if exc.keywords:
                raise _unsupported(line)
            if exc.args:
                return f"(raise {args})"
            return f"(raise (name {exc.func.id}))"
        raise _unsupported(line)

    def expr(self, node: ast.expr) -> str:
        """Render one expression node as a sexp string.

        Args:
            node: The expression to render.

        Returns:
            The canonical sexp for the expression.

        Raises:
            SexpError: On any shape outside the syntactic subset.
        """
        line = getattr(node, "lineno", 1)
        if isinstance(node, ast.Constant):
            return self._constant(node)
        if isinstance(node, ast.Name):
            return f"(name {node.id})"
        if isinstance(node, ast.List):
            return f"(list {' '.join(self.expr(e) for e in node.elts)})" if node.elts else "(list)"
        if isinstance(node, ast.Tuple):
            return f"(tuple {' '.join(self.expr(e) for e in node.elts)})" if node.elts else "(tuple)"
        if isinstance(node, ast.Dict):
            return self._dict(node)
        if isinstance(node, ast.BinOp):
            return self._binop(node)
        if isinstance(node, ast.UnaryOp):
            return self._unaryop(node)
        if isinstance(node, ast.BoolOp):
            if not isinstance(node.op, (ast.And, ast.Or)):
                raise _unsupported(line)
            op = "and" if isinstance(node.op, ast.And) else "or"
            return f"(boolop {op} {' '.join(self.expr(v) for v in node.values)})"
        if isinstance(node, ast.Compare):
            return self._compare(node)
        if isinstance(node, ast.Subscript):
            return self._subscript(node, store=False)
        if isinstance(node, ast.Call):
            return self._call(node)
        if isinstance(node, ast.ListComp):
            return self._listcomp(node)
        if isinstance(node, ast.DictComp):
            return self._dictcomp(node)
        if isinstance(node, ast.JoinedStr):
            return self._joinedstr(node)
        if isinstance(node, ast.IfExp):
            raise _unsupported(line)
        if isinstance(node, (ast.GeneratorExp, ast.SetComp)):
            raise _unsupported(line)
        if isinstance(node, ast.Set):
            raise _unsupported(line)
        if isinstance(node, ast.Starred):
            raise _unsupported(line)
        if isinstance(node, ast.Attribute):
            return f"(attr {self.expr(node.value)} {node.attr})"
        if isinstance(node, ast.NamedExpr):
            raise _unsupported(line)
        raise _unsupported(line)

    def _constant(self, node: ast.Constant) -> str:
        """Render a literal constant with its verbatim spelling.

        Args:
            node: The ``Constant`` node; int/float/bool/None/str.

        Returns:
            The leaf sexp, with ints spelled verbatim from source.

        Raises:
            SexpError: On bytes/ellipsis literals, non-decimal int
                spellings, out-of-range ints, risky string escapes, or
                non-ASCII string values.
        """
        line = node.lineno
        value = node.value
        if value is None:
            return "(none)"
        if isinstance(value, bool):
            return f"(bool {value})"
        if isinstance(value, int):
            text = self._segment(node)
            if not text.isascii() or not text.isdigit():
                raise _unsupported(line)
            if len(text) > 1 and text.startswith("0"):
                raise _bad_token(line)
            if value != int(text):
                raise _unsupported(line)
            if not INT64_MIN <= value <= INT64_MAX:
                raise _unsupported(line)
            return f"(num {text})"
        if isinstance(value, float):
            return f"(float {self._segment(node)})"
        if isinstance(value, str):
            if not value.isascii():
                raise _unsupported(line)
            raw = self._segment(node)
            quote = raw[0] if raw else '"'
            inner = raw[1:-1] if len(raw) >= 2 else ""
            cursor = 0
            while cursor < len(inner):
                if inner[cursor] == "\\" and cursor + 1 < len(inner) and inner[cursor + 1] in RISKY_ESCAPES:
                    raise _unsupported(line)
                cursor += 2 if inner[cursor] == "\\" else 1
            _ = quote
            return f'(str "{_escape(value)}")'
        raise _unsupported(line)

    def _binop(self, node: ast.BinOp) -> str:
        """Render a binary operation.

        Args:
            node: The ``BinOp`` node with an admitted operator.

        Returns:
            The ``(binop ...)`` sexp.

        Raises:
            SexpError: On power, shifts, or other operators.
        """
        line = node.lineno
        if type(node.op) not in BINOP_SPELLING:
            raise _unsupported(line)
        op = BINOP_SPELLING[type(node.op)]
        return f"(binop {op} {self.expr(node.left)} {self.expr(node.right)})"

    def _unaryop(self, node: ast.UnaryOp) -> str:
        """Render a unary operation.

        Args:
            node: The ``UnaryOp`` node; ``-x`` or ``not x``. A literal
                ``-(2**63)`` spelling ``INT64_MIN`` is admitted even
                though the bare magnitude overflows.

        Returns:
            The ``(unary ...)`` sexp.

        Raises:
            SexpError: On ``+x``.
        """
        line = node.lineno
        if isinstance(node.op, ast.Not):
            return f"(unary not {self.expr(node.operand)})"
        if isinstance(node.op, ast.Invert):
            return f"(unary ~ {self.expr(node.operand)})"
        if not isinstance(node.op, ast.USub):
            raise _unsupported(line)
        operand = node.operand
        if (
            isinstance(operand, ast.Constant)
            and isinstance(operand.value, int)
            and not isinstance(operand.value, bool)
            and operand.value == ABS_LITERAL_MAX
        ):
            text = self._segment(operand)
            if text != "9223372036854775808":
                raise _unsupported(line)
            return f"(unary - (num {text}))"
        return f"(unary - {self.expr(operand)})"

    def _compare(self, node: ast.Compare) -> str:
        """Render a single comparison or a chained comparison.

        A single operator spells ``(cmp <op> <l> <r>)`` exactly as
        before; two or more operators spell
        ``(cmp-chain <op> ... <v> ...)`` with one more operand than
        operators, in source order.

        Args:
            node: The ``Compare`` node with one or more operators.

        Returns:
            The ``(cmp ...)`` or ``(cmp-chain ...)`` sexp.

        Raises:
            SexpError: On unsupported operators.
        """
        line = node.lineno
        for op in node.ops:
            if type(op) not in CMP_SPELLING:
                raise _unsupported(line)
        if len(node.ops) == 1 and len(node.comparators) == 1:
            op = CMP_SPELLING[type(node.ops[0])]
            return f"(cmp {op} {self.expr(node.left)} {self.expr(node.comparators[0])})"
        if len(node.ops) < 2 or len(node.comparators) != len(node.ops):
            raise _unsupported(line)
        ops = " ".join(CMP_SPELLING[type(op)] for op in node.ops)
        operands = " ".join([self.expr(node.left)] + [self.expr(comp) for comp in node.comparators])
        return f"(cmp-chain {ops} {operands})"

    def _subscript(self, node: ast.Subscript, store: bool) -> str:
        """Render a subscript read or store target.

        Args:
            node: The ``Subscript`` node.
            store: True for an assignment target (slices spell the same
                ``(slice ...)`` shape as loads; stepped slices included:
                the syntactic layer admits them and the frontend refuses
                stepped stores later).

        Returns:
            The ``(index ...)`` or ``(slice ...)`` sexp.

        Raises:
            SexpError: Never for slices; only on shapes outside the
                syntactic subset.
        """
        base = self.expr(node.value)
        index = node.slice
        if isinstance(index, ast.Slice):
            return f"(slice {base} {self._bound(index.lower)} {self._bound(index.upper)} {self._bound(index.step)})"
        if isinstance(index, ast.Tuple):
            if store:
                elts = " ".join(self.expr(e) for e in index.elts)
                return f"(index {base} (tuple {elts})" + ")"
            elts = " ".join(self.expr(e) for e in index.elts)
            if elts:
                return f"(index {base} (tuple {elts}))"
            return f"(index {base} (tuple))"
        return f"(index {base} {self.expr(index)})"

    def _bound(self, node: ast.expr | None) -> str:
        """Render an optional slice bound.

        Args:
            node: The bound expression, or None when omitted.

        Returns:
            The bound sexp, or ``_`` when omitted.
        """
        if node is None:
            return "_"
        return self.expr(node)

    def _call(self, node: ast.Call) -> str:
        """Render a call with positional, keyword, and unpacked arguments.

        ``*xs`` spells ``(star <expr>)`` and ``**d`` spells ``(dstar
        <expr>)``; plain keywords keep the ``(kw ...)`` shape.

        Args:
            node: The ``Call`` node; the callee is a plain name or an
                attribute (methods), never a bare expression.

        Returns:
            The ``(call ...)`` sexp.

        Raises:
            SexpError: On computed callees.
        """
        line = node.lineno
        func = node.func
        if isinstance(func, ast.Name):
            callee = f"(name {func.id})"
        elif isinstance(func, ast.Attribute):
            callee = f"(attr {self.expr(func.value)} {func.attr})"
        else:
            raise _unsupported(line)
        args: list[str] = []
        for arg in node.args:
            if isinstance(arg, ast.Starred):
                args.append(f"(star {self.expr(arg.value)})")
            else:
                args.append(self.expr(arg))
        for keyword in node.keywords:
            if keyword.arg is None:
                args.append(f"(dstar {self.expr(keyword.value)})")
            else:
                args.append(f"(kw (name {keyword.arg}) {self.expr(keyword.value)})")
        if args:
            return f"(call {callee} {' '.join(args)})"
        return f"(call {callee})"

    def _comprehension_target(self, target: ast.expr) -> str:
        """Render a comprehension target.

        Args:
            target: The ``for`` target; a plain name or a flat tuple
                of plain names.

        Returns:
            The target sexp.

        Raises:
            SexpError: On non-name or nested targets.
        """
        line = getattr(target, "lineno", 1)
        if isinstance(target, ast.Name):
            return f"(name {target.id})"
        if isinstance(target, ast.Tuple):
            names: list[str] = []
            for element in target.elts:
                if not isinstance(element, ast.Name):
                    raise _unsupported(line)
                names.append(f"(name {element.id})")
            return f"(tuple {' '.join(names)})"
        raise _unsupported(line)

    def _generator(self, gen: ast.comprehension) -> str:
        """Render one comprehension generator clause.

        Args:
            gen: The generator with target, iterable, and filters.

        Returns:
            The ``(comp ...)`` sexp.

        Raises:
            SexpError: On async generators.
        """
        line = getattr(gen, "lineno", 1)
        if gen.is_async:
            raise _unsupported(line)
        parts = [self._comprehension_target(gen.target), self.expr(gen.iter)]
        parts.extend(self.expr(cond) for cond in gen.ifs)
        return f"(comp {' '.join(parts)})"

    def _has_nested_comp(self, node: ast.AST) -> bool:
        """Decide whether a subtree holds a nested comprehension.

        Args:
            node: Root of the subtree to inspect.

        Returns:
            True when the subtree contains a comprehension anywhere.
        """
        for child in ast.walk(node):
            if isinstance(child, (ast.ListComp, ast.DictComp, ast.GeneratorExp, ast.SetComp)):
                return True
        return False

    def _listcomp(self, node: ast.ListComp) -> str:
        """Render a list comprehension.

        Args:
            node: The ``ListComp`` node with one generator.

        Returns:
            The ``(listcomp ...)`` sexp.

        Raises:
            SexpError: On multiple generators or nested comprehensions.
        """
        line = node.lineno
        if len(node.generators) != 1:
            raise _unsupported(line)
        gen = node.generators[0]
        if self._has_nested_comp(gen.iter) or self._has_nested_comp(node.elt):
            raise _unsupported(line)
        for cond in gen.ifs:
            if self._has_nested_comp(cond):
                raise _unsupported(line)
        return f"(listcomp {self.expr(node.elt)} {self._generator(gen)})"

    def _dictcomp(self, node: ast.DictComp) -> str:
        """Render a dict comprehension.

        Args:
            node: The ``DictComp`` node with one generator.

        Returns:
            The ``(dictcomp ...)`` sexp.

        Raises:
            SexpError: On multiple generators or nested comprehensions.
        """
        line = node.lineno
        if len(node.generators) != 1:
            raise _unsupported(line)
        gen = node.generators[0]
        if self._has_nested_comp(gen.iter) or self._has_nested_comp(node.key) or self._has_nested_comp(node.value):
            raise _unsupported(line)
        for cond in gen.ifs:
            if self._has_nested_comp(cond):
                raise _unsupported(line)
        return f"(dictcomp {self.expr(node.key)} {self.expr(node.value)} {self._generator(gen)})"

    def _joinedstr(self, node: ast.JoinedStr) -> str:
        """Render an ``f"..."`` string.

        Args:
            node: The ``JoinedStr`` node with literal and placeholder
                parts.

        Returns:
            The ``(fstr ...)`` sexp.

        Raises:
            SexpError: On conversions, format specs, or non-ASCII
                literal chunks.
        """
        line = node.lineno
        parts: list[str] = []
        for part in node.values:
            if isinstance(part, ast.Constant) and isinstance(part.value, str):
                if not part.value.isascii():
                    raise _unsupported(line)
                parts.append(f'(lit "{_escape(part.value)}")')
            elif isinstance(part, ast.FormattedValue):
                if part.conversion != -1:
                    raise _unsupported(line)
                if part.format_spec is not None:
                    raise _unsupported(line)
                parts.append(f"(field {self.expr(part.value)})")
            else:
                raise _unsupported(line)
        if parts:
            return f"(fstr {' '.join(parts)})"
        return "(fstr)"

    def _dict(self, node: ast.Dict) -> str:
        """Render a dict display.

        Args:
            node: The ``Dict`` node with parallel keys and values.

        Returns:
            The ``(dict ...)`` sexp.

        Raises:
            SexpError: On ``**`` unpacking.
        """
        line = node.lineno
        pairs: list[str] = []
        for key, value in zip(node.keys, node.values):
            if key is None:
                raise _unsupported(line)
            pairs.append(f"(pair {self.expr(key)} {self.expr(value)})")
        if pairs:
            return f"(dict {' '.join(pairs)})"
        return "(dict)"

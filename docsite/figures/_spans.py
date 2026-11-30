"""Which Python statement produced which lines of generated assembly, recovered without changing the assembly.

`src/aython/codegen.py` emits every statement through `_emit_stmt`, every
function body through `_emit_function`, and every `def`/`class` statement's
default evaluation through `_emit_def_defaults`/`_emit_class_defaults`. For one
build-time run this module wraps those four functions so each returned list of
lines is bracketed by two marker lines naming the AST node, runs the real
`frontend.compile_source` plus `codegen.generate`, and then strips the markers
again. The stripped text must be byte-identical to the unwrapped output that
`aython run` assembles (`Repo.emitted`), or the build stops: the reader can
never show a mapping for assembly other than the real one.

The frontend flattens imports into one merged tree, so a statement may come
from a helper module. `frontend.parse_source` is wrapped too, to remember
which file each parsed statement node came from (by object identity; the
frontend renames and rewrites nodes in place, so identity survives).

Nothing here is imported by the build as a figure module (the leading
underscore); `examples.py` and `emitter.py` use it. The originals are
restored in a `finally`, so a failed run leaves codegen as it was.
"""
from __future__ import annotations

import ast
import logging
from dataclasses import dataclass, field
from pathlib import Path

from aython import codegen, frontend

from ..sources import SourceError

log = logging.getLogger(__name__)

# Marker lines bracketing one node's output. A NUL byte never appears in
# generated assembly (every line is printable ASCII), so no real line can be
# mistaken for a marker.
MARK_BEGIN = "\x00span-begin "
MARK_END = "\x00span-end"
# Owner index meaning "no statement": file directives, main_main's prologue
# and epilogue, the .bss and .rodata sections.
NO_OWNER = -1
# Statement kinds whose first line(s) are a header above an indented body.
COMPOUND = (ast.If, ast.While, ast.For, ast.Try, ast.FunctionDef, ast.ClassDef)


@dataclass
class Stmt:
    """One statement (or def/class) that produced assembly.

    Attributes:
        node: The AST node from the merged tree.
        file: Repository-relative path of the file it was written in, or None
            when the frontend synthesised it.
        first: First source line, 1-based.
        last: Last source line, 1-based, inclusive.
        head: (first, last) of the header lines: the whole statement for a simple
            statement, the lines above the body for a compound one.
        ancestors: Indices of the statements that contain this one in the source,
            innermost first.
    """

    node: ast.AST
    file: str | None
    first: int
    last: int
    head: tuple[int, int]
    ancestors: list[int] = field(default_factory=list)


@dataclass
class Spans:
    """Generated assembly with, for each line, the statement that emitted it.

    Attributes:
        asm: The generated assembly, exactly as `aython run` writes it.
        lines: `asm` split into lines (no newlines).
        owner: For each line, the index into `stmts` of the innermost statement
            whose emission produced it, or `NO_OWNER`.
        stmts: The statements, in order of first emission.
        files: The source files involved, entry program first.
        imports: Per file, the first lines of its `import` and `from ... import`
            statements, which the frontend replaces and which emit nothing themselves.
    """

    asm: str
    lines: list[str]
    owner: list[int]
    stmts: list[Stmt]
    files: list[str]
    imports: dict[str, list[int]] = field(default_factory=dict)

    def block(self, file: str, line: int) -> tuple[int, int]:
        """Find the contiguous run of assembly emitted for the statement starting on a line.

        Args:
            file: Repository-relative path of the source file.
            line: The statement's first source line.

        Returns:
            (start, end): 0-based line indices into `lines`, end exclusive, covering the
            first emission of that statement and everything nested in it.

        Raises:
            SourceError: If no emitted statement starts on that line.
        """
        index = next((i for i, s in enumerate(self.stmts) if s.file == file and s.first == line), None)
        if index is None:
            raise SourceError(f"{file}: no emitted statement starts on line {line}")
        hits = [i for i, o in enumerate(self.owner) if o == index or (o != NO_OWNER and index in self.stmts[o].ancestors)]
        start = hits[0]
        end = start
        while end < len(self.owner) and (self.owner[end] == index or
                                          (self.owner[end] != NO_OWNER and index in self.stmts[self.owner[end]].ancestors)):
            end += 1
        return start, end


def _header(node: ast.AST) -> tuple[int, int]:
    """Say which source lines are a statement's header.

    Args:
        node: A statement node with position information.

    Returns:
        (first, last), 1-based inclusive: for a compound statement the lines before
        its first body statement, otherwise the whole statement.
    """
    first, last = node.lineno, node.end_lineno or node.lineno
    if isinstance(node, COMPOUND) and getattr(node, "body", None):
        return first, max(first, node.body[0].lineno - 1)
    return first, last


def _position(node: ast.AST) -> tuple:
    """Read a node's full source position.

    Args:
        node: Any AST node.

    Returns:
        (lineno, col_offset, end_lineno, end_col_offset); missing parts are None.
    """
    return tuple(getattr(node, key, None) for key in ("lineno", "col_offset", "end_lineno", "end_col_offset"))


def _parents(tree: ast.Module) -> dict[int, ast.AST]:
    """Map each statement node to the statement that contains it in the merged tree.

    Args:
        tree: The merged module.

    Returns:
        id(node) -> nearest enclosing statement node, for every nested statement.
    """
    parents: dict[int, ast.AST] = {}

    def visit(node: ast.AST, parent: ast.AST | None) -> None:
        """Record `parent` for `node` when it is a statement, then descend.

        Args:
            node: Any AST node.
            parent: The nearest enclosing statement, or None at module level.
        """
        here = parent
        if isinstance(node, ast.stmt):
            if parent is not None:
                parents[id(node)] = parent
            here = node
        for child in ast.iter_child_nodes(node):
            visit(child, here)

    visit(tree, None)
    return parents


def emit_with_spans(root: Path, rel: str, expected: str) -> Spans:
    """Run the real frontend and codegen over a program and recover statement spans.

    Args:
        root: The repository root.
        rel: The program's path relative to the root, e.g. "tests/mvp/pass_fn_fib.py".
        expected: The assembly the unwrapped pipeline emits for it (`Repo.emitted`);
            the recovered text must equal it.

    Returns:
        The assembly with its line owners and statements.

    Raises:
        SourceError: If the frontend refuses the program, or if the wrapped run's
            output differs from `expected` in any byte.
    """
    path = root / rel
    origin: dict[int, tuple[ast.AST, str]] = {}
    order: dict[int, int] = {}
    nodes: list[ast.AST] = []

    original_parse = frontend.parse_source
    originals = {name: getattr(codegen, name) for name in
                 ("_emit_stmt", "_emit_function", "_emit_def_defaults", "_emit_class_defaults")}

    def parse(source: str, filename: str) -> ast.Module:
        """Parse as the frontend does, remembering the file of every statement node.

        Args:
            source: Module text.
            filename: The path the frontend passes, absolute or as given.

        Returns:
            The parsed module, unchanged.
        """
        tree = original_parse(source, filename)
        try:
            label = Path(filename).resolve().relative_to(root).as_posix()
        except ValueError:
            label = filename
        for node in ast.walk(tree):
            if isinstance(node, ast.stmt):
                # Keep the node itself, so its id cannot be reused by a later object.
                origin[id(node)] = (node, label)
        return tree

    def bracket(node: ast.AST, lines: list[str]) -> list[str]:
        """Wrap one node's emitted lines in markers naming it.

        Args:
            node: The statement, def or class the lines belong to.
            lines: What the real emitter returned.

        Returns:
            The same lines between a begin and an end marker.
        """
        if id(node) not in order:
            order[id(node)] = len(nodes)
            nodes.append(node)
        return [f"{MARK_BEGIN}{order[id(node)]}", *lines, MARK_END]

    def emit_stmt(node, frame, depth):
        """Wrapped `codegen._emit_stmt`.

        Args:
            node: Statement node.
            frame: Frame layout.
            depth: Temp base.

        Returns:
            The real lines, bracketed.
        """
        return bracket(node, originals["_emit_stmt"](node, frame, depth))

    def emit_function(tree, name):
        """Wrapped `codegen._emit_function`: the whole function belongs to its `def`.

        Args:
            tree: Merged module.
            name: Function name from the function table.

        Returns:
            The real lines, bracketed.
        """
        lines = originals["_emit_function"](tree, name)
        node = codegen._find_def(tree, name)
        return bracket(node, lines) if node is not None else lines

    def emit_def_defaults(node, frame):
        """Wrapped `codegen._emit_def_defaults`.

        Args:
            node: The `def` node.
            frame: Defining frame.

        Returns:
            The real lines, bracketed.
        """
        return bracket(node, originals["_emit_def_defaults"](node, frame))

    def emit_class_defaults(node, frame):
        """Wrapped `codegen._emit_class_defaults`.

        Args:
            node: The `class` node.
            frame: Defining frame.

        Returns:
            The real lines, bracketed.
        """
        return bracket(node, originals["_emit_class_defaults"](node, frame))

    frontend.parse_source = parse
    codegen._emit_stmt = emit_stmt
    codegen._emit_function = emit_function
    codegen._emit_def_defaults = emit_def_defaults
    codegen._emit_class_defaults = emit_class_defaults
    try:
        tree, variables, funcs = frontend.compile_source(path.read_text(encoding="utf-8"), str(path))
        marked = codegen.generate(tree, variables, funcs)
    except frontend.FrontendError as error:
        raise SourceError(f"{rel}: the frontend refuses it: {error}") from error
    finally:
        frontend.parse_source = original_parse
        for name, function in originals.items():
            setattr(codegen, name, function)

    lines: list[str] = []
    owner: list[int] = []
    stack: list[int] = []
    for line in marked.split("\n"):
        if line.startswith(MARK_BEGIN):
            stack.append(int(line[len(MARK_BEGIN):]))
        elif line == MARK_END:
            stack.pop()
        else:
            lines.append(line)
            owner.append(stack[-1] if stack else NO_OWNER)
    asm = "\n".join(lines)
    if asm != expected:
        raise SourceError(f"{rel}: assembly with span markers removed differs from the real output")
    # generate() ends the text with a newline, which split() turned into a final empty line.
    if lines and lines[-1] == "":
        lines.pop()
        owner.pop()

    parents = _parents(tree)
    entry = path.relative_to(root).as_posix()
    files = [entry]
    # The frontend synthesises one statement per from-imported variable
    # (`x = m__x`), copying the position of the `from ... import` statement it
    # replaces. Such a node is attributed to the file holding the one import
    # statement at exactly that position.
    imports: dict[tuple, list[str]] = {}
    for known_node, label in origin.values():
        if isinstance(known_node, (ast.Import, ast.ImportFrom)):
            imports.setdefault(_position(known_node), []).append(label)
    stmts: list[Stmt] = []
    for node in nodes:
        known = origin.get(id(node))
        file = known[1] if known is not None and known[0] is node else None
        if file is None and len(imports.get(_position(node), [])) == 1:
            file = imports[_position(node)][0]
        if file is not None and file not in files:
            files.append(file)
        stmts.append(Stmt(node=node, file=file, first=node.lineno, last=node.end_lineno or node.lineno,
                          head=_header(node)))
    index_of = {id(s.node): i for i, s in enumerate(stmts)}
    for stmt in stmts:
        parent = parents.get(id(stmt.node))
        while parent is not None:
            if id(parent) in index_of:
                stmt.ancestors.append(index_of[id(parent)])
            parent = parents.get(id(parent))
    import_lines: dict[str, list[int]] = {}
    for known_node, label in origin.values():
        if isinstance(known_node, (ast.Import, ast.ImportFrom)) and label in files:
            import_lines.setdefault(label, []).append(known_node.lineno)
    log.debug("spans %s: %d lines, %d statements, files %s", rel, len(lines), len(stmts), files)
    return Spans(asm=expected, lines=lines, owner=owner, stmts=stmts, files=files,
                 imports={f: sorted(set(v)) for f, v in import_lines.items()})

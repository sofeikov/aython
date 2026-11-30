"""Reads the repository for the site: runtime helpers, generated assembly, Python source, CPython output.

Everything a page quotes from the repository goes through one `Repo` object
per build, so each expensive result (running the frontend and codegen over a
corpus program, running CPython over it) is produced once per build however
many pages quote it. Every lookup that finds nothing raises `SourceError`,
which stops the build: a page can never quote code that no longer exists.

Nothing here writes into the repository. CPython runs over a private copy of
the corpus in a temporary directory, because some corpus programs write files
next to themselves and several builds may run at once.
"""
from __future__ import annotations

import ast
import logging
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from html import escape
from pathlib import Path

from pygments import highlight as pygments_highlight
from pygments.formatters import HtmlFormatter
from pygments.lexers import get_lexer_by_name
from pygments.util import ClassNotFound

from aython import codegen, frontend, judge

log = logging.getLogger(__name__)

# The repository's root: this file lives in <root>/docsite/.
ROOT = Path(__file__).resolve().parent.parent
RUNTIME = ROOT / "runtime.s"
# The directory of corpus programs, relative to the root. CPython runs over a
# copy of it, because programs name their data files by this relative path.
CORPUS_DIR = Path("tests") / "mvp"

# Pygments lexer names for the two languages the site quotes.
ASM_LEXER = "gas"
PYTHON_LEXER = "python"
PLAIN_LEXER = "text"

# `.globl name` (optionally followed by a comment): declares an exported symbol.
_GLOBL = re.compile(r"^\.globl\s+([A-Za-z_][\w.]*)")
# `name:` at the start of a line: defines a label. `.L` labels are file-local.
_LABEL = re.compile(r"^([A-Za-z_.][\w.$]*):")
# Assembler directives that belong to the helper defined just below them.
_PRELUDE_DIRECTIVES = (".p2align", ".globl", ".type", ".balign", ".align")
# Prefix of a file-local label in GNU as.
LOCAL_LABEL_PREFIX = ".L"
# Lines of context kept on each side of a match by `around`, unless the page asks otherwise.
DEFAULT_CONTEXT = 3
# Line shown between two separate pieces of a cut listing.
GAP_MARKER = "..."
# Seconds CPython may take over one corpus program before the build gives up on it.
PYTHON_TIMEOUT_S = 30
# A `lines` argument: "12-40" (1-based, inclusive) or a single "12".
_LINE_RANGE = re.compile(r"^\s*(\d+)\s*(?:-\s*(\d+))?\s*$")


class SourceError(Exception):
    """A page or figure asked for something the repository does not have. The build stops."""


@dataclass(frozen=True)
class Excerpt:
    """A piece of a repository file, ready to show.

    Attributes:
        text: The lines, joined, ending in a newline.
        path: The file, relative to the repository root, with forward slashes.
        first: Line number of the first line in the file, counted from 1;
            None when the text is not a contiguous run of the file's lines.
        last: Line number of the last line, counted from 1; None as for `first`.
    """

    text: str
    path: str
    first: int | None = None
    last: int | None = None


def highlight(code: str, lang: str) -> str:
    """Highlight code as HTML spans, with no surrounding element.

    Args:
        code: The source text.
        lang: A Pygments lexer name or alias ("python", "gas", "asm", "text", ...).
            An unknown name falls back to plain text.

    Returns:
        HTML for the inside of a `<code>` element. The site's stylesheet colours the
        Pygments token classes.
    """
    try:
        lexer = get_lexer_by_name(lang or PLAIN_LEXER)
    except ClassNotFound:
        lexer = get_lexer_by_name(PLAIN_LEXER)
    return pygments_highlight(code, lexer, HtmlFormatter(nowrap=True))


def _relative(path: Path) -> str:
    """Spell a path inside the repository relative to its root, with forward slashes.

    Args:
        path: An absolute path inside the repository.

    Returns:
        The relative path, e.g. "tests/mvp/pass_arith.py".
    """
    return path.relative_to(ROOT).as_posix()


def parse_lines(spec: str, total: int) -> tuple[int, int]:
    """Read a `lines` argument.

    Args:
        spec: "a-b" or "a", 1-based and inclusive.
        total: How many lines the file has.

    Returns:
        The first and last line, 1-based and inclusive.

    Raises:
        SourceError: If the spec is malformed or outside the file.
    """
    match = _LINE_RANGE.match(spec)
    if not match:
        raise SourceError(f"lines={spec!r}: expected 'first-last' or a single line number")
    first = int(match.group(1))
    last = int(match.group(2) or first)
    if not 1 <= first <= last <= total:
        raise SourceError(f"lines={spec!r}: outside the file's {total} lines")
    return first, last


def cut_label(text: str, label: str) -> tuple[str, int]:
    """Cut one label's block out of an assembly listing.

    A global label's block starts at the directives just above it (`.globl`,
    `.type`, `.p2align`) and runs to the next global label, so the local `.L`
    labels inside a function stay with it. A `.L` label's block runs to the next
    label of any kind.

    Args:
        text: The whole listing.
        label: The label's name, without the colon.

    Returns:
        The block, and the line number (from 1) of its first line in `text`.

    Raises:
        SourceError: If no line defines the label.
    """
    lines = text.splitlines(keepends=True)
    start = next((i for i, line in enumerate(lines) if line.startswith(label + ":")), None)
    if start is None:
        raise SourceError(f"label {label!r} is not defined in the listing")
    local = label.startswith(LOCAL_LABEL_PREFIX)
    end = len(lines)
    for i in range(start + 1, len(lines)):
        match = _LABEL.match(lines[i])
        if match and (local or not match.group(1).startswith(LOCAL_LABEL_PREFIX)):
            end = i
            break
    if not local:
        while start > 0 and lines[start - 1].lstrip().startswith(_PRELUDE_DIRECTIVES):
            start -= 1
        # Leave the next function's directives to the next function.
        while end > start + 1 and lines[end - 1].lstrip().startswith(_PRELUDE_DIRECTIVES):
            end -= 1
    return "".join(lines[start:end]), start + 1


def cut_around(text: str, pattern: str, context: int = DEFAULT_CONTEXT) -> str:
    """Keep only the lines that match a pattern, with some lines either side.

    Runs of kept lines that are not adjacent are separated by a line holding
    `GAP_MARKER`.

    Args:
        text: The listing to cut.
        pattern: A regular expression (Python `re` syntax), searched in each line.
        context: Lines kept before and after each matching line; at least 0.

    Returns:
        The kept lines, ending in a newline.

    Raises:
        SourceError: If no line matches.
    """
    lines = text.splitlines()
    regex = re.compile(pattern)
    keep: set[int] = set()
    for i, line in enumerate(lines):
        if regex.search(line):
            keep.update(range(max(0, i - context), min(len(lines), i + context + 1)))
    if not keep:
        raise SourceError(f"no line matches {pattern!r}")
    out, previous = [], None
    for i in sorted(keep):
        if previous is not None and i != previous + 1:
            out.append(GAP_MARKER)
        out.append(lines[i])
        previous = i
    return "\n".join(out) + "\n"


class Repo:
    """The repository as one build sees it, with results cached for the build's lifetime.

    Call `close` when the build ends, to remove the temporary corpus copy.
    """

    def __init__(self, root: Path = ROOT) -> None:
        """Start with empty caches.

        Args:
            root: The repository's root directory.
        """
        self.root = root
        # Generated assembly by corpus path, so each program is compiled once per build.
        self._emitted: dict[str, str] = {}
        # CPython's (stdout, returncode) by corpus path.
        self._stdout: dict[str, tuple[str, int]] = {}
        # Parsed Python modules by path.
        self._trees: dict[str, ast.Module] = {}
        # A private copy of the corpus that CPython runs in, made on first use.
        self._sandbox: Path | None = None

    def close(self) -> None:
        """Remove the temporary corpus copy, if one was made."""
        if self._sandbox is not None:
            shutil.rmtree(self._sandbox, ignore_errors=True)
            self._sandbox = None

    # ------------------------------------------------------------- files

    def path(self, rel: str) -> Path:
        """Resolve a repository-relative path to a file that must exist.

        Args:
            rel: Path relative to the repository root, e.g. "tests/mvp/pass_arith.py".

        Returns:
            The absolute path.

        Raises:
            SourceError: If the path leaves the repository or is not a file.
        """
        path = (self.root / rel).resolve()
        if self.root not in path.parents or not path.is_file():
            raise SourceError(f"{rel}: no such file in the repository")
        return path

    def read(self, rel: str) -> str:
        """Read a repository file as text.

        Args:
            rel: Path relative to the repository root.

        Returns:
            The file's contents.
        """
        return self.path(rel).read_text(encoding="utf-8")

    def file(self, rel: str, lines: str | None = None) -> Excerpt:
        """Read a whole file, or a range of its lines.

        Args:
            rel: Path relative to the repository root.
            lines: "a-b" (1-based, inclusive) to keep only those lines, or None for all.

        Returns:
            The text and where it came from.
        """
        text = self.read(rel)
        all_lines = text.splitlines(keepends=True)
        first, last = parse_lines(lines, len(all_lines)) if lines else (1, len(all_lines))
        body = "".join(all_lines[first - 1:last])
        return Excerpt(body if body.endswith("\n") else body + "\n", _relative(self.path(rel)), first, last)

    # ----------------------------------------------------------- runtime

    def runtime_text(self) -> str:
        """Read `runtime.s`.

        Returns:
            The file's text.
        """
        return RUNTIME.read_text(encoding="utf-8")

    def runtime_symbols(self) -> list[str]:
        """List the symbols `runtime.s` exports with `.globl`, in file order, each once.

        Returns:
            The symbol names.

        Raises:
            SourceError: If the file exports nothing, which means the parse is wrong.
        """
        seen: dict[str, None] = {}
        for line in self.runtime_text().splitlines():
            match = _GLOBL.match(line)
            if match:
                seen.setdefault(match.group(1), None)
        if not seen:
            raise SourceError("runtime.s: found no .globl symbols")
        return list(seen)

    def runtime_excerpt(self, symbol: str) -> Excerpt:
        """Cut one exported helper out of `runtime.s`, with the comment block above it.

        The excerpt starts at the comment lines and directives directly above the
        symbol's label (up to a blank line) and ends before the next exported
        symbol's own comment block, so a helper's internal labels stay with it.

        Args:
            symbol: A name `runtime.s` exports with `.globl`.

        Returns:
            The helper's lines and their position in the file.

        Raises:
            SourceError: If the symbol is not exported, or exported but never defined.
        """
        exported = set(self.runtime_symbols())
        if symbol not in exported:
            raise SourceError(f"runtime.s: {symbol!r} is not among the .globl symbols")
        lines = self.runtime_text().splitlines(keepends=True)
        start = next((i for i, line in enumerate(lines) if line.startswith(symbol + ":")), None)
        if start is None:
            raise SourceError(f"runtime.s: {symbol!r} is exported but no line defines it")
        end = len(lines)
        for i in range(start + 1, len(lines)):
            match = _LABEL.match(lines[i])
            if match and match.group(1) in exported:
                end = i
                break
        begin = start
        while begin > 0 and lines[begin - 1].strip() and (
                lines[begin - 1].lstrip().startswith("#") or lines[begin - 1].lstrip().startswith(_PRELUDE_DIRECTIVES)):
            begin -= 1
        # Hand the next helper back its own header: directives, comments and blank lines above it.
        while end > start + 1 and (not lines[end - 1].strip() or lines[end - 1].lstrip().startswith("#")
                                   or lines[end - 1].lstrip().startswith(_PRELUDE_DIRECTIVES)):
            end -= 1
        return Excerpt("".join(lines[begin:end]), _relative(RUNTIME), begin + 1, end)

    # ----------------------------------------------------------- codegen

    def emitted(self, rel: str) -> str:
        """Return the assembly the real frontend and codegen emit for a program.

        Args:
            rel: The program's path relative to the repository root.

        Returns:
            The whole generated assembly file, as `aython run` would assemble it.

        Raises:
            SourceError: If the frontend refuses the program or codegen fails.
        """
        if rel not in self._emitted:
            path = self.path(rel)
            try:
                tree, variables, funcs = frontend.compile_source(path.read_text(encoding="utf-8"), str(path))
                self._emitted[rel] = codegen.generate(tree, variables, funcs)
            except (frontend.FrontendError, codegen.CodegenError) as error:
                raise SourceError(f"{rel}: the frontend refuses it: {error}") from error
        return self._emitted[rel]

    # ------------------------------------------------------------ python

    def _tree(self, rel: str) -> ast.Module:
        """Parse a Python file once per build.

        Args:
            rel: Path relative to the repository root.

        Returns:
            The module's syntax tree.
        """
        if rel not in self._trees:
            self._trees[rel] = ast.parse(self.read(rel), filename=rel)
        return self._trees[rel]

    def python_def(self, rel: str, qualname: str) -> Excerpt:
        """Cut one function or class out of a Python file, decorators included.

        Args:
            rel: Path relative to the repository root, e.g. "src/aython/codegen.py".
            qualname: The definition's dotted name inside the module: "generate",
                "Frame", or "Outer.method" for a method or nested function.

        Returns:
            The definition's source lines and their position.

        Raises:
            SourceError: If no definition has that name.
        """
        body = self._tree(rel).body
        node = None
        for part in qualname.split("."):
            node = next((n for n in body if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))
                         and n.name == part), None)
            if node is None:
                raise SourceError(f"{rel}: no function or class {qualname!r}")
            body = node.body
        first = min([node.lineno] + [d.lineno for d in node.decorator_list])
        lines = self.read(rel).splitlines(keepends=True)
        return Excerpt("".join(lines[first - 1:node.end_lineno]), rel, first, node.end_lineno)

    def _corpus_copy(self) -> Path:
        """Return a private copy of the repository's corpus directory, making it on first use.

        Returns:
            A temporary directory that holds `tests/mvp/` as the repository does.
        """
        if self._sandbox is None:
            self._sandbox = Path(tempfile.mkdtemp(prefix="docsite-corpus-"))
            shutil.copytree(self.root / CORPUS_DIR, self._sandbox / CORPUS_DIR)
        return self._sandbox

    def python_stdout(self, rel: str) -> tuple[str, int]:
        """Run a corpus program under CPython, the way the judge's oracle does.

        The interpreter is the one running the build (`sys.executable`), with the
        judge's own drivers for programs that call the file and argv builtins or
        import relatively, and the program's `# mvp-argv:` arguments. It runs in a
        temporary copy of the corpus, from that copy's root, so relative data paths
        such as "tests/mvp/data.txt" resolve and nothing is written to the repository.

        Args:
            rel: The program's path relative to the repository root; it must be
                inside `tests/mvp/`.

        Returns:
            What the program printed to stdout, and its exit status.

        Raises:
            SourceError: If the program is not in the corpus, or CPython times out.
        """
        if rel not in self._stdout:
            path = self.path(rel)
            if (self.root / CORPUS_DIR).resolve() not in path.parents:
                raise SourceError(f"{rel}: python_output runs corpus programs only (under {CORPUS_DIR.as_posix()}/)")
            sandbox = self._corpus_copy()
            source = sandbox / rel
            extra = judge.parse_argv(source)
            if judge.needs_package_shim(source):
                argv = [sys.executable, "-c", judge.PKG_DRIVER, str(source.parent), str(source.parent.parent),
                        rel, *extra]
            elif extra or judge.needs_shim(source):
                argv = [sys.executable, "-c", judge.SHIM_DRIVER, rel, *extra]
            else:
                argv = [sys.executable, rel]
            # Without this, CPython would leave __pycache__ beside imported helpers; harmless
            # in the sandbox, but the build should not depend on it.
            env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONIOENCODING="utf-8")
            try:
                done = subprocess.run(argv, cwd=sandbox, capture_output=True, timeout=PYTHON_TIMEOUT_S, env=env)
            except subprocess.TimeoutExpired as error:
                raise SourceError(f"{rel}: CPython took longer than {PYTHON_TIMEOUT_S}s") from error
            self._stdout[rel] = (done.stdout.decode("utf-8"), done.returncode)
            log.debug("ran %s under CPython: exit %d", rel, done.returncode)
        return self._stdout[rel]


def listing(excerpt: Excerpt, lang: str, repo_url: str, title: str | None = None) -> str:
    """Wrap an excerpt as the site's code listing: a highlighted block headed by where it came from.

    The result is one HTML block that starts with `<pre`, so Markdown passes it
    through untouched even when the code holds blank lines. Put it on a line of
    its own in a page.

    Args:
        excerpt: The code and its origin.
        lang: Pygments lexer name for the code.
        repo_url: The repository's GitHub URL, without a trailing slash, for the source link.
        title: Text after the file name in the header, e.g. a symbol name; None for none.

    Returns:
        The listing's HTML, ending in a newline.
    """
    anchor = f"#L{excerpt.first}-L{excerpt.last}" if excerpt.first is not None else ""
    href = f"{repo_url}/blob/main/{excerpt.path}{anchor}"
    label = escape(excerpt.path) + (f" · <b>{escape(title)}</b>" if title else "")
    lines = f'<span class="listing-lines">lines {excerpt.first}–{excerpt.last}</span>' if excerpt.first else ""
    head = f'<a class="listing-src" href="{escape(href)}"><span>{label}</span>{lines}</a>'
    return (f'<pre class="code listing" data-lang="{escape(lang)}">{head}'
            f'<code>{highlight(excerpt.text, lang)}</code></pre>\n')

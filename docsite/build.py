"""Builds the site: pages, reader data, templates and static files.

A page is Markdown under ``pages/``, listed in ``site.toml``. It is
rendered to HTML and placed in the page template. The interactive
reader (``reader`` page) is fed by ``data/examples.json``, generated
from real repo sources at build time: the frontend emits assembly for
a few corpus programs, and runtime excerpts are cut out of the actual
``runtime.s`` — never copied by hand.
"""

from __future__ import annotations

import json
import logging
import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass, field
from pathlib import Path

from jinja2 import Environment, FileSystemLoader, StrictUndefined
from markdown_it import MarkdownIt
from pygments import highlight
from pygments.formatters import HtmlFormatter
from pygments.lexers import GasLexer, PythonLexer

from aython import codegen, frontend

log = logging.getLogger(__name__)

SITE = Path(__file__).resolve().parent
PAGES = SITE / "pages"
TEMPLATES = SITE / "templates"
STATIC = SITE / "static"
CONFIG = SITE / "site.toml"
DEFAULT_OUT = Path("build/site")
MARKER = ".docsite"
NO_JEKYLL = ".nojekyll"
INDEX = "index.html"

# Corpus examples shown in the reader, with the runtime helpers each one
# exercises. Symbols must match .globl names in runtime.s; the build fails
# loudly if one goes missing, so the page can never quote dead code.
READER_EXAMPLES = [
    ("pass_arith.py", ["int_new", "int_add", "int_mul", "aython_print_obj"]),
    ("pass_if_basic.py", ["obj_lt", "obj_eq", "aython_not", "aython_print_obj"]),
    ("pass_while_sum.py", ["obj_le", "int_add", "aython_not", "aython_print_obj"]),
    ("pass_fn_fib.py", ["obj_lt", "int_sub", "aython_not", "aython_print_obj"]),
    ("pass_seq_ops.py", ["int_add", "int_mul", "obj_len", "aython_print_obj"]),
    ("pass_str_basic.py", ["str_new", "obj_getitem", "obj_slice", "obj_eq", "aython_print_obj"]),
    ("pass_dict_basic.py", ["dict_new", "obj_getitem", "obj_setitem", "obj_eq", "aython_print_obj"]),
    ("pass_for_range.py", ["obj_getitem", "obj_len", "range_new", "dict_key_at", "aython_print_obj"]),
    ("pass_try_basic.py", ["exc_push", "exc_pop", "exc_raise", "exc_check", "exc_propagate"]),
    ("pass_list_mut.py", ["list_new", "list_append", "obj_getitem", "obj_setitem", "obj_len"]),
    ("pass_alias.py", ["aython_incref", "aython_decref", "list_append"]),
]

# Pygments style for code blocks (CSS emitted once into the output).
CODE_STYLE = "tango"


@dataclass
class Page:
    """One page of the site, as ``site.toml`` lists it."""

    # URL path under the site root, without slashes; "" is the home page.
    path: str
    # Markdown file under ``pages/``.
    source: str
    # Title shown at the top of the page and in the browser tab.
    title: str
    # Shorter title for navigation (defaults to the title).
    label: str = ""
    # One or two sentences under the title.
    summary: str = ""
    # Which template variant to use: "home" or "doc".
    layout: str = "doc"

    def __post_init__(self) -> None:
        """Default the nav label to the full title."""
        if not self.label:
            self.label = self.title


@dataclass
class Site:
    """The whole site: config plus pages in navigation order."""

    # Site name shown in the header.
    title: str
    # One line under the name.
    tagline: str
    # Repository URL for the header link.
    repo: str
    # URL prefix the site is served under ("" = domain root).
    base: str = ""
    # Cache-buster for static assets (short git SHA, or "dev" off-git).
    asset_v: str = "dev"
    # Pages in navigation order.
    pages: list[Page] = field(default_factory=list)


def _asset_version() -> str:
    """Derive a cache-busting version for static asset URLs.

    Returns:
        The short git SHA when the checkout has one, else ``"dev"`` so
        local builds still produce valid (merely unversioned) URLs.
    """
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            capture_output=True,
            text=True,
            cwd=SITE.parent,
            timeout=10,
        )
    except Exception:
        return "dev"
    sha = proc.stdout.strip() if proc.returncode == 0 else ""
    return sha if sha else "dev"


def load_config() -> Site:
    """Read ``site.toml`` into a Site.

    Returns:
        The site title, tagline, repo URL and ordered pages.
    """
    raw = tomllib.loads(CONFIG.read_text(encoding="utf-8"))
    return Site(
        title=raw["title"],
        tagline=raw.get("tagline", ""),
        repo=raw.get("repo", ""),
        base=raw.get("base", ""),
        asset_v=_asset_version(),
        pages=[Page(**p) for p in raw.get("page", [])],
    )


def make_md() -> MarkdownIt:
    """Build the Markdown renderer (tables + fenced code).

    Returns:
        A configured MarkdownIt instance.
    """
    return MarkdownIt("commonmark", {"html": True}).enable("table")


def highlight_code(code: str, lang: str) -> str:
    """Render a code block to HTML with syntax highlighting.

    Args:
        code: Source text to highlight.
        lang: Lexer name: ``python`` or ``asm`` (GAS Intel syntax).

    Returns:
        An HTML fragment with the highlighted code.
    """
    lexer = PythonLexer() if lang == "python" else GasLexer()
    return highlight(code, lexer, HtmlFormatter(nowrap=False))


def runtime_excerpts(symbols: list[str]) -> dict[str, str]:
    """Cut named helper sections out of the real ``runtime.s``.

    A section runs from its ``.globl NAME`` line to the next ``.globl``
    (or ``.section``) line. Fails loudly on a missing symbol so pages
    can never quote code that no longer exists.

    Args:
        symbols: Exported symbol names to extract.

    Returns:
        Mapping of symbol name to its assembly source text.
    """
    root = SITE.parent
    text = (root / "runtime.s").read_text(encoding="utf-8")
    lines = text.splitlines(keepends=True)
    starts: dict[str, int] = {}
    order: list[tuple[int, str]] = []
    for i, line in enumerate(lines):
        match = re.match(r"\.globl\s+(\S+)", line)
        if match:
            starts[match.group(1)] = i
            order.append((i, match.group(1)))
    order.sort()
    out: dict[str, str] = {}
    for sym in symbols:
        if sym not in starts:
            raise KeyError(f"reader: {sym} not found among .globl in runtime.s")
        begin = starts[sym] - 1  # include the comment block above .globl
        while begin > 0 and not lines[begin].startswith("# --"):
            begin -= 1
        idx = next(i for i, (_, name) in enumerate(order) if name == sym)
        end = order[idx + 1][0] if idx + 1 < len(order) else len(lines)
        out[sym] = "".join(lines[begin:end]).rstrip() + "\n"
    return out


def reader_data() -> dict:
    """Generate the interactive reader's dataset from repo sources.

    For each example: the corpus source, the assembly the current
    frontend emits for it, and the highlighted runtime helpers it
    exercises — all produced now, not pasted in by hand.

    Returns:
        A JSON-serializable dict with one entry per example.
    """
    from aython.judge import find_runtime  # local import: repo layout

    root = SITE.parent
    examples = []
    wanted = sorted({s for _, syms in READER_EXAMPLES for s in syms})
    excerpts = runtime_excerpts(wanted)
    highlighted_helpers = {s: highlight_code(src, "asm") for s, src in excerpts.items()}
    for filename, syms in READER_EXAMPLES:
        path = root / "tests" / "mvp" / filename
        source = path.read_text(encoding="utf-8")
        tree, variables, funcs = frontend.compile_source(source, filename)
        asm = codegen.generate(tree, variables, funcs)
        examples.append(
            {
                "name": filename,
                "python": highlight_code(source, "python"),
                "python_raw": source,
                "asm": highlight_code(asm, "asm"),
                "helpers": [
                    {"name": s, "code": highlighted_helpers[s]} for s in syms
                ],
            }
        )
    return {"examples": examples}


def render_page(md: MarkdownIt, env: Environment, site: Site, page: Page, out_dir: Path) -> None:
    """Render one page to its ``index.html`` and write it.

    Args:
        md: Markdown renderer.
        env: Jinja environment over the templates directory.
        site: Site config for navigation.
        page: Page to render.
        out_dir: Site output root.
    """
    raw = (PAGES / page.source).read_text(encoding="utf-8")
    template = env.get_template("page.html.j2")
    body = md.render(raw)
    dest = out_dir / page.path / INDEX if page.path else out_dir / INDEX
    dest.parent.mkdir(parents=True, exist_ok=True)
    base = site.base
    nav = [{"url": f"{base}/{p.path}/" if p.path else f"{base}/", "label": p.label} for p in site.pages]
    dest.write_text(
        template.render(site=site, page=page, body=body, nav=nav),
        encoding="utf-8",
    )
    log.info("wrote %s", dest)


def render_404(env: Environment, site: Site, out_dir: Path) -> None:
    """Write a standalone ``404.html`` with working site links.

    GitHub Pages serves it for any mistyped path under the project
    root, so unlike the stock 404 it can point the reader home instead
    of stranding them. It shares the stylesheet, hence the base prefix.

    Args:
        env: Jinja environment over the templates directory.
        site: Site config for base-prefixed links.
        out_dir: Site output root.
    """
    base = site.base
    body = (
        "<p>Nothing lives at this URL. The site moved on; the link did not.</p>\n"
        f'<p><a href="{base}/">Home</a> · <a href="{base}/start/">Get started</a> · '
        f'<a href="{base}/reader/">Assembly reader</a> · <a href="{site.repo}">Repo</a></p>\n'
    )
    html = env.get_template("404.html.j2").render(site=site, body=body)
    dest = out_dir / "404.html"
    dest.write_text(html, encoding="utf-8")
    log.info("wrote %s", dest)


def build(out: Path = DEFAULT_OUT) -> None:
    """Build the whole site into static files.

    Empties ``out`` (only if it holds a previous build, marked by
    ``MARKER``), renders pages, writes reader data, copies static
    assets, and leaves ``.nojekyll`` so GitHub Pages serves files as-is.

    Args:
        out: Directory to build into.
    """
    site = load_config()
    if out.exists():
        if not (out / MARKER).exists():
            raise RuntimeError(f"refusing to empty non-build directory: {out}")
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)
    (out / MARKER).write_text("aython docsite build\n", encoding="utf-8")
    (out / NO_JEKYLL).write_text("", encoding="utf-8")

    md = make_md()
    env = Environment(loader=FileSystemLoader(str(TEMPLATES)), undefined=StrictUndefined)

    data_dir = out / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    payload = reader_data()
    (data_dir / "examples.json").write_text(json.dumps(payload), encoding="utf-8")
    log.info("wrote %s (%d examples)", data_dir / "examples.json", len(payload["examples"]))

    for page in site.pages:
        render_page(md, env, site, page, out)
    render_404(env, site, out)

    css = HtmlFormatter(style=CODE_STYLE).get_style_defs(".highlight")
    css += (
        "\n/* Our dialect is Intel-syntax GAS ([base + index*scale]); the "
        "generic GAS lexer mis-tags every such + as an error token. All "
        "1000+ err spans in the reader are that one character on valid, "
        "assembling code, so un-error it here rather than drawing red "
        "boxes around correct assembly. */\n"
        ".highlight .err { color: inherit; border: none; }\n"
    )
    (out / "static").mkdir(exist_ok=True)
    for item in STATIC.iterdir():
        shutil.copy2(item, out / "static" / item.name) if item.is_file() else None
    with (out / "static" / "code.css").open("a", encoding="utf-8") as fh:
        fh.write(css)
    log.info("built site at %s", out)

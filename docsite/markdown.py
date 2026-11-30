"""Markdown to HTML for the site's pages.

Pages are CommonMark with a few additions: tables, footnotes, `::: note`
callouts, fenced `mermaid` diagrams with a caption on the fence line, heading
anchors, `$maths$` on pages that ask for it, and two link shorthands. A link
to `/report/judge/` is rewritten to be relative to the page it is on, so the
site works under any path prefix (GitHub Pages serves it under `/aython/`),
and a link to `repo:runtime.s` points at that file on GitHub.
"""
from __future__ import annotations

from dataclasses import dataclass
from html import escape

from markdown_it import MarkdownIt
from mdit_py_plugins.anchors import anchors_plugin
from mdit_py_plugins.container import container_plugin
from mdit_py_plugins.dollarmath import dollarmath_plugin
from mdit_py_plugins.footnote import footnote_plugin

from .sources import highlight

# The fence language that marks a diagram instead of code.
MERMAID = "mermaid"
# Link prefix for a file in the repository, and where such links lead.
REPO_SCHEME = "repo:"
REPO_BLOB_PATH = "/blob/main/"
# The kinds of callout a page can use: `::: note Optional title`.
CALLOUTS = ("note", "aside", "warning", "takeaway")
# Headings that get an id and a "#" link, and the level listed in a page's table of contents.
ANCHOR_MIN_LEVEL, ANCHOR_MAX_LEVEL = 2, 3
TOC_TAG = "h2"
# What the link beside a heading shows, and what it says to a screen reader.
PERMALINK_SYMBOL = "#"
PERMALINK_LABEL = "Link to this section"
# The class the anchors plugin gives the link beside a heading.
PERMALINK_CLASS = "header-anchor"
# Lexer used when a fence names no language.
PLAIN_LEXER = "text"


@dataclass
class Rendered:
    """A page's Markdown, rendered."""

    # The page body as HTML.
    html: str
    # The page's second-level headings, as (id, text) pairs in document order.
    toc: list[tuple[str, str]]
    # Whether the page holds a diagram, so the template loads the renderer.
    has_diagram: bool
    # Whether the page holds maths, so the template loads the typesetter.
    has_math: bool


def _fence(self, tokens, idx, options, env) -> str:
    """Render a fenced block: a diagram for `mermaid`, highlighted code otherwise.

    Args:
        self: The markdown-it renderer.
        tokens: The token stream.
        idx: Index of the fence token.
        options: The parser's options. Unused.
        env: The render environment. Unused.

    Returns:
        The block's HTML. A diagram is left as text for the browser to draw;
        anything after `mermaid` on the opening line becomes its caption.
    """
    token = tokens[idx]
    language, _, rest = token.info.strip().partition(" ")
    if language == MERMAID:
        caption = f"<figcaption>{escape(rest)}</figcaption>" if rest else ""
        return f'<figure class="diagram"><pre class="mermaid">{escape(token.content)}</pre>{caption}</figure>\n'
    code = highlight(token.content, language or PLAIN_LEXER)
    return f'<pre class="code" data-lang="{escape(language)}"><code>{code}</code></pre>\n'


def _link_open(self, tokens, idx, options, env) -> str:
    """Render the opening tag of a link, expanding the two shorthands.

    Args:
        self: The markdown-it renderer.
        tokens: The token stream.
        idx: Index of the link token.
        options: The parser's options.
        env: The render environment: `root` is the relative path from the page
            to the site root, and `repo` the repository's URL.

    Returns:
        The `<a>` tag.
    """
    token = tokens[idx]
    href = token.attrGet("href") or ""
    if href.startswith(REPO_SCHEME):
        token.attrSet("href", env["repo"] + REPO_BLOB_PATH + href[len(REPO_SCHEME):])
    elif href.startswith("/") and not href.startswith("//"):
        token.attrSet("href", env["root"] + href[1:])
    if token.attrGet("class") == PERMALINK_CLASS:
        token.attrSet("aria-label", PERMALINK_LABEL)
    return self.renderToken(tokens, idx, options, env)


def _table_open(self, tokens, idx, options, env) -> str:
    """Open a table inside a wrapper that scrolls sideways on a narrow screen.

    Args:
        self: The markdown-it renderer.
        tokens: The token stream.
        idx: Index of the token.
        options: The parser's options.
        env: The render environment.

    Returns:
        The wrapper and the `<table>` tag.
    """
    return '<div class="table-wrap">' + self.renderToken(tokens, idx, options, env)


def _table_close(self, tokens, idx, options, env) -> str:
    """Close a table and its scrolling wrapper.

    Args:
        self: The markdown-it renderer.
        tokens: The token stream.
        idx: Index of the token.
        options: The parser's options.
        env: The render environment.

    Returns:
        The closing tags.
    """
    return self.renderToken(tokens, idx, options, env) + "</div>"


def _callout(self, tokens, idx, options, env) -> str:
    """Render the opening or closing of a `::: kind Title` callout.

    Args:
        self: The markdown-it renderer.
        tokens: The token stream.
        idx: Index of the container token.
        options: The parser's options. Unused.
        env: The render environment. Unused.

    Returns:
        An `<aside>` tag carrying the callout's kind, with its title if it has one.
    """
    token = tokens[idx]
    if token.nesting != 1:
        return "</aside>\n"
    kind, _, title = token.info.strip().partition(" ")
    heading = f'<p class="callout-title">{escape(title)}</p>' if title else ""
    return f'<aside class="callout {kind}">{heading}\n'


def make_parser(math: bool = False) -> MarkdownIt:
    """Build the Markdown parser pages are rendered with.

    Args:
        math: Whether `$...$` and `$$...$$` are maths. Off by default, because a
            page about shells and assembly says "$" for other reasons; a page
            turns it on with `math = true` in `site.toml`.

    Returns:
        A parser with the site's extensions and render rules installed.
    """
    md = MarkdownIt("commonmark", {"html": True, "typographer": True}).enable(["table", "replacements", "smartquotes"])
    md.use(anchors_plugin, min_level=ANCHOR_MIN_LEVEL, max_level=ANCHOR_MAX_LEVEL,
           permalink=True, permalinkSymbol=PERMALINK_SYMBOL)
    md.use(footnote_plugin)
    if math:
        md.use(dollarmath_plugin, allow_labels=False, double_inline=False)
    for kind in CALLOUTS:
        md.use(container_plugin, name=kind, render=_callout)
    md.add_render_rule("fence", _fence)
    md.add_render_rule("link_open", _link_open)
    md.add_render_rule("table_open", _table_open)
    md.add_render_rule("table_close", _table_close)
    return md


def _heading_text(children: list) -> str:
    """Return a heading's text, without the "#" link the anchors plugin appends.

    Args:
        children: The heading's inline tokens.

    Returns:
        The words of the heading, code spans included.
    """
    words, inside_permalink = [], False
    for child in children:
        if child.type == "link_open" and child.attrGet("class") == PERMALINK_CLASS:
            inside_permalink = True
        elif child.type == "link_close" and inside_permalink:
            inside_permalink = False
        elif not inside_permalink and child.type in ("text", "code_inline"):
            words.append(child.content)
    return "".join(words).strip()


def _toc(tokens: list) -> list[tuple[str, str]]:
    """Collect a page's table of contents from its tokens.

    Args:
        tokens: The page's block tokens, after the anchors plugin has run.

    Returns:
        The (id, text) of every second-level heading, in order.
    """
    return [(token.attrGet("id") or "", _heading_text(tokens[i + 1].children or []))
            for i, token in enumerate(tokens) if token.type == "heading_open" and token.tag == TOC_TAG]


def render(md: MarkdownIt, text: str, root: str, repo: str) -> Rendered:
    """Render one page.

    Args:
        md: A parser from `make_parser`.
        text: The page's Markdown, after templating.
        root: Relative path from the page to the site root, ending in "/" or empty.
        repo: URL of the repository on GitHub, without a trailing slash.

    Returns:
        The page's HTML and what the template needs to know about it.
    """
    env = {"root": root, "repo": repo}
    tokens = md.parse(text, env)
    html = md.renderer.render(tokens, md.options, env)
    return Rendered(
        html=html,
        toc=_toc(tokens),
        has_diagram='class="mermaid"' in html,
        has_math='class="math' in html,
    )


def render_inline(md: MarkdownIt, text: str, root: str = "", repo: str = "") -> str:
    """Render a single line of Markdown, without a surrounding paragraph.

    Args:
        md: A parser from `make_parser`.
        text: One line of Markdown.
        root: Relative path from the page it will appear on to the site root,
            for `/...` links; "" when it is not known.
        repo: URL of the repository on GitHub, for `repo:` links.

    Returns:
        The line as HTML.
    """
    return md.renderInline(text, {"root": root, "repo": repo})

"""Builds the site: pages, templates, static files and build-time data into one directory.

A page is a Markdown file under `pages/`, listed in `site.toml`. It is first
run through Jinja, so it can quote numbers and code from the repository
instead of repeating them (`data.*` from `docsite/figures/`, and the helpers in
`docsite/helpers.py`), then rendered to HTML and placed in the page template.

Jinja's usual delimiters collide with the braces in code samples and
diagrams, so pages use square ones: `[[ value ]]`, `[% for ... %]`, `[# note #]`.

Every URL a page writes is relative to that page, so the same output works
under GitHub Pages' `/aython/` prefix and at the root of a local server. The
one exception is `404.html`, which GitHub Pages serves at whatever path was
mistyped; its links start with `base` from `site.toml`.

The build assembles the site in a staging directory of its own and swaps it
in only when everything succeeded, so a failed build leaves the previous site
in place and builds into different output directories can run at once.
"""
from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import shutil
import tomllib
from dataclasses import dataclass
from functools import partial
from pathlib import Path
from urllib.parse import unquote, urlsplit

from jinja2 import Environment, FileSystemLoader, StrictUndefined

from .figures import Context, collect_all
from .helpers import PageHelpers
from .markdown import make_parser, render, render_inline
from .sources import ROOT, Repo, SourceError

log = logging.getLogger(__name__)

SITE = Path(__file__).resolve().parent
PAGES = SITE / "pages"
TEMPLATES = SITE / "templates"
STATIC = SITE / "static"
CONFIG = SITE / "site.toml"
# Where the site is built unless the caller says otherwise. `build/` is ignored by git.
DEFAULT_OUT = ROOT / "build" / "site"

PAGE_TEMPLATE = "page.html.j2"
# Left in the output directory by a build. A directory without it is not ours to delete.
MARKER = ".docsite"
# Tells GitHub Pages to serve the files as they are, without running Jekyll over them.
NO_JEKYLL = ".nojekyll"
# Appended to the output directory's name, with the process id, for the directory a
# build is assembled in; the id keeps two builds from sharing one.
STAGING_SUFFIX = ".staging"
# File name a page is written under, so its URL is the directory.
INDEX = "index.html"
# The page GitHub Pages shows for a path that does not exist: its source under
# pages/ (not listed in site.toml, so it is in no navigation) and its output name.
NOT_FOUND_SOURCE = "404.md"
NOT_FOUND_OUTPUT = "404.html"
# Directory names inside the output.
STATIC_DIR, DATA_DIR = "static", "data"
# Reading speed used for the "minutes" shown on a page, in words per minute.
WORDS_PER_MINUTE = 230
# Hex digits of the static files' hash appended to their URLs, so a browser
# refetches them when they change and not otherwise.
VERSION_DIGITS = 10
# Layouts: the report's pages are numbered and linked in sequence.
REPORT_LAYOUT, DOC_LAYOUT, HOME_LAYOUT = "report", "doc", "home"
LAYOUTS = (HOME_LAYOUT, DOC_LAYOUT, REPORT_LAYOUT)

_TAG = re.compile(r"<[^>]+>")
# href="..." and src="..." in the built HTML, for the link check.
_URL_ATTR = re.compile(r'\b(?:href|src)="([^"]*)"')
# id="..." in the built HTML, for checking #fragment links.
_ID_ATTR = re.compile(r'\bid="([^"]+)"')
# URL schemes and prefixes the link check leaves alone: they leave the site.
_EXTERNAL = ("http://", "https://", "mailto:", "data:", "//")


class BuildError(Exception):
    """The site cannot be built as its sources stand."""


@dataclass
class Page:
    """One page of the site, as `site.toml` lists it."""

    # URL path under the site root, without slashes at either end; "" is the home page.
    path: str
    # Markdown file under `pages/`.
    source: str
    # Title shown at the top of the page and in the browser tab.
    title: str
    # Shorter title for navigation.
    label: str
    # One or two sentences under the title, also used as the page description.
    summary: str
    # Which page template variant to use: "home", "doc" or "report".
    layout: str
    # Whether `$...$` on this page is maths, typeset with KaTeX.
    math: bool = False
    # Position among the report's chapters, counted from 0; None outside the report.
    chapter: int | None = None
    # The path back to the site root, when it is not derived from `path` (the 404 page).
    root_override: str | None = None

    @property
    def url(self) -> str:
        """The page's path from the site root.

        Returns:
            The path ending in "/", or "" for the home page.
        """
        return f"{self.path}/" if self.path else ""

    @property
    def root(self) -> str:
        """The relative path from this page back to the site root.

        Returns:
            "" for the home page, otherwise "../" repeated once per path segment, or
            `root_override` when it is set.
        """
        if self.root_override is not None:
            return self.root_override
        return "../" * len(self.path.split("/")) if self.path else ""


def load_config() -> tuple[dict, list[Page]]:
    """Read `site.toml`.

    Returns:
        The site-wide settings, and the pages in the order they are listed,
        with the report's pages numbered in that order.

    Raises:
        BuildError: If a page names an unknown layout, a missing source, or a path twice.
    """
    config = tomllib.loads(CONFIG.read_text(encoding="utf-8"))
    pages, chapter, seen = [], 0, set()
    for entry in config.pop("page"):
        page = Page(label=entry.pop("label", entry["title"]), **entry)
        if page.layout not in LAYOUTS:
            raise BuildError(f"site.toml: page {page.path!r} has layout {page.layout!r}; use one of {LAYOUTS}")
        if not (PAGES / page.source).is_file():
            raise BuildError(f"site.toml: page {page.path!r} names pages/{page.source}, which does not exist")
        if page.path in seen:
            raise BuildError(f"site.toml: path {page.path!r} is listed twice")
        seen.add(page.path)
        if page.layout == REPORT_LAYOUT:
            page.chapter, chapter = chapter, chapter + 1
        pages.append(page)
    listed = {p.source for p in pages} | {NOT_FOUND_SOURCE}
    for source in sorted(p.relative_to(PAGES).as_posix() for p in PAGES.rglob("*.md")):
        if source not in listed:
            log.warning("pages/%s is not listed in site.toml and is not built", source)
    return config, pages


def _static_version() -> str:
    """Hash every static file, for cache-busting their URLs.

    Returns:
        The first `VERSION_DIGITS` hex digits of a SHA-256 over the files' paths and contents.
    """
    digest = hashlib.sha256()
    for path in sorted(p for p in STATIC.rglob("*") if p.is_file()):
        digest.update(path.relative_to(STATIC).as_posix().encode())
        digest.update(path.read_bytes())
    return digest.hexdigest()[:VERSION_DIGITS]


def _is_ours(directory: Path) -> bool:
    """Say whether a directory may be replaced: it is missing, empty, or an earlier build.

    Args:
        directory: The directory in question.

    Returns:
        True when replacing it cannot destroy anything a build did not make.
    """
    return not directory.exists() or not any(directory.iterdir()) or (directory / MARKER).exists()


def _staging(out: Path) -> Path:
    """Create an empty directory next to the output, to build into.

    Args:
        out: The directory the finished site will be moved to.

    Returns:
        The staging directory, holding only the build marker and `.nojekyll`.

    Raises:
        BuildError: If `out` exists and was not made by a build.
    """
    if not _is_ours(out):
        raise BuildError(f"{out} exists and was not made by docsite; refusing to replace it")
    staging = out.with_name(f"{out.name}{STAGING_SUFFIX}-{os.getpid()}")
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)
    (staging / MARKER).write_text("Built by `uv run docsite build`. Safe to delete.\n", encoding="utf-8")
    (staging / NO_JEKYLL).write_text("", encoding="utf-8")
    return staging


def _publish(staging: Path, out: Path) -> None:
    """Replace the output directory with a finished build.

    Args:
        staging: The directory the site was built into.
        out: Where it belongs.
    """
    if out.exists():
        shutil.rmtree(out)
    staging.rename(out)


def _minutes(html: str) -> int:
    """Estimate how long a page takes to read.

    Args:
        html: The page body.

    Returns:
        Whole minutes, at least one.
    """
    words = len(_TAG.sub(" ", html).split())
    return max(1, round(words / WORDS_PER_MINUTE))


def _content_env() -> Environment:
    """Make the Jinja environment page sources are rendered in, with square delimiters.

    Returns:
        The environment. Undefined names fail the build.
    """
    return Environment(loader=FileSystemLoader(PAGES), undefined=StrictUndefined,
                       variable_start_string="[[", variable_end_string="]]",
                       block_start_string="[%", block_end_string="%]",
                       comment_start_string="[#", comment_end_string="#]",
                       trim_blocks=True, lstrip_blocks=True, keep_trailing_newline=True)


def _check_links(staging: Path) -> None:
    """Check that every relative link and asset in the built site leads somewhere.

    A link `a/b/` must reach a directory with an index.html, any other link a
    file, and a `#fragment` an id on the target page. `404.html` is skipped: its
    links start with the site's base path and only resolve once deployed.

    Args:
        staging: The built site.

    Raises:
        BuildError: Listing every broken link.
    """
    ids: dict[Path, set[str]] = {}
    pages = [p for p in staging.rglob("*.html") if p.name != NOT_FOUND_OUTPUT]
    for page in pages:
        ids[page.resolve()] = set(_ID_ATTR.findall(page.read_text(encoding="utf-8")))
    broken = []
    for page in pages:
        for url in _URL_ATTR.findall(page.read_text(encoding="utf-8")):
            if not url or url.startswith(_EXTERNAL):
                continue
            parts = urlsplit(url)
            target = page.resolve() if not parts.path else (page.parent / unquote(parts.path)).resolve()
            if target.is_dir():
                target = target / INDEX
            if not target.is_file():
                broken.append(f"{page.relative_to(staging)}: {url}")
            elif parts.fragment and target.suffix == ".html" and parts.fragment not in ids.get(target, set()):
                broken.append(f"{page.relative_to(staging)}: {url} (no such id)")
    if broken:
        raise BuildError("broken links:\n  " + "\n  ".join(broken))


def build(out: Path = DEFAULT_OUT) -> int:
    """Build the whole site.

    Args:
        out: Directory to build into. It is replaced when the build succeeds.

    Returns:
        The number of pages written, the 404 page included.

    Raises:
        BuildError: If a page, a helper or a figure module fails; the message names it.
    """
    out = out.resolve()
    config, pages = load_config()
    parsers = {False: make_parser(math=False), True: make_parser(math=True)}
    repo = Repo()
    staging = None
    try:
        ctx = Context(repo=repo, root=ROOT, inline=partial(render_inline, parsers[False]))
        try:
            data, published = collect_all(ctx)
        except SourceError as error:
            raise BuildError(f"figure data: {error}") from error

        staging = _staging(out)
        shutil.copytree(STATIC, staging / STATIC_DIR)
        (staging / DATA_DIR).mkdir()
        for name in published:
            (staging / DATA_DIR / f"{name}.json").write_text(json.dumps(data[name]), encoding="utf-8")

        templates = Environment(loader=FileSystemLoader(TEMPLATES), undefined=StrictUndefined, autoescape=True,
                                trim_blocks=True, lstrip_blocks=True)
        content = _content_env()
        template = templates.get_template(PAGE_TEMPLATE)
        chapters = [p for p in pages if p.layout == REPORT_LAYOUT]
        version = _static_version()
        base = config.get("base", "").rstrip("/")
        not_found = Page(path="404", source=NOT_FOUND_SOURCE, title="Not found", label="Not found",
                         summary="Nothing lives at this address.", layout=DOC_LAYOUT, root_override=base + "/")

        for page in [*pages, not_found]:
            md = parsers[page.math]
            helpers = PageHelpers(repo, md, page.root, config["repo"], page.source).as_dict()
            try:
                text = content.get_template(page.source).render(data=data, site=config, page=page, root=page.root,
                                                                pages=pages, chapters=chapters, **helpers)
            except Exception as error:
                raise BuildError(f"pages/{page.source}: {type(error).__name__}: {error}") from error
            rendered = render(md, text, page.root, config["repo"])
            neighbours = {"previous": None, "next": None}
            if page.chapter is not None:
                neighbours["previous"] = chapters[page.chapter - 1] if page.chapter > 0 else None
                neighbours["next"] = chapters[page.chapter + 1] if page.chapter + 1 < len(chapters) else None
            html = template.render(site=config, page=page, pages=pages, chapters=chapters, root=page.root,
                                   content=rendered.html, toc=rendered.toc, has_diagram=rendered.has_diagram,
                                   has_math=rendered.has_math, minutes=_minutes(rendered.html), version=version,
                                   **neighbours)
            target = staging / NOT_FOUND_OUTPUT if page is not_found else staging / page.path / INDEX
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(html, encoding="utf-8")
        _check_links(staging)
        _publish(staging, out)
        staging = None
    finally:
        repo.close()
        if staging is not None and staging.exists():
            shutil.rmtree(staging, ignore_errors=True)
    log.info("Built %d pages into %s", len(pages) + 1, out)
    return len(pages) + 1

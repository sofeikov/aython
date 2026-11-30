"""The overview pages' data: the command lines, the subset's vocabulary, CI's fixed counts, page headings.

Everything here is read from the code that defines it, so the home page, Get
started, the report overview and the glossary cannot drift from the tools:

- "commands": every command of `aython` and `docsite`, with its arguments and
  options, read from the Typer apps themselves (`aython.cli.app`,
  `docsite.cli.app`).
- "subset": the builtins, methods, exception kinds and `isinstance` type names
  the frontend admits, read from its own tables (`frontend.BUILTIN_CALLABLES`,
  `METHOD_ARITIES`, `EXC_KINDS`, `ISINSTANCE_BITS`). Methods are grouped by
  receiver here, because the frontend's table is untyped; the grouping must
  cover the table exactly, or the build stops.
- "ci": the fuzzer runs and the stdlib-census floor in `.github/workflows/ci.yml`.
- "headings": the `##`/`###` ids of every page, so a page can link to a section
  of another page only when that section exists (the glossary uses this).
- "readme": the figures `README.md` quotes, checked against the repository.
  README is static Markdown that GitHub renders, so it cannot read build-time
  data; instead the build fails when one of its figures is out of date, naming
  the sentence to change.

Pages: `data.overview.commands`, `data.overview.subset.builtins`,
`data.overview.ci.fuzz_programs`, `data.overview.headings["report/objects"]`.
Not published as JSON: no widget reads it.
"""
from __future__ import annotations

import logging
import re
import tomllib
from pathlib import Path

import typer.main

from aython import frontend
from aython.cli import app as aython_app
from docsite.cli import app as docsite_app

from ..markdown import make_parser
from ..sources import ROOT, SourceError
from . import bench as bench_figures
from . import census as census_figures
from . import corpus as corpus_figures

log = logging.getLogger(__name__)

# The site's page list, and the directory page sources live in.
SITE_TOML = Path("docsite") / "site.toml"
PAGES_DIR = Path("docsite") / "pages"
# The workflow whose fixed counts pages quote.
CI_WORKFLOW = Path(".github") / "workflows" / "ci.yml"
# A fuzzer step in ci.yml: `uv run aython fuzz --count 150 --seed 7`.
FUZZ_STEP = re.compile(r"aython fuzz --count (\d+) --seed (\d+)")
# The heading tags whose ids a page may link to (the anchors plugin gives h2 and h3 ids).
LINKABLE_HEADINGS = ("h2", "h3")
# The two command-line programs, by the name a user types after `uv run`.
TOOLS = (("aython", aython_app), ("docsite", docsite_app))
# Option names every command has, left out of the per-command lists and said once on the page.
COMMON_OPTIONS = ("verbose",)

# Which receiver takes which method, in the order the design doc lists them
# (docs/core-design.md, "Methods"). `pop`, `remove` and `update` appear under more
# than one receiver: the frontend admits a name once, whatever the receiver, and
# the runtime dispatches on the receiver's type tag.
METHODS_BY_RECEIVER = {
    "str": ["split", "join", "find", "replace", "strip", "lstrip", "rstrip", "upper", "lower",
            "startswith", "endswith", "splitlines", "count"],
    "list": ["append", "extend", "pop", "remove"],
    "set": ["add", "remove", "discard", "pop", "update", "intersection", "union", "difference",
            "symmetric_difference", "issubset", "issuperset", "clear", "copy", "isdisjoint",
            "difference_update", "intersection_update", "symmetric_difference_update"],
    "dict": ["get", "pop", "keys", "values", "items", "update", "setdefault"],
}

# Builtins in the order a reader meets them: output and sizes, numbers and
# sequences, then program input and exit. Anything the frontend admits that is
# missing here is appended at the end, so the list is never short.
BUILTIN_ORDER = ("print", "len", "range", "repr", "isinstance", "chr", "ord", "abs", "sum", "min", "max",
                 "sorted", "reversed", "enumerate", "zip", "set", "read_file", "write_file", "append_file",
                 "argv", "exit")
# The kind id that means "catch everything" (bare `except:` or `except Exception:`).
CATCH_ALL_KIND = 0

# Rounding for the runtime's line count in README.md, which says "about N lines":
# to the nearest thousand, so an ordinary runtime change does not move it.
README_LINES_ROUNDING = -3
# The file whose quoted figures are checked, and the benchmark programs whose
# recorded ratios it quotes.
README = Path("README.md")
README_BENCH = ("sum10m.py", "fib30.py")


def _command_rows(tool: str, app: typer.Typer) -> list[dict]:
    """Describe every command of one Typer app.

    Args:
        tool: The program's name, as typed after `uv run` (`aython`, `docsite`).
        app: The Typer application.

    Returns:
        One entry per command, in registration order: "tool", "name", "usage"
        (the command with its arguments as a user writes them), "help" (the first
        line of its docstring), "arguments" and "options" (each "name", "flag",
        "default" as text or "", "help", "is_flag").
    """
    group = typer.main.get_command(app)
    rows = []
    for name, command in group.commands.items():
        arguments, options = [], []
        for param in command.params:
            if param.name in COMMON_OPTIONS:
                continue
            entry = {
                "name": param.name,
                "flag": param.opts[0] if param.param_type_name == "option" else param.name.upper(),
                "default": _default_text(param.default),
                "help": param.help or "",
                "is_flag": bool(getattr(param, "is_flag", False)),
            }
            (options if param.param_type_name == "option" else arguments).append(entry)
        usage = " ".join([tool, name] + [_argument_usage(param) for param in command.params
                                         if param.param_type_name == "argument"])
        rows.append({
            "tool": tool,
            "name": name,
            "usage": usage,
            "help": (command.help or "").strip().splitlines()[0],
            "arguments": arguments,
            "options": options,
        })
    if not rows:
        raise SourceError(f"overview: {tool} has no commands")
    return rows


def _argument_usage(param) -> str:
    """Spell one positional argument the way a usage line does.

    Args:
        param: A Click argument.

    Returns:
        `SOURCE`, `[FILES]...` for an optional list, `FILES...` for a required one.
    """
    name = param.name.upper()
    if param.nargs == -1:
        return f"{name}..." if param.required else f"[{name}...]"
    return name if param.required else f"[{name}]"


def _default_text(value: object) -> str:
    """Spell an option's default for a table.

    Args:
        value: The default Click reports.

    Returns:
        "" for no default or a false flag; for an absolute path under the
        repository (`docsite`'s defaults are), the path relative to its root;
        otherwise the value as text.
    """
    if value is None or value is False:
        return ""
    if isinstance(value, Path) and value.is_absolute() and value.is_relative_to(ROOT):
        return value.relative_to(ROOT).as_posix()
    if isinstance(value, Path):
        return value.as_posix()
    return str(value)


def _subset() -> dict:
    """Read the frontend's vocabulary.

    Returns:
        "builtins": admitted builtin call names in reading order; "methods": the
        receivers with their methods; "method_count": distinct method names;
        "exceptions": kind names with their runtime ids (catch-all first);
        "isinstance": admitted type names.

    Raises:
        SourceError: If the receiver grouping does not cover the frontend's
            method table exactly.
    """
    admitted = set(frontend.METHOD_ARITIES)
    grouped = {name for names in METHODS_BY_RECEIVER.values() for name in names}
    if grouped != admitted:
        missing = sorted(admitted - grouped)
        extra = sorted(grouped - admitted)
        raise SourceError("overview: METHODS_BY_RECEIVER in docsite/figures/overview.py does not match "
                          f"frontend.METHOD_ARITIES (missing {missing}, not admitted {extra})")
    builtins = [name for name in BUILTIN_ORDER if name in frontend.BUILTIN_CALLABLES]
    builtins += sorted(frontend.BUILTIN_CALLABLES - set(builtins))
    kinds = [{"name": name, "id": kind_id} for name, kind_id in frontend.EXC_KINDS.items()]
    return {
        "builtins": builtins,
        "methods": [{"receiver": receiver, "names": names} for receiver, names in METHODS_BY_RECEIVER.items()],
        "method_count": len(admitted),
        "exceptions": kinds,
        "raisable": [k["name"] for k in kinds if k["id"] != CATCH_ALL_KIND],
        "isinstance": list(frontend.ISINSTANCE_BITS),
    }


def _ci(root: Path) -> dict:
    """Read the fixed counts CI runs with.

    Args:
        root: The repository root.

    Returns:
        "fuzz": each fuzzer step's "count" and "seed"; "fuzz_programs": their
        total, the number of generated programs every CI run checks.

    Raises:
        SourceError: If the workflow has no fuzzer step.
    """
    text = (root / CI_WORKFLOW).read_text(encoding="utf-8")
    runs = [{"count": int(count), "seed": int(seed)} for count, seed in FUZZ_STEP.findall(text)]
    if not runs:
        raise SourceError(f"overview: no `aython fuzz --count N --seed S` step in {CI_WORKFLOW.as_posix()}")
    return {"fuzz": runs, "fuzz_programs": sum(run["count"] for run in runs)}


def _headings(root: Path) -> dict[str, list[str]]:
    """List the section ids of every page in site.toml.

    The page sources are parsed as Markdown before templating, which gives the
    same ids the build gives as long as a heading's text holds no template
    expression (none does).

    Args:
        root: The repository root.

    Returns:
        Page path (as in site.toml, "" for home) to the ids of its h2 and h3
        headings, in document order.

    Raises:
        SourceError: If site.toml lists no pages.
    """
    config = tomllib.loads((root / SITE_TOML).read_text(encoding="utf-8"))
    pages = config.get("page", [])
    if not pages:
        raise SourceError(f"overview: {SITE_TOML.as_posix()} lists no pages")
    md = make_parser()
    headings = {}
    for page in pages:
        source = root / PAGES_DIR / page["source"]
        text = source.read_text(encoding="utf-8") if source.is_file() else ""
        tokens = md.parse(text, {"root": "", "repo": ""})
        headings[page["path"]] = [t.attrGet("id") for t in tokens
                                  if t.type == "heading_open" and t.tag in LINKABLE_HEADINGS and t.attrGet("id")]
    return headings


def _readme_facts(root: Path, corpus_counts: dict[str, int], census: tuple[int, int], runtime_lines: int,
                  fuzz_programs: int, ratios: dict[str, float]) -> list[dict]:
    """Check the figures README.md quotes against the repository.

    Args:
        root: The repository root.
        corpus_counts: Corpus files per expectation kind.
        census: Accepted and total files of the latest stdlib census entry.
        runtime_lines: Lines in runtime.s.
        fuzz_programs: Generated programs CI's fuzzer steps check, in total.
        ratios: Recorded ELF/CPython ratio per benchmark program, first machine.

    Returns:
        One entry per checked figure: "text" (what README.md must say) and "what".

    Raises:
        SourceError: Naming every figure README.md gets wrong.
    """
    readme = (root / README).read_text(encoding="utf-8")
    accepted, total = census
    facts = [{"text": f"{n} `{kind}`", "what": f"corpus files marked {kind}"} for kind, n in corpus_counts.items()]
    facts.append({"text": f"{accepted} of {total}", "what": "stdlib files the latest census accepts"})
    facts.append({"text": f"about {round(runtime_lines, README_LINES_ROUNDING):,} lines",
                  "what": "runtime.s size, to the nearest thousand"})
    facts.append({"text": f"{fuzz_programs} generated programs", "what": "programs CI's fuzzer steps check"})
    for program in README_BENCH:
        if program not in ratios:
            raise SourceError(f"overview: README.md quotes {program}, which has no recorded result in bench/results/")
        facts.append({"text": f"`{program}` at {ratios[program]:.2f}x", "what": f"the recorded ratio of {program}"})
    wrong = [fact for fact in facts if fact["text"] not in readme]
    if wrong:
        listed = "; ".join(f"{fact['what']}: README.md should say \"{fact['text']}\"" for fact in wrong)
        raise SourceError(f"overview: README.md is out of date ({listed})")
    return facts


def collect(ctx) -> dict:
    """Gather the overview pages' data and check README.md's figures.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "commands", "subset", "ci", "headings" and "readme", as described in the
        module docstring.

    Raises:
        SourceError: If a source has nothing to read, the method grouping is out
            of step with the frontend, or README.md quotes a stale figure.
    """
    commands = [row for tool, app in TOOLS for row in _command_rows(tool, app)]
    # README is checked against the very numbers the site shows: the corpus and
    # census modules' own parses (called directly, so no build order is assumed).
    latest = census_figures.collect(ctx)["latest"]
    ratios = {name: row["ratio"] for name, row in bench_figures.collect(ctx)["by_program"].items()}
    runtime_lines = len(ctx.repo.runtime_text().splitlines())
    ci = _ci(ctx.root)
    readme = _readme_facts(ctx.root, corpus_figures.collect(ctx)["counts"], (latest["accepted"], latest["total"]),
                           runtime_lines, ci["fuzz_programs"], ratios)
    log.debug("overview: %d commands, README figures checked: %d", len(commands), len(readme))
    return {
        "commands": commands,
        "subset": _subset(),
        "ci": ci,
        "headings": _headings(ctx.root),
        "readme": readme,
    }

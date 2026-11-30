"""The subset the frontend admits: its tables, what it returns, and the exact refusal for every reject program.

Everything comes from running the real `aython.frontend` at build time:

- the tables it checks against (`EXC_KINDS`, `BUILTIN_ARITIES`,
  `METHOD_ARITIES`, `ISINSTANCE_BITS`, the import constants), read from the module;
- for a few corpus programs, the variable list and function table
  `compile_source` returns, and the merged tree printed back as Python with
  `ast.unparse`, so a page can show what import flattening and class
  flattening did;
- the C3 method resolution order and chosen `__init__` of every class in one
  multiple-inheritance program;
- for every `reject` program in tests/mvp/, the message the frontend refuses
  it with, which of its three stages refused it (parsing, import flattening,
  checking), and the frontend function and line that raised the refusal. The
  three stages are run one by one exactly as `compile_source` chains them, and
  the message must equal what `compile_source` itself raises.

Pages: `data.subset.refusals` (a list), `data.subset.counts`, `data.subset.tables`,
`data.subset.compiled`, `data.subset.merged`, `data.subset.mro`.
Widgets: data/subset.json, read by static/widgets/refusals.js.
"""
from __future__ import annotations

import ast
import traceback
from collections import Counter
from pathlib import Path

from aython import frontend, judge

from ..sources import CORPUS_DIR, PYTHON_LEXER, SourceError, highlight

PUBLISH = True

# Stages of `frontend.compile_source`, in the order it runs them.
STAGE_PARSE = "parse"
STAGE_IMPORTS = "imports"
STAGE_CHECK = "check"
STAGE_LABELS = {
    STAGE_PARSE: "parsing (parse_source)",
    STAGE_IMPORTS: "import flattening (_expand_imports)",
    STAGE_CHECK: "checking (check_program)",
}
# The frontend function that raised a refusal decides the category the widget
# files it under. Names not listed fall into OTHER.
CATEGORIES = {
    "Statements": {"check_statement", "_check_assign", "_check_multi_assign", "_check_annassign",
                   "_check_augassign", "_check_expr_statement", "_check_while", "_check_for", "_check_delete",
                   "_check_unpack_target", "_check_subscript_store_target", "_check_attr_store_target"},
    "Expressions": {"check_expr", "_check_constant", "_check_joinedstr", "_check_binop", "_check_unaryop",
                    "_check_boolop", "_check_compare", "_check_index", "_check_subscript_load",
                    "_check_attr_load", "_check_comp_generators", "_check_comp_target"},
    "Names and scope": {"_check_name_load", "_remember"},
    "Calls and builtins": {"_check_call", "_check_method_call", "_check_isinstance_types", "_check_class_call"},
    "Functions": {"_register_def", "_check_def", "_check_return"},
    "Classes": {"_register_class", "_register_class_bases", "_register_class_value", "_check_class",
                "_check_slots_decl", "_linearize_bases", "_c3_merge"},
    "Exceptions": {"_check_try", "_check_raise", "parse_source"},
}
# Refusals raised while flattening imports (see `_category`).
IMPORTS = "Imports"
OTHER = "Other"
# The order categories are listed in.
CATEGORY_ORDER = [*CATEGORIES, IMPORTS, OTHER]
# Programs whose compile results a page shows: the variable list and function table.
COMPILED = ("pass_arith.py", "pass_fn_fib.py", "pass_class_basic.py", "pass_import_from.py")
# Programs whose merged tree a page shows, printed back as Python.
MERGED = ("pass_import_from.py", "pass_class_basic.py")
# The multiple-inheritance program whose class orders a page shows.
MRO_PROGRAM = "pass_multi_bases.py"


def _raise_site(error: BaseException) -> tuple[str, int]:
    """Find the frontend function, and the line in it, that raised an error.

    Args:
        error: A `FrontendError` with its traceback.

    Returns:
        The innermost frame in src/aython/frontend.py: its function name and line number.

    Raises:
        SourceError: If no frame of the traceback is in the frontend.
    """
    own = Path(frontend.__file__).resolve()
    frames = [f for f in traceback.extract_tb(error.__traceback__) if Path(f.filename).resolve() == own]
    if not frames:
        raise SourceError(f"refusal {error} was not raised inside frontend.py")
    return frames[-1].name, frames[-1].lineno


def _refuse(path: Path) -> tuple[str, str, str, int]:
    """Run the frontend's stages one by one over a program that must be refused.

    Args:
        path: A corpus file.

    Returns:
        (message, stage, raising function, raising line).

    Raises:
        SourceError: If the program is accepted, or the staged run disagrees with
            `compile_source`.
    """
    text = path.read_text(encoding="utf-8")
    stage = STAGE_PARSE
    try:
        tree = frontend.parse_source(text, str(path))
        stage = STAGE_IMPORTS
        merged = frontend._expand_imports(tree, str(path))
        stage = STAGE_CHECK
        frontend.check_program(merged)
    except frontend.FrontendError as error:
        staged = error
    else:
        raise SourceError(f"{path.name}: a reject program, but the frontend accepts it")
    try:
        frontend.compile_source(text, str(path))
    except frontend.FrontendError as error:
        if str(error) != str(staged):
            raise SourceError(f"{path.name}: staged run says {staged}, compile_source says {error}") from error
    function, line = _raise_site(staged)
    return str(staged), stage, function, line


def _category(function: str) -> str:
    """File a refusal under a category by the function that raised it.

    Args:
        function: Name of a function in src/aython/frontend.py.

    Returns:
        `IMPORTS` for the import flattener's functions, else a key of
        `CATEGORIES`, or `OTHER`.
    """
    if function.startswith(("do_", "_do_", "load_", "expand_", "transform_", "check_delete", "_check_prefix")):
        return IMPORTS
    return next((name for name, functions in CATEGORIES.items() if function in functions), OTHER)


def _refusals(root: Path) -> list[dict]:
    """Collect the refusal of every reject program in the corpus.

    Args:
        root: The repository root.

    Returns:
        One dict per program, in file-name order.

    Raises:
        SourceError: If there are no reject programs.
    """
    out = []
    for path in sorted((root / CORPUS_DIR).glob("*.py")):
        kind, detail = judge.parse_expectation(path)
        if kind != judge.EXPECT_REJECT:
            continue
        message, stage, function, line = _refuse(path)
        source = path.read_text(encoding="utf-8")
        out.append({
            "name": path.name,
            "path": path.relative_to(root).as_posix(),
            "wanted": detail,
            "message": message,
            "feature": message.removeprefix(frontend.UNSUPPORTED_PREFIX).strip(),
            "stage": stage,
            "function": function,
            "line": line,
            "category": _category(function),
            "source": highlight(source, PYTHON_LEXER).rstrip("\n").split("\n"),
        })
    if not out:
        raise SourceError("subset: no reject programs in the corpus")
    return out


def _compile(root: Path, name: str) -> tuple[ast.Module, list[str], dict[str, list[str]]]:
    """Run `compile_source` over one corpus program.

    Args:
        root: The repository root.
        name: File name under tests/mvp/.

    Returns:
        What `compile_source` returns: merged tree, variables, function table.
    """
    path = root / CORPUS_DIR / name
    return frontend.compile_source(path.read_text(encoding="utf-8"), str(path))


def _mro(root: Path) -> list[dict]:
    """Read the class orders the frontend computed for the multiple-inheritance program.

    Args:
        root: The repository root.

    Returns:
        One dict per class: name, direct user bases, C3 order, and the flattened
        `__init__` construction calls (None when no class in the order defines one).

    Raises:
        SourceError: If the program defines no classes.
    """
    _compile(root, MRO_PROGRAM)
    # check_program leaves its class tables in module globals until the next run.
    rows = [{"name": cls, "bases": list(frontend._class_base[cls]), "mro": list(frontend._class_mro[cls]),
             "init": frontend._classes[cls]} for cls in frontend._class_mro]
    if not rows:
        raise SourceError(f"subset: {MRO_PROGRAM} defines no classes")
    return rows


def collect(ctx) -> dict:
    """Read the frontend's tables and run it over the corpus.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "refusals": per reject program, `name`, `path`, `wanted` (the marker's
        substring), `message`, `feature` (message without the prefix), `stage`,
        `function` and `line` (where frontend.py raised it), `category`, and the
        highlighted `source` lines. "counts": refusals per `stage` and per `category`,
        and `total`. "categories": category names in display order; "stages": stage
        key -> label. "tables": the frontend's constants. "compiled": per program in
        `COMPILED`, its `variables` and `funcs`. "merged": per program in `MERGED`, the
        merged tree as Python source. "mro": per class of `MRO_PROGRAM`, its bases,
        order and `__init__`.
    """
    root = ctx.root
    refusals = _refusals(root)
    compiled = {}
    for name in COMPILED:
        _, variables, funcs = _compile(root, name)
        compiled[name] = {"variables": variables, "funcs": funcs}
    merged = {name: ast.unparse(_compile(root, name)[0]) for name in MERGED}
    by_stage = Counter(r["stage"] for r in refusals)
    by_category = Counter(r["category"] for r in refusals)
    tables = {
        "prefix": frontend.UNSUPPORTED_PREFIX,
        "exc_kinds": frontend.EXC_KINDS,
        "erased_only": sorted(frontend.EXC_ERASED_BASES - set(frontend.EXC_KINDS)),
        "builtin_arities": {k: list(v) for k, v in frontend.BUILTIN_ARITIES.items()},
        "method_arities": {k: list(v) for k, v in frontend.METHOD_ARITIES.items()},
        "method_count": len(frontend.METHOD_ARITIES),
        "builtin_callables": sorted(frontend.BUILTIN_CALLABLES),
        "builtin_count": len(frontend.BUILTIN_CALLABLES),
        "isinstance_bits": frontend.ISINSTANCE_BITS,
        "module_sep": frontend.MODULE_PREFIX_SEP,
        "max_relative_level": frontend.MAX_RELATIVE_LEVEL,
        "int64_min": frontend.INT64_MIN,
        "int64_max": frontend.INT64_MAX,
    }
    return {
        "refusals": refusals,
        "counts": {"total": len(refusals), "stage": {s: by_stage[s] for s in STAGE_LABELS},
                   "category": {c: by_category[c] for c in CATEGORY_ORDER if by_category[c]}},
        "categories": [c for c in CATEGORY_ORDER if by_category[c]],
        "stages": STAGE_LABELS,
        "tables": tables,
        "compiled": compiled,
        "merged": merged,
        "mro": _mro(root),
    }

"""The self-hosted track: parser/*.s, its Python references, and the CI checks that tie them together.

Read for the "Python without Python" chapter. Everything is parsed from the
repository at build time:

- line counts of each assembly file under parser/;
- line ranges of chosen routines (`cuts`), found by their labels, so a page
  can show `asmfile("parser/tok.s", lines=data.parser.cuts.emit_token)` and the
  excerpt follows the code when lines move;
- the node tags `parse.s` builds, read from the `.Pprint` dispatch;
- the expression-precedence chain, read from the first `call .P...` in each
  precedence routine of `parse.s`;
- the CI steps that check tok.s and parse.s against the references, and the
  file sets of `parser/emitdiff.sh`;
- what the two Python references (`aython.tokdump`, `aython.sexpdump`) make of
  every corpus file CI checks, which is also what the assembly must print.

Pages: `data.parser.files`, `data.parser.cuts`, `data.parser.tags`,
`data.parser.chain`, `data.parser.ci`, `data.parser.emitdiff`,
`data.parser.corpus`, `data.parser.indent`, `data.parser.kinds`,
`data.parser.messages`, `data.parser.shared_prefix`, `data.parser.double_ops`,
`data.parser.single_ops`, `data.parser.max_indent`.
"""
from __future__ import annotations

import logging
import re
from collections import Counter
from pathlib import Path

from aython import sexpdump, tokdump

from ..sources import SourceError

log = logging.getLogger(__name__)

PARSER_DIR = "parser"
# The assembly files of the track, in the order a reader meets them.
TRACK_FILES = ("dump.s", "tok.s", "parse.s", "emit.s")
CI_WORKFLOW = ".github/workflows/ci.yml"
EMITDIFF = "parser/emitdiff.sh"
# The corpus globs CI's tokdump/sexpdump loops run over (ci.yml, the `for f in ...` lines).
CI_GLOBS = ("tests/mvp/*.py", "tests/mvp/inc_dotpkg/*.py")
# Excerpts shown on the page: name -> (file, first line's pattern, pattern of the first line
# NOT included). Patterns are regular expressions matched at the start of a line.
CUTS = {
    "emit_token": ("tok.s", r"emit_token:", r"write_all:"),
    "int_scan": ("tok.s", r"\.Lint:", r"\.Lstr:"),
    "indent": ("tok.s", r"\.Lsp_done:", r"\.Lscan:"),
    "node_layout": ("parse.s", r"# Node layout", r"\.Pparse:"),
    "pparse": ("parse.s", r"\.Pparse:", r"\.Pparse_err:"),
    "palloc": ("parse.s", r"\.Palloc:", r"\.Ptmp_mark:"),
    "padd": ("parse.s", r"\.Padd:", r"\.Pbor:"),
    "die_unsupported": ("emit.s", r"die_unsupported:", r"write_all:"),
}
# The expression levels of parse.s, loosest first, as parser-design.md lists them.
# The chain shown on the page is read from the code: the routine each one calls first.
PRECEDENCE = (".Por", ".Pand", ".Pnot", ".Pcmp", ".Pbor", ".Pbxor", ".Pband",
              ".Pshift", ".Padd", ".Pmul", ".Punary", ".Ppower")
# `cmp rax, 14  # NAME tag?` in the `.Pprint` dispatch of parse.s.
_TAG = re.compile(r"^\s*cmp rax, (\d+)\s+#\s+(\w+) tag\?")
# `call .Pxxx`, or a jump such as `jne .Pcmp` / `jmp .Ppower` (a tail call), on a line.
_CALL = re.compile(r"\b(?:call|j[a-z]+) (\.P\w+)")
# What a precedence level hands over to: the next level, or the atoms at the bottom.
CHAIN_TARGETS = frozenset(PRECEDENCE) | {".Patom"}
# A label definition at the start of a line.
_LABEL = re.compile(r"^([A-Za-z_.][\w.$]*):")
# `mov edi, 1  # NAME kind id` in tok.s: the kind each token type is stored with.
_KIND = re.compile(r"^\s*mov edi, (\d+)\s+#\s+([A-Z]+) kind id")
# `.ascii "parser: bad byte (line "` in tok.s: a refusal's exact stderr prefix.
_MESSAGE = re.compile(r'^\s*\.ascii "(parser: [^"(\\]*?)\s*(?:\(line |\\n)')
# `SUBSET="pass_arith pass_floor ..."` and `REFUSE_SEXP="..."` in emitdiff.sh.
_SHELL_LIST = re.compile(r'^(SUBSET|REFUSE_SEXP)="([^"]*)"', re.MULTILINE)
# What identifies the CI steps of the track, in ci.yml order.
CI_MARKERS = ("parser/dump.s", "tok.elf", "parse.elf", "emitdiff.sh")
# Corpus file kinds by name prefix (tests/mvp naming), for the table of sexp verdicts.
KIND_PREFIXES = ("pass", "err", "abort", "rej", "inc")
# The indentation stepper: named lines inside the `indent` cut, found by their text,
# so the page's stepper highlights the right instruction after the code moves.
INDENT_MARKS = {
    "tab": r"cmp byte ptr \[rsi\], 0x09",
    "hash": r"cmp byte ptr \[rsi\], 0x23",
    "brackets": r"test r15, r15",
    "width": r"sub rax, r13",
    "top": r"mov rdx, \[rdx \+ rcx\*8 - 8\]  # rdx = current top width",
    "compare": r"cmp rax, rdx  # deeper, same, or shallower",
    "pop_entry": r"^\.Lpop:",
    "dedent": r"mov edi, 7",
    "emit_dedent": r"call emit_token  # append the marker to the array",
    "forget": r"dec qword ptr \[rip \+ idepth\]",
    "newtop": r"mov rdx, \[rdx \+ rcx\*8 - 8\]  # rdx = new top width",
    "recompare": r"cmp rax, rdx  # still deeper than the line",
    "equal": r"jmp \.Lscan  # equal: the line belongs here",
    "push_entry": r"^\.Lpush:",
    "store": r"mov \[rdx \+ rcx\*8\], rax",
    "indent_kind": r"mov edi, 6",
}


def _find(lines: list[str], pattern: str, start: int, what: str) -> int:
    """Find the first line at or after `start` that matches a pattern at its start.

    Args:
        lines: The file's lines.
        pattern: A regular expression, matched with `re.match` (anchored at the line start).
        start: Index (from 0) to search from.
        what: Description for the error message.

    Returns:
        The index (from 0) of the matching line.

    Raises:
        SourceError: If no line matches.
    """
    regex = re.compile(pattern)
    for i in range(start, len(lines)):
        if regex.match(lines[i]):
            return i
    raise SourceError(f"{what}: no line matches {pattern!r}")


def _cuts(texts: dict[str, list[str]]) -> dict[str, str]:
    """Turn each excerpt's start and stop patterns into a "first-last" line range.

    Args:
        texts: Lines of each track file, by file name.

    Returns:
        Excerpt name -> "a-b" (1-based, inclusive), as `asmfile(..., lines=...)` takes it.
    """
    out = {}
    for name, (file, first, stop) in CUTS.items():
        lines = texts[file]
        a = _find(lines, first, 0, f"parser/{file} cut {name}")
        b = _find(lines, stop, a + 1, f"parser/{file} cut {name}")
        out[name] = f"{a + 1}-{b}"
    return out


def _tags(lines: list[str]) -> list[dict]:
    """Read the node tags from the `.Pprint` dispatch of parse.s.

    Args:
        lines: parse.s's lines.

    Returns:
        [{"id": int, "name": str}], ordered by id.

    Raises:
        SourceError: If the dispatch has no tag compares.
    """
    start = _find(lines, r"\.Pprint:", 0, "parser/parse.s .Pprint")
    tags = {}
    for line in lines[start:]:
        if line.strip().startswith("ud2"):
            break
        if match := _TAG.match(line):
            tags[int(match.group(1))] = match.group(2)
    if not tags:
        raise SourceError("parser/parse.s: the .Pprint dispatch compares no tags")
    return [{"id": i, "name": tags[i]} for i in sorted(tags)]


def _chain(lines: list[str]) -> list[dict]:
    """Read which level each precedence routine of parse.s hands over to first.

    Helper calls (`.Ptok_is`, `.Ptmp_mark`, `.Palloc`) and a level's recursion into
    itself are skipped: the first call or jump to another level, or to `.Patom`,
    is the next tighter level.

    Args:
        lines: parse.s's lines.

    Returns:
        [{"level": ".Por", "calls": ".Pand"}, ...], loosest level first.

    Raises:
        SourceError: If a level is missing or calls nothing.
    """
    out = []
    for level in PRECEDENCE:
        start = _find(lines, re.escape(level) + ":", 0, f"parser/parse.s {level}")
        callee = None
        for line in lines[start + 1:]:
            label = _LABEL.match(line)
            if label and not label.group(1).startswith(level + "_"):
                break
            match = _CALL.search(line)
            if match and match.group(1) in CHAIN_TARGETS and match.group(1) != level:
                callee = match.group(1)
                break
        if callee is None:
            raise SourceError(f"parser/parse.s {level}: calls no other routine")
        out.append({"level": level, "calls": callee})
    return out


def _ci(ctx) -> dict:
    """Find the CI steps that build and check the track.

    Args:
        ctx: The build context.

    Returns:
        "text": those lines of ci.yml joined; "first"/"last": their line numbers
        (from 1); "steps": how many.

    Raises:
        SourceError: If a marker is missing from ci.yml.
    """
    lines = ctx.repo.read(CI_WORKFLOW).splitlines()
    hits = [i for i, line in enumerate(lines) if any(m in line for m in CI_MARKERS)]
    for marker in CI_MARKERS:
        if not any(marker in lines[i] for i in hits):
            raise SourceError(f"{CI_WORKFLOW}: no step mentions {marker}")
    first, last = hits[0], hits[-1]
    return {"text": "\n".join(line.strip() for line in lines[first:last + 1]),
            "first": first + 1, "last": last + 1, "steps": last - first + 1}


def _emitdiff(ctx) -> dict:
    """Read the program lists of parser/emitdiff.sh.

    Args:
        ctx: The build context.

    Returns:
        "subset": corpus names behavior-diffed; "refuse": names of the hand-written
        sexp probes emit.s must refuse.

    Raises:
        SourceError: If either list is missing.
    """
    found = dict(_SHELL_LIST.findall(ctx.repo.read(EMITDIFF)))
    if "SUBSET" not in found or "REFUSE_SEXP" not in found:
        raise SourceError(f"{EMITDIFF}: no SUBSET or REFUSE_SEXP list")
    return {"subset": found["SUBSET"].split(), "refuse": found["REFUSE_SEXP"].split()}


def _kind(name: str) -> str:
    """Name the corpus kind of a file from its prefix.

    Args:
        name: File name, e.g. "rej_global.py".

    Returns:
        One of KIND_PREFIXES, or "other".
    """
    prefix = name.split("_", 1)[0]
    return prefix if prefix in KIND_PREFIXES else "other"


def _corpus(root: Path) -> dict:
    """Run both Python references over every corpus file CI checks.

    These are the outputs tok.s and parse.s must reproduce byte for byte (or, for
    a refusal, match by exit status), so they describe what CI proves.

    Args:
        root: The repository root.

    Returns:
        "files": how many; "tokens": total token lines; "token_kinds": kind -> count;
        "tok_refused": files tokdump refuses; "sexp_ok"/"sexp_refused": counts;
        "sexp_by_kind": corpus kind -> {"ok", "refused"}; "sexp_messages": message -> count.

    Raises:
        SourceError: If the globs find no files.
    """
    files = [p for pattern in CI_GLOBS for p in sorted(root.glob(pattern))]
    if not files:
        raise SourceError(f"no corpus files match {CI_GLOBS}")
    kinds: Counter[str] = Counter()
    messages: Counter[str] = Counter()
    by_kind: dict[str, Counter[str]] = {}
    tok_refused, total = 0, 0
    for path in files:
        try:
            lines = tokdump.dump_path(path)
            total += len(lines)
            kinds.update(line.split(" ", 1)[0] for line in lines)
        except tokdump.TokError:
            tok_refused += 1
        verdict = by_kind.setdefault(_kind(path.name), Counter())
        try:
            sexpdump.dump_path(path)
            verdict["ok"] += 1
        except sexpdump.SexpError as exc:
            verdict["refused"] += 1
            # "parser: unsupported (line 4)" -> "parser: unsupported"
            messages[str(exc).split(" (line", 1)[0]] += 1
    ok = sum(v["ok"] for v in by_kind.values())
    return {
        "files": len(files), "tokens": total, "token_kinds": dict(kinds.most_common()),
        "tok_refused": tok_refused, "sexp_ok": ok, "sexp_refused": len(files) - ok,
        "sexp_by_kind": {k: {"ok": v["ok"], "refused": v["refused"]} for k, v in sorted(by_kind.items())},
        "sexp_messages": dict(messages.most_common()),
    }


def _indent(texts: dict[str, list[str]], cut: str) -> dict:
    """The indentation excerpt of tok.s as text, with named lines for the stepper.

    Args:
        texts: Lines of each track file, by file name.
        cut: The excerpt's "a-b" line range.

    Returns:
        "code": the excerpt's text; "marks": name -> line number inside the excerpt (from 1).

    Raises:
        SourceError: If a marked instruction is no longer in the excerpt.
    """
    a, b = (int(n) for n in cut.split("-"))
    lines = texts["tok.s"][a - 1:b]
    marks = {}
    for name, pattern in INDENT_MARKS.items():
        regex = re.compile(pattern)
        hit = next((i for i, line in enumerate(lines) if regex.search(line)), None)
        if hit is None:
            raise SourceError(f"parser/tok.s indentation excerpt: no line matches {pattern!r} ({name})")
        marks[name] = hit + 1
    return {"code": "\n".join(lines), "marks": marks}


def _kinds(lines: list[str]) -> list[dict]:
    """Read the token kind ids tok.s stores at +0 of each token.

    Args:
        lines: tok.s's lines.

    Returns:
        [{"id": int, "name": str}], ordered by id.

    Raises:
        SourceError: If no kind id is found.
    """
    kinds = {int(m.group(1)): m.group(2) for line in lines if (m := _KIND.match(line))}
    if not kinds:
        raise SourceError("parser/tok.s: no `mov edi, N  # KIND kind id` lines")
    return [{"id": i, "name": kinds[i]} for i in sorted(kinds)]


def _messages(lines: list[str]) -> list[dict]:
    """Read the tokenizer's refusal messages from tok.s's read-only data.

    Args:
        lines: tok.s's lines.

    Returns:
        [{"text": "parser: bad byte", "line": bool}] in file order; "line" is True
        when the message is followed by "(line N)".

    Raises:
        SourceError: If none is found.
    """
    out = []
    for line in lines:
        if match := _MESSAGE.match(line):
            out.append({"text": match.group(1), "line": "(line " in line})
    if not out:
        raise SourceError("parser/tok.s: no `.ascii \"parser: ...\"` messages")
    return out


def _shared_prefix(a: list[str], b: list[str]) -> int:
    """Count the leading lines two files have in common.

    Args:
        a: One file's lines.
        b: The other's.

    Returns:
        How many lines from the top are identical.
    """
    n = 0
    while n < min(len(a), len(b)) and a[n] == b[n]:
        n += 1
    return n


def collect(ctx) -> dict:
    """Read the track's files, its CI checks, and the references' view of the corpus.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "files": [{"name", "path", "lines"}]; "total_lines": their sum; "cuts": excerpt
        name -> "a-b"; "tags": node tags; "chain": precedence calls; "ci": the CI steps;
        "emitdiff": its lists; "corpus": the references over the corpus; "indent": the
        stepper's code and marks; "kinds": token kind ids; "messages": tokenizer
        refusals; "shared_prefix": lines parse.s copies from tok.s; "double_ops",
        "single_ops", "max_indent": tokdump's punctuation and nesting limit.
    """
    texts = {name: ctx.repo.read(f"{PARSER_DIR}/{name}").splitlines() for name in TRACK_FILES}
    files = [{"name": name, "path": f"{PARSER_DIR}/{name}", "lines": len(texts[name])} for name in TRACK_FILES]
    cuts = _cuts(texts)
    return {
        "files": files,
        "by_name": {f["name"]: f["lines"] for f in files},
        "total_lines": sum(f["lines"] for f in files),
        "cuts": cuts,
        "tags": _tags(texts["parse.s"]),
        "chain": _chain(texts["parse.s"]),
        "ci": _ci(ctx),
        "emitdiff": _emitdiff(ctx),
        "corpus": _corpus(ctx.root),
        "indent": _indent(texts, cuts["indent"]),
        "kinds": _kinds(texts["tok.s"]),
        "messages": _messages(texts["tok.s"]),
        # parse.s starts with a copy of tok.s's reader and tokenizer, then parses
        # instead of replaying the tokens.
        "shared_prefix": _shared_prefix(texts["tok.s"], texts["parse.s"]),
        "double_ops": list(tokdump.DOUBLE_OPS),
        "single_ops": "".join(sorted(tokdump.SINGLE_OPS)),
        "max_indent": tokdump.MAX_INDENT,
    }

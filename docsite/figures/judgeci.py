"""The CI pipeline and the fuzzer's CI runs, for the judge page.

Reads `.github/workflows/ci.yml`: every `- run:` step of the test job, in order,
each matched to a short description of what it checks. A step no pattern here
recognises stops the build, so a new CI step cannot go undescribed on the page.

The fuzzer steps (`aython fuzz --count N --seed S`) are then replayed on the
generating side only: for every program those steps generate, the real
`aython.fuzz.Fuzzer` writes the source from the same seed (program i of a run
uses seed S + i, as `fuzz.fuzz` does) and CPython runs it the way the judge's
oracle does. No ELF is built or run here. The data files `read_file` probes
read are written to a temporary directory, so the absolute path the generator
embeds in a program differs from CI's; the page shows it as `<out>/...`.

Pages: `data.judgeci.steps` (each `run`, `short`, `kind`, `what`, `catches`),
`data.judgeci.groups` (consecutive steps of one kind: `kind`, `what`, `catches`, `runs`),
`data.judgeci.fuzz_runs` (each `count`, `seed`), `data.judgeci.fuzz_total`,
`data.judgeci.sample` (`name`, `seed`, `source`, `stdout`, `rc`),
`data.judgeci.fuzz_py` (`exit0`, `nonzero`, `kinds`: CPython error kind -> count),
`data.judgeci.leak_files`, `data.judgeci.leak_harness` (the probe's assembly exactly as
`judge.leak_check` writes it) with `data.judgeci.leak_lines` (1-based line of each
instruction the page steps through), `data.judgeci.judge` (the judge's tool and
limit constants), `data.judgeci.fuzz_bounds` (the generator's bounds).
"""
from __future__ import annotations

import logging
import os
import random
import re
import subprocess
import sys
import tempfile
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from aython import fuzz, judge

from ..sources import SourceError

log = logging.getLogger(__name__)

CI_WORKFLOW = ".github/workflows/ci.yml"
# A step line in the workflow: "      - run: uv run aython check ...".
_RUN = re.compile(r"^\s*- run:\s*(.+?)\s*$", re.MULTILINE)
# "uv run aython fuzz --count 150 --seed 7".
_FUZZ = re.compile(r"aython fuzz --count (\d+) --seed (\d+)")
# "uv run aython check --leak tests/mvp/pass_leakflat.py ...".
_LEAK_FILES = re.compile(r"(tests/mvp/\S+\.py)")
# Placeholder the page shows instead of the build's temporary directory.
OUT_PLACEHOLDER = "<out>"
# Wall-clock limit per CPython run of a generated program, seconds.
RUN_TIMEOUT_S = 30
# Concurrent CPython processes.
WORKERS = 8
# Which generated program the page shows: the first of the first fuzz step.
SAMPLE_INDEX = 0
# Longest command the step table shows before cutting it.
SHORT_COMMAND_CHARS = 64
# Instructions of the leak harness the page steps through, by the text that starts each line.
LEAK_STEPS = {
    "align": "and rsp, -16",
    "init": "call arena_init",
    "run1": "call main_main",
    "used1": "call arena_used",
    "park": "mov [rip + used1], rax",
    "cmp": "cmp rax, [rip + used1]",
    "jne": "jne leak_grew",
    "exit0": "xor edi, edi  # exit status 0",
    "grew": "leak_grew:",
}

# Step kinds, matched in order against each `run:` command. Each gives a short
# name for what the step does and what it catches, in Markdown.
STEP_KINDS = (
    ("setup", re.compile(r"^uv sync$"),
     "Install the locked dependencies",
     "Nothing by itself; every later step runs through `uv run`"),
    ("leak", re.compile(r"aython check --leak "),
     "Arena-flatness probe: run `main_main` twice in one process",
     "A missing `decref` that strands a header outside the free lists"),
    ("corpus", re.compile(r"aython check tests/mvp/\*\.py"),
     "Differential judge over every corpus file, by its `# mvp:` marker",
     "Wrong output, wrong exit status, wrong error kind, a refusal that went missing"),
    ("dump", re.compile(r"parser/dump\.s|/tmp/dump\.elf"),
     "Self-hosted reader: build `parser/dump.s`, copy files through it",
     "A reader that drops, reorders or invents bytes, or exits 0 on a missing file"),
    ("tok", re.compile(r"parser/tok\.s|tokdump"),
     "Self-hosted tokenizer: `parser/tok.s` against `aython tokdump` on every corpus file",
     "Any token line that differs from the Python reference tokenizer"),
    ("parse", re.compile(r"parser/parse\.s|sexpdump"),
     "Self-hosted parser: `parser/parse.s` against `aython sexpdump` on every corpus file",
     "A tree that prints differently, or one side refusing what the other accepts"),
    ("emit", re.compile(r"parser/emitdiff\.sh"),
     "Self-hosted emitter: host codegen against `parser/emit.s`, both assembled and run",
     "Different stdout or exit status between the two emitters' executables"),
    ("fuzz", _FUZZ,
     "Seeded differential fuzzer",
     "Mismatches on programs nobody wrote by hand"),
    ("census", re.compile(r"aython stdlib-census --min-accepted"),
     "Stdlib census with a floor",
     "A change that makes the frontend refuse stdlib files it used to accept"),
    ("docsite", re.compile(r"docsite build"),
     "Build this site",
     "A page quoting a helper, label or file that no longer exists; a broken link"),
    ("bench", re.compile(r"aython bench --quick"),
     "Benchmark harness smoke test: two programs, one round",
     "A harness that no longer builds or runs; never a slow result"),
)


def _classify(command: str) -> tuple[str, str, str]:
    """Match one CI command to its step kind.

    Args:
        command: The text after `- run:`.

    Returns:
        (kind, what it does, what it catches), the last two in Markdown.

    Raises:
        SourceError: If no step kind matches: the page would have a step it cannot describe.
    """
    for kind, pattern, what, catches in STEP_KINDS:
        if pattern.search(command):
            return kind, what, catches
    raise SourceError(f"{CI_WORKFLOW}: no description for the step `{command[:80]}`; add one to docsite/figures/judgeci.py")


def _run_cpython(directory: Path, path: Path) -> tuple[str, int, str]:
    """Run one generated program under CPython the way the judge's `run_cpython` does.

    Args:
        directory: Working directory for the run (holds the data files).
        path: The generated program.

    Returns:
        (stdout, exit status, last non-blank stderr line). A timeout returns status -1.
    """
    extra = judge.parse_argv(path)
    if extra or judge.needs_shim(path):
        argv = [sys.executable, "-c", judge.SHIM_DRIVER, str(path), *extra]
    else:
        argv = [sys.executable, str(path)]
    env = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONIOENCODING="utf-8")
    try:
        done = subprocess.run(argv, cwd=directory, capture_output=True, timeout=RUN_TIMEOUT_S, env=env)
    except subprocess.TimeoutExpired:
        return "", -1, ""
    err = [line for line in done.stderr.decode("utf-8", errors="replace").splitlines() if line.strip()]
    return done.stdout.decode("utf-8", errors="replace"), done.returncode, err[-1].strip() if err else ""


def _short(command: str) -> str:
    """Cut a CI command to its first clause, for the step table.

    Args:
        command: The full `run:` text.

    Returns:
        The text before the first `&&`, `;` or `|`, cut to `SHORT_COMMAND_CHARS` with an ellipsis.
    """
    head = re.split(r"\s(?:&&|;|\|)\s|;\s", command, maxsplit=1)[0].strip()
    return head if len(head) <= SHORT_COMMAND_CHARS else head[:SHORT_COMMAND_CHARS - 1] + "…"


def _leak_harness() -> tuple[str, dict]:
    """Render the leak probe's harness exactly as `judge.leak_check` writes it.

    Returns:
        The assembly text, and for each `LEAK_STEPS` name the 1-based line it starts
        on (the first matching line; `run1`/`used1` also get `run2`/`used2`, the second).

    Raises:
        SourceError: If an instruction the page steps through is no longer in the harness.
    """
    text = judge.LEAK_HARNESS_ASM.format(arena=judge.LEAK_ARENA_BYTES)
    lines = [line.strip() for line in text.splitlines()]
    found: dict[str, int] = {}
    for name, start in LEAK_STEPS.items():
        hits = [i + 1 for i, line in enumerate(lines) if line.startswith(start)]
        if not hits:
            raise SourceError(f"judge.LEAK_HARNESS_ASM: no line starts with {start!r}")
        found[name] = hits[0]
        if name in ("run1", "used1"):
            if len(hits) < 2:
                raise SourceError(f"judge.LEAK_HARNESS_ASM: expected two lines starting with {start!r}")
            found[name[:-1] + "2"] = hits[1]
    return text, found


def _replay(runs: list[dict]) -> tuple[dict, dict]:
    """Generate every program the CI fuzz steps generate and run each under CPython.

    Args:
        runs: The fuzz steps, each with "count" and "seed".

    Returns:
        The sample program for the page, and the tally of CPython outcomes over all
        generated programs: "exit0", "nonzero", "kinds" (error kind -> count).
    """
    with tempfile.TemporaryDirectory(prefix="docsite-fuzz-") as tmp:
        out = Path(tmp)
        read_paths = fuzz.write_data_files(out)
        jobs = []
        for run_no, run in enumerate(runs):
            for i in range(run["count"]):
                seed = run["seed"] + i
                path = out / f"run{run_no}_fuzz_{i:04d}.py"
                path.write_text(fuzz.Fuzzer(random.Random(seed), read_paths).program(), encoding="utf-8")
                jobs.append((seed, i, path))
        with ThreadPoolExecutor(max_workers=WORKERS) as pool:
            results = list(pool.map(lambda job: _run_cpython(out, job[2]), jobs))
        kinds: Counter = Counter()
        exit0 = 0
        for _, rc, err in results:
            if rc == 0:
                exit0 += 1
            else:
                kind = fuzz.extract_kind("py", err.encode())
                kinds[kind or "unparsed"] += 1
        seed, index, path = jobs[SAMPLE_INDEX]
        stdout, rc, _ = results[SAMPLE_INDEX]
        resolved = str(out.resolve())
        sample = {
            "name": f"fuzz_{index:04d}.py",
            "seed": seed,
            "source": path.read_text(encoding="utf-8").replace(resolved, OUT_PLACEHOLDER),
            "stdout": stdout.rstrip("\n"),
            "rc": rc,
        }
    tally = {"exit0": exit0, "nonzero": len(jobs) - exit0, "kinds": dict(kinds.most_common())}
    return sample, tally


def collect(ctx) -> dict:
    """Read the CI workflow's steps and replay its fuzz runs on the CPython side.

    Args:
        ctx: The build context (`docsite.figures.Context`).

    Returns:
        "steps", "fuzz_runs", "fuzz_total", "sample", "fuzz_py", "leak_files"
        (see the module docstring).

    Raises:
        SourceError: If the workflow has no steps, no fuzz step, or a step with no description.
    """
    text = ctx.repo.read(CI_WORKFLOW)
    commands = _RUN.findall(text)
    if not commands:
        raise SourceError(f"{CI_WORKFLOW}: found no `- run:` steps")
    steps = []
    for command in commands:
        kind, what, catches = _classify(command)
        # Markdown, not HTML: the page's step table renders it (rendering twice would re-parse the HTML's text).
        steps.append({"run": command, "short": _short(command), "kind": kind, "what": what, "catches": catches})
    # Consecutive steps of one kind (build, then run) make one row on the page.
    groups: list[dict] = []
    for step in steps:
        if groups and groups[-1]["kind"] == step["kind"]:
            groups[-1]["runs"].append(step["short"])
        else:
            groups.append({"kind": step["kind"], "what": step["what"], "catches": step["catches"],
                           "runs": [step["short"]]})
    runs = [{"count": int(c), "seed": int(s)} for c, s in _FUZZ.findall(text)]
    if not runs:
        raise SourceError(f"{CI_WORKFLOW}: found no `aython fuzz --count N --seed S` step")
    leak_files = sorted({f for step in steps if step["kind"] == "leak" for f in _LEAK_FILES.findall(step["run"])})
    sample, tally = _replay(runs)
    harness, harness_lines = _leak_harness()
    log.debug("judgeci: %d steps, %d fuzz programs replayed", len(steps), sum(r["count"] for r in runs))
    return {
        "steps": steps,
        "groups": groups,
        "fuzz_runs": runs,
        "fuzz_total": sum(r["count"] for r in runs),
        "sample": sample,
        "fuzz_py": tally,
        "leak_files": leak_files,
        "leak_harness": harness,
        "leak_lines": harness_lines,
        "judge": {
            "elf_timeout_s": judge.ELF_TIMEOUT_S,
            "cpython_timeout_s": judge.CPYTHON_TIMEOUT_S,
            "cpython": judge.CPYTHON_CMD,
            "assembler": judge.ASSEMBLER_CMD,
            "linker": judge.LINKER_CMD,
            "math_lib": judge.LINK_MATH_LIB,
            "arena_mib": judge.LEAK_ARENA_BYTES // (1 << 20),
            "leak_entry": judge.LEAK_ENTRY,
        },
        "fuzz_bounds": {
            "int_lo": fuzz.INT_LO, "int_hi": fuzz.INT_HI, "shift_lo": fuzz.SHIFT_LO, "shift_hi": fuzz.SHIFT_HI,
            "max_loop": fuzz.MAX_LOOP, "max_stmts": fuzz.MAX_STMTS, "max_funcs": fuzz.MAX_FUNCS,
            "max_list": fuzz.MAX_LIST_LEN, "floats": fuzz.FLOAT_LITERALS, "chr_hi": fuzz.CHR_HI,
            "known_divergence": fuzz.KNOWN_DIVERGENCE,
        },
    }

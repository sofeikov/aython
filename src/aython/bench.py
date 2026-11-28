"""Differential timing: ELF vs CPython, best-of-N alternating rounds.

Builds each benchmark program once, then times both sides in
alternating order (even rounds ELF-first, odd rounds CPython-first) so
a drifting machine does not systematically favor one side. The reported
figure per side is the best (minimum) round, like the hotkernels judge:
for short programs the minimum is the run with the least interference.

Ratios are ELF time divided by CPython time: below 1 means the ELF was
faster, above 1 means CPython was. No conclusion is drawn from a single
machine or a single day; see docs/bench-design.md.
"""

import logging
import platform
import re
import subprocess
import sys
import time
from dataclasses import dataclass, field
from pathlib import Path

from .judge import CPYTHON_CMD, build_program, find_runtime

log = logging.getLogger(__name__)

# Per-run wall-clock ceiling; benchmark programs are sized to finish in
# seconds, so hitting this means something hung, not something slow.
RUN_TIMEOUT_S = 120
# Machine tag for the results file: hostname plus CPU, filesystem-safe.
CPU_RE = re.compile(r"model name\s*:\s*(.+)")


@dataclass
class BenchResult:
    """Timing outcome for one program.

    Args:
        name: Program file name.
        elf_times: Seconds per ELF round, in run order.
        py_times: Seconds per CPython round, in run order.
        best_elf: Minimum ELF round.
        best_py: Minimum CPython round.
        ratio: best_elf / best_py (< 1 favors the ELF).
    """

    name: str
    elf_times: list[float] = field(default_factory=list)
    py_times: list[float] = field(default_factory=list)
    best_elf: float = 0.0
    best_py: float = 0.0
    ratio: float = 0.0


def machine_tag() -> str:
    """Derive a filesystem-safe machine tag for the results file.

    Returns:
        ``<hostname>-<cpu>`` lowercased with runs of non-alphanumerics
        collapsed to single dashes.
    """
    node = platform.node() or "unknown"
    cpu = "unknown-cpu"
    try:
        text = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="replace")
        match = CPU_RE.search(text)
        if match:
            cpu = match.group(1)
    except OSError:
        pass
    tag = f"{node}-{cpu}".lower()
    return re.sub(r"[^a-z0-9]+", "-", tag).strip("-")


def time_argv(argv: list[str], timeout_s: int) -> float:
    """Run a command once, returning wall-clock seconds.

    Args:
        argv: Command and arguments to execute.
        timeout_s: Wall-clock limit in seconds.

    Returns:
        Elapsed seconds (timeout counts as the full limit).

    Raises:
        subprocess.CalledProcessError: On non-zero exit.
    """
    start = time.perf_counter()
    try:
        subprocess.run(argv, capture_output=True, timeout=timeout_s, check=True)
    except subprocess.TimeoutExpired:
        return float(timeout_s)
    return time.perf_counter() - start


def bench_one(source: Path, runtime_src: Path, repeat: int) -> BenchResult:
    """Time one program on both sides with alternating order.

    Args:
        source: Benchmark ``.py`` file (already differential-checked).
        runtime_src: Path to ``runtime.s``.
        repeat: Round count; even rounds run ELF first, odd CPython first.

    Returns:
        The per-round times plus best-of-N figures for both sides.
    """
    from .judge import run_cpython, run_elf  # local import: repo layout

    elf_path = build_program(source, runtime_src)
    result = BenchResult(name=source.name)
    for i in range(repeat):
        first, second = ("elf", "py") if i % 2 == 0 else ("py", "elf")
        times: dict[str, float] = {}
        for side in (first, second):
            if side == "elf":
                times["elf"] = time_argv([str(elf_path)], RUN_TIMEOUT_S)
            else:
                times["py"] = time_argv([CPYTHON_CMD, str(source)], RUN_TIMEOUT_S)
        result.elf_times.append(times["elf"])
        result.py_times.append(times["py"])
        log.info("%s round %d/%d: elf %.3fs py %.3fs", source.name, i + 1, repeat, times["elf"], times["py"])
    result.best_elf = min(result.elf_times)
    result.best_py = min(result.py_times)
    result.ratio = result.best_elf / result.best_py if result.best_py > 0 else float("inf")
    return result


def bench_many(sources: list[Path], runtime_src: Path, repeat: int) -> list[BenchResult]:
    """Time every listed program in order.

    Args:
        sources: Benchmark ``.py`` files to time.
        runtime_src: Path to ``runtime.s``.
        repeat: Round count per program.

    Returns:
        One result per input file, in input order.
    """
    return [bench_one(path, runtime_src, repeat) for path in sources]


def cpython_info() -> tuple[str, str]:
    """Describe the timed CPython interpreter for the bench report.

    Queries the same ``CPYTHON_CMD`` binary the rounds execute, so the
    recorded version is the one actually timed. Falls back to this
    process's interpreter if the query fails.

    Returns:
        The ``(version, build)`` pair: dotted version plus the
        whitespace-flattened one-line ``sys.version`` build string.
    """
    try:
        proc = subprocess.run(
            [CPYTHON_CMD, "-c", "import platform, sys; print(platform.python_version()); print(sys.version)"],
            capture_output=True,
            text=True,
            timeout=10,
        )
    except Exception:
        proc = None
    if proc is not None and proc.returncode == 0:
        parts = proc.stdout.strip().splitlines()
        if len(parts) >= 2:
            return parts[0].strip(), " ".join(parts[1].split())
        if parts:
            return parts[0].strip(), parts[0].strip()
    return platform.python_version(), " ".join(sys.version.split())


def render_markdown(results: list[BenchResult], repeat: int) -> str:
    """Render results as a Markdown table with a reading guide.

    Args:
        results: Per-program outcomes in run order.
        repeat: Round count the best-of figures were taken over.

    Returns:
        Full Markdown document text.
    """
    version, build = cpython_info()
    lines = [
        f"# Bench results ({machine_tag()})",
        "",
        f"CPython {version} ({build}).",
        f"Commands timed per program: ELF `<program>.elf` with no arguments; "
        f"CPython `{CPYTHON_CMD} <program>` with no arguments.",
        "",
        f"Best of {repeat} alternating rounds per program. Ratio is ELF best divided by CPython best: below 1 favors the ELF, above 1 favors CPython. Times are wall-clock seconds on native hardware; see docs/bench-design.md for the method and what the numbers do and do not say.",
        "",
        "| Program | ELF best (s) | CPython best (s) | ELF/CPython |",
        "|---|---|---|---|",
    ]
    for r in results:
        lines.append(f"| `{r.name}` | {r.best_elf:.3f} | {r.best_py:.3f} | {r.ratio:.2f}x |")
    lines += [
        "",
        "## Per-round times",
        "",
        "Best-of figures above; every round below, in run order (even rounds ran ELF first, odd rounds CPython first).",
        "",
    ]
    for r in results:
        elf = ", ".join(f"{t:.3f}" for t in r.elf_times)
        py = ", ".join(f"{t:.3f}" for t in r.py_times)
        lines.append(f"- `{r.name}` ELF [{elf}] CPython [{py}]")
    lines.append("")
    return "\n".join(lines)

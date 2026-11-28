"""Differential judge: ELF output versus CPython on the MVP corpus.

Each corpus file carries a marker in a ``# mvp: ...`` comment:

- ``pass`` — ELF stdout bytes and exit 0 must equal CPython.
- ``error:<Kind>`` — both sides must fail and both stderrs must name
  the ``<Kind>`` (e.g. ``ZeroDivisionError``); stdout is not compared.
- ``abort:<Kind>`` — the ELF must abort with ``<Kind>`` on stderr while
  the CPython result is ignored. Used for documented deviations from
  CPython: i64 overflow.
- ``reject:<substr>`` — the frontend must refuse with a message
  containing ``<substr>``; nothing is assembled or run.
- ``skip`` — helper module, not a standalone program (``inc_*.py``
  files imported by multi-file tests): reported ok-skip without
  building, so ``check tests/mvp/*.py`` stays green and corpus recounts
  exclude them.

A file may also carry ``# mvp-argv: ...`` with shell-like extra
arguments, passed to both sides (to the ELF as process argv, to CPython
as ``sys.argv[1:]``). Files calling ``read_file``/``argv`` run their
CPython oracle through a small shim: ``builtins.argv`` returns
``list(sys.argv)`` and ``builtins.read_file`` reads a file like the ELF
helper, because CPython has neither builtin. The ELF ``argv()[0]`` is
the ELF path while the shim sees the source path, so corpus tests only
compare ``argv()[1:]``.
"""

import logging
import re
import shlex
import subprocess
from dataclasses import dataclass
from pathlib import Path

from . import codegen, frontend

log = logging.getLogger(__name__)

# Marker prefix scanned in corpus files.
MARKER_PREFIX = "# mvp:"
# Extra-argv marker prefix: ``# mvp-argv: hello world``.
ARGV_MARKER_PREFIX = "# mvp-argv:"
# Expectation kinds.
EXPECT_PASS = "pass"
EXPECT_ERROR = "error"
EXPECT_ABORT = "abort"
EXPECT_REJECT = "reject"
# Helper modules (``inc_*.py``) carry this marker: they are imported by
# multi-file tests, never built or run standalone.
EXPECT_SKIP = "skip"
# External tools and process policy.
CPYTHON_CMD = "python3"
ASSEMBLER_CMD = "as"
LINKER_CMD = "cc"
# Math library for libm helpers the runtime calls (``int_pow`` uses libc
# ``pow``); linked everywhere the runtime object is linked, including the
# leak-probe harness below.
LINK_MATH_LIB = "-lm"
ELF_TIMEOUT_S = 5
CPYTHON_TIMEOUT_S = 5
# Generated artifact suffixes next to the source file.
ASM_SUFFIX = ".s.gen"
OBJ_SUFFIX = ".o"
ELF_SUFFIX = ".elf"
RUNTIME_SRC_NAME = "runtime.s"
RUNTIME_OBJ_NAME = "runtime.o"
# Leak-probe harness entry symbol (linked with -Wl,-e) and artifact suffixes.
LEAK_ENTRY = "leak_start"
LEAK_ASM_SUFFIX = ".leak.s"
LEAK_OBJ_SUFFIX = ".leak.o"
LEAK_ELF_SUFFIX = ".leak.elf"
LEAK_ARENA_BYTES = 67108864
# Exit codes.
EXIT_OK = 0


@dataclass(frozen=True)
class CheckResult:
    """Outcome of checking one corpus file.

    Args:
        name: Corpus file name.
        kind: Expectation kind (``pass``/``error``/``abort``/``reject``).
        ok: Whether the check passed.
        detail: One-line human-readable evidence for the verdict.
    """

    name: str
    kind: str
    ok: bool
    detail: str


def parse_expectation(path: Path) -> tuple[str, str]:
    """Read the ``# mvp:`` marker from a corpus file.

    Args:
        path: Corpus ``.py`` file to inspect.

    Returns:
        A ``(kind, payload)`` pair; ``payload`` is the error kind or
        reject substring, empty for ``pass``. Files without a marker
        default to ``pass``.
    """
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line.startswith(MARKER_PREFIX):
            continue
        marker = line[len(MARKER_PREFIX):].strip()
        if ":" in marker:
            kind, _, payload = marker.partition(":")
            return kind.strip(), payload.strip()
        return marker, ""
    return EXPECT_PASS, ""


def find_runtime(program_dir: Path, override: Path | None) -> Path:
    """Locate ``runtime.s`` for assembling against.

    Args:
        program_dir: Directory holding the program under test.
        override: Explicit runtime path from the CLI, if any.

    Returns:
        Path to the runtime assembly source.

    Raises:
        FileNotFoundError: If no candidate exists.
    """
    candidates: list[Path] = []
    if override is not None:
        candidates.append(override)
    candidates.append(program_dir / RUNTIME_SRC_NAME)
    candidates.append(Path.cwd() / RUNTIME_SRC_NAME)
    for candidate in candidates:
        if candidate.is_file():
            return candidate
    raise FileNotFoundError(f"runtime.s not found (tried {candidates})")


def build_program(source: Path, runtime_src: Path) -> Path:
    """Compile a source file all the way to an ELF executable.

    Args:
        source: Program ``.py`` file; artifacts land beside it.
        runtime_src: Path to ``runtime.s`` providing ``main``/``arena_init``.

    Returns:
        Path to the linked ``.elf`` executable.

    Raises:
        frontend.FrontendError: If the program is outside the subset.
        subprocess.CalledProcessError: If assembly or linking fails.
    """
    # Resolve so artifact paths are absolute: the kernel execs the ELF
    # directly, and a bare relative name (no directory component) would
    # make execvp search PATH instead of the current directory.
    source = source.resolve()
    runtime_src = runtime_src.resolve()
    text = source.read_text(encoding="utf-8")
    tree, variables, funcs = frontend.compile_source(text, str(source))
    asm_text = codegen.generate(tree, variables, funcs)
    asm_path = source.with_suffix(ASM_SUFFIX)
    obj_path = source.with_suffix(OBJ_SUFFIX)
    elf_path = source.with_suffix(ELF_SUFFIX)
    runtime_obj = elf_path.parent / RUNTIME_OBJ_NAME
    asm_path.write_text(asm_text, encoding="utf-8")
    log.debug("wrote %s (%d vars)", asm_path, len(variables))
    subprocess.run([ASSEMBLER_CMD, "-o", str(obj_path), str(asm_path)], check=True)
    subprocess.run([ASSEMBLER_CMD, "-o", str(runtime_obj), str(runtime_src)], check=True)
    subprocess.run(
        [LINKER_CMD, "-o", str(elf_path), str(obj_path), str(runtime_obj), LINK_MATH_LIB],
        check=True,
    )
    return elf_path


def run_capture(argv: list[str], timeout_s: int) -> tuple[bytes, bytes, int, bool]:
    """Run a child process, capturing its output.

    Args:
        argv: Command and arguments to execute.
        timeout_s: Wall-clock limit in seconds.

    Returns:
        ``(stdout, stderr, returncode, timed_out)`` with output as
        bytes; ``returncode`` is -1 when the timeout fired.
    """
    try:
        completed = subprocess.run(argv, capture_output=True, timeout=timeout_s)
        return completed.stdout, completed.stderr, completed.returncode, False
    except subprocess.TimeoutExpired as exc:
        out = exc.stdout or b""
        err = exc.stderr or b""
        if isinstance(out, str):
            out = out.encode()
        if isinstance(err, str):
            err = err.encode()
        return out, err, -1, True


def run_elf(elf_path: Path, argv: list[str] | None = None) -> tuple[bytes, bytes, int, bool]:
    """Execute a built ELF with the standard timeout.

    Args:
        elf_path: Executable produced by ``build_program``.
        argv: Extra process arguments after the program name.

    Returns:
        ``(stdout, stderr, returncode, timed_out)`` as byte strings.
    """
    return run_capture([str(elf_path)] + list(argv or []), ELF_TIMEOUT_S)


# Calls the frontend refuses to compile (``read_file``/``write_file``/
# ``append_file``/``argv`` have no CPython builtin), detected so the oracle can shim them in.
SHIM_CALL_RE = re.compile(r"\b(argv|read_file|write_file|append_file)\s*\(")
# Relative imports (``from . import m``) only resolve inside a package,
# which a script run as ``__main__`` never is, so the oracle execs those
# files with a synthetic package rooted at the corpus directory (see
# ``PKG_DRIVER``). A comment or string mentioning one shims harmlessly.
RELATIVE_IMPORT_RE = re.compile(r"^\s*from\s+\.+", re.MULTILINE)

# Driver for corpus files needing the shim: resets ``sys.argv`` to the
# source plus extras (``-c`` would otherwise leave ``-c`` at [0]), then
# installs ``argv``/``read_file``/``write_file``/``append_file`` builtins with ELF-matching
# semantics and execs the source under its own path for tracebacks.
SHIM_DRIVER = (
    "import sys,builtins;"
    "sys.argv=[sys.argv[1]]+sys.argv[2:];"
    "builtins.argv=lambda: list(sys.argv);"
    "builtins.read_file=lambda p: open(p).read();"
    "builtins.write_file=lambda p,d: open(p,'w').write(d);"
    "builtins.append_file=lambda p,d: open(p,'a').write(d);"
    "_src=sys.argv[0];"
    "exec(compile(open(_src,encoding='utf-8').read(),_src,'exec'))"
)


def needs_shim(source: Path) -> bool:
    """Decide whether the CPython oracle needs the builtin shim.

    Args:
        source: Program ``.py`` file to inspect.

    Returns:
        True when the text calls ``argv``/``read_file``/``write_file``/
        ``append_file``, which CPython lacks as builtins (a comment or
        string mentioning them shims harmlessly: the shim only adds
        builtins the file never uses).
    """
    return bool(SHIM_CALL_RE.search(source.read_text(encoding="utf-8")))


# Driver for corpus files with relative imports: like ``SHIM_DRIVER``,
# but the entry runs as ``__main__`` of a synthetic nested package
# (``aython_rel_gp.aython_rel_pkg`` rooted at the corpus directory with
# its parent above it, from ``sys.argv[1]``/``sys.argv[2]``), so
# ``from . import m`` resolves to the sibling ``m.py`` the ELF flattens
# and ``from ..m import f`` walks up one directory — the same rule on
# both sides. The helper keeps its file basename out of the picture: it
# loads as ``...aython_rel_pkg.<base>``, so corpus checks only assert
# the ``__name__ == "__main__"`` guard outcome, never the helper's
# name. ``sys.path`` gains the corpus directory too, so a helper's
# absolute sibling imports resolve exactly like the script-directory
# rule.
PKG_DRIVER = (
    "import sys,builtins,types;"
    "_pkgdir=sys.argv[1];"
    "_parentdir=sys.argv[2];"
    "sys.argv=[sys.argv[3]]+sys.argv[4:];"
    "sys.path.insert(0,_parentdir);"
    "sys.path.insert(0,_pkgdir);"
    "_gp='aython_rel_gp';"
    "_gpm=types.ModuleType(_gp);_gpm.__path__=[_parentdir];sys.modules[_gp]=_gpm;"
    "_pkg='aython_rel_gp.aython_rel_pkg';"
    "_mod=types.ModuleType(_pkg);_mod.__path__=[_pkgdir];sys.modules[_pkg]=_mod;"
    "builtins.argv=lambda: list(sys.argv);"
    "builtins.read_file=lambda p: open(p).read();"
    "builtins.write_file=lambda p,d: open(p,'w').write(d);"
    "builtins.append_file=lambda p,d: open(p,'a').write(d);"
    "_src=sys.argv[0];"
    "_g={'__name__':'__main__','__package__':_pkg,'__file__':_src};"
    "exec(compile(open(_src,encoding='utf-8').read(),_src,'exec'),_g)"
)


def needs_package_shim(source: Path) -> bool:
    """Decide whether the CPython oracle needs the package shim.

    Args:
        source: Program ``.py`` file to inspect.

    Returns:
        True when the text holds a relative ``from`` import, which only
        resolves inside a package (a comment or string mentioning one
        shims harmlessly: the driver matches direct execution otherwise).
    """
    return bool(RELATIVE_IMPORT_RE.search(source.read_text(encoding="utf-8")))


def run_cpython(source: Path, argv: list[str] | None = None) -> tuple[bytes, bytes, int, bool]:
    """Execute a corpus file under CPython as the oracle.

    Args:
        source: Program ``.py`` file.
        argv: Extra arguments, exposed as ``sys.argv[1:]``.

    Returns:
        ``(stdout, stderr, returncode, timed_out)`` as byte strings.
    """
    extra = list(argv or [])
    if needs_package_shim(source):
        resolved = source.resolve()
        pkgdir = str(resolved.parent)
        parentdir = str(resolved.parent.parent)
        return run_capture([CPYTHON_CMD, "-c", PKG_DRIVER, pkgdir, parentdir, str(source)] + extra, CPYTHON_TIMEOUT_S)
    if extra or needs_shim(source):
        return run_capture([CPYTHON_CMD, "-c", SHIM_DRIVER, str(source)] + extra, CPYTHON_TIMEOUT_S)
    return run_capture([CPYTHON_CMD, str(source)], CPYTHON_TIMEOUT_S)


def parse_argv(path: Path) -> list[str]:
    """Read the ``# mvp-argv:`` extra arguments from a corpus file.

    Args:
        path: Corpus ``.py`` file to inspect.

    Returns:
        Shell-split extra arguments, or an empty list when the file
        carries no argv marker (or it fails to parse).
    """
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line.startswith(ARGV_MARKER_PREFIX):
            continue
        try:
            return shlex.split(line[len(ARGV_MARKER_PREFIX):].strip())
        except ValueError:
            return []
    return []


def check_file(path: Path, runtime_src: Path) -> CheckResult:
    """Check one corpus file against its declared expectation.

    Args:
        path: Corpus ``.py`` file.
        runtime_src: Path to ``runtime.s`` for buildable cases.

    Returns:
        The verdict with one line of evidence.
    """
    kind, payload = parse_expectation(path)
    if kind == EXPECT_REJECT:
        return _check_reject(path, payload)
    if kind == EXPECT_SKIP:
        return CheckResult(path.name, EXPECT_SKIP, True, "helper module: not a standalone program (ok-skip)")
    try:
        elf_path = build_program(path, runtime_src)
    except frontend.FrontendError as exc:
        return CheckResult(path.name, kind, False, f"frontend refused buildable case: {exc}")
    except subprocess.CalledProcessError as exc:
        return CheckResult(path.name, kind, False, f"toolchain failed: {exc}")
    elf_out, elf_err, elf_rc, elf_timed_out = run_elf(elf_path, parse_argv(path))
    if elf_timed_out:
        return CheckResult(path.name, kind, False, "ELF timed out")
    py_out, py_err, py_rc, py_timed_out = run_cpython(path, parse_argv(path))
    if py_timed_out:
        return CheckResult(path.name, kind, False, "CPython timed out")
    if kind == EXPECT_PASS:
        return _check_pass(path, elf_out, elf_rc, py_out, py_rc)
    if kind == EXPECT_ERROR:
        return _check_error(path, payload, elf_out, elf_err, elf_rc, py_err, py_rc)
    if kind == EXPECT_ABORT:
        return _check_abort(path, payload, elf_rc, elf_err)
    return CheckResult(path.name, kind, False, f"unknown expectation {kind!r}")


def _check_reject(path: Path, wanted: str) -> CheckResult:
    """Assert the frontend refuses a program.

    Args:
        path: Corpus file expected to be refused.
        wanted: Required substring of the refusal message (empty means
            any message with the unsupported prefix qualifies).

    Returns:
        The verdict; building or running never happens here.
    """
    try:
        frontend.compile_source(path.read_text(encoding="utf-8"), str(path))
    except frontend.FrontendError as exc:
        message = str(exc)
        if frontend.UNSUPPORTED_PREFIX not in message:
            return CheckResult(path.name, EXPECT_REJECT, False, f"wrong refusal: {message}")
        if wanted and wanted not in message:
            return CheckResult(path.name, EXPECT_REJECT, False, f"refusal lacks {wanted!r}: {message}")
        return CheckResult(path.name, EXPECT_REJECT, True, f"refused: {message}")
    return CheckResult(path.name, EXPECT_REJECT, False, "frontend accepted a reject case")


def _check_pass(path: Path, elf_out: bytes, elf_rc: int, py_out: bytes, py_rc: int) -> CheckResult:
    """Assert byte-identical stdout and clean exits.

    Args:
        path: Corpus file name for the verdict.
        elf_out: ELF stdout bytes.
        elf_rc: ELF exit status.
        py_out: CPython stdout bytes.
        py_rc: CPython exit status.

    Returns:
        The verdict with the matched byte count as evidence.
    """
    if elf_rc != EXIT_OK:
        return CheckResult(path.name, EXPECT_PASS, False, f"ELF exit {elf_rc}")
    if py_rc != EXIT_OK:
        return CheckResult(path.name, EXPECT_PASS, False, f"CPython exit {py_rc}")
    if elf_out != py_out:
        return CheckResult(path.name, EXPECT_PASS, False, f"stdout differs: {elf_out!r} vs {py_out!r}")
    return CheckResult(path.name, EXPECT_PASS, True, f"{len(elf_out)} stdout bytes match")


def _check_error(
    path: Path,
    error_kind: str,
    elf_out: bytes,
    elf_err: bytes,
    elf_rc: int,
    py_err: bytes,
    py_rc: int,
) -> CheckResult:
    """Assert both sides fail at runtime naming the same error kind.

    Args:
        path: Corpus file name for the verdict.
        error_kind: Expected kind, e.g. ``ZeroDivisionError``.
        elf_out: ELF stdout bytes (unused beyond the signature).
        elf_err: ELF stderr bytes.
        elf_rc: ELF exit status.
        py_err: CPython stderr bytes.
        py_rc: CPython exit status.

    Returns:
        The verdict with the matched kind as evidence.
    """
    _ = elf_out
    elf_text = elf_err.decode("utf-8", errors="replace")
    py_text = py_err.decode("utf-8", errors="replace")
    if elf_rc == EXIT_OK:
        return CheckResult(path.name, EXPECT_ERROR, False, "ELF exited 0 on error case")
    if py_rc == EXIT_OK:
        return CheckResult(path.name, EXPECT_ERROR, False, "CPython exited 0 on error case")
    if error_kind not in elf_text:
        return CheckResult(path.name, EXPECT_ERROR, False, f"ELF stderr lacks {error_kind!r}: {elf_text!r}")
    if error_kind not in py_text:
        return CheckResult(path.name, EXPECT_ERROR, False, f"CPython stderr lacks {error_kind!r}")
    return CheckResult(path.name, EXPECT_ERROR, True, f"both abort {error_kind}")


def _check_abort(path: Path, error_kind: str, elf_rc: int, elf_err: bytes) -> CheckResult:
    """Assert the ELF aborts where CPython legitimately diverges.

    Args:
        path: Corpus file name for the verdict.
        error_kind: Expected kind on the ELF stderr.
        elf_rc: ELF exit status.
        elf_err: ELF stderr bytes.

    Returns:
        The verdict with the matched kind as evidence.
    """
    elf_text = elf_err.decode("utf-8", errors="replace")
    if elf_rc == EXIT_OK:
        return CheckResult(path.name, EXPECT_ABORT, False, "ELF exited 0 on abort case")
    if error_kind not in elf_text:
        return CheckResult(path.name, EXPECT_ABORT, False, f"ELF stderr lacks {error_kind!r}: {elf_text!r}")
    return CheckResult(path.name, EXPECT_ABORT, True, f"ELF aborts {error_kind} (oracle skipped)")


def check_many(paths: list[Path], runtime_src: Path) -> list[CheckResult]:
    """Check every listed corpus file in order.

    Args:
        paths: Corpus files to check.
        runtime_src: Path to ``runtime.s`` for buildable cases.

    Returns:
        One verdict per input file, in input order.
    """
    return [check_file(path, runtime_src) for path in paths]


# Leak-probe harness: inits the 64 MiB arena through the runtime's
# ``arena_init`` (libc mmap), calls the generated ``main_main`` twice in
# one process, and exits 0 only when the second run moves the bump
# pointer by zero. A missing decref would strand a header outside the
# free lists, forcing the rerun to bump fresh bytes and tripping the
# ``leak:`` message. Probe programs must stay header-only (big-int
# arithmetic, ``print``): item, byte, and entry buffers leak by design,
# so any container use grows the bump on purpose and fails this probe.
# ``{arena}`` is filled in from ``LEAK_ARENA_BYTES`` so the probe and the
# runtime cannot drift apart. Linked with ``cc -Wl,-e,leak_start``; the
# harness only uses init-safe libc leaves (mmap via arena_init, write,
# _exit), and arena_init aborts MemoryError itself when mmap fails.
LEAK_HARNESS_ASM = """\
.intel_syntax noprefix  # numbers/names need no % or $ below
.text  # one entry point plus one message exit, libc-linked like the runtime
.globl leak_start  # the linker enters here (-Wl,-e leak_start), not main
.type leak_start, @function  # marks it as code (not data) for the linker
.p2align 4  # align the entry to 16 bytes for efficient fetching
leak_start:  # entry: arena setup, two main_main calls, flatness assert
    and rsp, -16  # align the stack: arena_init expects call alignment
    xor edi, edi  # argc 0: probe programs never read argv
    xor esi, esi  # argv NULL to match
    call arena_init  # stash 0/NULL, mmap the {arena}-byte arena via libc
    call main_main  # first run: headers bump, then recycle on return
    call arena_used  # rax = arena bytes consumed by the first run
    mov [rip + used1], rax  # park run-1 usage (rbx may not survive calls)
    call main_main  # second run: free-list reuse must bump nothing
    call arena_used  # rax = arena bytes consumed after both runs
    cmp rax, [rip + used1]  # second run moved the bump pointer?
    jne leak_grew  # yes: a header stranded outside the free lists
    xor edi, edi  # exit status 0: arena flat across reruns
    call _exit  # leave via libc, never returns
    ud2  # crash if _exit ever returned
leak_grew:  # the rerun consumed fresh arena: a leak by the probe's rule
    mov rdi, 2  # stderr fd
    lea rsi, [rip + leak_msg]  # pointer to leak message bytes
    mov rdx, leak_msg_end - leak_msg  # leak message byte count
    call write  # tell the user, errors ignored here
    mov edi, 1  # exit status 1: failure
    call _exit  # leave via libc, never returns
    ud2  # crash if _exit ever returned
.section .rodata  # read-only message bytes
leak_msg:  # printed when the rerun grows the arena
    .ascii "leak: arena grew across reruns\\n"  # exact stderr bytes
leak_msg_end:  # marker for end of leak bytes
.section .bss  # zeroed writable section for the saved usage
used1:  # arena bytes consumed after the first run
    .skip 8  # reserve 8 bytes for the run-1 usage
.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety
"""


def leak_check(source: Path, runtime_src: Path) -> CheckResult:
    """Assert a program leaves the arena flat across back-to-back runs.

    Builds ``source`` to its ``main_main`` object, links it with the
    runtime and the double-call harness above, then runs the result:
    exit 0 plus silence means the rerun bumped zero fresh bytes (every
    header recycled through the free lists). Only header-only programs
    qualify — anything allocating item, byte, or entry buffers fails by
    design, since those buffers are never reused.

    Args:
        source: Probe ``.py`` file; ``.leak.*`` artifacts land beside it.
        runtime_src: Path to ``runtime.s`` providing the arena helpers.

    Returns:
        The verdict with the flatness evidence, or the build/run
        failure that stopped the probe.
    """
    try:
        elf_path = build_program(source, runtime_src)
    except frontend.FrontendError as exc:
        return CheckResult(source.name, "leak", False, f"frontend refused probe case: {exc}")
    except subprocess.CalledProcessError as exc:
        return CheckResult(source.name, "leak", False, f"toolchain failed: {exc}")
    harness_asm = source.with_suffix(LEAK_ASM_SUFFIX)
    harness_obj = source.with_suffix(LEAK_OBJ_SUFFIX)
    harness_elf = source.with_suffix(LEAK_ELF_SUFFIX)
    try:
        harness_asm.write_text(LEAK_HARNESS_ASM.format(arena=LEAK_ARENA_BYTES), encoding="utf-8")
        subprocess.run([ASSEMBLER_CMD, "-o", str(harness_obj), str(harness_asm)], check=True)
        prog_obj = elf_path.with_suffix(OBJ_SUFFIX)
        runtime_obj = elf_path.parent / RUNTIME_OBJ_NAME
        subprocess.run(
            [
                LINKER_CMD,
                "-o",
                str(harness_elf),
                str(prog_obj),
                str(runtime_obj),
                str(harness_obj),
                LINK_MATH_LIB,
                f"-Wl,-e,{LEAK_ENTRY}",
            ],
            check=True,
        )
    except subprocess.CalledProcessError as exc:
        return CheckResult(source.name, "leak", False, f"probe toolchain failed: {exc}")
    out, err, rc, timed_out = run_capture([str(harness_elf)], ELF_TIMEOUT_S)
    _ = out
    if timed_out:
        return CheckResult(source.name, "leak", False, "probe ELF timed out")
    if rc != EXIT_OK:
        text = err.decode("utf-8", errors="replace").strip()
        return CheckResult(source.name, "leak", False, f"probe failed: {text}")
    return CheckResult(source.name, "leak", True, "arena flat across reruns")

# Working in this repository

aython is a tiny Python subset running as hand-written x86-64 assembly on Linux, with a Python host frontend that emits the assembly and a runtime written in assembly. Read [docs/core-design.md](docs/core-design.md) for the project: what the MVP subset is, the object layout, the correctness rule, and the phases.

This file is for coding agents. It covers workflows: how designs, code, and docs move together. Assembly instruction details live in the design docs, not here.

## General rules

- Design and implementation ship in the same branch and pull request. Every behavior change carries its `docs/` update with it — never a design-only PR, never code without the doc.
- `docs/` holds proposals and decisions. `README.md` describes the present state only: what exists and how to use it. No phases, status, roadmap, or development history in READMEs; plans belong in `docs/`, history belongs in git. When a change makes a README inaccurate, update it in the same change.
- Run everything through `uv` once tooling exists (`uv run aython ...`). There is no other setup. Until then, say how you assembled and ran the output.
- Timings and behavior claims are only meaningful on native x86-64 Linux hardware. Never report numbers taken under emulation.
- A change is not finished until every text it affects is right. See [Documentation moves with the change](#documentation-moves-with-the-change).

## Documentation moves with the change

The documentation is part of the change, not a follow-up. Update it in the same pull request as the code, every time, without being asked.

**Find what the change made untrue.** Search the repository for the feature name, the builtin, and any count or figure the change moves (`grep -rn "straight-line" --include='*.md' .`). A statement that was true before the change and is false after it is a defect of the change, wherever it is written.

**Where to look.**

| The change affects | Update |
|---|---|
| The subset grammar (statements, expressions, builtins admitted or rejected) | `docs/core-design.md` (Program contract), `README.md` if user-visible |
| Object layout, refcount rules, allocator, abort behavior | `docs/core-design.md` (Object layout, Correctness policy) and any header comment in `runtime.s` |
| Frontend CLI (`run`, `check`, output format) | `README.md`, `docs/core-design.md` (Phases / Correctness policy) |
| The judge: corpus layout, pass/reject criteria | `docs/core-design.md` (Phases: judge + harness) |
| The fuzzer: generation rules, verdict kinds, CI counts | `src/aython/fuzz.py`, `.github/workflows/ci.yml` |
| Benchmarks: programs, method, reading ratios | `docs/bench-design.md`, `src/aython/bench.py`, `bench/programs/`, `bench/results/` |
| A new milestone (control flow, strings, dicts, self-hosted parser) | New section in `docs/core-design.md` under Later, or a new `docs/<topic>-design.md` linked from it |
| User-facing explanation, interactive reader, site nav or layout | `docsite/pages/`, `docsite/site.toml`, `docsite/templates/` in the same pull request; `uv run docsite build` must pass |

**Design documents.** A design in `docs/` ships in the same pull request as the code it describes. When the building departs from the plan, say so in the document in the same pull request (a "What changed in the building" section), and resolve what it listed as open. Do not leave a design that describes something other than what was built.

**Say what you updated.** The pull request description lists the documents changed, or says that the change makes no existing statement untrue and how that was checked.

## Documentation site (GitHub Pages)

`docsite/` is the interactive reader for learning, published to GitHub Pages. It is additional work on top of the MVP runtime: same workflow as the code, not a separate process.

- Pages are Markdown under `docsite/pages/` and are listed in `docsite/site.toml`. Static assets live in `docsite/static/`, page templates in `docsite/templates/`.
- The interactive assembly reader (source Python on the left, generated `prog.s` in the middle, annotated `runtime.s` helper on the right, plus object-layout diagrams) is built from the real files in the repo, not from copies. When `runtime.s` or codegen changes, the pages that quote it change in the same pull request.
- `uv run docsite build` must succeed after any change to `docsite/`, to `README.md`, or to any file the site reads (currently `README.md`, `docs/core-design.md`, `runtime.s` header comments, `tests/mvp/manifest.toml`). `uv run docsite serve` builds and serves locally for checking.
- No phases, status, or roadmap in the pages themselves beyond a short "What exists" note. Plans belong in `docs/`, history belongs in git.
- Figures and annotated listings are generated at build time from repo sources where possible; checked-in images under `docsite/static/` are only for hand-drawn diagrams with the source noted.

## Python code standards

These apply to all Python in this repository (frontend, judge, tooling).

- **Command lines use `typer`.** Never `argparse`.
- **Output uses the `logging` module.** Never a bare `print`. Each module gets `log = logging.getLogger(__name__)`; the CLI configures the handler.
- **Every module, class and function has a docstring**, including private and nested ones. Say what it does and anything a reader could not guess from the signature.
- **Docstrings describe every parameter and the return value**, in `Args:` and `Returns:` sections: what each one means, its unit where it has one, and any constraint on it.
- **No magic constants.** Numbers and strings with meaning get a named module-level constant, with a comment explaining the value where it is not obvious.
- **Comment the non-obvious.** Where code depends on something outside itself, such as a syscall number, a calling convention, or the object memory layout, explain it at the point of use.
- **Small functions over closures that mutate outer state.** Return values; do not use `nonlocal` counters.

## Assembly standards (x86-64 Linux only)

- The file starts with `.intel_syntax noprefix`. It is GNU assembler syntax, assembled with GNU `as`.
- The symbol for C-visible function `foo` is `foo`. Declare it with `.globl foo` and `.type foo, @function`, align with `.p2align 4`.
- Labels that start with `.L` are local to the file. Use them for everything except exported symbols.
- Integer and pointer arguments arrive in `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`; result in `rax`. A seventh integer argument is at `[rsp + 8]`.
- You may freely use `rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8` to `r11`. You must preserve `rbx`, `rbp`, `r12` to `r15` and `rsp`. Leave the direction flag clear.
- `#` starts a comment.
- Read-only constants go in `.section .rodata`, addressed relative to `rip`.
- End every assembly file with `.section .note.GNU-stack,"",@progbits`.

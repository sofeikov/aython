# Working in this repository

aython is a tiny Python subset running as hand-written x86-64 assembly on Linux, with a Python host frontend that emits the assembly and a runtime written in assembly. Read [docs/core-design.md](docs/core-design.md) for the project: what the MVP subset is, the object layout, the correctness rule, and the phases.

This file is for coding agents. It covers workflows: how designs, code, and docs move together. Assembly instruction details live in the design docs, not here.

## General rules

- Design and implementation ship in the same branch and pull request. Every behavior change carries its `docs/` update with it — never a design-only PR, never code without the doc.
- `docs/` holds proposals and decisions. `README.md` describes the present state only: what exists and how to use it. No phases, status, roadmap, or development history in READMEs; plans belong in `docs/`, history belongs in git. When a change makes a README inaccurate, update it in the same change.
- Run everything through `uv` (`uv run aython ...`, `uv run docsite ...`). There is no other setup.
- Timings and behavior claims are only meaningful on native x86-64 Linux hardware. Never report numbers taken under emulation.
- A change is not finished until every text it affects is right. See [Documentation moves with the change](#documentation-moves-with-the-change).

## Documentation moves with the change

The documentation and the explanations written for learners are part of the change, not a follow-up. Update them in the same pull request as the code, every time, without being asked.

**Find what the change made untrue.** Search the repository for the feature name, the builtin, the runtime symbol, and any count or figure the change moves (`grep -rn "straight-line" --include='*.md' .`). A statement that was true before the change and is false after it is a defect of the change, wherever it is written. The interactive figures in `docsite/static/widgets/` and the figure modules in `docsite/figures/` hold rules and names as code, so search them too (`grep -rn "int_floordiv" docsite/`).

**Where to look.**

| The change affects | Update |
|---|---|
| The subset: a statement, expression, builtin, method or import form admitted or refused | `docs/core-design.md` (Program contract); "The subset" in `README.md`; "What the subset admits" in `docsite/pages/start.md`; `docsite/pages/report/frontend.md`. A new method also goes in `METHODS_BY_RECEIVER` in `docsite/figures/overview.py`: the build fails until the grouping matches `frontend.METHOD_ARITIES`. A new difference from CPython also goes in `docsite/pages/report/limits.md` |
| Object layout, reference-count rules, immortals, the allocator or its free lists | `docs/core-design.md` (Object layout), the header comment of `runtime.s`, `docsite/pages/report/objects.md`, and every widget whose header comment names the changed layout or symbol |
| A runtime helper: added, renamed, removed, or its algorithm changed | `docsite/pages/report/runtime.md`; `READER_EXAMPLES` in `docsite/figures/examples.py` (a helper the reader names that `runtime.s` no longer exports fails the build); the pages that cut it with `runtime("<symbol>")`; any widget that simulates it, which must reproduce the new algorithm |
| Code generation: frame and slot layout, the calling sequence, ownership calls, control flow, exception unwinding | `docsite/pages/report/codegen.md`, `docsite/pages/report/machine.md` where it explains emitted code, `docs/core-design.md`. Steppers on those pages carry hand-written register and slot values for the code they step through: re-read each against the new listing |
| Abort behaviour, exception kinds, the handler stack | `docs/core-design.md` (Correctness policy, Exceptions), `docsite/pages/report/runtime.md` and `codegen.md`; the kind list on `start.md` is read from `frontend.EXC_KINDS` |
| The command line: a command or option of `aython` or `docsite` added, renamed or removed, or its output format | The "Using ..." sections of `README.md`; the examples and sample output lines in `docsite/pages/start.md` (its command table is generated from the Typer apps); `docs/core-design.md` where it describes `run` or `check` |
| The judge: marker kinds, verdict rules, the leak probe, the CPython shims | `docs/core-design.md` (Correctness policy, Phases), `docsite/pages/report/judge.md`, the marker table in `docsite/pages/start.md`, "What is here" in `README.md` |
| The corpus: programs added or removed | The counts in `README.md` ("What is here"), which `uv run docsite build` checks against `tests/mvp/`; pages read every other count from `data.corpus` |
| The fuzzer: generation rules, verdict kinds, CI counts | The docstring of `src/aython/fuzz.py`, `.github/workflows/ci.yml`, the fuzzer total in `README.md` (checked by the build), `docsite/pages/report/judge.md` |
| Benchmarks: a program, the method, a recorded result | `docs/bench-design.md`, `src/aython/bench.py`, `bench/programs/`, `bench/results/`, `docsite/pages/report/speed.md`, and the two ratios `README.md` quotes (checked by the build). Only results from native x86-64 Linux |
| The stdlib census: a new entry or a moved floor | `docs/stdlib-census.md` (the site reads its entries from there), `--min-accepted` in `.github/workflows/ci.yml`, the census figure in `README.md` (checked by the build), `docsite/pages/report/census.md` |
| The parser track: a slice, a token or node kind, a refusal | `docs/parser-design.md`, `parser/README.md`, `docsite/pages/report/parser.md`, "Using the parser track" in `README.md`, and the parser steps in `.github/workflows/ci.yml` |
| A decision, or building that departs from a design | The design document ("Decisions made in review", "What changed in the building"), `docsite/pages/report/decisions.md` |
| A new milestone (a new type, statement family or track) | A new section in `docs/core-design.md` under Later, or a new `docs/<topic>-design.md` linked from it and from "Documentation" in `README.md`; the report chapter that the milestone belongs to |
| An interactive figure's subject: anything a figure in `docsite/static/widgets/` encodes, which its header comment names | The figure itself. Run `uv run docsite serve`, open the page, and try every control with the mouse and the keyboard, on a narrow window (375 px, no sideways scroll) and in both the light and dark themes |
| Site navigation or layout, a page added or renamed | `docsite/site.toml`, the top bar in `docsite/templates/page.html.j2`, `docsite/README.md`, and the chapter list in "Documentation" in `README.md` |

**Design documents.** A design in `docs/` ships in the same pull request as the code it describes. When the building departs from the plan, say so in the document in the same pull request (a "What changed in the building" section), and resolve what it listed as open. Do not leave a design that describes something other than what was built.

**Explain it to a learner.** Where a change is visible in what a program can do, or in how the system works, the report chapter that covers it says what changed in its own terms: the Python a reader writes, the assembly that results, and why. A fact recorded only in a design document is not yet explained.

**Say what you updated.** The pull request description lists the documents changed, or says that the change makes no existing statement untrue and how that was checked.

## Documentation site (GitHub Pages)

`docsite/` is the learning site published at https://sofeikov.github.io/aython/: getting started, a technical report in chapters, an interactive assembly reader and a glossary. It follows the same workflow as the code, not a separate process. [docsite/README.md](docsite/README.md) is the reference for writing pages, figure data and widgets.

- Pages are Markdown under `docsite/pages/`, listed in `docsite/site.toml`. Build-time data comes from the modules in `docsite/figures/`, interactive figures are ES modules in `docsite/static/widgets/`, and the one page template is `docsite/templates/page.html.j2`.
- Code shown on a page is cut from the repository when the site is built, never pasted: generated assembly with `emit(...)`, runtime helpers with `runtime(...)`, Python with `pydef(...)` and `pyfile(...)`, CPython's output with `python_output(...)`. Numbers that move are read from `data.*`, never typed in. When the code a page quotes changes, the page's explanation of it changes in the same pull request.
- The build reads `runtime.s`, `src/aython/`, `tests/mvp/` (each program's expectation is its `# mvp:` comment; there is no manifest), `docs/stdlib-census.md`, `bench/`, `.github/workflows/ci.yml`, `docsite/` itself, and `README.md`, whose figures it checks. `uv run docsite build` must succeed after any change to any of them, and fails, naming the page, when a quoted symbol, label, file or function no longer exists, a figure module finds nothing to parse, or a link or anchor leads nowhere.
- A widget that simulates runtime or code-generator behaviour reproduces the algorithm `runtime.s` or `codegen.py` actually implements, and its header comment names the file and symbols it follows. Change the widget in the same pull request as the code.
- After changing a page or a widget, run `uv run docsite serve` and look at it: diagrams render, listings are the right cut, every interactive figure works with the keyboard, at phone width and in both themes.
- No phases, status or roadmap in the pages beyond a short "What exists" note. Explaining why the current design is what it is, including what was tried and rejected, is the point. Plans belong in `docs/`, history belongs in git.
- Checked-in images under `docsite/static/` are only for hand-drawn diagrams, with their source noted.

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

# aython

A tiny Python subset that runs as hand-written x86-64 assembly on Linux. Straight lines only: assignment, arithmetic, lists, `print`/`len`/`append`. No CPython at runtime — the executable is yours, down to the `mmap` and the `write` syscalls.

This site is the learning companion: [get started](start/) with the toolchain, then [read the assembly](reader/) pane by pane — Python on the left, generated assembly in the middle, runtime helpers on the right, all built from the repository itself at site-build time.

## Where things live

| | |
|---|---|
| Subset and rules | [docs/core-design.md](https://github.com/sofeikov/aython/blob/docs/core-design/docs/core-design.md) |
| Frontend and judge | `src/aython/` |
| Runtime | `runtime.s`, fully annotated |
| Tests | `tests/mvp/`, each file carrying its `# mvp:` expectation |

## Status

Straight-line MVP. Control flow (`if`/`while`/`def`), strings, dicts, and a self-hosted parser are explicitly later — the design doc says in what order.

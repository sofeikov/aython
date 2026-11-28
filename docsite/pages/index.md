# aython

A tiny Python subset that runs as hand-written x86-64 assembly on Linux. Branches, loops, functions, minimal classes, iteration, and exceptions: `if`/`elif`/`else`, `while`, `for x in ...` over lists, strings, dicts, and `range(...)`, `try`/`except`/`finally`, `and`/`or` chains, top-level `def`, minimal `class`. No CPython at runtime — the executable is yours, down to the `mmap` and the `write` syscalls.

This site is the learning companion: [get started](start/) with the toolchain, then [read the assembly](reader/) pane by pane — Python on the left, generated assembly in the middle, runtime helpers on the right, all built from the repository itself at site-build time.

## Where things live

| | |
|---|---|
| Subset and rules | [docs/core-design.md](https://github.com/sofeikov/aython/blob/main/docs/core-design.md) |
| Parser track | [docs/parser-design.md](https://github.com/sofeikov/aython/blob/main/docs/parser-design.md) |
| Frontend and judge | `src/aython/` |
| Runtime | `runtime.s`, fully annotated |
| Tests | `tests/mvp/`, each file carrying its `# mvp:` expectation |

## Status

Control flow, strings, dicts, ranges, `for`, `try`/`except`/`finally` (plus bare-`raise` re-raising), and `and`/`or` are done; the bench harness records ELF-vs-CPython numbers; the self-hosted parser track has a design doc and its first slice (a raw-syscall file reader). The design docs say what comes next, in what order.

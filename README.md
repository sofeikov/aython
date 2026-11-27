# aython

Python subset in x86-64 assembly. MVP: straight-line programs compiled by a host frontend into assembly plus a hand-written runtime, judged against CPython.

See [docs/core-design.md](docs/core-design.md) for what is being built and why.

## Status

Design only. Nothing runs yet. The MVP covers straight-line code (assign, arithmetic, lists, `print`/`len`/`append`) with no control flow — see the design doc.

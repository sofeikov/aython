# Parser track (self-hosted reader + tokenizer + parser)

Slice 1 of `docs/parser-design.md`: `dump.s` copies a file to stdout
through libc `open`/`read`/`write`/`close` — the I/O half the future tokenizer needs.

Slice 2: `tok.s` reads the file into a 64 MiB arena, tokenizes the MVP
subset (`NAME`, `INT`, `STR` in either quote style, punctuation,
`NEWLINE`/`INDENT`/`DEDENT`/`EOF`) into a bump-allocated array, and
replays it one token per line. The first bad byte aborts with
`parser: <what> (line N)` on stderr and exit 1.

Slice 3: `parse.s` reuses the slice-2 front end, then runs a
recursive-descent parser over the token array (one function per
grammar rule, arena-allocated AST nodes) and prints the canonical
sexp: one s-expression per top-level statement, names and literals
spelled out. `aython sexpdump` is the Python oracle that dumps `ast`
the same way. The first bad token aborts with
`parser: <what> (line N)` on stderr and exit 1, no recovery.

```bash
as -o dump.o dump.s && cc -o dump.elf dump.o
./dump.elf dump.s | diff - dump.s && echo IDENTICAL
seq 1 3000 > /tmp/big.txt && ./dump.elf /tmp/big.txt | diff - /tmp/big.txt && echo CHUNKED-OK
./dump.elf /nonexistent; echo "exit=$? (want 1)"
./dump.elf; echo "exit=$? (want 1)"
rm -f dump.o dump.elf

as -o tok.o tok.s && cc -o tok.elf tok.o
for f in ../tests/mvp/*.py; do
  uv run aython tokdump "$f" > /tmp/ref.out
  ./tok.elf "$f" > /tmp/got.out
  diff /tmp/ref.out /tmp/got.out || echo "DIFF in $f"
done && echo TOKENS-IDENTICAL
./tok.elf /nonexistent; echo "exit=$? (want 1)"
printf 'x = 1\n\x01\n' > /tmp/bad.py && ./tok.elf /tmp/bad.py; echo "exit=$? (want 1)"
rm -f tok.o tok.elf

as -o parse.o parse.s && cc -o parse.elf parse.o
for f in ../tests/mvp/*.py; do
  uv run aython sexpdump "$f" > /tmp/ref.out 2>/tmp/referr; ref_code=$?
  ./parse.elf "$f" > /tmp/got.out 2>/tmp/goterr; got_code=$?
  if [ $ref_code -eq 0 ] && [ $got_code -eq 0 ]; then
    diff /tmp/ref.out /tmp/got.out || echo "DIFF in $f"
  elif [ $ref_code -ne 0 ] && [ $got_code -ne 0 ]; then
    true  # both refuse: exit-code parity is the contract here
  else
    echo "EXIT-DIFF in $f (ref=$ref_code got=$got_code)"
  fi
done && echo SEXP-CHECKED
./parse.elf /nonexistent; echo "exit=$? (want 1)"
printf 'x = \n' > /tmp/badexpr.py && ./parse.elf /tmp/badexpr.py; echo "exit=$? (want 1)"
rm -f parse.o parse.elf
```

Slice 5: `emit.s` reads the canonical sexp (one statement per line, as
printed by `parse.elf`) for straight-line programs and writes
equivalent assembly to stdout. Anything else is refused with
`parser: unsupported (line N)` (the sexp line). `emitdiff.sh`
behavior-diffs the self-hosted chain against the host codegen over the
straight-line `pass_*` subset.

```bash
as -o emit.o emit.s && cc -o emit.elf emit.o
./parse.elf prog.py > prog.sexp && ./emit.elf prog.sexp > prog_emit.s
as -o prog.o prog_emit.s && cc -o prog.elf prog.o ../runtime.s && ./prog.elf
bash emitdiff.sh && echo EMITDIFF-IDENTICAL
rm -f emit.o emit.elf
```

Errors print one `parser: ...` line to stderr and exit 1, matching the
runtime's error policy. The sexp is syntactic: semantic checks
(unknown calls, arity, use-before-assignment) stay in the host
frontend, and both sexp sides accept that superset identically — see
`docs/parser-design.md` for the slices and the scope decisions.

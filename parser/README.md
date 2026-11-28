# Parser track (self-hosted reader + tokenizer)

Slice 1 of `docs/parser-design.md`: `dump.s` copies a file to stdout
through libc `open`/`read`/`write`/`close` — the I/O half the future tokenizer needs.

Slice 2: `tok.s` reads the file into a 64 MiB arena, tokenizes the MVP
subset (`NAME`, `INT`, `STR` in either quote style, punctuation,
`NEWLINE`/`INDENT`/`DEDENT`/`EOF`) into a bump-allocated array, and
replays it one token per line. The first bad byte aborts with
`parser: <what> (line N)` on stderr and exit 1.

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
```

Errors print one `parser: ...` line to stderr and exit 1, matching the
runtime's error policy. See `docs/parser-design.md` for the slices.

# Parser track (self-hosted reader)

Slice 1 of `docs/parser-design.md`: `dump.s` copies a file to stdout
with raw syscalls only — the I/O half the future tokenizer needs.

```bash
as -o dump.o dump.s && ld -o dump.elf dump.o -e _start
./dump.elf dump.s | diff - dump.s && echo IDENTICAL
seq 1 3000 > /tmp/big.txt && ./dump.elf /tmp/big.txt | diff - /tmp/big.txt && echo CHUNKED-OK
./dump.elf /nonexistent; echo "exit=$? (want 1)"
./dump.elf; echo "exit=$? (want 1)"
rm -f dump.o dump.elf
```

Errors print one `parser: ...` line to stderr and exit 1, matching the
runtime's error policy. See `docs/parser-design.md` for the slices.

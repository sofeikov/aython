#!/bin/bash
# emitdiff: behavioral diff of the self-hosted straight-line emitter.
#
# For every straight-line program in SUBSET below, this generates assembly
# twice: once with the host frontend (frontend.py + codegen.py) and once
# with the self-hosted chain (parse.elf sexp piped through emit.elf).
# Both outputs are assembled with runtime.s and run; stdout bytes and the
# exit status must agree. Files outside the straight-line subset must be
# refused by emit.elf with one "parser: unsupported (line N)" stderr line
# and exit 1. Not touching src/aython/cli.py: plain shell plus one tiny
# throwaway host driver, CI-style like the sexp check in ci.yml.
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# Straight-line subset: assign, int/str literals, + - * / // % on ints,
# print, len, list displays, subscript load. Anything else is refused.
SUBSET="pass_arith pass_floor pass_list pass_nested pass_seq_ops pass_leakflat"
REFUSE_SEXP="ref_if ref_cmp ref_callattr"
as -o "$WORK/emit.o" "$ROOT/parser/emit.s" || exit 1
cc -o "$WORK/emit.elf" "$WORK/emit.o" || exit 1
as -o "$WORK/parse.o" "$ROOT/parser/parse.s" || exit 1
cc -o "$WORK/parse.elf" "$WORK/parse.o" || exit 1
cat > "$WORK/hostgen.py" <<'EOF'
"""Throwaway host codegen driver for emitdiff (not part of the CLI)."""
import sys
from pathlib import Path
from aython.codegen import generate
from aython.frontend import compile_source
src = Path(sys.argv[1]).read_text()
tree, variables, funcs = compile_source(src, sys.argv[1])
sys.stdout.write(generate(tree, variables, funcs))
EOF
fail=0
for name in $SUBSET; do
  f="$ROOT/tests/mvp/$name.py"
  uv run --project "$ROOT" python3 "$WORK/hostgen.py" "$f" > "$WORK/host.s" 2>"$WORK/host.err" || { echo "HOST-REFUSED $name (not a straight-line file?)"; cat "$WORK/host.err"; fail=1; continue; }
  as -o "$WORK/host.o" "$WORK/host.s" || { echo "HOST-AS-FAIL $name"; fail=1; continue; }
  cc -o "$WORK/host.elf" "$WORK/host.o" "$ROOT/runtime.s" -lm || { echo "HOST-CC-FAIL $name"; fail=1; continue; }
  "$WORK/host.elf" > "$WORK/host.out" 2>"$WORK/host.stderr"; host_code=$?
  "$WORK/parse.elf" "$f" > "$WORK/prog.sexp" 2>"$WORK/parse.err" || { echo "SEXPDIFF-FAIL $name: parse.elf refused a corpus file"; fail=1; continue; }
  "$WORK/emit.elf" "$WORK/prog.sexp" > "$WORK/emit.s" 2>"$WORK/emit.err" || { echo "EMIT-REFUSED $name"; cat "$WORK/emit.err"; fail=1; continue; }
  as -o "$WORK/emit.o" "$WORK/emit.s" || { echo "EMIT-AS-FAIL $name"; fail=1; continue; }
  cc -o "$WORK/prog.elf" "$WORK/emit.o" "$ROOT/runtime.s" -lm || { echo "EMIT-CC-FAIL $name"; fail=1; continue; }
  "$WORK/prog.elf" > "$WORK/emit.out" 2>"$WORK/emit.stderr"; emit_code=$?
  if [ "$host_code" -ne "$emit_code" ]; then echo "EXIT-DIFF $name (host=$host_code emit=$emit_code)"; fail=1; continue; fi
  cmp -s "$WORK/host.out" "$WORK/emit.out" || { echo "STDOUT-DIFF $name"; diff <(od -c "$WORK/host.out") <(od -c "$WORK/emit.out") | head -10; fail=1; continue; }
  echo "IDENTICAL $name (exit=$host_code, $(wc -c < "$WORK/host.out") stdout bytes)"
done
printf '(if (name x) (block (assign (name y) (num 1))) (block))\n' > "$WORK/ref_if.sexp"
printf '(assign (name x) (cmp < (name x) (num 1)))\n' > "$WORK/ref_cmp.sexp"
printf '(expr (call (attr (name a) append) (num 1)))\n' > "$WORK/ref_callattr.sexp"
for name in $REFUSE_SEXP; do
  "$WORK/emit.elf" "$WORK/$name.sexp" > "$WORK/$name.s" 2>"$WORK/$name.err"; code=$?
  if [ "$code" -ne 1 ]; then echo "REFUSE-FAIL $name (exit=$code, want 1)"; fail=1; continue; fi
  grep -q "^parser: unsupported (line 1)$" "$WORK/$name.err" || { echo "REFUSE-MSG-FAIL $name"; cat "$WORK/$name.err"; fail=1; continue; }
  echo "REFUSED $name (as specified)"
done
if [ "$fail" -ne 0 ]; then echo "EMITDIFF-DIFFERENT"; exit 1; fi
echo "EMITDIFF-IDENTICAL"

# Parser design: reading source without Python

The host frontend parses with Python's `ast`, so today the project still
needs CPython to translate anything. The self-hosted track removes that:
an assembly program that opens a source file, tokenizes it, parses the
MVP subset with a recursive-descent parser, and builds syntax trees in
the arena. Its prerequisites — strings for names, dicts for symbol
tables — already exist, which is why this track is unblocked now.

## Goal

`parser/parse.elf prog.py` prints a canonicalsexp of the program (one
s-expression per statement, names and literals spelled out) that a
future emitter lowers to the same `.s.gen` the host writes today. The
sexp is the contract: diffable, testable against a Python reference
that dumps `ast` the same way. Slice 5 lowers the straight-line subset
of that sexp to equivalent assembly; everything past straight lines
still waits for the general emitter.

## Non-goals for the track

- No error recovery: first bad byte aborts with a line number, like the
  host frontend refuses today.
- No accepted superset: exactly the subset `frontend.py` accepts, no
  more. Anything else is refused with `unsupported`, same words.
- No general codegen in the track: the host emitter stays Python for
  everything past straight lines. Only the straight-line subset
  (slice 5) has moved to assembly, now that the tree printer is
  byte-stable.

## Slices

1. **Reader (done).** `parser/dump.s` opens `argv[1]` with libc
   `open`/`read`/`write`/`close` and copies it to stdout.
   No arena, no parsing — it proves the syscall half (fd handling,
   chunk loop, partial writes, error exits) in project style.
2. **Tokenizer (done).** `parser/tok.s` reads the file into the tail
   of a fresh 64 MiB `mmap` arena (via libc, same size as the runtime), scans bytes to a bump-allocated
   array of 32-byte tokens (`NAME`, `INT`, `STR`, punctuation,
   `NEWLINE`/`INDENT`/`DEDENT`, `EOF`), then replays the array one
   line per token. Tested by dumping tokens for every corpus file and
   diffing against the `aython tokdump` Python reference, which
   implements the same rules and the same `parser: ... (line N)`
   errors.

What changed in the building: the plan said single-quoted `STR`,
but the corpus spells strings double-quoted, so both quote styles
tokenize to the same `STR` contents. Punctuation covers the whole
refusal corpus too (`/`, f-string braces, `@`), not just the MVP
operators, so every `tests/mvp/*.py` file dumps cleanly. Newlines
and indentation are suppressed inside `([{` brackets, like CPython.
3. **Parser (done).** Recursive descent over the token array, one function per
   grammar rule, building arena nodes. Tested by sexp-diffing the corpus
   against the Python reference.
4. **Tree printer (done).** Canonical sexp output, byte-stable against
   the reference (see Slice 3).
5. **Emitter, straight lines (done).** `parser/emit.s` reads the
   canonical sexp (one statement per line, as printed by `parse.s`)
   for straight-line programs and writes equivalent assembly to
   stdout: `assign` to plain names, int/str literals (negatives via
   `(unary - ...)`), `+ - * / // %` through the same runtime helpers,
   `print`, `len`, list displays, and subscript loads. Anything else
   exits 1 with `parser: unsupported (line N)` naming the sexp line.
   Tested by `parser/emitdiff.sh`, which behavior-diffs the
   self-hosted chain against the host codegen over the straight-line
   `pass_*` corpus subset, plus sexp refusal probes.
6. **Imports (done).** `import m [, n [as l]]` and
   `from m import f [, g [as h]]` parse in `parse.s` (new `.Pimport`
   and `.Pfrom` over the shared alias loop, new node tags 47 `AS`,
   48 `IMPORT`, 49 `FROM`) and print as `(import <alias> ...)` and
   `(from <level> (<mod>) <alias> ...)` with aliases as `(name X)` or
   `(as X Y)`, byte-identical to the `sexpdump.py` reference. The
   level is the leading-dot count (0 for absolute imports); a missing
   module (`from . import m`, level 1) spells an empty `(name )` child
   so the module slot stays in place. Absolute dotted modules spell
   with their dots (`(name a.b)`, `(as a.b c)`); dotted parts after
   relative dots and star imports refuse `unsupported` on
   both sides; parenthesized name lists refuse `bad token` on both
   sides; every other malformed shape refuses `bad token` on both
   sides. The emitter refuses the new nodes like every other
   non-straight-line shape (`emitdiff`'s 6 files have none).

## Slice 3 (done)

`parser/parse.s` reuses the slice-2 reader and tokenizer front end
(open/read into the 64 MiB arena, bump-allocated 32-byte tokens), then
runs a recursive-descent parser over the token array and prints the
canonical sexp: one s-expression per top-level statement, names and
literals spelled out. `src/aython/sexpdump.py` (wired as
`aython sexpdump`) is the Python oracle that dumps `ast` the same way;
CI sexp-diffs every `tests/mvp/*.py` file (stdout byte-identical when
both sides accept, exit-1 parity when both refuse).

Node layout (bump-allocated, 8-byte aligned): `+0` tag id,
`+8` info word (high 32 = aux op id or leaf text length, low 32 =
source line), `+16` child count, `+24` child pointers. Expression
levels mirror CPython precedence (`or`/`and`/`not`/comparison/`|`/
`^`/`&`/shift/add/mul/unary/power/postfix (power right-associative, tighter than unary)); `def` headers parse the full flexible grammar (positional defaults, `*args` or bare `*`, keyword-only with or without defaults, `**kwargs`) and call tails parse `*`/`**` unpacking alongside keywords, reusing power's adjacency rule (a `**` is two `*` tokens with the second starting where the first ends, so `* *x` stays one unpacking whose rest dies in the operand parse); floats reassemble from adjacent
`INT`/`OP(.)`/`NAME`
tokens by pointer arithmetic (`1e-300` is four tokens); f-string
fields re-tokenize inline from the same file image. Errors keep the
track policy: one `parser: <what> (line N)` stderr line, exit 1, no
recovery. Refusal whats stay coarse (`bad token` vs `unsupported`);
wording parity with the reference is exit-code only, since the oracle
spells refusals from `ast` shapes.

What changed in the building: the sexp is deliberately syntactic, not
a second frontend. Semantic checks (unknown calls, arity,
use-before-assignment, method-name vocabulary, non-ASCII escapes past
`\u`/`\U`/`\x`/`\N`) stay in `frontend.py`; both sexp sides accept
that syntactic superset identically, so refusal-parity files
(`rej_float_conv`, `rej_global`, `rej_kwargs`, …) still diff clean and
no corpus file is excluded. Same-line suites (`if x: y = 1`,
`def f(): return 1`) parse like the multiline form. Refusal wording
matches the frontend where both refuse (`unsupported`), with the
offending construct's line: `else`/`finally` clauses report their
keyword line, `except` handlers report the `except` line, and a second
`for` in a comprehension reports `unsupported` at its `for` (the
generic junk path stays `bad token`). Power landed after slice 3 with
the same treatment: a right-associative `power` level between `unary`
and `postfix` (so `-2**2` is `-4` while `(-2)**2` is `4`), spelling
`(binop ** ...)` with aux id 10 and `(augassign ** ...)` with aug aux
id 4. The tokenizer never fuses stars, so `**` is two adjacent
single-`*` `OP` tokens and `**=` is `*` plus an adjacent two-byte `*=`;
`2 * * 3` stays two multiplies (refused, like CPython) because the
second star must start where the first ends. The remaining augmented
assignments landed the same way, with aug aux ids 5–12 mirroring the
binop numbering (`/` `//` `%` `|` `^` `&` `<<` `>>`; `**` stays 4):
`(augassign / ...)` through `(augassign >> ...)` spell identically on
both sexp sides. Their token shapes follow from what the tokenizer
already fuses: `/=`/`%=`/`&=`/`|=`/`^=` arrive as two adjacent
single-byte `OP` tokens, `//=` as two-byte `//` plus an adjacent `=`,
and `<<=`/`>>=` as a single `<`/`>` plus the fused `<=`/`>=` tail (the
tokenizer merges the last two bytes, so the parser checks the tail
spelling and adjacency instead). `.Passign_expr` and `.Pae_*` check
each shape with the same adjacency rule as `**=` (spaced `x / = 2` or
`x < <= 2` stays refused on both sides, like CPython), advancing past
both tokens before the shared `.Pae_aug` path, and each expression
level stops before a fused tail — `.Pmul` for `/`/`%`/`//`, `.Pbor` /
`.Pbxor` / `.Pband` for `|`/`^`/`&`, `.Pcmp` for `<`/`>` — mirroring
`.Pmul_ckwide`, so the statement fold sees the operator untouched and
every pre-existing sexp stays byte-identical. Annotations landed after
slice 3 the same way: each `:` type (one per parameter, one after
`->`, one in `AnnAssign`) parses a single `.Pexpr` and discards it,
so only subset-shaped annotations are admitted and no new sexp node
exists — a valued `x: T = v` spells `(assign ...)` exactly like
`x = v`, and a bare `x: T` spells no line at all. The bare form
returns a `-1` skip sentinel from `.Pstmt`; all three statement
collectors (top-level, indented suite, same-line suite — the last
spelling an empty `(block)`) advance the cursor without pushing. The
`-`/`>` of `->` are two adjacent single-byte `OP` tokens, checked
like `**` adjacency; annotated tuple/subscript targets stay
`unsupported`. `parser/emit.s` is unaffected: no new sexp shape
exists, so `emitdiff.sh` still passes unmodified.

Multi-target chains landed the same way, but this time the sexp does
grow: `a = b = v` spells `(assign (name a) (name b) <v>)` on both
sides, so every pre-chain sexp stays byte-identical while chains print
targets-then-value through the generic assign printer (which already
prints all children — no printer change). `.Pae_assign` parks each
target on the temp stack and loops on `=`: every link must be a plain
`NAME` leaf with fresh text (subscript, attribute, tuple, starred, and
repeated targets refuse `unsupported` at the `=` token; annotated
chains never reach the loop — `x: T = y = v` is a syntax error on both
sides, `bad token` in the assembly, a parse failure in the
reference). The build fills one `ASSIGN` node with the parked targets
plus the shared value. `parser/emit.s` is unaffected: it parses one
`(name ...)` target and one value expression, so a two-name assign
fails its closing-paren check exactly like any other non-straight-line
shape, and `emitdiff.sh` still passes unmodified.

second star must start where the first ends. Flexible signatures landed
after power the same way: new node tags 40–46 (`DEFAULT`, `VARARG`,
`STAR` with 0 children for bare `*` and 1 for `*x`, `KWONLY`,
`KWDEFAULT`, `KWARG`, `DSTAR`) spell params and unpackings, with plain
positionals staying bare names so every pre-flexsig sexp is
byte-identical; `raise` args keep stars refused (gated on the call's
keyword flag, matching the reference). Tuple `except` handlers landed
after flexsigs the same way: no new node tag exists — the handler's
kind child is a `TUPLE` node of `NAME` leaves, printed `(handler
(tuple (name A) (name B)) (block ...))` (`(tuple)` when empty), so
every pre-tuple sexp is byte-identical. A parenthesized single
(`except (A):`) parses to the same bare `NAME` leaf `ast` yields, and
each listed name must be supported on both sides (unknown names stay
`unsupported`, keeping refusal parity).

## Slice 5 (done)

`parser/emit.s` closes the straight-line loop without Python: it reads
the canonical sexp file (one statement per line, as printed by
`parse.elf`), collects variable names in a first scan, emits one flat
`main_main` frame with the same helpers and ownership discipline the
host uses (`int_new`/`int_add`/… for values, `aython_incref` on reads,
release-old/compute/store on assignment, per-element `list_append`,
`obj_getitem`/`obj_len` borrowed, `aython_print_obj` plus separators
and newline), then flushes the pooled string literals as `.rodata`
and the stack note. Supported shapes are exactly `assign` to plain
names, int/str literals (negatives via `(unary - ...)`), `+ - * / //
%` on ints, `print`, `len`, list displays, and subscript loads —
everything else (including `augassign`, comparisons, slices, and
method calls) exits 1 with `parser: unsupported (line N)` naming the
sexp-file line. `parser/emitdiff.sh` is the check: it builds both
toolchains, and over the straight-line `pass_*` subset
(`pass_arith`, `pass_floor`, `pass_list`, `pass_nested`,
`pass_seq_ops`, `pass_leakflat`) both ELFs must print byte-identical
stdout with the same exit status; hand-written sexp probes pin the
refusal spelling. CI runs it next to the sexp check.

What changed in the building: the plan said the emitter moves only
once, whole, after byte-stability. It moves in two steps instead:
this slice lowers just the straight-line subset straight from the
sexp text (never from the `.py`), so refusal lines are sexp-file
lines, not source lines. The frame is a fixed upper bound (`nvars` +
1024 temp slots) rather than the host's node-count sizing, and
variable order is first-sexp-appearance (targets and reads in line
order) rather than the frontend's value-before-target order — slots
and comments differ from the host's, so `emitdiff` compares behavior
(stdout bytes plus exit status), not assembly bytes.

## Docstrings (done, slices 3–5 follow-up)

A bare string literal used as a statement (a docstring: module,
function, or stray) is skipped silently everywhere, keeping one sexp
line per statement. The parser accepts a bare `STR` token where a
statement can start and builds a `DOC` node (tag 39, same
pointer/length layout as `STR`), which the tree printer spells `(doc
"...")` with the same escaper as `(str ...)` — including the same
risky-escape refusal, so parity with the reference holds by
construction. The emitter skips `(doc ...)` lines: the quoted
literal is validated with the same decoder as `(str ...)`, but no
code or reference is emitted. The reference printer (`sexpdump`)
reuses its `(str ...)` leaf, so a docstring refuses on exactly the
inputs a string literal refuses. Bare `f"..."` stays refused like every other non-string bare
expression.

## Slice 6 (done)

`import` and `from` parse everywhere a simple statement can start
(top level, indented suites, same-line suites, and — syntactically —
function bodies, where the frontend inlines them at the import point
(from-bindings become locals; nested defs still refuse)). `.Pimport` and `.Pfrom` share one alias loop over
the temp stack: each alias is a `NAME` leaf or an `AS` node (tag 47)
wrapping the module and local leaves, collected into an `IMPORT`
node (tag 48) or a `FROM` node (tag 49, module leaf first). `.Pfrom`
counts the leading dots into the `FROM` aux word (the level: 0 for
absolute imports, 1 for `from .`, 2 for `from ..`); `import` right
after the dots means the module is absent (`from . import m`), spelled
as an empty `(name )` leaf, while a `NAME` there is the module (a dot
after an absolute module extends the leaf across the adjacent dotted
parts by pointer arithmetic, exactly like floats reassemble from
adjacent tokens; a dot on a relative import, or a spaced dot, is
refused). Dotted parts after relative dots, dotted from-aliases, and
star imports refuse `unsupported` at the offending token;
parenthesized name lists and every other malformed shape refuse `bad
token`. The reference mirrors each rule (including the segment scans
that keep parenthesized lists a `bad token` refusal and spaced dots an
`unsupported` refusal), so the sexp gate holds on importing corpus
files, dotted ones included. The tree printer spells the new nodes
with the generic head-plus-kids shape (`(import` / `(from <level>`,
`(as` spelled from the two leaf texts, dotted modules spelling their
dots inside the leaf text), and the emitter refuses them
like every other non-straight-line shape, so `emitdiff.sh` still
passes unmodified.

What changed in the building: the plan spelled relative imports
refused, but the frontend slice needed them, so `FROM` carries the dot
level in aux (absolute imports spell `(from 0 ...)` too — both sides
moved together, keeping the gate at zero mismatch) and the frontend
refuses only what packages would need (level 3+ as above the
top-level package, dotted parts after the dots). The dotted-imports
slice then taught both sides absolute dotted modules (`import a.b`,
`from a.b import x`, `import a.b as c`): one `(name a.b)` / `(as a.b
c)` leaf with the dots inside, extended in assembly by the shared
`.Pial_dot` routine (which drops its own return address before
refusing, since the import-failure labels pop the import frame).

## Classes (done)

Minimal classes parse in `parse.s` (new `.Pclass` after `.Pdef`,
new node tag 50 `CLASS`) and print as `(class <name> (block ...))`
with methods as plain `(def ...)` nodes inside — the reference
(`sexpdump._class`) never renames them, so both sides agree
byte-for-byte. Only the header shape is checked at this layer:
`class Name:` or `class Name():` (the empty parens are admitted and
discarded); any base class, keyword, or decorator refuses
`unsupported`, nested classes refuse `unsupported` (tracked with a
new `class_depth` counter beside `func_depth`, so `def` methods still
parse inside the body while `class` inside a function or class does
not), and malformed headers refuse `bad token`. Bare attribute reads
(`c.x`) parse now too: `.Ppost_attr` builds the `ATTR` node and chains
back into `.Ppost_loop` when no `(` follows, and `.Pae_assign`
accepts `ATTR` targets — so `(attr ...)` spells loads, stores, and
call receivers with one shape on both sides. Slice-5 subset files
never contain either shape, and the emitter refuses `(class ...)`
like every other non-straight-line head (`parser: unsupported`),
so `emitdiff.sh` still passes unmodified. Cross-module classes need
no parser change: the sexp is per-file and syntactic (each file still
spells its own `(class ...)`), while module flattening and
`m__`-prefixed method names live entirely in the host frontend —
the sexp gate stays at zero mismatch with both sides unchanged.

## Class values: pass (done)

Bare `pass` parses in `parse.s` (new `.Ppass` after `.Preturn`,
new node tag 52 `PASS`) and prints as `(pass)` — a leaf mirroring the
`(doc ...)` precedent — on both sides byte-identical. The syntactic
layer admits it everywhere a statement can start (top level, indented
and same-line suites, function and class bodies, like docstrings), so
the sexp gate stays green; the frontend skips it only in class bodies
and refuses it elsewhere as today (`def f: pass` stays refused).
`Assign` and valued `AnnAssign` inside class bodies needed no change:
they already print as generic block children (`(assign ...)`), with
bare `x: T` spelling no line, so both sides round-tripped with zero
mismatch before this slice (verified over the class corpus). The
emitter keeps refusing `(class ...)` at the head without descending,
so `emitdiff.sh` still passes unmodified.

What changed in the building: the plan suggested the emitter might
need a pass case, but it never sees one — straight-line subset files
contain no classes and no passes, and class files refuse at the head.

## Single-inheritance bases (done)

`.Pclass` admits one base in the header: `class D(B):` builds a NAME
leaf for the base, and dotted chains (`m.B`, `a.b.C`) extend it into
nested `ATTR` nodes reusing the `.Ppost_attr` layout (receiver plus
name leaf), so `m.B` spells `(attr (name m) B)` on both sides. The
CLASS node carries three children (name, base, body) and prints as
`(class D (base (name B)) (block ...))`; baseless headers keep the
old two-child shape, so every pre-base sexp is byte-identical.
Exactly one base keeps this shape; two or more move to the base-list
shape below (`(B,)` keeps the CPython trailing-comma shape in both).
Keyword bases (`metaclass=...`), star-unpacked bases, and non-name
bases (`5`, `B + C`, `f(x).B`) refuse `unsupported` at the offending
token on the assembly side and in `sexpdump._class_bases` on the
reference side — exit-code parity
holds either way, and every admitted shape spells byte-identical.
`class D():`, `class D(object):` (a plain `(name object)` leaf: the
no-op is a frontend rule, not a sexp one), and spaced dots (`m . B`,
like every other attribute read) all spell the same on both sides.
`parser/emit.s` is unaffected: it refuses `(class ...)` at the head
without descending, so a based node refuses exactly like a baseless
one and `emitdiff.sh` still passes unmodified.

What changed in the building: the plan said only `()` is admitted,
never bases; the single-inheritance slice needed the base, so the
header now parses one `NAME` or dotted chain with the trailing-comma
shape admitted to match CPython exactly, while the frontend keeps
the semantic wall (registered-class-or-`object` only, no overrides,
inherited `__init__`) described in `docs/core-design.md`.

## Multiple bases (done)

`.Pclass` collects any number of bases on the temp stack (one `NAME`
or dotted `ATTR` build per base, same shapes as the single-base
path), then builds the CLASS node with one child per base plus name
and body. One base keeps the old three-child `(class D (base B)
...)` shape byte-identical; two or more spell `(class D (bases B C
...) ...)` — a new head, so no old sexp changes meaning — and
baseless headers keep the two-child shape, so the gate holds on every
pre-existing corpus file. Commas continue the list (`D(A, B)`),
a trailing comma closes it (`D(A, B,)` and the single-base `(B,)`
both admitted, matching CPython); anything else after a base (a
second `=`, a star, a number) refuses `unsupported` at the offending
token, and the reference (`sexpdump._class_bases`, one entry per
base) mirrors each rule, so exit-code parity holds on every refusal.
The node layout comment tracks the three shapes (two, three, or
four-plus children); the multi-base print loop reuses the `.Ppr_kids`
idiom with the body read as the last child. `parser/emit.s` is
unaffected: it refuses `(class ...)` at the head without descending,
so a `(bases ...)` node refuses exactly like a `(base ...)` one and
`emitdiff.sh` still passes unmodified.

What changed in the building: the plan said the merge machinery
might complicate the header parse (registers versus the temp stack)
and that single-base output must stay byte-identical. The header
does use the temp stack after all — the mark rides on the machine
stack, not in a register, because `r12` is the threaded token-array
end and no scratch register survives `.Psuite_colon` — with the count
dispatch (`0`/`1`/`N` bases) after the suite so one- and zero-base
headers keep their exact old nodes (verified by the unchanged sexp
gate over the whole corpus). A flag-clobber trap bit once during the
building (`xor` between the count `sub` and its `je` made every
header take the two-child path) and is recorded here so the next
slice keeps flag-setting and flag-testing instructions adjacent.

## Exception bases (done)

Builtin-exception bases need no parser change: `class E(ValueError):`
is a plain `NAME` base, spelling `(class E (base (name ValueError))
(block ...))` on both sides, so the existing header shape already
round-trips every erased base (`Exception`, the raisable kinds, and
`BaseException`). The frontend erases them at registration like
`object` (see `docs/core-design.md`); `parse.s`, `sexpdump.py`, and
`parser/emit.s` are byte-identical, with the sexp gate over the new
`pass_exception_bases` corpus files as evidence.

## Try-else (done)

`else` on a `try` with handlers parses in `parse.s` (`.Ptry_else`
after `.Ptry_nohandler`, new node tag 51 `ELSE` with one child) and
prints as a trailing `(else (block ...))` arm, so a guarded block
spells `(try <body> <handlers> [(else <block>)])`. The reference
(`sexpdump._try`) renders the same arm in the same position, and both
sides keep refusing `finally` (`unsupported` at its keyword), so every
pre-else sexp is byte-identical and the gate holds on the new
`pass_try_else` / `rej_try_else_finally` corpus files. A handler-less
`else` never reaches either `_try`: `ast` rejects it first (a
`try`/`finally` takes no `else`), and both the frontend
(`parse_source`) and the reference reshape that one syntax error into
an `unsupported` refusal at the `else` line, matching the assembly
side, which refuses the same token. The bare-`try` shape (same CPython
message, different line) keeps its syntax-error path on both sides.
`parser/emit.s` is unaffected: it refuses `(try ...)` at the head
without descending, so `emitdiff.sh` still passes unmodified.

## Slice stores (done)

`a[lo:hi] = v` parses in `parse.s` (`.Pae_assign` accepts tag 32
`SLICE` beside tag 31 `INDEX`) and prints as `(assign (slice
<base> <lo> <hi> <step>) <value>)` through the generic assign
printer — no printer change, and the reference (`sexpdump._subscript`
with `store=True`) spells the same shape, so the sexp gate holds with
both sides byte-identical. Stepped stores parse and print the same
way; only the host frontend refuses them (`unsupported: stepped
slice store`), so the gate never sees a refusal there.

`del a[lo:hi]` parses in `parse.s` (`.Pdel` takes a slice-rest branch
mirroring `.Psub_slice` with `DEL[base, SLICE[base,lo,hi,step]]`
builds) and prints as `(del <base> (slice ...))` through the generic
del printer; the reference renders the same string. An absent lower
bound (`del a[:]`) checks for the colon before parsing an index,
mirroring `.Ppost_sub`. `parser/emit.s` is unaffected: it refuses
`(assign ...)` slice targets and `(del ...)` slice children like
every other non-straight-line shape, so `emitdiff.sh` still passes
unmodified.

What changed in the building: the `.Pdel` slice rest duplicates the
`.Psub_slice` bound logic with `DEL` terminal builds instead of
chaining into `.Ppost_loop` (a shared tail was not possible: slice
loads chain, deletions wrap). Junk after the closing bracket reports
the bracket cursor, like the load path.

## Conventions (track-wide)

- Same assembly standards as `runtime.s`: `.intel_syntax noprefix`,
  `.globl` + `.type` + `.p2align 4`, local `.L` labels, callee-saved
  discipline, `#` comments, `.note.GNU-stack`.
- Same error policy: one `parser: <what>\n` line on stderr, exit 1.
  No tracebacks, matching the runtime. Tokenizer errors append the
  line number (`parser: bad byte (line 3)`); the first bad byte wins.
- Buffers live in `.bss` until the arena exists; the tokenizer takes
  the arena with it (slice 2 wires `mmap`, same 64 MiB size).
- Every slice ships its check in `.github/workflows/ci.yml` next to
  the existing `check`/`fuzz`/`docsite`/`bench --quick` steps.

## Why this order

The reader is libc calls with no decisions in it, so it cannot
miscompile anything — it either copies bytes or fails loudly. The
tokenizer needs only the reader plus the arena. The parser needs only
tokens. Each slice is verifiable by diffing bytes, the same oracle
habit as the judge.

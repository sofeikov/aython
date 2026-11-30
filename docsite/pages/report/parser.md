<p class="lede">aython's compiler reads Python with CPython's own <code>ast</code> module, so translating a program still needs CPython installed. The self-hosted track replaces that reading step with assembly: a tokenizer and a recursive-descent parser that turn source bytes into a syntax tree with no Python involved, plus a first emitter that turns straight-line trees back into assembly. This chapter shows how each piece works, and how CI checks it, byte for byte, against a Python reference on every corpus file.</p>

The track is four assembly programs under [`parser/`](repo:parser), each a standalone executable with its own `main`:

| File | Lines | Reads | Writes | What it is for |
|---|---|---|---|---|
[% for f in data.parser.files %]| [`[[ f.name ]]`](repo:[[ f.path ]]) | [[ f.lines ]] | [% if f.name == "dump.s" %]a file | the same bytes | Proves the file reading: `open`, a chunked `read` loop, `write` and the error exits[% elif f.name == "tok.s" %]a `.py` file | one token per line | The tokenizer: bytes to `NAME`, `INT`, `STR`, `OP` and layout markers[% elif f.name == "parse.s" %]a `.py` file | one s-expression per statement | The parser and tree printer: tokens to a tree in memory, printed in a fixed text form[% else %]that text form | assembly | The emitter for straight-line programs: tree text to a `.s` file the runtime links with[% endif %] |
[% endfor %]

Together they are [[ data.parser.total_lines ]] lines, against [[ data.runtime.lines ]] in [`runtime.s`](repo:runtime.s). None of them is part of `aython run`, which still uses the Python frontend described in [From source to a checked program](/report/frontend/). The track is a second, independent reader of the same programs.

```mermaid Two ways to read a program. The host path is what aython run uses today; the self-hosted path reads the same file with no CPython, and each of its stages is checked against a Python reference.
flowchart LR
  src["prog.py"]
  subgraph host["host frontend (Python)"]
    ast["ast.parse"] --> check["frontend.py<br/>subset check"] --> cg["codegen.py"]
  end
  subgraph self["self-hosted track (assembly)"]
    tok["tok.s<br/>tokens"] --> parse["parse.s<br/>tree + sexp"] --> emit["emit.s<br/>straight lines only"]
  end
  src --> ast
  src --> tok
  cg --> asm1["prog.s"]
  emit --> asm2["prog_emit.s"]
  asm1 --> link["as + cc with runtime.s"]
  asm2 --> link
  class tok,parse,emit accent
  class ast py
```

## Why a second parser

[`docs/parser-design.md`](repo:docs/parser-design.md) states the goal in one line: the host frontend parses with Python's `ast`, so the project still needs CPython to translate anything, and the track removes that. It also states what the track will not do, and those limits shape everything below:

- **No error recovery.** The first bad byte or token stops the program with one line on stderr and exit status 1, the same policy as the runtime's aborts.
- **Nothing outside the subset's grammar.** The plan said exactly what `frontend.py` accepts, no more. In the building the tree printer became purely syntactic: it refuses shapes outside the subset's grammar with `unsupported`, but prints programs the frontend refuses for semantic reasons, such as a call to an unknown function (see [When the parser refuses](#when-the-parser-refuses) below).
- **No general code generation.** Only straight-line programs are lowered to assembly. Everything with a branch, a loop or a call still goes through `codegen.py`.

The prerequisites were the runtime's strings (for names) and dicts (for symbol tables), which is why the track could start once those existed. In practice the tokenizer and parser use neither: they keep pointers into the file's bytes and compare them byte by byte, as the rest of this chapter shows.

## The contract: bytes against a Python reference

Nobody reads ten thousand lines of parser assembly to decide whether it is right. The track uses the same habit as [the judge](/report/judge/): pick an oracle, then require identical bytes. For the tokenizer and the parser the oracle is a Python program in the repository:

| Implementation under test | Reference | What must match | What the reference is built on |
|---|---|---|---|
| `parser/tok.s` | `aython tokdump` ([`tokdump.py`](repo:src/aython/tokdump.py)) | stdout byte for byte, on every corpus file | Hand-written rules that mirror `tok.s` line for line. Its docstring says any rule change must land in both |
| `parser/parse.s` | `aython sexpdump` ([`sexpdump.py`](repo:src/aython/sexpdump.py)) | stdout byte for byte when both accept; only the exit status when both refuse | CPython's `ast.parse`, then a printer that spells the tree in the canonical form |
| `parser/emit.s` | `codegen.py` through `parser/emitdiff.sh` | the compiled program's stdout and exit status, not the assembly | The host compiler itself |

The two references are not alike. `tokdump` is not CPython's tokenizer: it implements exactly the rules `tok.s` implements, so the check proves that the assembly does what the Python says, not that either agrees with CPython. `sexpdump` does start from CPython (`ast.parse`), so for the parser the check reaches all the way to CPython's own grammar, over the files in the corpus.

::: warning The references are only compared on the corpus
The two references are never compared with each other. Outside the corpus they disagree: a block indented with a tab, or a line ending in a backslash continuation, prints a tree from `sexpdump` (CPython accepts both) but is refused by `tokdump` (`parser: tab indent`, `parser: bad byte`). `parse.s` carries the same tokenizer as `tok.s`, so it refuses those files too. CI never sees such a file, because no corpus program contains one.
:::

## Reading a file: dump.s

`dump.s` is the smallest program in the track and the only one with no decisions in it. It opens `argv[1]` with libc `open`, reads it in 8192-byte chunks into a buffer in `.bss`, writes each chunk to stdout, and closes the file. It can only copy bytes or fail with a message, so it was built first: it settles file descriptors, the read loop, short writes and error exits before anything depends on them. CI checks it by copying `dump.s` itself, by copying 3000 lines of `seq` output (several chunks), and by requiring a non-zero exit for a missing file and for no argument at all.

## The tokenizer, tok.s

`tok.s` reads the whole file into memory, scans it once, line by line, into an array of tokens, then prints the array, one token per line.

### Memory: one arena, no copies

Like the runtime, the tokenizer asks libc `mmap` for one 64 MiB block of memory (an *arena*) and hands out pieces of it by moving a pointer forward. The file's bytes are read straight into the start of the arena. The token array starts at the next 8-byte boundary after the last byte, and grows from there:

```text
arena_base                file_end  tok_base                                arena_ptr
|  the file's bytes, as read  |pad|  token 0  |  token 1  |  token 2  | ...  |  free ...
                                    32 bytes    32 bytes
```

A token is four 8-byte words, written by `emit_token`:

[[ asmfile("parser/tok.s", lines=data.parser.cuts.emit_token) ]]

| Offset | Field | Meaning |
|---|---|---|
| +0 | kind | [% for k in data.parser.kinds %]`[[ k.id ]]` [[ k.name ]][% if not loop.last %], [% endif %][% endfor %] |
| +8 | line | The 1-based source line, which `r14` carries through the whole scan |
| +16 | length | Bytes of text; 0 for the layout markers |
| +24 | pointer | Where the text starts *inside the file image*. The text is never copied |

The last row is the important one. A `NAME` token for `fib` is a pointer to the three bytes `f`, `i`, `b` where they sit in the file, plus the length 3. The parser later compares names by walking those bytes (`.Ptok_is` in `parse.s`), and the tree printer writes them out from the same place. Nothing in the track allocates a string.

`emit_token` also shows the [calling convention](/report/machine/) at work: the kind arrives in `rdi`, the text pointer in `rsi` and the length in `rdx`, the first three argument registers. The routine pushes and pops those three so that its caller can keep scanning with them, and clobbers only `rax` and `rcx`, which a caller may never rely on anyway.

### Classifying bytes

The scan looks at the first byte of each token and jumps on what it is: a letter or `_` starts a `NAME`, a digit starts an `INT`, a quote starts a `STR`, and anything in the punctuation set is an `OP`. Space and tab between tokens are skipped; `#` ends the line's code. Every other byte, including any byte at or above `0x80`, stops the program.

The rules are deliberately small, and each one leaves work for the parser:

- **Keywords are names.** `def`, `if` and `return` come out as `NAME def`, `NAME if`, `NAME return`. The parser tells them apart by comparing bytes.
- **Digits only.** An `INT` is a run of digits and nothing else, so `1.5` is three tokens, `INT 1`, `OP .`, `INT 5`, and `1e-300` is four. The parser glues adjacent pieces back into one float literal by pointer arithmetic, which works because each token points into the file and "adjacent" means "this token ends where the next one starts".

[[ asmfile("parser/tok.s", lines=data.parser.cuts.int_scan) ]]

- **Strings keep their escapes.** A `STR` token's text is what is between the quotes, byte for byte, with a backslash and the byte after it skipped as a pair so that `\"` does not end the string. Both quote styles give the same kind. Strings must end on the line they start, so a triple-quoted string is three tokens (`STR` empty, `STR a`, `STR` empty).
- **Few two-byte operators.** Only [% for op in data.parser.double_ops %]`[[ op ]]`[% if not loop.last %], [% endif %][% endfor %] are fused, checked by loading two bytes at once (`mov ax, [rbx]`) and comparing against one 16-bit constant each. Everything else is single bytes: `**` is two `OP *` tokens, `<<=` is `OP <` followed by `OP <=`, and `->` is `OP -` then `OP >`. The parser accepts such a pair only when the second token starts exactly where the first ends, so `2 * * 3` is refused like CPython refuses it.
- **Brackets pause the layout.** `r15` counts open `(`, `[` and `{`. While it is above zero, the end of a line is not a `NEWLINE` and indentation is ignored, as in CPython, so a list may span lines.

### Indentation becomes markers

Python's blocks are its indentation, and a parser wants explicit block boundaries. The tokenizer converts one into the other with a stack of indentation widths, starting with one entry, 0. At the first code byte of each line it measures the width (the cursor minus the line's start) and compares it with the top of the stack:

- **Deeper:** push the new width and emit one `INDENT`.
- **The same:** emit nothing.
- **Shallower:** pop and emit one `DEDENT` per level until the width matches. If it falls between two levels, the line is refused with `parser: bad dedent`.

At the end of the file one `DEDENT` is emitted for every level still open. Blank lines never reach this code, a comment-only line leaves it at the `#` check before the stack is touched, and a tab in the indentation is refused outright, because a tab has no fixed width.

Here is that code, stepped through for the program below. Its lines are 0, 4, 8, 4 and 0 spaces deep:

[[ pyfile("tests/mvp/pass_fn_fib.py") ]]

[% set m = data.parser.indent.marks %]
[[ stepper(
  code=data.parser.indent.code,
  title="tok.s: the indentation stack, line by line",
  state_title="Tokenizer state",
  steps=[
    {"label": "line 1", "note": "`# mvp: pass`: the first non-space byte is `#`, so the line is a comment. It jumps to `.Lblank` and produces no tokens; the stack is untouched.",
     "lines": [m.hash, m.hash + 1], "state": {"r14 (line)": "1", "rax (width)": "–", "indent_stack": "[0]", "idepth": "1", "markers so far": "none"}},
    {"label": "line 2", "note": "`def fib(n):` starts in column 1. The width is the first code byte's address minus the line's start (`r13`): 0.",
     "lines": [m.width - 1, m.width], "state": {"r14 (line)": "2", "rax (width)": "0", "indent_stack": "[0]", "idepth": "1", "markers so far": "none"}},
    {"label": "line 2", "note": "The top of the stack is the entry at `idepth - 1`, read with a scaled index (`rcx*8 - 8`). 0 equals 0: `je .Lscan`, no marker, straight on to the tokens of the line.",
     "lines": [m.top, m.compare, m.compare + 2], "state": {"r14 (line)": "2", "rax (width)": "0", "indent_stack": "[0]", "idepth": "1", "markers so far": "none"}},
    {"label": "line 3", "note": "`    if n < 2:` is 4 spaces deep. 4 is greater than the top, 0: `jg .Lpush`.",
     "lines": [m.width, m.compare, m.compare + 1], "state": {"r14 (line)": "3", "rax (width)": "4", "indent_stack": "[0]", "idepth": "1", "markers so far": "none"}},
    {"label": "line 3", "note": "`.Lpush` checks there is room (64 levels above the base), stores 4 at `indent_stack[idepth]`, counts it, and emits kind 6, `INDENT`, with no text.",
     "lines": [m.push_entry, m.store, m.store + 1, m.indent_kind, m.indent_kind + 3], "state": {"r14 (line)": "3", "rax (width)": "4", "indent_stack": "[0, 4]", "idepth": "2", "markers so far": "INDENT"}},
    {"label": "line 4", "note": "`        return n` is 8 deep, deeper than 4: one more push and one more `INDENT`.",
     "lines": [m.push_entry, m.store, m.indent_kind, m.indent_kind + 3], "state": {"r14 (line)": "4", "rax (width)": "8", "indent_stack": "[0, 4, 8]", "idepth": "3", "markers so far": "INDENT INDENT"}},
    {"label": "line 5", "note": "`    return fib(n - 1) + ...` is 4 deep. 4 is less than the top, 8, so neither jump is taken and execution falls into `.Lpop`.",
     "lines": [m.compare, m.compare + 1, m.compare + 2, m.pop_entry], "state": {"r14 (line)": "5", "rax (width)": "4", "indent_stack": "[0, 4, 8]", "idepth": "3", "markers so far": "INDENT INDENT"}},
    {"label": "line 5", "note": "`.Lpop` saves the width on the machine stack (the call may clobber `rax`), emits kind 7, `DEDENT`, and restores it.",
     "lines": [m.pop_entry + 1, m.dedent, m.emit_dedent, m.emit_dedent + 2], "state": {"r14 (line)": "5", "rax (width)": "4", "indent_stack": "[0, 4, 8]", "idepth": "3", "markers so far": "INDENT INDENT DEDENT"}},
    {"label": "line 5", "note": "One level is forgotten (`idepth` 3 to 2), so the new top is 4. 4 equals 4: the line belongs to this level, `jmp .Lscan`. The 8 is still in memory but no longer counted.",
     "lines": [m.forget, m.newtop, m.recompare, m.equal], "state": {"r14 (line)": "5", "rax (width)": "4", "indent_stack": "[0, 4]", "idepth": "2", "markers so far": "INDENT INDENT DEDENT"}},
    {"label": "line 6", "note": "`print(fib(10))` is back at 0: one pop, one `DEDENT`, the top is 0, equal. At the end of the file only the base is left, so no more `DEDENT`s follow, and the array ends with `EOF`.",
     "lines": [m.pop_entry, m.dedent, m.emit_dedent, m.forget, m.newtop, m.recompare, m.equal], "state": {"r14 (line)": "6", "rax (width)": "0", "indent_stack": "[0]", "idepth": "1", "markers so far": "INDENT INDENT DEDENT DEDENT"}},
  ]) ]]

### See it on real programs

The figure below runs the reference over a few corpus programs at build time. Every token is shown with the bytes it came from, and every top-level statement with the tree the parser must print for it. These tokens are `aython tokdump`'s output, not `tok.s`'s: this site is built without assembling anything. CI requires the two to be byte-identical on every one of these files.

<figure class="widget">
<div data-widget="tokens"></div>
<figcaption>Tokens and trees for five corpus programs, from the Python references at build time. Point at a token, or tab into the list and use the arrow keys, to see the bytes it covers; point at a statement to see its lines. Try <code>float_imm</code> for the three-token float and <code>fstring</code> for a NAME <code>f</code> followed by a STR.</figcaption>
</figure>

### When the tokenizer refuses

The tokenizer stops at the first problem, with one line on stderr and exit status 1. These are its messages, read from `tok.s`'s read-only data:

| Message | When |
|---|---|
[% for msg in data.parser.messages %]| `[[ msg.text ]][% if msg.line %] (line N)[% endif %]` | [% if "open" in msg.text %]`open` returned -1 (no such file, no permission)[% elif "read" in msg.text %]`read` returned -1[% elif "write" in msg.text %]a write to stdout fell short[% elif "memory" in msg.text %]`mmap` failed, or the file or the tokens overran the 64 MiB arena[% elif "bad byte" in msg.text %]a byte that starts no token, such as a backslash, `$`, `?` or a carriage return (files are LF-only)[% elif "bad string" in msg.text %]a string still open at the end of its line[% elif "bad dedent" in msg.text %]a dedent that lands between two open levels[% elif "tab" in msg.text %]a tab in the indentation[% elif "unclosed" in msg.text %]a bracket still open at the end of the file[% elif "non-ascii" in msg.text %]a byte at or above `0x80`, anywhere[% elif "bad indent" in msg.text %]more than [[ data.parser.max_indent ]] levels of indentation[% else %]see `tok.s`[% endif %] |
[% endfor %]

## The parser, parse.s

`parse.s` begins with a copy of `tok.s`: its first [[ data.parser.shared_prefix ]] lines are identical, line for line, to `tok.s`'s. Where `tok.s` jumps to `.Ldump` to print the token array, `parse.s` jumps to `.Pparse` instead, and parses it.

### Nodes in the arena

The parser builds a tree of nodes in the same arena, after the tokens. Every node has the same header, and its children follow it:

[[ asmfile("parser/parse.s", lines=data.parser.cuts.node_layout) ]]

`.Palloc` makes one. It is a bump allocation exactly like the runtime's: the size is `24 + 8 × children`, the pointer moves forward, and there is no free. The whole program dies at exit, so nothing is ever released.

[[ asmfile("parser/parse.s", lines=data.parser.cuts.palloc) ]]

Note how the info word is built: the operator id (the *aux*) goes into the high 32 bits with `shl rdx, 32`, and the source line is OR-ed into the low 32. One 8-byte load later gives both. The error path reads the line back out of a token the same way, with a 32-bit load (`mov eax, [rax + 8]`).

The node kinds, read from the tree printer's dispatch in `.Pprint`: [% for t in data.parser.tags %]`[[ t.id ]]` [[ t.name ]][% if not loop.last %], [% endif %][% endfor %].

### One routine per precedence level

The parser is *recursive descent*: one routine per grammar rule, each calling the routine for the rule below it. For expressions, the rules are the precedence levels, loosest first, so a tighter operator is parsed deeper in the recursion and ends up deeper in the tree. The table is read from the code: for each level, the first other level its routine calls or jumps to.

[% set words = {".Por": "`or`", ".Pand": "`and`", ".Pnot": "`not`", ".Pcmp": "`<` `<=` `==` `!=` `>` `>=` `is` `in`, chains", ".Pbor": "`\\|`", ".Pbxor": "`^`", ".Pband": "`&`", ".Pshift": "`<<` `>>`", ".Padd": "`+` `-`", ".Pmul": "`*` `/` `//` `%`", ".Punary": "unary `-` and `~`", ".Ppower": "`**`", ".Patom": "names, literals, displays, then calls, `.attr` and `[...]`"} %]
| Level | Routine | Parses | Operands come from |
|---|---|---|---|
[% for step in data.parser.chain %]
| [[ loop.index ]] | `[[ step.level ]]` | [[ words[step.level] ]] | `[[ step.calls ]]` |
[% endfor %]
| [[ data.parser.chain|length + 1 ]] | `[[ data.parser.chain[-1].calls ]]` | [[ words[data.parser.chain[-1].calls] ]] | tokens |

The convention every routine follows is written once in `parse.s`, above `.Pparse`: the token cursor arrives in `rdi`, the end of the token array stays in `r12` for the whole parse, and a routine returns the node in `rax` and the new cursor in `rdx`. A refusal returns 0 in `rax` with the offending token in `rdx`, and every caller passes the 0 straight up. Here is the level for `+` and `-`, in full:

[[ asmfile("parser/parse.s", lines=data.parser.cuts.padd) ]]

Read it as a loop. It parses one term with `.Pmul`, keeps it in `r14`, and while the next token is a one-byte `OP` spelled `+` or `-`, parses another term, allocates a `BINOP` node (tag 20) with the old left side and the new term as children, and makes that the new left side. So `a - b - c` becomes `(a - b) - c`: left-associative, as in Python. The four callee-saved registers it uses (`rbx`, `r13`, `r14`, `r15`) are pushed on entry and popped on both exits, because `.Pmul` and `.Palloc` may be called many times in between and must not lose them.

`.Ppower` is the exception that proves the rule. Power is right-associative and binds tighter than unary minus on its left but not on its right, so its right operand is parsed with `.Punary` again. That is why `-2**2` prints as `(unary - (binop ** (num 2) (num 2)))`, which is -4, while `2**-1` is legal and prints as `(binop ** (num 2) (unary - (num 1)))`.

### Children of unknown number

A block may hold any number of statements, a call any number of arguments. A node's children are a fixed-size array, so the parser cannot allocate the node before it knows the count. It parks each finished child on a small stack in `.bss` (`tmp_stack`, 1024 entries), and when the list ends allocates the node with the right count and copies the pointers in. `.Ptmp_mark` remembers where a list started, `.Ptmp_push` parks a pointer, `.Ptmp_get` reads one back, `.Ptmp_reset` drops them. Nested lists each take their own mark, so an argument list inside a list display does not disturb it.

### Printing the tree

The tree is printed in a fixed text form, a canonical *s-expression* (sexp): one line per top-level statement, each node as `(head child child ...)`, names and literals spelled out. `.Pparse` drives it: parse the whole program into one `BLOCK`, then print each child statement and a newline.

[[ asmfile("parser/parse.s", lines=data.parser.cuts.pparse) ]]

The format is the contract with the reference. `sexpdump` produces the same lines from `ast`:

[[ pydef("src/aython/sexpdump.py", "dump_source") ]]

The sexp spells what is written, not what it means. `elif` has no node: it is an `if` inside the `else` block, exactly as `ast` represents it. An annotation is parsed and dropped, so `x: int = 1` prints as `(assign (name x) (num 1))`, and a bare `x: int` prints no line at all. A docstring is `(doc "...")`.

### What the tokens leave for the parser

Because the tokenizer is so plain, the parser does some lexical work:

- **Floats** are reassembled from adjacent `INT`, `OP .` and `NAME` tokens (in `1e5`, the `e5` is a `NAME`) and printed as one `(float ...)` leaf.
- **f-strings** arrive as `NAME f` immediately followed by a `STR`. The parser re-tokenizes the string's `{...}` fields from the same file image into a separate small token array (`mini_base`), and the printer spells `(fstr (lit "...") (field ...))`.
- **Multi-byte operators** that the tokenizer does not fuse (`**`, `->`, `<<=`, `//=`) are recognised as adjacent single tokens, as described above.

### When the parser refuses

The parser refuses with one of two words, `bad token` for a shape outside the grammar and `unsupported` for a recognised shape the subset excludes, followed by the line of the offending token. Unlike the tokenizer's, these words are not compared with the reference's: `sexpdump` derives its refusals from `ast` shapes, so CI checks only that both sides refuse. Over the [[ data.parser.corpus.files ]] corpus files CI runs, the reference prints a tree for [[ data.parser.corpus.sexp_ok ]] and refuses [[ data.parser.corpus.sexp_refused ]]:

| Corpus kind | Tree printed | Refused | What it shows |
|---|---|---|---|
[% for kind, v in data.parser.corpus.sexp_by_kind.items() %]| `[[ kind ]]` | [[ v.ok ]] | [[ v.refused ]] | [% if kind == "pass" %]Programs the host compiles that the self-hosted parser does not yet read: set displays, `finally`, a bare `raise`, comprehensions with two `for` clauses or nested in another, `\x` escapes, a name repeated in a chain like `x = x = 1`[% elif kind == "rej" %]Programs the frontend refuses: many still print a tree, because their problem is semantic (an unknown call, a global read in a function), not syntactic[% elif kind == "err" %]Programs that fail at run time: most are syntactically ordinary[% elif kind == "abort" %]Programs the executable must abort while the CPython oracle is skipped (documented divergences, arena exhaustion): almost all parse[% elif kind == "inc" %]Helper modules imported by other corpus programs[% else %]Files in `tests/mvp/inc_dotpkg/`, a package the import tests use[% endif %] |
[% endfor %]

The `pass` row measures the gap between the two readers: those programs compile and run through the host frontend, but the self-hosted parser refuses them. The `rej` row shows the other side of "syntactic, not a second frontend". Checks such as arity, use before assignment and unknown calls stay in `frontend.py`, so the sexp admits a syntactic superset of what the frontend accepts, and both references admit the same superset.

## The straight-line emitter, emit.s

`emit.s` reads the sexp text that `parse.s` prints, one statement per line, and writes assembly for it. It reads the *text*, not the tree in memory, so it is a separate program, and the two are joined by a file:

```bash
./parse.elf prog.py > prog.sexp && ./emit.elf prog.sexp > prog_emit.s
as -o prog.o prog_emit.s && cc -o prog.elf prog.o runtime.s -lm && ./prog.elf
```

It accepts only the straight-line shapes: assignment to a plain name, int and str literals (a negative number arrives as `(unary - ...)`), `+ - * / // %` on ints, `print`, `len`, list displays and subscript loads. It scans the file once to collect variable names, emits one flat `main_main` frame, and calls the same runtime helpers with the same ownership discipline the host compiler uses (see [Emitting assembly](/report/codegen/)). Anything else ends it here, with the line number of the sexp line, not of the source:

[[ asmfile("parser/emit.s", lines=data.parser.cuts.die_unsupported) ]]

[`parser/emitdiff.sh`](repo:parser/emitdiff.sh) is its check. For each program in its list ([% for p in data.parser.emitdiff.subset %]`[[ p ]]`[% if not loop.last %], [% endif %][% endfor %]) it compiles the program twice, once with the host compiler and once through `parse.elf` and `emit.elf`, links both with `runtime.s`, runs both, and requires the same stdout bytes and the same exit status. It then feeds `emit.elf` [[ data.parser.emitdiff.refuse|length ]] hand-written sexp lines (an `if`, a comparison, a method call) and requires `parser: unsupported (line 1)` for each.

```mermaid What emitdiff.sh compares for each straight-line program: the behaviour of two executables, not their assembly.
flowchart LR
  py["pass_arith.py"] --> host["frontend.py + codegen.py"] --> a1["host.s"] --> e1["host.elf"] --> o1["stdout, exit status"]
  py --> p["parse.elf"] --> sx["prog.sexp"] --> em["emit.elf"] --> a2["emit.s"] --> e2["prog.elf"] --> o2["stdout, exit status"]
  o1 --- cmp{"identical?"} --- o2
  class p,em,e2 accent
```

The assembly is not compared, and cannot be. `emit.s` sizes its frame as the number of variables plus a fixed 1024 temporary slots, where the host sizes it from the tree, and it numbers variables in order of first appearance in the sexp, where the frontend orders values before targets. The slot offsets and comments differ, so the check compares what the programs do.

## How CI proves it

These are the track's steps in [`.github/workflows/ci.yml`](repo:.github/workflows/ci.yml#L[[ data.parser.ci.first ]]-L[[ data.parser.ci.last ]]), on an `ubuntu-latest` runner, the only place the assembly is built and run:

```yaml
[[ data.parser.ci.text ]]
```

In order: build and check `dump.s`; build `tok.s`, then for every file in `tests/mvp/*.py` and `tests/mvp/inc_dotpkg/*.py` diff `tokdump`'s output against `tok.elf`'s, stopping at the first difference, and require the exact message `parser: bad byte (line 2)` for a planted bad byte; build `parse.s` and, for the same files, diff the sexp when both accept, accept when both refuse, and fail when only one refuses; finally run `emitdiff.sh`.

Over the current corpus that is [[ data.parser.corpus.files ]] files and [[ "{:,}".format(data.parser.corpus.tokens) ]] token lines that `tok.s` must reproduce exactly ([% for kind, n in data.parser.corpus.token_kinds.items() %][[ "{:,}".format(n) ]] `[[ kind ]]`[% if not loop.last %], [% endif %][% endfor %]), and [[ data.parser.corpus.sexp_ok ]] trees `parse.s` must print exactly. Every new corpus program, added for any feature, becomes a new test of the tokenizer and parser for free.

::: takeaway The track's correctness argument
Neither assembly program is trusted because someone read it. `tok.s` is trusted because, on every corpus file, it prints the same bytes as a short Python program that states the rules; `parse.s` because it prints the same tree as CPython's own parser, spelled by another short Python program; `emit.s` because the programs it produces print the same bytes as the host compiler's.
:::

## Conventions

The track follows the runtime's rules, recorded in `docs/parser-design.md` and `AGENTS.md`:

| Convention | Why |
|---|---|
| `.intel_syntax noprefix`, `.globl` + `.type` + `.p2align 4` on `main`, `.L` labels for everything local, `.note.GNU-stack` at the end | The same assembler dialect and layout as `runtime.s`, so one reading habit covers both |
| Callee-saved registers (`rbx`, `rbp`, `r12`–`r15`) pushed on entry and popped on exit by the routines that use them; `rsp` 16-byte aligned at every libc call (six pushes plus `sub rsp, 8` in `main`) | System V rules: libc may clobber everything else, and some libc routines fault on a misaligned stack |
| One `parser: <what> (line N)` line on stderr and exit 1; the first error wins | The runtime's abort policy: no tracebacks, a message a test can grep |
| Arena from `mmap`, same 64 MiB as the runtime; state in `.bss` | No allocator to write, and nothing to free in a program that exits after one pass |
| Every slice ships its CI check in the same change | Each piece is verifiable by diffing bytes, the same oracle habit as the judge |

The design document gives the order of the slices the same reason: the reader is libc calls with no decisions in it, so it cannot miscompile anything; the tokenizer needs only the reader and the arena; the parser needs only tokens. Each step could be checked by diffing bytes before the next one depended on it.

## Where it differs from CPython's parser

- **Bytes.** ASCII only, LF line endings only, no tab indentation, no backslash line continuation, no string spanning lines.
- **Literals.** No hex, octal or binary integers (`0x10` tokenizes as `INT 0`, `NAME x10`, which the parser refuses); `\u`, `\U`, `\x` and `\N` escapes in strings are refused on both sexp sides, because a verbatim-escape tokenizer cannot tell whether they decode to ASCII.
- **Grammar.** Only what the subset admits, minus the shapes listed in the `pass` row above.
- **Errors.** No recovery and no message beyond `bad token` or `unsupported` with a line number. CPython names the problem and points at a column.
- **Limits.** At most [[ data.parser.max_indent ]] levels of indentation and 1024 children pending on the temp stack; a 64 MiB arena for the file, its tokens and its tree together.
- **Nothing runs it.** `aython run` and `aython check` use the host frontend. The track is checked in CI, not used to build programs.

## Where this lives

| Concept | Where |
|---|---|
| File reader | [`parser/dump.s`](repo:parser/dump.s) `main` |
| Tokenizer | [`parser/tok.s`](repo:parser/tok.s) `main` (`.Lnext_line`, `.Ltok`, `.Lpop`, `.Lpush`), `emit_token` |
| Token reference | [`src/aython/tokdump.py`](repo:src/aython/tokdump.py) `tokenize_bytes`; `aython tokdump` in [`cli.py`](repo:src/aython/cli.py) |
| Parser and node allocation | [`parser/parse.s`](repo:parser/parse.s) `.Pparse`, `.Pprogram`, `.Pstmt`, `.Por` … `.Ppower`, `.Patom`, `.Palloc`, `.Ptmp_*` |
| Tree printer | [`parser/parse.s`](repo:parser/parse.s) `.Pprint` |
| Sexp reference | [`src/aython/sexpdump.py`](repo:src/aython/sexpdump.py) `dump_source`, `_Dumper`; `aython sexpdump` |
| Straight-line emitter | [`parser/emit.s`](repo:parser/emit.s) `parse_stmt`, `parse_assign`, `parse_expr`, `emit_header`, `emit_tail`, `die_unsupported` |
| Behaviour check of the emitter | [`parser/emitdiff.sh`](repo:parser/emitdiff.sh) |
| CI steps | [`.github/workflows/ci.yml`](repo:.github/workflows/ci.yml#L[[ data.parser.ci.first ]]-L[[ data.parser.ci.last ]]) |
| Design, slices, decisions | [`docs/parser-design.md`](repo:docs/parser-design.md), [`parser/README.md`](repo:parser/README.md) |
| This page's data | [`docsite/figures/parser.py`](repo:docsite/figures/parser.py), [`docsite/figures/tokens.py`](repo:docsite/figures/tokens.py) |

## Check yourself

[[ quiz([
  {"q": "What does `tok.s` emit for the line `x = 1.5`?",
   "choices": ["`NAME x`, `OP =`, `FLOAT 1.5`, `NEWLINE`", "`NAME x`, `OP =`, `INT 1`, `OP .`, `INT 5`, `NEWLINE`", "`NAME x`, `OP =`, `INT 1.5`, `NEWLINE`", "It refuses the line: there is no float token"],
   "answer": 1,
   "explain": "An `INT` is a run of digits only, and `.` is a one-byte `OP`. The parser sees that the three tokens are adjacent in the file and prints one `(float 1.5)` leaf."},
  {"q": "The indentation stack holds `[0, 4, 8]` and the next code line starts 2 spaces deep. What happens?",
   "choices": ["One `DEDENT`, then the line is scanned at level 4", "Two `DEDENT`s, then an `INDENT` to level 2", "`parser: bad dedent (line N)` on stderr, exit 1, and no tokens on stdout", "Nothing: indentation inside a block is free"],
   "answer": 2,
   "explain": "`.Lpop` pops 8 and emits a `DEDENT`, finds the new top is 4, and 2 is still smaller, so it pops 4 and emits another; the top is now 0, and 2 is greater than 0, so the width lies between two levels and `jg .Lbad_dedent` refuses the line. The token array is only printed after the whole file is scanned (`.Ldump`), so a refusal prints no tokens at all."},
  {"q": "Where is the text of a `NAME` token stored?",
   "choices": ["In a fresh runtime `str` object", "In the 32-byte token itself", "Nowhere: the token points into the file's bytes in the arena, with a length", "In a symbol table dict"],
   "answer": 2,
   "explain": "`emit_token` stores the pointer at `+24` and the length at `+16`. The file image stays in the arena for the whole run, so nothing is copied, and names are compared byte by byte with `.Ptok_is`."},
  {"q": "For one corpus file, `sexpdump` refuses with `parser: unsupported (line 4)` and `parse.elf` refuses with `parser: bad token (line 7)`. What does CI do?",
   "choices": ["Fails: the messages differ", "Fails: the line numbers differ", "Passes: when both sides refuse, only the exit status is compared", "Skips the file"],
   "answer": 2,
   "explain": "The sexp step diffs stdout only when both exit 0. When both exit non-zero it accepts; it fails only when exactly one side refuses. The reference spells refusals from `ast` shapes, so word-for-word parity is not required."},
  {"q": "Why does `emitdiff.sh` compare the programs' output instead of the assembly `emit.s` writes?",
   "choices": ["Assembly cannot be diffed", "`emit.s` lays out the frame differently (variables plus 1024 temporaries, first-appearance order), so offsets and comments differ while behaviour must not", "The host compiler's output changes on every run", "To save CI time"],
   "answer": 1,
   "explain": "The design records the choice: a fixed upper-bound frame and a different variable order mean `[rbp-...]` offsets cannot match, so the check compares stdout bytes and exit status of the two executables."},
]) ]]

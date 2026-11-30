[# chlink: a Markdown link "[Chapter N](...)" to a report page, numbered from site.toml's order. #]
[% macro chlink(path, word="Chapter") %][% for c in chapters if c.path == path %][[ "[" ~ word ~ " " ~ c.chapter ~ "](" ~ root ~ c.url ~ ")" ]][% endfor %][% endmacro %]
<p class="lede">A Python program normally runs inside an interpreter: a large C program that reads your code and does what it says, one step at a time. aython removes the interpreter. It turns a small subset of Python into x86-64 machine code that runs on its own, and it proves each translation right by running the same program under CPython and demanding the same output, byte for byte. This report explains how every part of that works, and why it was built the way it was.</p>

It is written for a strong Python programmer who has never written assembly, a compiler or a language runtime. Nothing is assumed below the level of Python itself. The report teaches the registers, the stack, the calling convention and the memory layout of an object at the point each one is first needed, and every listing is cut from the real repository when the site is built: the generated assembly by running the real frontend and code generator, the runtime helpers from the real `runtime.s`, the Python from the real source files. If the code changes, the pages change with it, or the build fails.

## The short version

- **The machine is small.** A processor has sixteen 64-bit general-purpose registers, a stack in memory, and instructions that move, add, compare and jump. A function call follows one fixed contract, System V AMD64: arguments in `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`, the result in `rax`. Everything this report shows rests on a few dozen instructions and that one contract. [[ chlink("report/machine") ]].
- **Every Python value is a pointer to a box.** Each box starts with a 16-byte header, a reference count at offset 0 and a type pointer at offset 8, followed by its payload: an int is 24 bytes, a list 40 plus a separate buffer for its items. `None`, `True`, `False` and the integers from -5 to 256 are immortal and never freed. Everything else comes from one 64 MiB arena obtained with a single `mmap`. [[ chlink("report/objects") ]].
- **CPython parses, aython decides.** The frontend reads the program with Python's own `ast` module, so no parser had to be written, and then checks it construct by construct. Anything outside the subset is refused by name (`aython: unsupported: assert statement`) and never reaches assembly; [[ data.corpus.counts.reject ]] corpus programs exist only to be refused. [[ chlink("report/frontend") ]].
- **The generated code is deliberately plain.** Every variable and every intermediate value has its own 8-byte slot on the stack, almost every operation is a `call` into the runtime, and every change of ownership is an explicit `aython_incref` or `aython_decref`. Slow, but each line can be checked by eye, and control flow needs no merge logic. [[ chlink("report/codegen") ]].
- **The runtime is the language.** [[ "{:,}".format(data.runtime.lines) ]] lines of hand-written assembly export [[ data.runtime.symbol_count ]] symbols: integer arithmetic that aborts on overflow instead of wrapping, floats printed exactly as CPython prints them, dicts in insertion order, sets in CPython's own table order, and one clean abort path. libc provides only process start-up and the calls into the kernel. [[ chlink("report/runtime") ]].
- **CPython is the specification.** The judge checks every one of the [[ data.corpus.programs ]] corpus programs: its standard output byte for byte against CPython's, or its error kind against CPython's, or its refusal message against the expected one. A leak probe, a seeded fuzzer that checks [[ data.overview.ci.fuzz_programs ]] generated programs on every push, and CI stand behind that. [[ chlink("report/judge") ]].
- **Speed is measured, not promised.** On the one native machine recorded, a ten-million-step loop (`sum10m.py`) takes [[ data.bench.by_program["sum10m.py"].ratio ]]x CPython's time, while recursive `fib(30)` takes [[ data.bench.by_program["fib30.py"].ratio ]]x, because every call pays for explicit ownership. Small programs mostly measure CPython's start-up. [[ chlink("report/speed") ]].
- **The differences are few, and each is pinned by a test.** Integers stop at 64 bits, strings are ASCII, instances are dicts, cycles leak. Beyond the core, a parser written in assembly reads Python without CPython ([[ chlink("report/parser", "chapter") ]]), a census counts how much of CPython's own standard library the frontend accepts, [[ data.census.latest.accepted ]] of [[ data.census.latest.total ]] files ([[ chlink("report/census", "chapter") ]]), and every significant decision is collected with its rejected alternative ([[ chlink("report/decisions", "chapter") ]]). [[ chlink("report/limits") ]].

## The whole system on one page

```mermaid How a Python file becomes a native executable, and how each part is checked. Solid arrows are the build; dashed arrows are checks.
flowchart TD
  fuzz["<b>Fuzzer</b><br/>seeded in-subset programs"]
  src["<b>prog.py</b><br/>and the sibling modules it imports"]
  census["<b>Stdlib census</b><br/>[[ data.census.latest.total ]] real files, frontend only"]
  fe["<b>Frontend</b><br/>ast.parse, then admit or refuse"]
  refuse["<b>Refused</b><br/>aython: unsupported: feature"]
  cg["<b>Code generator</b><br/>prog.s.gen: main_main, fn_name"]
  rt["<b>runtime.s</b><br/>[[ "{:,}".format(data.runtime.lines) ]] lines, by hand"]
  link["<b>as, then cc</b><br/>with libc and libm"]
  elf["<b>prog.elf</b><br/>native executable"]
  cpy["<b>CPython</b><br/>python3 prog.py"]
  judge["<b>Judge</b><br/>same bytes, same error kind,<br/>or the expected refusal"]
  ptrack["<b>Parser track</b><br/>tok.s, parse.s, emit.s"]

  fuzz --> src
  src --> fe
  census --> fe
  fe -->|"outside the subset"| refuse
  fe -->|"checked tree"| cg
  cg --> link
  rt --> link
  link --> elf
  elf -.-> judge
  cpy -.->|"the specification"| judge
  src --> cpy
  refuse -.-> judge
  src --> ptrack
  ptrack -.->|"against tokdump, sexpdump<br/>and the code generator"| judge

  class fe,cg,rt,link,elf,ptrack accent
  class cpy py
  class refuse bad
  class judge good
```

Read it from the top. A program passes the frontend or is refused, becomes assembly, is linked with the runtime into an executable, and the judge compares what the executable does with what CPython does. Everything off that main line tests it from another angle: the fuzzer feeds it programs nobody wrote by hand, the census feeds the frontend the real-world code of CPython's standard library, and the parser track rebuilds the front of the pipeline in assembly and is checked against the Python it replaces: its tokens against `aython tokdump`, its trees against `aython sexpdump`, and the programs it emits against the code generator's.

## Three things carry the weight

1. **The ownership rule.** Every runtime helper *borrows* its inputs, meaning it does not keep or release them, and returns a *new owned* reference that the caller must eventually release. The generated code makes every transfer explicit: a value stored into a slot is owned by the slot, the old value is released first, temporaries are released as soon as they are used. With one rule applied everywhere, the generated code and [[ "{:,}".format(data.runtime.lines) ]] lines of runtime manage memory without a garbage collector, and a forgotten release is visible as a missing line. [Objects in memory](/report/objects/) and [Emitting assembly](/report/codegen/) take it apart.
2. **The subset boundary.** The frontend refuses rather than guesses. A construct is either admitted, which means the code generator and the runtime handle every case of it, or refused with its name, before any assembly exists. That keeps the runtime free of half-supported features and gives the corpus a whole category of tests: each refusal is itself a test, so a construct cannot slip in by accident. [From source to a checked program](/report/frontend/).
3. **The oracle.** Python has no written specification precise enough to test against; CPython is the specification. A program passes only if the executable prints exactly what CPython prints. Nobody reads the generated assembly line by line, so the judge, its corpus and the fuzzer are the only reviewers it has, and most of the care in the project went into making them strict. [Proving it right](/report/judge/).

## Reading guide

The chapters build on each other in order, but each says at the start what it relies on, so you can also go straight to the one you care about.

- **Foundations**: the machine and the objects. Read these first if assembly is new to you; everything after quotes registers and offsets without explaining them again.
- **The pipeline**: the frontend, the code generator and the runtime, in the order a program passes through them.
- **Trust**: how correctness is established, how fast the result is, and exactly where it differs from CPython.
- **Reaching further**: the parser in assembly, the census of the standard library, and the decision log.

<ol class="chapter-cards">
[% for chapter in chapters[1:] %]
<li><a href="[[ root ]][[ chapter.url ]]"><span class="num">[[ chapter.chapter ]]</span><b>[[ chapter.title ]]</b><span class="what">[[ chapter.summary ]]</span></a></li>
[% endfor %]
</ol>

The [glossary](/glossary/) defines every term with a link to where it is explained, and [the assembly reader](/reader/) puts a program, its assembly and the runtime helpers it calls side by side.

## Ground rules for the code and the numbers

- **Listings are generated.** A block of assembly headed by a file name was produced by running `frontend.compile_source` and `codegen.generate` on that file when the site was built, exactly as `aython run` does; a runtime helper was cut from `runtime.s` at its label. Comments in those listings are the code generator's and the runtime's own.
- **Outputs are CPython's.** Where a page shows what a program prints, it is CPython's output for that corpus program, produced at build time. The site is built on machines that cannot run x86-64 executables, so no output on these pages comes from running one. For a `pass` program the judge requires the executable to print the same bytes, and CI checks that on Linux on every push.
- **Counts are read from the repository.** Corpus sizes, the runtime's line count, the census figures and the fuzzer's CI counts are computed when the site is built, so they are never older than the code beside them.
- **Timings come from one machine.** The only timings quoted are those recorded in `bench/results/`, measured on native x86-64 Linux. Numbers taken under emulation are never quoted.

## How to learn from this

A suggested route, if the goal is to understand the whole thing rather than look something up:

1. Read [the machine](/report/machine/) and [objects in memory](/report/objects/) slowly. They are short, and every later chapter assumes them.
2. Open [the assembly reader](/reader/) on the arithmetic example and follow one line of Python through its assembly and into the helper it calls, using the [glossary](/glossary/) when a word is new.
3. Read [the frontend](/report/frontend/), [emitting assembly](/report/codegen/) and [the runtime](/report/runtime/) in order, with `src/aython/codegen.py` and `runtime.s` open beside them.
4. Read [proving it right](/report/judge/), then [where it differs](/report/limits/): together they say exactly what "works" means here.
5. Leave [the parser track](/report/parser/), [the census](/report/census/) and [the decisions](/report/decisions/) until the core makes sense.

Reading is not enough to learn a runtime; changing one is. These exercises need Linux on x86-64 for anything that assembles, and nothing else:

**Write a program and read what it became.** Write a few lines inside the subset in `mine.py`, then:

```bash
uv run aython run mine.py        # writes mine.s.gen, mine.o, runtime.o and mine.elf, then runs it
uv run aython tokdump mine.py    # the tokens the parser track's tok.s must produce (any machine)
uv run aython sexpdump mine.py   # the tree, as S-expressions, that parse.s must produce (any machine)
```

Open `mine.s.gen`. The code generator writes a `# line N:` comment before the code for each statement; find yours, and name every `call` in it.

**Get refused on purpose.** Add `assert x > 0` to your program and run it again. The frontend refuses it before anything is assembled. Find the refusal in `src/aython/frontend.py` (search for `"assert statement"`) and the corpus file that pins it, `tests/mvp/rej_assert.py`.

**Break the runtime and watch the judge catch it.** Python's `//` rounds toward negative infinity, while the processor's `idiv` instruction truncates toward zero, so `-7 // 2` is `-4` in Python and `-3` in C. `int_floordiv` corrects the quotient after `idiv`: when the remainder is not zero and its sign differs from the divisor's, one `dec rax` moves the quotient down by one:

[[ runtime("int_floordiv", around="idiv rcx|dec rax", context=3) ]]

In a scratch copy of the repository, delete the `dec rax` line and judge the program that pins floor division:

```bash
uv run aython check tests/mvp/pass_floor.py
```

The judge fails it, because the executable no longer prints what CPython prints. Put `dec rax` back, and this time make the code generator forget a release: in `_emit_binary` in `src/aython/codegen.py`, delete the line that emits `# release left operand` and the `call` line after it. Then:

```bash
uv run aython check tests/mvp/pass_leakflat.py          # passes: every output is still right
uv run aython check --leak tests/mvp/pass_leakflat.py   # the leak probe
```

The second command runs the program's body twice in one process. Objects the first run never released cannot be reused, so the second run has to take fresh memory from the arena, and the probe reports it.

**Generate programs.** Run `aython fuzz --count 20 --seed 1` and read a few of the programs it wrote under `build/fuzz/`. Each was judged against CPython like a corpus file. The header of `src/aython/fuzz.py` explains why every one of them is guaranteed to terminate.

## Where this lives

| Part | Where | What to read first |
|---|---|---|
| Command line | [src/aython/cli.py](repo:src/aython/cli.py) | `run` and `check`: the whole pipeline in two functions |
| Frontend | [src/aython/frontend.py](repo:src/aython/frontend.py) | `compile_source`, the entry point; `UNSUPPORTED_PREFIX` and the refusals |
| Code generator | [src/aython/codegen.py](repo:src/aython/codegen.py) | `generate`, which emits `main_main` and one `fn_<name>` per function |
| Runtime | [runtime.s](repo:runtime.s) | The header comment: the object layouts, the ownership rule, the calling convention |
| Judge | [src/aython/judge.py](repo:src/aython/judge.py) | `build_program` (assemble and link) and `check_file` (the verdict) |
| Corpus | [tests/mvp/](repo:tests/mvp) | Any file's `# mvp:` line, then the file |
| Fuzzer | [src/aython/fuzz.py](repo:src/aython/fuzz.py) | The module docstring: what is generated and why it terminates |
| Benchmarks | [src/aython/bench.py](repo:src/aython/bench.py), [bench/](repo:bench) | `bench/results/` for the recorded numbers |
| Stdlib census | [src/aython/stdlib.py](repo:src/aython/stdlib.py), [docs/stdlib-census.md](repo:docs/stdlib-census.md) | The census log, newest entry last |
| Parser track | [parser/](repo:parser) | `parser/README.md`, then `tok.s` |
| Design | [docs/core-design.md](repo:docs/core-design.md) | The program contract and the decisions made in review |

## Check yourself

[[ quiz([
  {"q": "A program uses `assert`. What happens when you run `aython run` on it?",
   "choices": ["It compiles, and the assertion is skipped at run time", "It compiles, and the executable aborts with `AssertionError`", "The frontend refuses it with `aython: unsupported: assert statement`, and nothing is assembled"],
   "answer": 2,
   "explain": "The frontend admits a construct only when the code generator and runtime handle all of it. Everything else is refused by name before any assembly exists, and `tests/mvp/rej_assert.py` pins that refusal."},
  {"q": "What decides whether the executable for a `# mvp: pass` program is correct?",
   "choices": ["Its standard output is byte-identical to CPython's for the same file, and both exit 0", "A person reviews the generated assembly", "It exits 0 within the time limit"],
   "answer": 0,
   "explain": "CPython is the specification. The judge runs both and compares the bytes. Standard error is not compared, because CPython prints a traceback where aython prints one line."},
  {"q": "In the recorded benchmark results, recursive `fib(30)` ran slower as an aython executable than under CPython, while a ten-million-step flat loop ran faster. Why?",
   "choices": ["The executable is interpreted after all", "CPython compiles `fib` to machine code", "Each call pays explicit bookkeeping, checking arity, adopting arguments and releasing every local, and nothing is inlined"],
   "answer": 2,
   "explain": "A flat loop becomes a short native loop with no interpreter dispatch. A call pays for a frame, an arity check and a release of each slot on return, every transfer an explicit `call`. [How fast, and why](/report/speed/) takes it apart."},
  {"q": "Where does the int object for `x = 1000` live, and how big is it?",
   "choices": ["In a register, 8 bytes", "In the 64 MiB arena, 24 bytes: reference count, type pointer, value", "On the stack, 16 bytes"],
   "answer": 1,
   "explain": "Every value is a pointer to a box with a 16-byte header, and an int adds its 8-byte value. 1000 is outside the immortal range -5 to 256, so `int_new` allocates it from the arena (or reuses a freed int header). The stack slot holds only the pointer. [Objects in memory](/report/objects/) draws the layout."},
]) ]]

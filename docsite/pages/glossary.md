[# at(path, *ids): the URL of a page, with the first of the given section ids that the
   page actually has (read from the page sources by figures/overview.py), or the page
   itself when it has none of them. A renamed section never breaks the build; the link
   falls back to the chapter. #]
[% macro at(path) %][[ root ]][[ path ]]/[% for f in varargs if f in data.overview.headings.get(path, []) %][% if loop.first %]#[[ f ]][% endif %][% endfor %][% endmacro %]
<p class="lede">Every term a learner meets on this site, grouped by where it first comes up. Each one links to the chapter that explains it, and can itself be linked to as <code>glossary/#term</code>.</p>

## The machine

<dl>
<dt id="register">Register</dt>
<dd>One of the sixteen 64-bit storage slots inside the processor: <code>rax</code>, <code>rbx</code>, <code>rcx</code>, <code>rdx</code>, <code>rsi</code>, <code>rdi</code>, <code>rbp</code>, <code>rsp</code> and <code>r8</code> to <code>r15</code>. Instructions work on registers; memory is reached through them. <a href="[[ at('report/machine', 'registers', 'the-registers', 'sixteen-registers') ]]">The machine</a>.</dd>
<dt id="intel-syntax">Intel syntax</dt>
<dd>The way of writing x86-64 assembly used everywhere here: destination first (<code>mov rax, rbx</code> copies <code>rbx</code> into <code>rax</code>), no <code>%</code> or <code>$</code> prefixes, memory in square brackets (<code>[rbp-8]</code>). Every file starts with <code>.intel_syntax noprefix</code> to tell GNU <code>as</code>. <a href="[[ at('report/machine', 'reading-an-instruction', 'instructions', 'intel-syntax') ]]">The machine</a>.</dd>
<dt id="stack">Stack, stack pointer</dt>
<dd>A region of memory that grows downward, used for return addresses and local values. <code>rsp</code> always points at its top: <code>push</code> and <code>call</code> move it down by 8 bytes, <code>pop</code> and <code>ret</code> move it back. <a href="[[ at('report/machine', 'the-stack', 'stack') ]]">The machine</a>.</dd>
<dt id="frame">Frame, frame pointer</dt>
<dd>The part of the stack one function call owns. Generated functions start with <code>push rbp</code>, <code>mov rbp, rsp</code> and one <code>sub rsp, N</code> that reserves every slot at once, then address their slots relative to <code>rbp</code>, the frame pointer. <a href="[[ at('report/codegen', 'one-frame-fixed-for-the-whole-function') ]]">Emitting assembly</a>.</dd>
<dt id="prologue">Prologue, epilogue</dt>
<dd>The few instructions at the start of a function that set up its frame, and at the end that release its locals, restore <code>rbp</code> and return. <a href="[[ at('report/codegen', 'one-frame-fixed-for-the-whole-function') ]]">Emitting assembly</a>.</dd>
<dt id="system-v">System V AMD64 calling convention</dt>
<dd>The contract every function call on x86-64 Linux follows, so separately written code can call each other: integer and pointer arguments in <code>rdi</code>, <code>rsi</code>, <code>rdx</code>, <code>rcx</code>, <code>r8</code>, <code>r9</code>, the result in <code>rax</code>, and <code>rsp</code> a multiple of 16 at every <code>call</code>. aython's generated calls add one register of their own, the argument count in <code>r10d</code>. <a href="[[ at('report/machine', 'the-calling-convention', 'calling-convention', 'system-v') ]]">The machine</a>.</dd>
<dt id="callee-saved">Callee-saved, caller-saved</dt>
<dd>Which registers survive a call. A function must put back <code>rbx</code>, <code>rbp</code>, <code>r12</code> to <code>r15</code> and <code>rsp</code> before it returns (callee-saved); every other register may hold anything afterwards (caller-saved). This is why generated code parks values in stack slots across calls rather than in registers. <a href="[[ at('report/machine', 'callee-saved-registers', 'which-registers-survive-a-call', 'the-calling-convention', 'calling-convention') ]]">The machine</a>.</dd>
<dt id="red-zone">Red zone</dt>
<dd>The 128 bytes below <code>rsp</code> that System V lets a function use without moving <code>rsp</code>, because nothing else may write there. aython does not use it: every frame is reserved explicitly with <code>sub rsp, N</code>. <a href="[[ at('report/machine', 'the-stack', 'stack') ]]">The machine</a>.</dd>
<dt id="rip-relative">rip-relative addressing</dt>
<dd>Addressing data by its distance from the current instruction, written <code>[rip + label]</code> or <code>label[rip]</code>. It works wherever the executable is loaded in memory, and is how code reaches the type tags, the immortal singletons and the runtime's globals, as in <code>lea rax, aython_none[rip]</code>. <a href="[[ at('report/machine', 'rip-relative-addressing', 'addressing-memory', 'memory') ]]">The machine</a>.</dd>
<dt id="flags">Flags, overflow flag</dt>
<dd>Single bits the processor sets after arithmetic and comparisons, which conditional jumps read. <code>int_add</code> follows <code>add</code> with <code>jo abort_overflow</code>, a jump taken only when the signed result did not fit in 64 bits. <a href="[[ at('report/machine', 'flags-and-jumps', 'comparisons-and-jumps', 'jumps') ]]">The machine</a>.</dd>
<dt id="label">Label, local label</dt>
<dd>A name for an address in the assembly, written <code>name:</code>. A <code>.globl</code> label is visible to the linker, so other files can call it; a label starting with <code>.L</code> exists only inside its file and is used for branch targets such as <code>.Lbody_fn_fib</code>. <a href="[[ at('report/machine', 'labels', 'labels-and-sections') ]]">The machine</a>.</dd>
<dt id="section">Section</dt>
<dd>A region of the executable with one purpose: <code>.text</code> for code, <code>.data</code> for initialised writable data such as the type tags and singletons, <code>.bss</code> for zeroed globals such as the arena pointers, <code>.rodata</code> for constants such as string literals. <a href="[[ at('report/machine', 'sections', 'labels-and-sections') ]]">The machine</a>.</dd>
<dt id="syscall">System call, libc wrapper</dt>
<dd>The way a program asks the kernel for something it cannot do itself: write bytes, map memory, open a file, exit. aython calls libc's small wrappers (<code>write</code>, <code>mmap</code>, <code>open</code>, <code>read</code>, <code>close</code>, <code>_exit</code>) instead of issuing the <code>syscall</code> instruction directly, a decision recorded in the design. <a href="[[ at('report/decisions', 'libc-instead-of-raw-system-calls', 'linking-against-libc', 'libc') ]]">Decisions</a>.</dd>
</dl>

## Objects and memory

<dl>
<dt id="object">Object, box</dt>
<dd>A Python value in memory: a block in the arena (or in the executable's data, for immortals) that starts with a header and continues with a payload. Every value the program handles is a pointer to one. <a href="[[ at('report/objects', 'every-value-is-a-pointer', 'the-header', 'objects') ]]">Objects in memory</a>.</dd>
<dt id="header">Header</dt>
<dd>The first 16 bytes of every object: the reference count at offset 0 and the type pointer at offset 8. An int adds its value at offset 16, making 24 bytes; a list adds its length, capacity and a pointer to its items, making 40. <a href="[[ at('report/objects', 'the-header', 'the-16-byte-header', 'layouts') ]]">Objects in memory</a>.</dd>
<dt id="type-tag">Type pointer, type tag</dt>
<dd>The address at offset 8 of an object, pointing at one of the runtime's type labels (<code>type_int</code>, <code>type_list</code>, ...). Checking a type is one comparison of addresses. Class instances carry the dict tag, which is why <code>isinstance(x, dict)</code> is refused. <a href="[[ at('report/objects', 'type-tags', 'the-type-pointer', 'the-header') ]]">Objects in memory</a>.</dd>
<dt id="refcount">Reference count</dt>
<dd>The number of owners an object has, at offset 0. Taking a reference adds one (<code>aython_incref</code>); releasing it subtracts one (<code>aython_decref</code>), and the object is taken apart and its header recycled when the count reaches zero. <a href="[[ at('report/objects', 'reference-counting', 'reference-counts', 'refcounts') ]]">Objects in memory</a>.</dd>
<dt id="owned-reference">Owned reference</dt>
<dd>A pointer whose holder is responsible for releasing it exactly once. Every runtime helper returns a new owned reference, and a variable's slot owns the value stored in it. <a href="[[ at('report/objects', 'ownership', 'owned-and-borrowed', 'the-ownership-rule') ]]">Objects in memory</a>.</dd>
<dt id="borrowed-reference">Borrowed reference</dt>
<dd>A pointer used for a while without taking ownership: nothing is added to the count and nothing must be released. Every runtime helper borrows its arguments. <a href="[[ at('report/objects', 'ownership', 'owned-and-borrowed', 'the-ownership-rule') ]]">Objects in memory</a>.</dd>
<dt id="adopt">Adopt</dt>
<dd>What a generated function does with its arguments: the caller's owned references become the callee's without an increment, and the callee releases them with its other locals when it returns. <a href="[[ at('report/codegen', 'calls-and-the-calling-convention') ]]">Emitting assembly</a>.</dd>
<dt id="immortal">Immortal</dt>
<dd>An object that is never freed: <code>None</code>, <code>True</code>, <code>False</code>, the empty tuple and the integers from -5 to 256. Their reference count is the sentinel 2<sup>62</sup>, which <code>aython_incref</code> and <code>aython_decref</code> recognise and leave alone. <a href="[[ at('report/objects', 'immortal-objects', 'immortals', 'singletons') ]]">Objects in memory</a>.</dd>
<dt id="small-int-cache">Small-int cache</dt>
<dd><code>small_ints</code> in <code>runtime.s</code>: 262 preallocated immortal ints for -5 to 256, which <code>int_new</code> returns instead of allocating, like CPython's own cache. <a href="[[ at('report/objects', 'small-ints', 'the-small-int-cache', 'immortal-objects') ]]">Objects in memory</a>.</dd>
<dt id="arena">Arena</dt>
<dd>The one 64 MiB block of memory the runtime asks for with <code>mmap</code> at start-up, in <code>arena_init</code>. Every object and buffer comes from it; running out aborts <code>MemoryError</code>. <a href="[[ at('report/objects', 'the-arena', 'the-allocator', 'allocation') ]]">Objects in memory</a>.</dd>
<dt id="bump-allocation">Bump allocation</dt>
<dd>Allocating by moving a pointer forward: <code>arena_ptr</code> advances by the size asked for, and there is no search and no bookkeeping. <a href="[[ at('report/objects', 'the-arena', 'the-allocator', 'allocation') ]]">Objects in memory</a>.</dd>
<dt id="free-list">Free list, size class</dt>
<dd>A list of freed object headers of one size, reused before the arena is bumped again. Headers are pooled by size: ints, floats (each 24 bytes, in separate pools), strings (32), lists and tuples (40, shared), dicts and ranges (48, separate), sets (56). <a href="[[ at('report/objects', 'free-lists', 'the-free-lists', 'the-allocator') ]]">Objects in memory</a>.</dd>
<dt id="buffer">Item buffer</dt>
<dd>The separate block that holds a list's element pointers, a string's bytes or a dict's entries. Buffers are sized exactly and are not reused when freed: they leak by design, which the 64 MiB arena makes harmless for the programs this runs. <a href="[[ at('report/objects', 'buffers', 'free-lists', 'the-allocator') ]]">Objects in memory</a>.</dd>
<dt id="reference-cycle">Reference cycle</dt>
<dd>Objects that refer to each other in a ring, such as a list that contains itself. Their counts never reach zero, so they are never freed; aython has no cycle collector, and this leak is accepted as long as it never crashes. <a href="[[ at('report/limits', 'reference-cycles-leak', 'cycles', 'memory') ]]">Where it differs</a>.</dd>
<dt id="slot">Slot</dt>
<dd>An 8-byte place in a function's frame, such as <code>[rbp-8]</code>, holding one pointer. Every variable has one, and so does every intermediate value, so nothing has to survive a call in a register. <a href="[[ at('report/codegen', 'one-frame-fixed-for-the-whole-function') ]]">Emitting assembly</a>.</dd>
</dl>

## The program and its translation

<dl>
<dt id="subset">Subset</dt>
<dd>The part of Python aython admits: what the frontend accepts and the code generator and runtime implement completely. Its exact definition is the program contract in <a href="https://github.com/sofeikov/aython/blob/main/docs/core-design.md#program-contract-the-mvp-subset"><code>docs/core-design.md</code></a>; <a href="[[ root ]]start/#what-the-subset-admits">Get started</a> has a summary.</dd>
<dt id="frontend">Frontend</dt>
<dd><code>src/aython/frontend.py</code>: parses with CPython's <code>ast</code> module, checks every construct against the subset, and flattens imported modules into one program. It runs on your machine, never in the executable. <a href="[[ at('report/frontend', 'the-pipeline') ]]">The frontend</a>.</dd>
<dt id="refusal">Refusal</dt>
<dd>The frontend's answer to anything outside the subset: <code>aython: unsupported: &lt;feature&gt;</code> and a non-zero exit, before any assembly is written. A <code># mvp: reject:</code> corpus file pins each one. <a href="[[ at('report/frontend', 'how-a-refusal-works') ]]">The frontend</a>.</dd>
<dt id="flattening">Flattening (imports)</dt>
<dd>How imports work without module objects: the imported sibling file is compiled into the same program at compile time, its names prefixed by the module's (<code>def fib</code> in <code>utils.py</code> becomes <code>utils__fib</code>). <a href="[[ at('report/frontend', 'imports-one-merged-module') ]]">The frontend</a>.</dd>
<dt id="mro">C3 linearization (MRO)</dt>
<dd>The rule CPython uses to order a class's bases into its method resolution order. aython computes it at compile time to decide which <code>__init__</code> and which class-level values a subclass inherits. <a href="[[ at('report/frontend', 'the-method-resolution-order') ]]">The frontend</a>.</dd>
<dt id="code-generator">Code generator</dt>
<dd><code>src/aython/codegen.py</code>: turns the checked tree into assembly text, with a comment on every line. <a href="[[ at('report/codegen', 'the-shape-of-the-output') ]]">Emitting assembly</a>.</dd>
<dt id="main-main">main_main, fn_&lt;name&gt;</dt>
<dd>The generated functions: <code>main_main</code> runs the module's top-level statements, and each <code>def f</code> becomes <code>fn_f</code>. The runtime's <code>main</code>, called by crt, sets up the arena and calls <code>main_main</code>. <a href="[[ at('report/codegen', 'the-shape-of-the-output') ]]">Emitting assembly</a>.</dd>
<dt id="temp">Temporary</dt>
<dd>An intermediate value, such as the boxed <code>1</code> in <code>x + 1</code>. The code generator parks each in its own slot and releases it as soon as it has been used. <a href="[[ at('report/codegen', 'temporaries-and-the-depth-discipline') ]]">Emitting assembly</a>.</dd>
<dt id="runtime">Runtime</dt>
<dd><code>runtime.s</code>, the hand-written assembly linked into every executable: the object model, allocator, reference counting, every operation's helper, printing, the exception machinery and <code>main</code>. <a href="[[ at('report/runtime', 'how-the-file-is-laid-out') ]]">The runtime</a>.</dd>
<dt id="helper">Helper</dt>
<dd>One exported runtime function the generated code calls, such as <code>int_add</code> or <code>list_append</code>. Each borrows its arguments and returns a new owned reference, or nothing. <a href="[[ at('report/runtime', 'a-typical-helper-int_add') ]]">The runtime</a>.</dd>
<dt id="abort">Abort</dt>
<dd>What a run-time failure does when no <code>try</code> catches it: write one line such as <code>aython: ZeroDivisionError</code> to standard error and exit with status 1. There is no traceback and no exception object. <a href="[[ at('report/runtime', 'exceptions-without-exception-objects') ]]">The runtime</a>.</dd>
<dt id="exception-kind">Exception kind, kind id</dt>
<dd>A failure is identified only by a small integer, 1 for <code>TypeError</code> through 11 for <code>NotImplementedError</code>; <code>except</code> clauses match by comparing it. The names and numbers are <code>EXC_KINDS</code> in <code>frontend.py</code>. <a href="[[ at('report/frontend', 'exceptions-as-kind-numbers') ]]">The frontend</a>.</dd>
<dt id="handler-stack">Handler stack, unwinding</dt>
<dd>Each <code>try</code> pushes its handler's address with the current <code>rbp</code> and <code>rsp</code> onto a 64-entry stack in the runtime. A failure restores the innermost entry's registers and jumps to its handler: that jump is the unwind. <a href="[[ at('report/runtime', 'the-handler-stack') ]]">The runtime</a>.</dd>
<dt id="floor-division">Floor division</dt>
<dd>Python's <code>//</code> rounds toward negative infinity, so <code>-7 // 2</code> is <code>-4</code>; the processor's <code>idiv</code> truncates toward zero and gives <code>-3</code>. <code>int_floordiv</code> corrects the quotient after <code>idiv</code>. <a href="[[ at('report/runtime', 'floor-division-and-modulo') ]]">The runtime</a>.</dd>
<dt id="ryu">Ryu</dt>
<dd>An algorithm that prints the shortest decimal string that reads back as the same double. The runtime's port of it is why <code>print(0.1)</code> spells <code>0.1</code>, exactly as CPython does. <a href="[[ at('report/runtime', 'why-printing-a-float-is-hard') ]]">The runtime</a>.</dd>
<dt id="fnv">FNV-1a</dt>
<dd>The simple, fixed hash function aython uses for strings. CPython seeds its string hash randomly per process, so the order in which a set of strings prints can differ between the two, and between two CPython runs. <a href="[[ at('report/runtime', 'the-hash-function') ]]">The runtime</a>.</dd>
<dt id="divergence">Divergence</dt>
<dd>A documented place where aython behaves differently from CPython, such as aborting <code>OverflowError</code> where CPython grows a big integer. Each is pinned by a corpus program, usually an <code>abort:</code> one. <a href="[[ at('report/limits') ]]">Where it differs</a>.</dd>
</dl>

## Building and linking

<dl>
<dt id="assembler">Assembler, object file</dt>
<dd>GNU <code>as</code> turns assembly text (<code>prog.s.gen</code>, <code>runtime.s</code>) into object files (<code>.o</code>): machine code with the names of the labels it defines and the ones it still needs. <a href="[[ at('report/judge', 'how-the-elf-is-built') ]]">Proving it right</a>.</dd>
<dt id="linker">Linker</dt>
<dd>Joins object files into one executable and resolves each call to the label it names. aython uses <code>cc</code> as the linker driver, which also brings in libc, libm and crt. <a href="[[ at('report/judge', 'how-the-elf-is-built') ]]">Proving it right</a>.</dd>
<dt id="elf">ELF</dt>
<dd>The Executable and Linkable Format, Linux's file format for executables and object files. <code>aython run</code> writes <code>prog.elf</code>, a dynamically linked ELF executable. <a href="[[ at('report/judge', 'how-the-elf-is-built') ]]">Proving it right</a>.</dd>
<dt id="crt">crt</dt>
<dd>The C runtime start-up files the linker adds. They provide <code>_start</code>, where the kernel begins a process, which sets up libc and calls <code>main(argc, argv)</code>: in aython, the <code>main</code> in <code>runtime.s</code>. <a href="[[ at('report/judge', 'how-the-elf-is-built') ]]">Proving it right</a>.</dd>
<dt id="libc">libc, libm</dt>
<dd>The C library and its maths library. aython uses libc only for process start-up and the kernel calls, and libm for <code>pow</code>; the allocator, objects and printing are its own. <a href="[[ at('report/decisions', 'libc-instead-of-raw-system-calls', 'linking-against-libc', 'libc') ]]">Decisions</a>.</dd>
</dl>

## Testing

<dl>
<dt id="oracle">Oracle</dt>
<dd>The program whose answer counts as right. For aython it is CPython, run on the same file as <code>python3</code>. <a href="[[ at('report/judge', 'one-file-one-verdict') ]]">Proving it right</a>.</dd>
<dt id="differential-testing">Differential testing</dt>
<dd>Testing by running two implementations on the same input and comparing what they do, instead of checking each against hand-written expected output. The judge and the fuzzer both work this way. <a href="[[ at('report/judge', 'one-file-one-verdict') ]]">Proving it right</a>.</dd>
<dt id="judge">Judge</dt>
<dd><code>src/aython/judge.py</code>, run by <code>aython check</code>: builds a corpus program, runs it and CPython, and gives the verdict its marker asks for. <a href="[[ at('report/judge', 'one-file-one-verdict') ]]">Proving it right</a>.</dd>
<dt id="corpus">Corpus, marker</dt>
<dd>The test programs in <code>tests/mvp/</code>, [[ data.corpus.total ]] files. Each says what must happen in a <code># mvp:</code> comment: <code>pass</code>, <code>error:Kind</code>, <code>abort:Kind</code>, <code>reject:text</code> or <code>skip</code>. <a href="[[ root ]]start/#check-it-against-cpython">Get started</a> lists the five; <a href="[[ at('report/judge', 'five-kinds-of-expectation') ]]">Proving it right</a> explains them.</dd>
<dt id="leak-probe">Leak probe, arena flatness</dt>
<dd><code>aython check --leak</code>: runs a program's body twice in one process and fails if the second run takes any fresh memory from the arena, which happens only when some object of the first run was never released. <a href="[[ at('report/judge', 'the-leak-probe') ]]">Proving it right</a>.</dd>
<dt id="fuzzer">Fuzzer, seed</dt>
<dd><code>aython fuzz</code>: generates random programs inside the subset, guaranteed to terminate, and judges each against CPython. The seed fixes the random stream, so a failing program can be generated again; CI checks [[ data.overview.ci.fuzz_programs ]] per push. <a href="[[ at('report/judge', 'the-fuzzer') ]]">Proving it right</a>.</dd>
<dt id="census">Stdlib census</dt>
<dd><code>aython stdlib-census</code>: runs the frontend alone over every file of CPython's standard library and counts how many it accepts unchanged, [[ data.census.latest.accepted ]] of [[ data.census.latest.total ]] at the latest count, with the construct that stops each of the rest. <a href="[[ at('report/census', 'what-is-measured') ]]">The stdlib census</a>.</dd>
<dt id="census-floor">Census floor</dt>
<dd>The smallest accepted count CI tolerates, <code>--min-accepted [[ data.census.ci_floor ]]</code> in the workflow. Raised when a change admits more files, so the subset cannot shrink unnoticed. <a href="[[ at('report/census', 'the-floor-in-ci-and-why-a-floor') ]]">The stdlib census</a>.</dd>
<dt id="ratio">Ratio (benchmarks)</dt>
<dd>The executable's best time divided by CPython's best time for one program; below 1 the executable is faster. Small programs mostly measure CPython's start-up. <a href="[[ at('report/speed', 'reading-a-ratio', 'how-to-read-a-ratio', 'the-method') ]]">How fast</a>.</dd>
</dl>

## The parser track

<dl>
<dt id="token">Token, tokenizer</dt>
<dd>A token is one meaningful piece of source text: a name, a number, a string, an operator, a newline, an indent. The tokenizer, <code>parser/tok.s</code>, cuts a file into them; <code>aython tokdump</code> is the Python reference it must match. <a href="[[ at('report/parser', 'the-tokenizer-toks') ]]">Python without Python</a>.</dd>
<dt id="recursive-descent">Recursive descent</dt>
<dd>A way of parsing with one function per grammar rule, each calling the others for the parts it contains. <code>parser/parse.s</code> is written this way, in assembly. <a href="[[ at('report/parser', 'one-routine-per-precedence-level', 'the-parser-parses') ]]">Python without Python</a>.</dd>
<dt id="s-expression">S-expression</dt>
<dd>A tree written as nested parentheses, such as <code>(assign (name x) (num 1))</code>. The parser track prints one per statement so that its tree can be compared, byte for byte, with what <code>aython sexpdump</code> prints from CPython's <code>ast</code>. <a href="[[ at('report/parser', 'printing-the-tree') ]]">Python without Python</a>.</dd>
<dt id="emitdiff">emitdiff</dt>
<dd><code>parser/emitdiff.sh</code>: compiles straight-line corpus programs twice, once through the host code generator and once through <code>parse.s</code> and <code>emit.s</code>, and requires both executables to behave identically. <a href="[[ at('report/parser', 'how-ci-proves-it', 'the-straight-line-emitter-emits') ]]">Python without Python</a>.</dd>
</dl>

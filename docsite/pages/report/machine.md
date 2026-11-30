<p class="lede">The rest of this report reads x86-64 assembly: the code aython generates for a program, and the [[ "{:,}".format(data.runtime.lines) ]]-line runtime it calls. This chapter teaches the part of the machine that reading needs, and nothing else: the registers, the dozen instructions that do most of the work, the stack, the calling convention that lets generated code and hand-written helpers call each other, how a text file becomes a running process, and the flag that turns an integer overflow into a clean error.</p>

Every example below is cut from the repository at build time: from `runtime.s`, or from the assembly the real frontend and code generator emit for a program in the test corpus. Nothing on this page was run on an x86-64 machine to make it; where the page says what a program prints, that is what CPython prints for it, which the [judge]([[ root ]]report/judge/) requires the executable to match byte for byte.

## Registers

The processor computes on **registers**: sixteen named 64-bit slots, plus an instruction pointer `rip` that says which instruction runs next. Memory is far larger and far slower, so code loads a value into a register, works on it there, and stores the result back. In aython, a register almost always holds one of two things: a pointer to a Python object, or a raw 64-bit number on its way into or out of one.

The names are historical, and most registers have a job by convention rather than by hardware:

| Register | Role in aython | Where you see it |
|---|---|---|
| `rax` | A helper's return value; scratch | Every helper returns its new object here |
| `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9` | Arguments one to six, in that order | `int_add` gets its operands in `rdi` and `rsi` |
| `r10`, `r11` | Scratch; generated code passes the **argument count** of a user-function call in `r10d` | `mov r10d, 1` before `call fn_fib` |
| `rbx`, `r12` to `r15` | Values that must survive calls; whoever uses them restores them | `int_add` keeps its left operand in `rbx`, its right in `r12` |
| `rbp` | The **frame base**: fixed for the duration of a function, so locals live at fixed offsets from it | `[rbp-8]` is the first variable's slot |
| `rsp` | The **stack pointer**: the lowest address in use on the stack | Moved by `push`, `pop`, `call`, `ret`, `sub rsp`, `add rsp` |
| `xmm0`, `xmm1`, ... | 128-bit registers used for floating point | Float helpers do their arithmetic here, and pass doubles to libc's `pow` |

Each 64-bit register also has smaller names for its low bits: `eax` is the low 32 bits of `rax`, `r10d` of `r10`, `al` the low 8 bits of `rax`. One rule about them matters for reading: **writing a 32-bit name clears the upper 32 bits** of the full register. That is why `xor eax, eax` is the usual way to set all of `rax` to zero, and why `mov r10d, 7` leaves exactly 7 in `r10`.

## Reading one line of Intel syntax

GNU `as` accepts two spellings of x86 assembly. Every assembly file here starts with `.intel_syntax noprefix`, which selects the Intel order (destination first) and drops the `%` and `$` prefixes of the older AT&T style. A line reads like an assignment, right to left:

```gas
mov rax, [rbx + 16]  # rax gets left boxed value
```

Square brackets mean memory: `[rbx + 16]` is the 8 bytes at the address in `rbx` plus 16. Here `rbx` points at an int object and offset 16 is where its value lives ([the next chapter]([[ root ]]report/objects/) draws every such layout). When the size of a memory operand cannot be inferred from a register, it is written out: `inc qword ptr [rdi]` adds one to the 8-byte reference count at the address in `rdi`. Everything after `#` is a comment. The code generator writes one on every line it emits, saying what the line does and, where ownership moves, whose reference is whose.

That is enough syntax to read the runtime's first allocating helper. `int_new` turns a raw number in `rdi` into a pointer to an int object in `rax`:

[[ runtime("int_new") ]]

Almost every instruction aython uses appears in a handful of forms:

| Instruction | What it does | Example in the repository |
|---|---|---|
| `mov a, b` | Copy `b` into `a`; one side may be memory | `mov [rax + 16], rbx` in `int_new` stores the value |
| `movabs r, imm` | Load a full 64-bit constant (`mov` takes at most 32 bits, sign-extended) | `movabs rdi, 10` boxes the literal `10`; `movabs rcx, SENTINEL` |
| `lea r, [addr]` | Compute an address without reading memory | `lea rax, [rdi + 5]` in `int_new` is arithmetic, not a load |
| `add`, `sub`, `imul`, `inc`, `dec`, `neg` | Arithmetic, in place on the destination | `imul rax, rax, 24`: multiply by the 24-byte entry size |
| `cmp a, b`, `test a, b` | Compute `a - b` (or `a & b`), keep only the flags | `cmp rdi, -5` before the signed jump `jl` |
| `jmp`, `je`, `jne`, `jl`, `jg`, `jae`, `ja`, `jo`, ... | Jump always, or if the flags say so | `jl intnew_alloc`: below the cache range |
| `push r`, `pop r` | Move `rsp` down 8 and store; load and move `rsp` up 8 | Every prologue starts `push rbp` |
| `call f`, `ret` | Push the return address and jump; pop it and jump back | `call int_new`, then `ret` at its end |
| `cqo`, `idiv r` | Sign-extend `rax` into `rdx:rax`; divide, quotient in `rax`, remainder in `rdx` | `int_floordiv`, `int_mod` |
| `rep movsq`, `rep stosq` | Copy, or fill, `rcx` 8-byte words from `[rsi]` to `[rdi]` | `list_append` copies the old item buffer when it grows |

## Sections and addresses

An assembly file is a list of things to put in memory, sorted into **sections** that the linker groups and the loader maps with different permissions:

| Section | Permissions | What aython puts there |
|---|---|---|
| `.text` | Read, execute | All code: the runtime's helpers and the generated `main_main` and `fn_*` functions |
| `.data` | Read, write | The type tags, the singletons `None`, `True`, `False`, the empty tuple, and the cache of small ints |
| `.bss` | Read, write, zero-filled, no space in the file | The arena pointers, the free-list heads, the depth guards, the exception handler stack, saved `argc`/`argv`, default-argument statics |
| `.rodata` | Read only | Error messages, the words `None`/`True`/`False`, punctuation for printing, float constants, the generated string-literal pool |

Code refers to anything in these sections **relative to `rip`**: `lea rcx, [rip + type_int]` (the runtime's spelling) or `lea rax, aython_none[rip]` (the generated code's) means "the address of `type_int`, as an offset from this instruction". The assembler and linker fill in the distance, so the code works wherever the loader places the executable. One limit shows up repeatedly in the runtime: a `rip`-relative operand cannot also take an index register, so a table lookup first loads the table's address and then indexes it. `int_new` does exactly this for the small-int cache, and says so in its comment: `lea rcx, [rip + small_ints]  # rcx = cache base (rip+index is illegal)`.

Memory is **little-endian**: the 8-byte number `0x0000000000000001` is stored as the byte `01` followed by seven zero bytes. This only becomes visible when one looks at bytes rather than numbers, as [the type tags]([[ root ]]report/objects/#type-tags) do.

## The stack

The **stack** is a region of memory the process gets from the kernel at start-up, used as last-in, first-out scratch space. It grows downwards: `push rax` subtracts 8 from `rsp` and stores `rax` at the new `rsp`; `pop rax` loads from `rsp` and adds 8. Everything above `rsp` is in use; everything below it is free.

`call f` is a push and a jump: it pushes the address of the instruction after itself, the **return address**, and jumps to `f`. `ret` pops that address and jumps to it. So at the first instruction of any function, `[rsp]` holds the address to return to, and the function's job is to leave `rsp` exactly there when it executes `ret`.

A function that needs memory of its own builds a **frame** on the stack. Every function aython generates builds it the same way, in three instructions:

[[ emit("tests/mvp/pass_fn_fib.py", label="fn_fib", around="^push rbp|^mov rbp, rsp|^sub rsp", context=0) ]]

`push rbp` saves the caller's frame base; `mov rbp, rsp` makes the current stack top this function's frame base; `sub rsp, N` reserves `N` bytes below it in one step. From then on `rbp` does not move, and every local lives at a fixed negative offset from it. Seen from inside the function:

```text
higher addresses
  [rbp+24]   argument 1      (only when a call passes arguments on the stack)
  [rbp+16]   argument 0
  [rbp+8]    return address  pushed by the caller's call
  [rbp]      caller's rbp    pushed by push rbp
  [rbp-8]    slot 0          the first parameter or variable
  [rbp-16]   slot 1
  ...        the return-value slot (functions only), then temporaries
  [rsp]      the frame's lowest address, after sub rsp, N
lower addresses
```

The epilogue undoes it as directly. `mov rsp, rbp` discards the whole frame at once, `pop rbp` restores the caller's frame base, and `ret` returns.

### How big codegen makes a frame

The code generator does not track how many temporaries an expression needs. It reserves a safe upper bound once, and never moves `rsp` again until the epilogue. The layout is a frozen dataclass:

[[ pydef("src/aython/codegen.py", "Frame") ]]

and the size is computed from the number of nodes in the program's syntax tree:

[[ pydef("src/aython/codegen.py", "_frame_bytes") ]]

That is [[ data.machine.rules.slots_per_node ]] slots per AST node, [[ data.machine.rules.spare_slots ]] spare, [[ data.machine.rules.exc_save_slots ]] reserved for saved exception kinds (one per possible `try` nesting level), plus the variables, all rounded up to a multiple of [[ data.machine.rules.align ]]. The bound is generous: `pass_fn_fib.py` is six lines, and its `fib` reserves [[ (data.machine.by_key.fib.frames | selectattr("fn", "equalto", "fn_fib") | first).bytes ]] bytes, of which it names two slots. Stack memory costs nothing until it is touched, and a fixed frame buys two things: every slot and temporary has an address known at compile time, and `rsp` is the same at every call the function makes. Why the second matters is the next section.

## The calling convention

Generated code calls runtime helpers, helpers call each other, and both call libc. That only works if every caller and every callee agree on where arguments go and which registers survive a call. aython uses the **System V AMD64 ABI**, the convention every compiler on Linux uses, so the same rules also govern its calls into libc:

| Rule | Consequence in aython |
|---|---|
| Integer and pointer arguments go in `rdi`, `rsi`, `rdx`, `rcx`, `r8`, `r9`; more go on the stack | A helper with three object arguments, such as `obj_setitem`, takes them in `rdi`, `rsi`, `rdx` |
| The result comes back in `rax` | Every helper returns its new object in `rax`; generated code stores it into a slot at once |
| `rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8` to `r11` are **caller-saved**: a call may change them | Generated code keeps nothing in registers across a call; every value lives in a frame slot |
| `rbx`, `rbp`, `r12` to `r15` are **callee-saved**: a function that uses them restores them | Helpers open with `push rbx`, `push r12`, ... and pop them in reverse before `ret` |
| `rsp` is a multiple of 16 at every `call` (so it is 8 more than a multiple of 16 at a function's first instruction) | Some library code stores 16-byte values to the stack with instructions that fault when the address is misaligned |
| The direction flag is clear on entry and exit | `rep movsq` copies forwards; helpers that copy say `cld` first anyway |

User functions follow the same register order. The constant that says so in the code generator:

[[ data.machine.listings.reg_args ]]

A call with up to six arguments evaluates each into a temporary slot, moves them into `rdi`, `rsi`, ... in order, puts the count in `r10d`, and calls. Here is `print(fib(10))` calling `fib`:

[[ emit("tests/mvp/pass_fn_fib.py", label="main_main", around="call fn_fib", context=5) ]]

The callee checks the count first, so a wrong number of arguments aborts with `TypeError` the way CPython raises it, and then **adopts** each argument: it stores the pointer in its own slot without counting a new reference, because the caller's reference travels with the call. (`r10d = [[ data.machine.rules.general_argc ]]` marks the general mode used for keywords and `*args`, where the caller passes a list and a dict instead; [the codegen chapter]([[ root ]]report/codegen/) covers it.)

[[ emit("tests/mvp/pass_fn_fib.py", label="fn_fib", around="^# adopt params|cmp r10d, 1|jne abort_type|mov \[rbp-8\], rdi", context=0) ]]

With seven or more arguments the registers run out, and every argument goes on the stack instead. The caller pushes them last to first, so argument 0 ends up nearest the return address, at `[rbp+16]` in the callee. Seven pushes are 56 bytes, which would leave `rsp` 8 bytes off a multiple of 16 at the `call`, so an odd count is padded first. After the call the caller removes what it pushed:

[[ emit("tests/mvp/pass_fn_wide.py", label="main_main", around="sub rsp, 8|push qword|mov r10d, 7|call fn_add7|add rsp, 64", context=0) ]]

That is the whole of `_emit_fast_call`'s stack path: pad first, push in reverse, call, clean up `8 × (n + n mod 2)` bytes.

[[ pydef("src/aython/codegen.py", "_emit_fast_call") ]]

### Stepping through a call

The figure below replays two real call sequences instruction by instruction, from the moment crt calls the runtime's `main`. Each step shows the registers and the live stack, and at every `call` it shows `rsp` modulo 16. The register call is `fib(10)` from `pass_fn_fib.py`; the stack call is `add7(1, ..., 7)` from `pass_fn_wide.py`.

<figure class="widget">
<div data-widget="callframe" data-trace="fib"></div>
<figcaption>Two real call sequences, replayed from the assembly codegen emits. Step with the buttons or the arrow keys and watch rsp: it is 8 off a multiple of 16 on entry to each function, back on one after <code>push rbp</code>, and on one at every call. Switch to <code>add7</code> to see the pad, the seven pushes, the callee reading <code>[rbp+16]</code> upwards, and the caller's <code>add rsp, 64</code>. Addresses are illustrative; their differences and their values modulo 16 are fixed by the code. The function bodies are skipped.</figcaption>
</figure>

Because a generated function reserves its frame in one `sub` of a multiple of 16 right after `push rbp`, `rsp` is a multiple of 16 for the function's whole body. Every register call it makes is aligned with no further work, and only the stack-argument path needs the pad.

::: warning Counting the return address
The comment at the top of `runtime.s` states the helpers' rule as "push rbp + five pushes = 48 bytes, a multiple of 16". The count leaves out the 8-byte return address the `call` pushed, so a helper that pushes `rbp` and five more registers has `rsp` 8 bytes off a multiple of 16 when it calls. `int_add` is one: its `call int_new` runs misaligned. Between runtime helpers that is harmless, because none of them stores to the stack with an alignment-sensitive instruction. Two of the helpers that call libc count correctly in their own comments: `write_all` subtracts 8 because "6 pushes leave rsp % 16 == 8", and `abort_msg` realigns with `and rsp, -16` because it is reached by jumps from anywhere. The pad in `write_all` is right only if `write_all` itself was called aligned, and `aython_print_newline`, which pushes six registers and calls `write_all` without a pad, does not do that, so the `write` call made for every newline runs 8 bytes off. It works in practice (nearly every corpus program prints a newline), so glibc's `write` evidently does not rely on the alignment; the ABI does not promise that it never will. Generated code does not have this problem: its frames make every call aligned.
:::

## From text to a running process

aython never produces machine code itself. It produces assembly text, and the standard toolchain does the rest:

```mermaid From a Python file to a process: the frontend and codegen run on the host; as and cc are the system's own assembler and C compiler driver; the ELF runs with no Python at all.
flowchart TB
  py[prog.py] --> fe[frontend.py<br/>parse with ast, check the subset]
  fe --> cg[codegen.py<br/>emit Intel-syntax assembly]
  cg --> s[prog.s.gen]
  s --> as1[as] --> o1[prog.o]
  rt[runtime.s] --> as2[as] --> o2[runtime.o]
  o1 --> cc[cc ... -lm<br/>link with crt, libc, libm]
  o2 --> cc
  cc --> elf[prog.elf]
  elf --> run[crt _start → main → arena_init, main_main → exit 0]
  class fe,cg,rt accent
```

The judge's `build_program` is that diagram in code: it runs the frontend and the code generator in-process, writes the assembly next to the source, assembles both files with `as`, and links with `cc`, adding libm because `int_pow` calls libc's `pow`:

[[ pydef("src/aython/judge.py", "build_program") ]]

`cc` adds the C runtime start-up files. Their `_start` is where the kernel begins executing the process; it hands control to libc's start-up code, which initialises libc and calls `main(argc, argv)`. `main` is the runtime's, and it is short:

[[ runtime("main", around="^main:|^    (push rbp|mov rbp|call|xor eax|pop rbp|ret)", context=0) ]]

`arena_init` saves `argc` and `argv` for the `argv()` builtin and asks the kernel for the [[ data.objects.arena_mib ]] MiB memory arena every object will live in, through libc's `mmap` (the [next chapter]([[ root ]]report/objects/#the-allocator) is about that arena). Then `main_main`, the generated program, runs; when it returns, `main` returns 0 and libc exits the process with that status. The figure above starts at the first `push rbp` here.

Leaving early goes through one place. Every runtime error that no `try` catches ends at `abort_msg`, which writes one line to standard error and exits with status 1, through libc's `write` and `_exit`:

[[ runtime("abort_msg", around="^abort_msg:|and rsp|call write|call _exit|ud2|mov (rdx|rsi|rdi|edi)", context=0) ]]

### Why libc, and not system calls

The original design said "no libc, only direct Linux system calls": put the call number in `rax` and execute the `syscall` instruction, as a program with no C library at all would. The build now links against libc, and `docs/core-design.md` records why, in "What changed in the building (libc link)":

| | Raw `syscall` (the first design) | libc (what is built) |
|---|---|---|
| Process start-up | The runtime's own `_start` | crt's `_start` calls the runtime's `main(argc, argv)` |
| Kernel calls | Hand-written stubs per call, raw system-call numbers and argument registers (`r10` for the fourth argument) | `write`, `mmap`, `open`, `read`, `close`, `_exit` as ordinary function calls (`rcx` for the fourth argument) |
| Error reporting | A negative error number in `rax` | `-1`, with the error in `errno` (`MAP_FAILED` for `mmap`) |
| What stays hand-written | Everything | The allocator, the object layout, every helper, printing, the abort messages |

The stubs had taught what they had to teach, and every new capability (file input, `argv`, the self-hosted tokenizer's arena) was paying the system-call conventions again. The question the original rule protected, "where can behaviour hide?", is answered by keeping all allocation and printing in hand-written code and letting libc own only start-up and the crossing into the kernel. The arena comment in `arena_init` shows the one place the difference is visible: `cmp rax, -1  # libc signals failure with exactly -1, unlike raw -errno`.

## Flags, and the overflow check

`cmp`, `test` and the arithmetic instructions leave their verdict in the **flags register**, a set of single bits that the conditional jumps read. Four matter here:

| Flag | Set when | Read by |
|---|---|---|
| ZF, zero | The result was 0 (for `cmp a, b`: `a == b`) | `je`, `jne`, `jz`, `jnz` |
| SF, sign | The result's top bit is 1 (negative, read as signed) | `js`, `jns`; with OF, `jl`, `jg` |
| CF, carry | The result did not fit as an **unsigned** number | `jb`, `jae`, `ja`, `jc` |
| OF, overflow | The result did not fit as a **signed** number | `jo`, `jno`; with SF, `jl`, `jg` |

The same bits mean different things depending on which jump reads them, and the runtime chooses deliberately. `int_new` uses the signed `jl`/`jg` because `-5` must compare below `256`. `aython_incref` uses the unsigned `jae` against the immortal sentinel. `alloc_raw` uses `jc` to catch a request so large that adding it to the arena pointer wraps around.

A Python int has no upper limit; an aython int is one signed 64-bit register. The design decision, in the review table of `docs/core-design.md`, is "Boxed i64, abort `OverflowError` on overflow. No bigint in MVP": a result that does not fit stops the program with a clear error instead of silently wrapping or growing into a big integer, which would need an allocator of its own. On x86-64 the check costs one instruction, because `add`, `sub` and `imul` set OF whenever the true result does not fit in 64 signed bits:

[[ runtime("int_add", around="jo abort_overflow", context=4) ]]

`int_mul` is the same with `imul rax, [r12 + 16]`. The runtime has [[ data.machine.jo_count ]] such `jo` checks. Negation is the one operation where the runtime tests the value instead of a flag: `-(-2**63)` does not fit, so `int_neg` compares with `INT64_MIN` before negating. The corpus pins the behaviour with a program CPython runs happily and the executable must refuse:

[[ pyfile("tests/mvp/abort_overflow.py") ]]

Its first line is the judge's expectation marker: the executable must exit non-zero with `aython: OverflowError` on standard error. `4611686018427387904` is 2<sup>62</sup>, which fits; four times it does not. [Where it differs from CPython]([[ root ]]report/limits/) lists this with the other divergences.

## Where this lives

| Concept | Where |
|---|---|
| Register use, calling convention, libc calls, in the runtime's own words | [runtime.s](repo:runtime.s), header comment |
| The program entry: crt calls `main`, which maps the arena and calls `main_main` | [runtime.s](repo:runtime.s) `main`, `arena_init` |
| Frame layout and size | [src/aython/codegen.py](repo:src/aython/codegen.py) `Frame`, `_frame_bytes`, `_slot`, `_temp`, `_ret_slot` |
| Prologue and epilogue | [src/aython/codegen.py](repo:src/aython/codegen.py) `_prologue_lines`, `_epilogue_lines`, `_emit_function` |
| Register and stack calls between generated functions | [src/aython/codegen.py](repo:src/aython/codegen.py) `REG_ARG_ORDER`, `GENERAL_ARGC`, `_emit_fast_call` |
| Assembling and linking | [src/aython/judge.py](repo:src/aython/judge.py) `build_program`, `ASSEMBLER_CMD`, `LINKER_CMD`, `LINK_MATH_LIB` |
| The single exit for errors | [runtime.s](repo:runtime.s) `abort_msg`, `exc_check` |
| Overflow checks | [runtime.s](repo:runtime.s) `int_add`, `int_sub`, `int_mul`, `int_neg`; [tests/mvp/abort_overflow.py](repo:tests/mvp/abort_overflow.py) |
| Why libc | [docs/core-design.md](repo:docs/core-design.md), "What changed in the building (libc link)" |
| The call-frame figure | [docsite/figures/machine.py](repo:docsite/figures/machine.py), [docsite/static/widgets/callframe.js](repo:docsite/static/widgets/callframe.js) |

## Check yourself

[[ quiz([
  {"q": "`int_add` starts with `push rbp` and then pushes `rbx`, `r12`, `r13`, `r14` and `r15`. It was called with `rsp` a multiple of 16. What is `rsp` modulo 16 when it executes `call int_new`?",
   "choices": ["0", "8", "It depends on the operands"],
   "answer": 1,
   "explain": "The `call` into `int_add` pushed 8 bytes, so it starts at 8 modulo 16. Six pushes are 48 bytes, a multiple of 16, which keeps it at 8. That is harmless because `int_new` never depends on alignment; it is also why helpers that call libc pad with `sub rsp, 8`."},
  {"q": "`add7` takes seven arguments. Inside `fn_add7`, where is argument 0?",
   "choices": ["In `rdi`", "At `[rbp+16]`", "At `[rbp-8]`, where the caller stored it"],
   "answer": 1,
   "explain": "Past six arguments every argument goes on the stack, pushed last to first. Above `rbp` sit the saved `rbp` at `[rbp]` and the return address at `[rbp+8]`, so argument 0 is at `[rbp+16]`, argument 1 at `[rbp+24]`, and so on. The callee then copies each into its own slot: `[rbp-8]` is the callee's slot for `a`, not the caller's."},
  {"q": "Why does a register call like `fib(n - 1)` never need a `sub rsp, 8` pad?",
   "choices": ["Because it passes an even number of arguments", "Because the function's frame is reserved once, in a multiple of 16 right after `push rbp`, and `rsp` does not move again", "Because `call` aligns the stack itself"],
   "answer": 1,
   "explain": "Entry leaves `rsp` 8 off; `push rbp` makes it a multiple of 16; `sub rsp, N` with `N` a multiple of 16 keeps it there for the whole body. Only pushes of stack arguments move `rsp` mid-function, which is why only that path pads."},
  {"q": "`big = 2**62` fits in a signed 64-bit register. What does `big * 4` do in an aython program?",
   "choices": ["Wraps around to 0, as C would", "Prints 18446744073709551616, as CPython does", "Aborts with `aython: OverflowError`, because `imul` sets the overflow flag and `jo abort_overflow` takes it"],
   "answer": 2,
   "explain": "aython ints are one signed 64-bit word by design. `imul` sets OF when the true product does not fit, and the next instruction jumps to the abort. CPython would print the big integer; `tests/mvp/abort_overflow.py` pins the difference."},
  {"q": "The original design called the kernel with raw `syscall` instructions. What does linking with libc change for the runtime?",
   "choices": ["The allocator and printing move into libc", "crt provides the process entry and calls `main`; kernel calls become ordinary calls to `write`, `mmap` and the rest, which report errors as -1 with `errno`", "Nothing; libc is only used for `pow`"],
   "answer": 1,
   "explain": "Only start-up and the crossing into the kernel moved. The arena, free lists, object layouts, helpers and abort messages are still hand-written in `runtime.s`; the error convention changed from a negative errno to -1, as `arena_init`'s `cmp rax, -1` shows."},
]) ]]

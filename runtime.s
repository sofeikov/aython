# runtime.s — aython MVP runtime (x86-64 Linux, libc-linked).
#
# What this file is: the kitchen the generated code cooks in. The host
# frontend (src/aython/) emits a single `main_main` function that only
# knows how to call the helpers here. Everything the program touches —
# object memory, reference counts, arithmetic, lists, printing, dying
# with a clean message — lives in this file.
#
# Object model (draw this on paper):
#   int   (24 bytes): +0 refcnt:i64 | +8 type:ptr | +16 value:i64
#   list  (40 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len:i64
#                    +24 cap:i64  | +32 items:ptr (cap * 8 bytes elsewhere)
#   tuple (40 bytes): same header as a list (refcnt/type/len/cap/items).
#                    Built with tuple_new/tuple_append during display only;
#                    user-visible stores abort TypeError, so the value is
#                    immutable from the program's point of view. Headers
#                    recycle through the same 40-byte free list as lists.
#   str   (32 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len:i64
#                    +24 data:ptr (len bytes elsewhere)
#   dict  (48 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len:i64
#                    +24 cap:i64  | +32 indices:ptr | +40 entries:ptr
#   range (48 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len:i64
#                    +24 start:i64 | +32 step:i64 | +40 stop:i64
#   float (24 bytes): +0 refcnt:i64 | +8 type:ptr | +16 payload:f64
#                    (IEEE-754 double bits; int/float promotion in helpers)
#   None/True/False are immortal singletons in .data. Their refcnt is a
#   huge sentinel so incref/decref can spot them and do nothing.
#
# Ownership rule the generated code relies on: every helper BORROWS its
# inputs (does not consume them) and returns a NEW owned reference (or
# nothing for void helpers). The caller shows every transfer with an
# explicit incref/decref. Helpers that store into a list incref what
# they keep; helpers that overwrite or release call decref.
#
# Calling convention: System V AMD64. Integer/pointer args in
# rdi, rsi, rdx; result in rax. We preserve rbx, rbp, r12-r15 and keep
# rsp 16-byte aligned before every call (push rbp + five pushes = 48
# bytes, a multiple of 16, then scratch). `#` starts a comment. The
# final .note.GNU-stack line marks the stack non-executable.
#
# Libc calls used (System V AMD64: args in rdi, rsi, rdx, rcx, r8, r9):
#   write = fd bytes out (returns the count, -1 on error)
#   mmap  = 64 MiB arena (4th arg in rcx, not r10; returns -1/MAP_FAILED)
#   open/read/close = file input (return -1 on error; read returns 0 on EOF)
#   _exit = terminate with a status, no flushing (we never buffer stdio,
#           so _exit is observably identical to exit here and stays safe
#           on paths that never ran crt init)
# Linked with cc: crt provides _start and calls our main. The allocator,
# object model, and abort spellings are unchanged — only the kernel
# crossing goes through libc instead of raw syscall instructions.
.intel_syntax noprefix  # use Intel syntax, no percent prefixes

# ---------------------------------------------------------------- data
.section .data  # writable data section for type tags
.p2align 3  # align next item to 8 bytes
.globl type_none  # make type_none visible to linker
type_none:  # label for None type tag
    .quad 0x6e6f6e65  # type tag bytes spelling none
.globl type_bool  # make type_bool visible to linker
type_bool:  # label for bool type tag
    .quad 0x626f6f6c  # type tag bytes spelling bool
.globl type_int  # make type_int visible to linker
type_int:  # label for int type tag
    .quad 0x00696e74  # type tag bytes spelling int
.globl type_list  # make type_list visible to linker
type_list:  # label for list type tag
    .quad 0x6c697374  # type tag bytes spelling list
.globl type_tuple  # make type_tuple visible to linker
type_tuple:  # label for tuple type tag
    .quad 0x7475706c65  # type tag bytes spelling tuple (truncated to 8)
.globl type_str  # make type_str visible to linker
type_str:  # label for str type tag
    .quad 0x73747200  # type tag bytes spelling str
.globl type_dict  # make type_dict visible to linker
type_dict:  # label for dict type tag
    .quad 0x64696374  # type tag bytes spelling dict
.globl type_range  # make type_range visible to linker
type_range:  # label for range type tag
    .quad 0x72616e6765  # type tag bytes spelling range (truncated to 8)
.globl type_float  # make type_float visible to linker
type_float:  # label for float type tag
    .quad 0x74616f6c66  # type tag bytes spelling float (5 chars, like str)
.globl type_set  # make type_set visible to linker
type_set:  # label for set type tag
    .quad 0x00746573  # type tag bytes spelling set

# Immortal singletons. refcnt = 2^62: real counts never get near it, so
# incref/decref test `refcnt >= SENTINEL` to detect immortals.
.equ SENTINEL, 0x4000000000000000  # define sentinel 2 to 62 for immortals

.p2align 3  # align next object to 8 bytes
.globl aython_none  # make aython_none visible to linker
aython_none:  # address of the None singleton object
    .quad SENTINEL  # refcnt sentinel so it is never freed
    .quad type_none  # type pointer for None object
    .quad 0  # payload slot unused for None
.globl aython_true  # make aython_true visible to linker
aython_true:  # address of the True singleton object
    .quad SENTINEL  # refcnt sentinel so it is never freed
    .quad type_bool  # type pointer for True object
    .quad 1  # boxed value 1 for True
.globl aython_false  # make aython_false visible to linker
aython_false:  # address of the False singleton object
    .quad SENTINEL  # refcnt sentinel so it is never freed
    .quad type_bool  # type pointer for False object
    .quad 0  # boxed value 0 for False

# Canonical empty tuple. Every empty-tuple value (`()`, `(1,) * 0`,
# `() + ()`, ``t[3:3]`` on an empty slice) returns this one object, so
# `() is ()` holds exactly like CPython. Nothing ever appends to it:
# displays with elements build their own headers via tuple_new, and the
# empty-result paths below return here directly instead of allocating.
.p2align 3  # align next object to 8 bytes
.globl empty_tuple  # make empty_tuple visible to linker
empty_tuple:  # address of the shared empty tuple
    .quad SENTINEL  # refcnt sentinel so it is never freed
    .quad type_tuple  # tuple type pointer
    .quad 0  # len 0
    .quad 0  # cap 0: no buffer, never appended to
    .quad 0  # items NULL

# Deleted-set-entry tombstone. Set tables are combined (hash, key) runs
# like CPython's setobject.c: key NULL (hash 0) means virgin, key
# set_dummy (hash -1) means deleted-but-probed-through. The pointer is
# never increfed or decrefed: probes compare it by identity and the
# release paths skip it, exactly like CPython skipping its dummy.
.p2align 3  # align next object to 8 bytes
.globl set_dummy  # make set_dummy visible to linker and generated guards
set_dummy:  # address of the shared deleted-entry marker
    .quad SENTINEL  # refcnt sentinel: never freed, never truly counted
    .quad type_none  # any valid type tag; only identity is ever tested

# ---- small-int cache: immortal singletons for -5..256, like CPython --------
# int_new returns these directly instead of allocating, so counters,
# bounds, and small arithmetic results never touch the arena or the int
# free list. 262 entries of 24 bytes (refcnt/type/value), entry i holding
# value i-5. Identity is unobservable (no `is` in the subset; `==`
# compares by value), and the sentinel refcnt makes incref/decref no-ops.
.globl small_ints  # make the cache base visible to generated code (unused)
small_ints:  # base of the cache; entry i holds value i - 5
    .set SMALL_VAL, -5
    .rept 262
    .quad SENTINEL  # immortal: never freed, never truly counted
    .quad type_int  # int tag, same pointer every box carries
    .quad SMALL_VAL  # the cached value
    .set SMALL_VAL, SMALL_VAL+1
    .endr

# ------------------------------------------------------------------ bss
.section .bss  # zeroed writable section for globals
.p2align 3  # align next global to 8 bytes
.globl arena_base  # make arena_base visible to probe harnesses
arena_base:  # start address of memory arena
    .skip 8  # reserve 8 bytes for arena base
.globl arena_ptr  # make arena_ptr visible to probe harnesses
arena_ptr:  # current bump pointer of arena
    .skip 8  # reserve 8 bytes for arena cursor
.globl arena_end  # make arena_end visible to probe harnesses
arena_end:  # end limit of memory arena
    .skip 8  # reserve 8 bytes for arena end
free_int_head:  # head of free 24-byte int objects
    .skip 8  # reserve 8 bytes for int free list
free_list_head:  # head of free 40-byte list/tuple headers (same shape, shared pool)
    .skip 8  # reserve 8 bytes for list/tuple free list
free_str_hdr:  # head of free 32-byte str headers
    .skip 8  # reserve 8 bytes for str header free list
free_dict_hdr:  # head of free 48-byte dict headers
    .skip 8  # reserve 8 bytes for dict header free list
free_range_hdr:  # head of free 48-byte range headers
    .skip 8  # reserve 8 bytes for range header free list
free_set_hdr:  # head of free 56-byte set headers (own pool: refcnt/type/used/fill/mask/table/finger)
    .skip 8  # reserve 8 bytes for set header free list
free_float_head:  # head of free 24-byte float objects (same size as ints, separate pool)
    .skip 8  # reserve 8 bytes for float free list
print_depth:  # nesting depth guard for printing
    .skip 8  # reserve 8 bytes for print depth
eq_depth:  # nesting depth guard for equality (obj_eq, shared with in/subset paths)
    .skip 8  # reserve 8 bytes for eq depth
repr_depth:  # live entries in the repr cycle stack below (reset on unwind, like print_depth)
    .skip 8  # reserve 8 bytes for repr cycle depth
repr_seen:  # container identities on the current repr() path (cycle markers [...]/ (...)/{...})
    .skip 4096  # reserve 512 qwords; overflow aborts RecursionError (defensive, unpinned)
exc_depth:  # active try-handler count (0 means uncaught aborts exit)
    .skip 8  # reserve 8 bytes for handler depth
exc_kind:  # kind id of the in-flight exception (1..11, see below)
    .skip 8  # reserve 8 bytes for the propagated kind
exc_stack_rbp:  # saved frame bases, one per active try (max 64)
    .skip 512  # reserve 64 qwords for saved rbp values
exc_stack_rsp:  # saved stack pointers, one per active try (max 64)
    .skip 512  # reserve 64 qwords for saved rsp values
exc_stack_rip:  # handler addresses, one per active try (max 64)
    .skip 512  # reserve 64 qwords for handler rips
saved_argc:  # process argc, stashed by main on entry (crt passes it in rdi)
    .skip 8  # reserve 8 bytes for the saved argument count
saved_argv:  # address of argv[0], stashed by main on entry (crt passes it in rsi)
    .skip 8  # reserve 8 bytes for the saved argument vector
file_chunk:  # 8 KiB read scratch reused by every file_read_all pass
    .skip 8192  # reserve 8192 bytes for the file read buffer

# --------------------------------------------------------------- rodata
.section .rodata  # read-only bytes for messages
msg_type:  # start of TypeError message
    .ascii "aython: TypeError\n"  # exact stderr line for bad operand types
msg_type_end:  # marker for end of TypeError text
msg_index:  # start of IndexError message
    .ascii "aython: IndexError\n"  # exact stderr line for bad list index
msg_index_end:  # marker for end of IndexError text
msg_key:  # start of KeyError message for missing dict keys
    .ascii "aython: KeyError\n"  # exact stderr line for a missing dict key
msg_key_end:  # marker for end of KeyError text
msg_value:  # start of ValueError message (e.g. range() with step 0)
    .ascii "aython: ValueError\n"  # exact stderr line for a bad value
msg_value_end:  # marker for end of ValueError text
msg_runtime:  # start of RuntimeError message (e.g. dict resized during iteration)
    .ascii "aython: RuntimeError\n"  # exact stderr line for a state violation
msg_runtime_end:  # marker for end of RuntimeError text
msg_zero:  # start of ZeroDivisionError message
    .ascii "aython: ZeroDivisionError\n"  # exact stderr line for // or % by zero
msg_zero_end:  # marker for end of ZeroDivision text
msg_overflow:  # start of OverflowError message
    .ascii "aython: OverflowError\n"  # exact stderr line for i64 overflow
msg_overflow_end:  # marker for end of Overflow text
msg_memory:  # start of MemoryError message
    .ascii "aython: MemoryError\n"  # exact stderr line when the arena is full
msg_memory_end:  # marker for end of Memory text
msg_recursion:  # start of RecursionError message
    .ascii "aython: RecursionError\n"  # exact stderr line for over-deep nesting
msg_recursion_end:  # marker for end of Recursion text
msg_file:  # start of FileNotFoundError message
    .ascii "aython: FileNotFoundError\n"  # exact stderr line for a missing input file
msg_file_end:  # marker for end of FileNotFoundError text
msg_notimpl:  # start of NotImplementedError message
    .ascii "aython: NotImplementedError\n"  # exact stderr line for an unimplemented path
msg_notimpl_end:  # marker for end of NotImplementedError text
word_none:  # start of word None for printing
    .ascii "None"  # spelling printed for the None singleton
word_true:  # start of word True for printing
    .ascii "True"  # spelling printed for True, never "1"
word_false:  # start of word False for printing
    .ascii "False"  # spelling printed for False, never "0"
word_range:  # start of word range for printing ranges
    .ascii "range"  # five bytes, parenthesis written separately
ch_obrack:  # single open bracket char
    .ascii "["  # list opening bracket
ch_cbrack:  # single close bracket char
    .ascii "]"  # list closing bracket
ch_comma:  # comma plus space separator
    .ascii ", "  # separator between list elements
ch_colon:  # colon plus space separator for dict entries
    .ascii ": "  # exact bytes between a dict key and its value
ch_obrace:  # single open brace char
    .ascii "{"  # dict opening brace
ch_cbrace:  # single close brace char
    .ascii "}"  # dict closing brace
word_set_empty:  # spelling of the empty set
    .ascii "set()"  # CPython spells an empty set set(), never {}
ch_oparen:  # single open parenthesis char
    .ascii "("  # range opening parenthesis
ch_cparen:  # single close parenthesis char
    .ascii ")"  # range closing parenthesis
ch_space:  # single space char
    .ascii " "  # separator between print() arguments
ch_nl:  # single newline char
    .ascii "\n"  # terminator printed after print() args
str_int64min:  # literal for most negative int64
    .ascii "-9223372036854775808"  # INT64_MIN cannot be negated, spelled once here
mark_list_cycle:  # spelling of a recursive list inside repr (CPython's [...] marker)
    .ascii "[...]"  # five bytes, boxed by str_new in repr_container
mark_tuple_cycle:  # spelling of a recursive tuple inside repr (CPython's (...) marker)
    .ascii "(...)"  # five bytes, boxed by str_new in repr_container
mark_dict_cycle:  # spelling of a recursive dict or set inside repr (CPython's {...} marker)
    .ascii "{...}"  # five bytes, boxed by str_new in repr_container
ch_dquote:  # single double-quote char for repr quote choice
    .ascii "\""  # exact byte wrapping a repr string that holds a single quote but no double quote
word_range_open:  # constructor head for repr of ranges
    .ascii "range("  # six bytes; int spellings and the tail append after it

# ----------------------------------------------------------------- text
.section .text  # executable code section follows

# ---- abort helpers: one shared stub per error kind --------------------
# Each loads its message and falls into abort_msg (write + exit, never
# returns). All runtime helpers jump here; sharing one copy keeps the
# spelling of every message in exactly one place. Exported so generated
# code (arity checks today) can abort the same way helpers do.
.globl abort_msg
.type abort_msg, @function
.globl abort_type
.type abort_type, @function
.globl abort_index
.type abort_index, @function
.globl abort_key
.type abort_key, @function
.globl abort_value
.type abort_value, @function
.globl abort_runtime
.type abort_runtime, @function
.globl abort_zero
.type abort_zero, @function
.globl abort_overflow
.type abort_overflow, @function
.globl abort_memory
.type abort_memory, @function
.globl abort_recursion
.type abort_recursion, @function
.globl abort_file
.type abort_file, @function
.globl abort_notimpl
.type abort_notimpl, @function
abort_msg:  # shared abort entry point
    and rsp, -16  # noreturn: realign unconditionally (callers arrive
                  # via mixed call/jmp chains, so entry alignment is unknown)
    mov rdx, rsi  # rdx gets message length from rsi
    mov rsi, rdi  # rsi gets message pointer from rdi
    mov rdi, 2  # rdi gets stderr fd 2
    call write  # write message to stderr via libc (errno ignored here)
    mov edi, 1  # rdi gets exit status 1
    call _exit  # terminate via libc, never returns
    ud2  # trap in case _exit ever returns
abort_type:  # entry for TypeError abort
    mov eax, 1  # kind 1 = TypeError (see exc kinds below)
    jmp exc_check  # unwind to a handler if any, else exit below
abort_index:  # entry for IndexError abort
    mov eax, 2  # kind 2 = IndexError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_key:  # entry for KeyError abort (missing dict key)
    mov eax, 3  # kind 3 = KeyError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_value:  # entry for ValueError abort (e.g. range() with step 0)
    mov eax, 4  # kind 4 = ValueError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_runtime:  # entry for RuntimeError abort (e.g. dict resized during iteration)
    mov eax, 5  # kind 5 = RuntimeError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_zero:  # entry for ZeroDivisionError abort
    mov eax, 6  # kind 6 = ZeroDivisionError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_overflow:  # entry for OverflowError abort
    mov eax, 7  # kind 7 = OverflowError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_memory:  # entry for MemoryError abort
    mov eax, 8  # kind 8 = MemoryError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_recursion:  # entry for RecursionError abort
    mov eax, 9  # kind 9 = RecursionError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_file:  # entry for FileNotFoundError abort
    mov eax, 10  # kind 10 = FileNotFoundError
    jmp exc_check  # unwind to a handler if any, else exit below
abort_notimpl:  # entry for NotImplementedError abort
    mov eax, 11  # kind 11 = NotImplementedError
    jmp exc_check  # unwind to a handler if any, else exit below

# ---- try/except machinery: handler stack plus kind-tagged unwind ----------------
# Exception kinds are small integers so generated dispatch is a compare:
# 1 TypeError, 2 IndexError, 3 KeyError, 4 ValueError, 5 RuntimeError,
# 6 ZeroDivisionError, 7 OverflowError, 8 MemoryError, 9 RecursionError,
# 10 FileNotFoundError, 11 NotImplementedError.
# `except Exception` (or bare `except:`) matches every kind, like CPython.
# Unwinding restores the try-entry rbp/rsp and jumps to its handler with
# the kind in exc_kind. Locals and temporaries abandoned mid-expression
# leak by design on the exceptional path (documented): the frame is
# discarded whole, so nothing double-frees, but nothing is released either.
.globl exc_depth  # generated code never touches this directly (helpers do)
.globl exc_kind  # generated handler dispatch reads the in-flight kind
.globl exc_push  # make handler-push visible to generated code
.type exc_push, @function
.globl exc_pop  # make handler-pop visible to generated code
.type exc_pop, @function
.globl exc_raise  # make explicit raise visible to generated code
.type exc_raise, @function
.globl exc_check  # abort_* entries jump here with the kind in eax
.type exc_check, @function
.globl exc_propagate  # handler mismatch jumps here to keep unwinding
.type exc_propagate, @function
exc_push:  # rdi = handler rip: record caller rbp/rsp plus handler
    mov rax, [rip + exc_depth]  # rax = active handler count
    cmp rax, 64  # room for one more?
    jae exc_push_full  # 64 nested trys is a state violation, abort directly
    mov rcx, rbp  # rcx = caller frame base (call preserves rbp)
    lea rdx, [rip + exc_stack_rbp]  # rdx = rbp-slot base (rip+index is illegal)
    mov [rdx + rax*8], rcx  # save rbp at slot depth
    lea rcx, [rsp + 8]  # rcx = caller rsp (skip our return address)
    lea rdx, [rip + exc_stack_rsp]  # rdx = rsp-slot base
    mov [rdx + rax*8], rcx  # save rsp at slot depth
    lea rdx, [rip + exc_stack_rip]  # rdx = rip-slot base
    mov [rdx + rax*8], rdi  # save handler rip at slot depth
    inc qword ptr [rip + exc_depth]  # one more active handler
    ret  # return to the try entry
exc_push_full:  # handler stack overflow: abort without unwinding (no recursion)
    lea rdi, [rip + msg_runtime]  # rdi points to RuntimeError message
    mov rsi, msg_runtime_end - msg_runtime  # rsi gets RuntimeError message length
    jmp abort_msg  # exit directly; routing via exc_check would recurse
exc_pop:  # drop the top handler on the normal (no-exception) path
    cmp qword ptr [rip + exc_depth], 0  # anything to pop?
    je exc_pop_empty  # popping nothing is a codegen bug, abort directly
    dec qword ptr [rip + exc_depth]  # forget the handler we just passed
    ret  # return to the normal path
exc_pop_empty:  # unbalanced pop: abort without unwinding (no recursion)
    lea rdi, [rip + msg_runtime]  # rdi points to RuntimeError message
    mov rsi, msg_runtime_end - msg_runtime  # rsi gets RuntimeError message length
    jmp abort_msg  # exit directly; routing via exc_check would recurse
exc_raise:  # rdi = kind id 1..11: explicit raise from generated code
    mov rax, rdi  # rax = kind for the shared check below
    jmp exc_check  # same unwind-or-exit as the abort_* entries
exc_check:  # rax = kind id: unwind to a handler, or exit when none
    cmp qword ptr [rip + exc_depth], 0  # any active handler?
    je exc_abort_uncaught  # none: exit with the kind's message
    mov [rip + exc_kind], rax  # remember the kind for handler dispatch
    mov qword ptr [rip + eq_depth], 0  # unwinding discards in-flight equality nesting: reset the guard
    mov qword ptr [rip + print_depth], 0  # same for printing: no live nesting survives a handler jump
    mov qword ptr [rip + repr_depth], 0  # same for repr cycle stack: stale identities must never fake a cycle
    mov rcx, [rip + exc_depth]  # rcx = count before popping
    dec rcx  # rcx = index of the top entry
    mov [rip + exc_depth], rcx  # pop it before restoring (reentry-safe)
    lea rdx, [rip + exc_stack_rbp]  # rdx = rbp-slot base (rip+index is illegal)
    mov rbp, [rdx + rcx*8]  # restore the try-entry frame base
    lea rdx, [rip + exc_stack_rsp]  # rdx = rsp-slot base
    mov rsp, [rdx + rcx*8]  # discard frames above the try
    lea rdx, [rip + exc_stack_rip]  # rdx = rip-slot base
    mov rcx, [rdx + rcx*8]  # rcx = handler address
    jmp rcx  # enter the handler with exc_kind set
exc_propagate:  # handler did not match: keep unwinding with the same kind
    mov rax, [rip + exc_kind]  # rax reloads the in-flight kind
    jmp exc_check  # pop the next handler, or exit when none remain
exc_abort_uncaught:  # rax = kind id with no handler: spell it and exit
    cmp rax, 1  # kind 1?
    je exc_abort_type  # TypeError message
    cmp rax, 2  # kind 2?
    je exc_abort_index  # IndexError message
    cmp rax, 3  # kind 3?
    je exc_abort_key  # KeyError message
    cmp rax, 4  # kind 4?
    je exc_abort_value  # ValueError message
    cmp rax, 5  # kind 5?
    je exc_abort_runtime  # RuntimeError message
    cmp rax, 6  # kind 6?
    je exc_abort_zero  # ZeroDivisionError message
    cmp rax, 7  # kind 7?
    je exc_abort_overflow  # OverflowError message
    cmp rax, 8  # kind 8?
    je exc_abort_memory  # MemoryError message
    cmp rax, 9  # kind 9?
    je exc_abort_recursion  # RecursionError message
    cmp rax, 10  # kind 10?
    je exc_abort_file  # FileNotFoundError message
    cmp rax, 11  # kind 11?
    je exc_abort_notimpl  # NotImplementedError message
    lea rdi, [rip + msg_runtime]  # unknown kind: blame RuntimeError
    mov rsi, msg_runtime_end - msg_runtime  # rsi gets message length
    jmp abort_msg  # exit with the fallback message
exc_abort_type:  # uncaught kind 1
    lea rdi, [rip + msg_type]  # rdi points to TypeError message
    mov rsi, msg_type_end - msg_type  # rsi gets TypeError message length
    jmp abort_msg  # exit with TypeError
exc_abort_index:  # uncaught kind 2
    lea rdi, [rip + msg_index]  # rdi points to IndexError message
    mov rsi, msg_index_end - msg_index  # rsi gets IndexError message length
    jmp abort_msg  # exit with IndexError
exc_abort_key:  # uncaught kind 3
    lea rdi, [rip + msg_key]  # rdi points to KeyError message
    mov rsi, msg_key_end - msg_key  # rsi gets KeyError message length
    jmp abort_msg  # exit with KeyError
exc_abort_value:  # uncaught kind 4
    lea rdi, [rip + msg_value]  # rdi points to ValueError message
    mov rsi, msg_value_end - msg_value  # rsi gets ValueError message length
    jmp abort_msg  # exit with ValueError
exc_abort_runtime:  # uncaught kind 5
    lea rdi, [rip + msg_runtime]  # rdi points to RuntimeError message
    mov rsi, msg_runtime_end - msg_runtime  # rsi gets RuntimeError message length
    jmp abort_msg  # exit with RuntimeError
exc_abort_zero:  # uncaught kind 6
    lea rdi, [rip + msg_zero]  # rdi points to ZeroDivision message
    mov rsi, msg_zero_end - msg_zero  # rsi gets ZeroDivision message length
    jmp abort_msg  # exit with ZeroDivisionError
exc_abort_overflow:  # uncaught kind 7
    lea rdi, [rip + msg_overflow]  # rdi points to Overflow message
    mov rsi, msg_overflow_end - msg_overflow  # rsi gets Overflow message length
    jmp abort_msg  # exit with OverflowError
exc_abort_memory:  # uncaught kind 8
    lea rdi, [rip + msg_memory]  # rdi points to Memory message
    mov rsi, msg_memory_end - msg_memory  # rsi gets Memory message length
    jmp abort_msg  # exit with MemoryError
exc_abort_recursion:  # uncaught kind 9
    lea rdi, [rip + msg_recursion]  # rdi points to Recursion message
    mov rsi, msg_recursion_end - msg_recursion  # rsi gets Recursion message length
    jmp abort_msg  # exit with RecursionError
exc_abort_file:  # uncaught kind 10
    lea rdi, [rip + msg_file]  # rdi points to FileNotFoundError message
    mov rsi, msg_file_end - msg_file  # rsi gets FileNotFoundError message length
    jmp abort_msg  # exit with FileNotFoundError
exc_abort_notimpl:  # uncaught kind 11
    lea rdi, [rip + msg_notimpl]  # rdi points to NotImplementedError message
    mov rsi, msg_notimpl_end - msg_notimpl  # rsi gets NotImplementedError message length
    jmp abort_msg  # exit with NotImplementedError
# ---- shared int-or-bool operand check --------------------------------------
# CPython treats True/False as 1/0 in arithmetic, and their payload layout
# matches int boxes (+16 holds the value), so every arithmetic helper
# accepts both tags here. Ordering comparisons use numeric_value instead
# (same rule); equality has its own lenient path in obj_eq.
check_intlike_rbx:  # rbx = borrowed operand; aborts TypeError unless int-like
    mov rax, [rbx + 8]  # rax = ob_type at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare tag against int
    je check_intlike_ret  # tag matches, done
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare tag against bool
    jne abort_type  # anything else aborts TypeError
check_intlike_ret:  # shared return for both entries below
    ret  # ownership untouched, rax/rcx clobbered only
check_intlike_rbx_r12:  # rbx/r12 = borrowed operands; aborts unless both int-like
    mov rax, [rbx + 8]  # rax = left ob_type at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je check_intlike_right  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne abort_type  # left is neither, abort TypeError
check_intlike_right:  # left ok; same test for the right operand
    mov rax, [r12 + 8]  # rax = right ob_type at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je check_intlike_ret  # right is an int, both pass
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    jne abort_type  # right is neither, abort TypeError
    ret  # both int-like; ownership untouched, rax/rcx clobbered only

# ---- internal: alloc_raw --------------------------------------------
# Input: rdi = byte size (multiple of 8). Output: rax = fresh address.
# Bump-allocates inside the arena. Aborts MemoryError when exhausted.
alloc_raw:  # entry for raw bump allocator, rdi size
    mov rax, [rip + arena_ptr]  # rax gets current arena cursor
    mov rcx, rax  # rcx copies cursor for math
    add rcx, rdi  # rcx advances by requested size
    jc abort_memory  # abort MemoryError if size wrapped
    cmp rcx, [rip + arena_end]  # compare new cursor with arena end
    ja abort_memory  # abort MemoryError if past the end
    mov [rip + arena_ptr], rcx  # save new cursor back to arena
    ret  # return fresh address in rax

# ---- internal: arena_used -------------------------------------------
# Input: none. Output: rax = arena bytes consumed since mmap.
# Lets the leak probe compare usage across runs: calling main_main
# twice must not move the bump pointer when every header recycles
# through the free lists (buffers leak by design, so probe programs
# stay header-only). Read-only: touches no allocator state.
.p2align 4  # align function to 16 bytes
.globl arena_used  # make arena_used visible to probe harnesses
.type arena_used, @function  # declare arena_used as function
arena_used:  # entry for arena usage query, no inputs
    mov rax, [rip + arena_ptr]  # rax gets current arena cursor
    sub rax, [rip + arena_base]  # rax drops the base, leaving bytes used
    ret  # return byte count in rax

# ---- internal: write_all --------------------------------------------
# Input: rdi = fd, rsi = buf, rdx = len. Loops until all bytes written.
write_all:  # entry for looped write, fd buf len
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds fd
    push r12  # save r12, holds buffer pointer
    push r13  # save r13, holds remaining length
    push r14  # save r14, kept aligned
    push r15  # save r15, keeps stack multiple of 16
    sub rsp, 8  # align for the libc call below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps fd across the libc call (callee-saved)
    mov r12, rsi  # r12 keeps current buffer position
    mov r13, rdx  # r13 keeps bytes still to write
write_all_loop:  # top of write retry loop
    test r13, r13  # check if bytes remain
    jz write_all_done  # exit loop when count is zero
    mov rdi, rbx  # rdi gets fd for the write call
    mov rsi, r12  # rsi gets current buffer address
    mov rdx, r13  # rdx gets remaining length
    call write  # write bytes to the file via libc
    cmp rax, 0  # check written count in rax
    jle write_all_done  # stop on error (-1) or zero return
    add r12, rax  # advance buffer by bytes written
    sub r13, rax  # shrink remaining count
    jmp write_all_loop  # retry with leftover bytes
write_all_done:  # loop exit, all or failed
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return to caller

# ---- aython_incref ----------------------------------------------------
# Input: rdi = object. Output: rax = same object, owned once more.
# No-op on singletons (refcnt sentinel). Never fails.
.p2align 4  # align function to 16 bytes
.globl aython_incref  # make aython_incref visible to linker
.type aython_incref, @function  # declare aython_incref as function
aython_incref:  # entry, rdi is borrowed object
    mov rax, [rdi]  # rax gets refcnt at offset 0
    movabs rcx, SENTINEL  # rcx gets sentinel 2 to 62
    cmp rax, rcx  # compare refcnt with sentinel
    jae incref_single  # skip inc if immortal singleton
    inc qword ptr [rdi]  # add one shared owner to refcnt
incref_single:  # shared path done
    mov rax, rdi  # rax returns same object pointer
    ret  # return to caller

# ---- aython_decref ----------------------------------------------------
# Input: rdi = object being released. At zero, ints go to the 24-byte
# free list, strs to the 32-byte one, lists and tuples (same 40-byte
# shape) to the shared 40-byte one, and dicts and ranges to the 48-byte
# one. Lists and tuples first release every element, dicts every key and
# value; ranges hold no pointers and free bare. Item, byte, index and
# entry buffers leak by MVP design (documented): freeing them would need
# size classes we do not have yet.
.p2align 4  # align function to 16 bytes
.globl aython_decref  # make aython_decref visible to linker
.type aython_decref, @function  # declare aython_decref as function
aython_decref:  # entry, rdi is object released
    mov rax, [rdi]  # rax gets refcnt at offset 0
    movabs rcx, SENTINEL  # rcx gets sentinel 2 to 62
    cmp rax, rcx  # compare refcnt with sentinel
    jae decref_ret  # return at once if immortal
    dec qword ptr [rdi]  # drop one owner from refcnt
    jnz decref_ret  # return if owners still remain
    push rbp  # save rbp before free path
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds object
    push r12  # save r12, holds length/count
    push r13  # save r13, holds items/entries pointer
    push r14  # save r14, holds loop index
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps object across calls
    mov rax, [rbx + 8]  # rax gets type pointer at offset 8
    lea rcx, [rip + type_int]  # rcx gets address of int tag
    cmp rax, rcx  # compare object type with int
    je decref_free_int  # go recycle int if it matches
    lea rcx, [rip + type_float]  # rcx gets address of float tag
    cmp rax, rcx  # compare object type with float
    je decref_free_float  # floats recycle 24-byte headers, payload needs no release
    lea rcx, [rip + type_list]  # rcx gets address of list tag
    cmp rax, rcx  # compare object type with list
    je decref_free_list  # go free list if it matches
    lea rcx, [rip + type_tuple]  # rcx gets address of tuple tag
    cmp rax, rcx  # compare object type with tuple
    je decref_free_list  # same 40-byte shape, same shared free list
    lea rcx, [rip + type_str]  # rcx gets address of str tag
    cmp rax, rcx  # compare object type with str
    je decref_free_str  # go free str if it matches
    lea rcx, [rip + type_dict]  # rcx gets address of dict tag
    cmp rax, rcx  # compare object type with dict
    je decref_free_dict  # go free dict if it matches
    lea rcx, [rip + type_set]  # rcx gets address of set tag
    cmp rax, rcx  # compare object type with set
    je decref_free_set  # go free set if it matches
    lea rcx, [rip + type_range]  # rcx gets address of range tag
    cmp rax, rcx  # compare object type with range
    je decref_free_range  # go free range if it matches
    jmp decref_unwind  # unknown type, just unwind
decref_free_int:  # int free path starts here
    mov rax, [rip + free_int_head]  # rax gets int free list head
    mov [rbx + 16], rax  # store old head in value slot
    mov [rip + free_int_head], rbx  # push freed block onto int list
    jmp decref_unwind  # done, go restore registers
decref_free_float:  # float free path: bare f64 payload, header recycles
    mov rax, [rip + free_float_head]  # rax gets float free list head
    mov [rbx + 16], rax  # store old head in payload slot
    mov [rip + free_float_head], rbx  # push freed block onto float list
    jmp decref_unwind  # done, go restore registers
decref_free_str:  # str free path: byte buffer leaks, header recycles
    mov rax, [rip + free_str_hdr]  # rax gets str free list head
    mov [rbx + 16], rax  # store old head in length slot
    mov [rip + free_str_hdr], rbx  # push freed block onto str list
    jmp decref_unwind  # done, go restore registers
decref_free_range:  # range free path: header only, no buffer ever existed
    mov rax, [rip + free_range_hdr]  # rax gets 48-byte range free list head
    mov [rbx + 16], rax  # store old head in length slot
    mov [rip + free_range_hdr], rbx  # push freed block onto the range list
    jmp decref_unwind  # done, go restore registers
decref_free_dict:  # dict free path: release every key and value first
    mov r12, [rbx + 16]  # r12 gets entry count at offset 16
    mov r13, [rbx + 40]  # r13 gets dense entry buffer base
    xor r14d, r14d  # clear r14 entry index to zero
decref_dict_loop:  # top of key/value release loop
    cmp r14, r12  # compare index with entry count
    jae decref_dict_done  # done when every entry is released
    imul rax, r14, 24  # rax = byte offset of entry r14
    add rax, r13  # rax = entry address (hash/key/val run)
    mov rdi, [rax + 8]  # rdi gets stored key pointer
    call aython_decref  # release one owned key
    mov rax, r14  # rax recomputes the offset (calls clobbered it)
    imul rax, rax, 24  # rax = byte offset again
    add rax, r13  # rax = entry address again
    mov rdi, [rax + 16]  # rdi gets stored value pointer
    call aython_decref  # release one owned value
    inc r14  # move to next entry index
    jmp decref_dict_loop  # repeat for next entry
decref_dict_done:  # all keys and values released
    mov rax, [rip + free_dict_hdr]  # rax gets dict free list head
    mov [rbx + 16], rax  # store old head in length slot
    mov [rip + free_dict_hdr], rbx  # push header onto dict free list
    jmp decref_unwind  # done, go restore registers
decref_free_set:  # set free path: release every active key first
    mov r12, [rbx + 40]  # r12 gets table buffer base
    mov r13, [rbx + 32]  # r13 gets mask for the slot bound
    xor r14d, r14d  # clear r14 cursor to zero
decref_set_loop:  # top of active-key release loop
    cmp r14, r13  # compare cursor against mask
    ja decref_set_done  # done when every slot visited
    mov rax, r14  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    add rax, r12  # rax = entry address (r12 survived: callee-saved)
    mov rdi, [rax + 8]  # rdi gets stored key pointer
    test rdi, rdi  # virgin?
    jz decref_set_next  # NULL key: nothing to release
    lea rcx, [rip + set_dummy]  # dummy marker address
    cmp rdi, rcx  # tombstone?
    je decref_set_next  # dummy: never owned, never released
    call aython_decref  # release one owned key
decref_set_next:  # advance the cursor
    inc r14  # move to next slot
    jmp decref_set_loop  # repeat for every slot
decref_set_done:  # all active keys released
    mov rax, [rip + free_set_hdr]  # rax gets set free list head
    mov [rbx + 16], rax  # store old head in used slot
    mov [rip + free_set_hdr], rbx  # push header onto set free list
    jmp decref_unwind  # done, go restore registers
decref_free_list:  # list free path starts here
    mov r12, [rbx + 16]  # r12 gets list length at offset 16
    mov r13, [rbx + 32]  # r13 gets items pointer at offset 32
    xor r14d, r14d  # clear r14 index to zero
decref_elem_loop:  # top of element release loop
    cmp r14, r12  # compare index with length
    jae decref_elem_done  # done when index reaches length
    mov rdi, [r13 + r14*8]  # rdi gets element pointer
    call aython_decref  # release one owned element
    inc r14  # move to next element index
    jmp decref_elem_loop  # repeat for next element
decref_elem_done:  # all elements released
    mov rax, [rip + free_list_head]  # rax gets list free list head
    mov [rbx + 16], rax  # store old head in length slot
    mov [rip + free_list_head], rbx  # push header onto list free list
decref_unwind:  # restore path starts here
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
decref_ret:  # free path done
    ret  # return to caller

# ---- int_new ----------------------------------------------------------
# Input: rdi = i64 value. Output: rax = new owned int.
.p2align 4  # align function to 16 bytes
.globl int_new  # make int_new visible to linker
.type int_new, @function  # declare int_new as function
int_new:  # entry, rdi holds raw int64 value
    cmp rdi, -5  # below the cached range?
    jl intnew_alloc  # uncached negatives allocate fresh below
    cmp rdi, 256  # above the cached range?
    jg intnew_alloc  # uncached positives allocate fresh below
    lea rax, [rdi + 5]  # rax = cache index 0..261 for value -5..256
    imul rax, rax, 24  # rax = byte offset into the table (24 bytes each)
    lea rcx, [rip + small_ints]  # rcx = cache base (rip+index is illegal)
    add rax, rcx  # rax = cached immortal int, no alloc and no free ever
    ret  # return the shared singleton, like CPython's small-int cache
intnew_alloc:  # uncached value: fall into the bump/free-list path
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds value (the only callee-saved reg this path uses; two pushes keep 16-alignment)
    mov rbx, rdi  # rbx keeps value across alloc
    mov rax, [rip + free_int_head]  # rax gets int free list head
    test rax, rax  # check if a recycled header is waiting
    jz intnew_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx gets next free link from payload slot
    mov [rip + free_int_head], rcx  # pop the head off the free list
    jmp intnew_fill  # skip bump path, fill the recycled block
intnew_bump:  # bump path for fresh 24 bytes
    mov rdi, 24  # rdi gets 24 byte int size
    call alloc_raw  # get fresh bytes from arena
intnew_fill:  # fill reused or fresh block
    mov qword ptr [rax], 1  # set refcnt 1, one owned reference
    lea rcx, [rip + type_int]  # rcx gets address of int tag
    mov [rax + 8], rcx  # store int type at offset 8
    mov [rax + 16], rbx  # store boxed value at offset 16
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

# ---- int_add / int_sub / int_mul --------------------------------------
.p2align 4  # align function to 16 bytes
.globl int_add  # make int_add visible to linker
.type int_add, @function  # declare int_add as function
int_add:  # entry, rdi rsi are borrowed ints
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    # Fast path first: both int-like goes straight to the add, skipping
    # the six sequence-tag compares below (fib/sum loops live here).
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Ladd_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Ladd_seq  # left is neither: sequence/error path
.Ladd_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Ladd_compute  # both int-like: add at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Ladd_compute  # both int-like: add at once
.Ladd_seq:  # at least one side is not int-like: float, concat, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Ladd_float  # float on the left: promote below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Ladd_float  # float on the right: promote below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx
    je .Ladd_concat  # [x] + [y] concatenates, like CPython
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx
    je .Ladd_tconcat  # (x,) + (y,) concatenates, like CPython
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx
    je .Ladd_str_concat  # "x" + "y" concatenates, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_list]  # sequence on the right?
    cmp rax, rcx
    je abort_type  # int + list is a TypeError in CPython too
    lea rcx, [rip + type_tuple]  # tuple on the right?
    cmp rax, rcx
    je abort_type  # int + tuple is a TypeError in CPython too
    lea rcx, [rip + type_str]  # str on the right?
    cmp rax, rcx
    je abort_type  # int + str is a TypeError in CPython too
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
.Ladd_compute:  # both sides int-like (fast path or validated slow path)
    mov rax, [rbx + 16]  # rax gets left boxed value
    add rax, [r12 + 16]  # add right boxed value, sets flags
    jo abort_overflow  # abort OverflowError on signed overflow
    mov rdi, rax  # rdi gets raw sum for int_new
    call int_new  # box sum as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Ladd_concat:  # both sides are lists: build one fresh concatenated list
    mov rdi, rbx  # arg1 = left list (borrowed)
    mov rsi, r12  # arg2 = right list (borrowed)
    call list_concat  # rax = new owned list with both element runs
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned list in rax
.Ladd_tconcat:  # both sides are tuples: build one fresh concatenated tuple
    mov rdi, rbx  # arg1 = left tuple (borrowed)
    mov rsi, r12  # arg2 = right tuple (borrowed)
    call tuple_concat  # rax = new owned tuple with both element runs
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned tuple in rax
.Ladd_str_concat:  # left side is a str: both must be, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # str + non-str is a TypeError in CPython too
    mov rdi, rbx  # arg1 = left str (borrowed)
    mov rsi, r12  # arg2 = right str (borrowed)
    call str_concat  # rax = new owned concatenated str
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned str in rax
.Ladd_float:  # float promotion for +: delegate to the float op
    mov rdi, rbx  # arg1 = left (op borrows it)
    mov rsi, r12  # arg2 = right (op borrows it)
    call float_add  # rax = new owned float (or aborts TypeError)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl int_sub  # make int_sub visible to linker
.type int_sub, @function  # declare int_sub as function
int_sub:  # entry, rdi rsi are borrowed ints
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lsub_float  # float on the left: promote below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Lsub_float  # float on the right: promote below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    jne .Lsub_noset  # not a set difference: numeric path below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set (rcx still holds set tag)
    jne .Lsub_noset  # mixed set/non-set: TypeError below, like CPython
    mov rdi, rbx  # arg1 = borrowed left set
    mov rsi, r12  # arg2 = borrowed right set
    call set_difference  # rax = new owned difference, left table order
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned set in rax
.Lsub_noset:  # numeric path: both operands must be int-like below
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    sub rax, [r12 + 16]  # subtract right value, sets flags
    jo abort_overflow  # abort OverflowError on signed overflow
    mov rdi, rax  # rdi gets raw difference for int_new
    call int_new  # box difference as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Lsub_float:  # float promotion for -: delegate to the float op
    mov rdi, rbx  # arg1 = left (op borrows it)
    mov rsi, r12  # arg2 = right (op borrows it)
    call float_sub  # rax = new owned float (or aborts TypeError)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl int_or  # make int_or visible to linker
.type int_or, @function  # declare int_or as function
int_or:  # entry, rdi rsi are borrowed operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    jne .Lor_int  # not a set union: int path below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set (rcx still holds set tag)
    jne .Lor_int  # mixed set/non-set: TypeError below, like CPython
    mov rdi, rbx  # arg1 = borrowed left set
    mov rsi, r12  # arg2 = borrowed right set
    call set_union  # rax = new owned union, left table order
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned set in rax
.Lor_int:  # int path: both operands must be int-like below
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    or rax, [r12 + 16]  # bitwise OR with right value (cannot overflow)
    lea rcx, [rip + type_bool]  # bool tag for the both-bool test
    cmp [rbx + 8], rcx  # left a bool?
    jne .Lor_new  # no: plain int result below
    cmp [r12 + 8], rcx  # right a bool too?
    jne .Lor_new  # no: plain int result below
    test rax, rax  # both bools: which singleton?
    jz .Lor_false  # zero means False
    lea rdi, [rip + aython_true]  # rdi = immortal True singleton
    call aython_incref  # own it for the caller (rax = True)
    jmp .Lor_join  # share the exit
.Lor_false:  # both bools with a zero result
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own it for the caller (rax = False)
    jmp .Lor_join  # share the exit
.Lor_new:  # at least one side is an int: box the raw result
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
.Lor_join:  # rax holds the owned bool/int result
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

.p2align 4  # align function to 16 bytes
.globl int_and  # make int_and visible to linker
.type int_and, @function  # declare int_and as function
int_and:  # entry, rdi rsi are borrowed operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    jne .Land_int  # not a set intersection: int path below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set (rcx still holds set tag)
    jne .Land_int  # mixed set/non-set: TypeError below, like CPython
    mov rdi, rbx  # arg1 = borrowed left set
    mov rsi, r12  # arg2 = borrowed right set
    call set_intersect  # rax = new owned intersection
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned set in rax
.Land_int:  # int path: both operands must be int-like below
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    and rax, [r12 + 16]  # bitwise AND with right value (cannot overflow)
    lea rcx, [rip + type_bool]  # bool tag for the both-bool test
    cmp [rbx + 8], rcx  # left a bool?
    jne .Land_new  # no: plain int result below
    cmp [r12 + 8], rcx  # right a bool too?
    jne .Land_new  # no: plain int result below
    test rax, rax  # both bools: which singleton?
    jz .Land_false  # zero means False
    lea rdi, [rip + aython_true]  # rdi = immortal True singleton
    call aython_incref  # own it for the caller (rax = True)
    jmp .Land_join  # share the exit
.Land_false:  # both bools with a zero result
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own it for the caller (rax = False)
    jmp .Land_join  # share the exit
.Land_new:  # at least one side is an int: box the raw result
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
.Land_join:  # rax holds the owned bool/int result
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

.p2align 4  # align function to 16 bytes
.globl int_xor  # make int_xor visible to linker
.type int_xor, @function  # declare int_xor as function
int_xor:  # entry, rdi rsi are borrowed operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    jne .Lxor_int  # not a set symmetric difference: int path below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set (rcx still holds set tag)
    jne .Lxor_int  # mixed set/non-set: TypeError below, like CPython
    mov rdi, rbx  # arg1 = borrowed left set
    mov rsi, r12  # arg2 = borrowed right set
    call set_symdiff  # rax = new owned symmetric difference
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned set in rax
.Lxor_int:  # int path: both operands must be int-like below
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    xor rax, [r12 + 16]  # bitwise XOR with right value (cannot overflow)
    lea rcx, [rip + type_bool]  # bool tag for the both-bool test
    cmp [rbx + 8], rcx  # left a bool?
    jne .Lxor_new  # no: plain int result below
    cmp [r12 + 8], rcx  # right a bool too?
    jne .Lxor_new  # no: plain int result below
    test rax, rax  # both bools: which singleton?
    jz .Lxor_false  # zero means False
    lea rdi, [rip + aython_true]  # rdi = immortal True singleton
    call aython_incref  # own it for the caller (rax = True)
    jmp .Lxor_join  # share the exit
.Lxor_false:  # both bools with a zero result
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own it for the caller (rax = False)
    jmp .Lxor_join  # share the exit
.Lxor_new:  # at least one side is an int: box the raw result
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
.Lxor_join:  # rax holds the owned bool/int result
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

# ---- slice shifts: int_shl, int_shr, int_invert -----------------------------
# CPython orders shifts between & and +/- (`1 | 2 << 3` is `1 | 16`), and
# `~x` is exactly `-x-1`. All three take int-like operands (bools count
# as 1/0, like every arithmetic helper) and always box a fresh int —
# even for two bools (`True << 1` is the int 2 in CPython, not True).
# A negative count aborts ValueError, like CPython. Counts past the i64
# range diverge on purpose: CPython would grow a bigint, while the MVP
# has none, so a nonzero left shift of 64+ aborts OverflowError (only
# `0 << big` stays 0) and a right shift of 63+ saturates to the sign
# (0 for non-negatives, -1 for negatives), which is what the infinite
# sign-extension converges to.
.p2align 4  # align function to 16 bytes
.globl int_shl  # make int_shl visible to linker
.type int_shl, @function  # declare int_shl as function
int_shl:  # entry, rdi rsi are borrowed operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    mov rcx, [r12 + 16]  # rcx gets raw shift count
    test rcx, rcx  # negative count?
    js abort_value  # yes: CPython raises ValueError here
    cmp rcx, 64  # count past the i64 range?
    jae .Lshl_big  # yes: only 0 << big stays 0, the rest overflow
    shl rax, cl  # rax = value << count (cl is the count: rcx < 64)
    mov rdx, rax  # rdx keeps the shifted value for the round-trip
    sar rdx, cl  # arithmetic back-shift must recover the input ...
    cmp rdx, [rbx + 16]  # ... else bits fell off the top: OverflowError
    jne abort_overflow  # lost bits mean the true product needs a bigint
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Lshl_big:  # count >= 64: CPython grows a bigint past this point
    test rax, rax  # 0 << big is still 0, like CPython?
    jnz abort_overflow  # nonzero: the true product needs a bigint
    xor edi, edi  # rdi = raw 0 for int_new
    call int_new  # box 0 as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int 0 in rax

.p2align 4  # align function to 16 bytes
.globl int_shr  # make int_shr visible to linker
.type int_shr, @function  # declare int_shr as function
int_shr:  # entry, rdi rsi are borrowed operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets left boxed value
    mov rcx, [r12 + 16]  # rcx gets raw shift count
    test rcx, rcx  # negative count?
    js abort_value  # yes: CPython raises ValueError here
    cmp rcx, 63  # count past the sign bit?
    jae .Lshr_big  # yes: saturate to the sign below
    sar rax, cl  # rax = arithmetic value >> count (cl is the count)
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Lshr_big:  # count >= 63: infinite sign-extension converges here
    sar rax, 63  # replicate the sign bit: -1 for negatives, 0 else
    mov rdi, rax  # rdi gets raw saturated result for int_new
    call int_new  # box result as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

.p2align 4  # align function to 16 bytes
.globl int_invert  # make int_invert visible to linker
.type int_invert, @function  # declare int_invert as function
int_invert:  # entry, rdi holds borrowed int pointer
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds operand
    push r12  # save r12, keeps stack aligned
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps borrowed operand object
    call check_intlike_rbx  # operand must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax gets boxed value
    not rax  # rax = ~value == -value-1, exact for every i64
    mov rdi, rax  # rdi gets raw result for int_new
    call int_new  # box result as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax

.p2align 4  # align function to 16 bytes
.globl int_mul  # make int_mul visible to linker
.type int_mul, @function  # declare int_mul as function
int_mul:  # entry, rdi rsi are borrowed ints
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    # Fast path first: both int-like goes straight to the multiply,
    # skipping the six sequence-tag compares below.
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lmul_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Lmul_seq  # left is neither: sequence/error path
.Lmul_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lmul_compute  # both int-like: multiply at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lmul_compute  # both int-like: multiply at once
.Lmul_seq:  # at least one side is not int-like: float, repeat, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lmul_float  # float on the left: promote below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Lmul_float  # float on the right: promote below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx
    je .Lmul_repeat_ab  # [x] * n repeats, like CPython
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx
    je .Lmul_trepeat_ab  # (x,) * n repeats, like CPython
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx
    je .Lmul_str_repeat_ab  # "x" * n repeats, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_list]  # list on the right?
    cmp rax, rcx
    je .Lmul_repeat_ba  # n * [x] repeats too
    lea rcx, [rip + type_tuple]  # tuple on the right?
    cmp rax, rcx
    je .Lmul_trepeat_ba  # n * (x,) repeats too
    lea rcx, [rip + type_str]  # str on the right?
    cmp rax, rcx
    je .Lmul_str_repeat_ba  # n * "x" repeats too
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
.Lmul_compute:  # both sides int-like (fast path or validated slow path)
    mov rax, [rbx + 16]  # rax gets left boxed value
    imul rax, [r12 + 16]  # signed multiply, sets overflow flag
    jo abort_overflow  # abort OverflowError on signed overflow
    mov rdi, rax  # rdi gets raw product for int_new
    call int_new  # box product as new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Lmul_repeat_ab:  # left is a list: repeat it by the right count
    mov rdi, rbx  # arg1 = list (borrowed; validated inside)
    mov rsi, r12  # arg2 = count object (borrowed; must be int-like)
    call list_repeat  # rax = new owned repeated list (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned list in rax
.Lmul_repeat_ba:  # right is a list: repeat it by the left count
    mov rdi, r12  # arg1 = list (borrowed; validated inside)
    mov rsi, rbx  # arg2 = count object (borrowed; must be int-like)
    call list_repeat  # rax = new owned repeated list (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned list in rax
.Lmul_trepeat_ab:  # left is a tuple: repeat it by the right count
    mov rdi, rbx  # arg1 = tuple (borrowed; validated inside)
    mov rsi, r12  # arg2 = count object (borrowed; must be int-like)
    call tuple_repeat  # rax = new owned repeated tuple (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned tuple in rax
.Lmul_trepeat_ba:  # right is a tuple: repeat it by the left count
    mov rdi, r12  # arg1 = tuple (borrowed; validated inside)
    mov rsi, rbx  # arg2 = count object (borrowed; must be int-like)
    call tuple_repeat  # rax = new owned repeated tuple (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned tuple in rax
.Lmul_str_repeat_ab:  # left is a str: repeat it by the right count
    mov rdi, rbx  # arg1 = str (borrowed; validated inside)
    mov rsi, r12  # arg2 = count object (borrowed; must be int-like)
    call str_repeat  # rax = new owned repeated str (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned str in rax
.Lmul_str_repeat_ba:  # right is a str: repeat it by the left count
    mov rdi, r12  # arg1 = str (borrowed; validated inside)
    mov rsi, rbx  # arg2 = count object (borrowed; must be int-like)
    call str_repeat  # rax = new owned repeated str (empty when count <= 0)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned str in rax
.Lmul_float:  # float promotion for *: delegate to the float op
    mov rdi, rbx  # arg1 = left (op borrows it)
    mov rsi, r12  # arg2 = right (op borrows it)
    call float_mul  # rax = new owned float (or aborts TypeError)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax
# ---- int_floordiv / int_mod (Python floor semantics) -------------------
# -7 // 2 is -4 in Python but -3 in C. After truncated idiv, when the
# remainder is nonzero and remainder/divisor disagree in sign, the
# truncated quotient is one too big: decrement it (floordiv), and the
# modulo follows as a - floor_div*b (takes the divisor's sign).
# Zero divisor aborts before touching idiv (which would trap as #DE).
# INT64_MIN // -1 would overflow: abort OverflowError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl int_floordiv  # export floordiv helper for generated code
.type int_floordiv, @function  # mark symbol as a function
int_floordiv:  # entry: rdi=dividend obj, rsi=divisor obj, both borrowed
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx holds borrowed dividend pointer
    mov r12, rsi  # r12 holds borrowed divisor pointer
    mov rax, [rbx + 8]  # rax = dividend tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare dividend tag against float
    je .Lfloordiv_float  # float dividend: promote below
    mov rax, [r12 + 8]  # rax = divisor tag at offset 8
    cmp rax, rcx  # compare divisor tag against float (rcx still holds float tag)
    je .Lfloordiv_float  # float divisor: promote below
    call check_intlike_rbx_r12  # both must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax loads dividend value at offset 16
    mov rcx, [r12 + 16]  # rcx loads divisor value at offset 16
    test rcx, rcx  # test divisor for zero
    jz abort_zero  # abort ZeroDivisionError before idiv would trap
    movabs rdx, 0x8000000000000000  # rdx holds INT64_MIN for overflow check
    cmp rax, rdx  # check whether dividend equals INT64_MIN
    jne floordiv_ok  # skip overflow test unless dividend is INT64_MIN
    cmp rcx, -1  # check whether divisor equals -1
    je abort_overflow  # INT64_MIN // -1 overflows, abort OverflowError
floordiv_ok:  # inputs validated, safe to divide
    mov rax, [rbx + 16]  # reload dividend value for idiv
    mov rcx, [r12 + 16]  # reload divisor value for idiv
    cqo  # sign-extend rax into rdx:rax for signed divide
    idiv rcx  # rax=C-truncated quotient, rdx=C remainder
    test rdx, rdx  # test whether remainder is zero
    jz floordiv_done  # exact division needs no floor fix-up
    mov r8, rdx  # r8 copies remainder for sign test
    xor r8, rcx  # xor sign bits of remainder and divisor
    jns floordiv_done  # same sign means C quotient already floors
    dec rax  # signs disagree, decrement quotient toward -inf
floordiv_done:  # rax holds Python-floored quotient
    mov rdi, rax  # rdi passes quotient value to boxing helper
    call int_new  # rax returns new owned int box
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned int pointer in rax
.Lfloordiv_float:  # float promotion for //: delegate to the float op
    mov rdi, rbx  # arg1 = dividend (op borrows it)
    mov rsi, r12  # arg2 = divisor (op borrows it)
    call float_floordiv  # rax = new owned float (or aborts ZeroDivisionError)
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned float pointer in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl int_mod  # export modulo helper for generated code
.type int_mod, @function  # mark symbol as a function
int_mod:  # entry: rdi=dividend obj, rsi=divisor obj, both borrowed
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx holds borrowed dividend pointer
    mov r12, rsi  # r12 holds borrowed divisor pointer
    mov rax, [rbx + 8]  # rax = dividend tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare dividend tag against float
    je .Lmod_float  # float dividend: promote below
    mov rax, [r12 + 8]  # rax = divisor tag at offset 8
    cmp rax, rcx  # compare divisor tag against float (rcx still holds float tag)
    je .Lmod_float  # float divisor: promote below
    call check_intlike_rbx_r12  # both must be int-like; bools count as 1/0
    mov rcx, [r12 + 16]  # rcx loads divisor value at offset 16
    test rcx, rcx  # test divisor for zero
    jz abort_zero  # abort ZeroDivisionError before idiv would trap
    mov rax, [rbx + 16]  # rax loads dividend value at offset 16
    cqo  # sign-extend rax into rdx:rax for signed divide
    idiv rcx  # rax=C quotient, rdx=C remainder, rcx=divisor kept
    test rdx, rdx  # test whether C remainder is zero
    jz mod_done_zero  # zero remainder means result is plain zero
    mov r8, rdx  # r8 copies remainder for sign test
    xor r8, rcx  # xor sign bits of remainder and divisor
    jns mod_have  # same sign means C remainder already has divisor sign
    add rdx, rcx  # signs disagree, shift remainder by one divisor
    jo abort_overflow  # adding divisor overflowed, abort OverflowError
mod_have:  # rdx holds Python modulo with divisor sign
    mov rdi, rdx  # rdi passes modulo value to boxing helper
    call int_new  # rax returns new owned int box
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned int pointer in rax
mod_done_zero:  # remainder was zero, result is zero
    xor edi, edi  # edi zeroes value argument for int_new
    call int_new  # rax returns new owned zero int box
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned int pointer in rax
.Lmod_float:  # float promotion for %: delegate to the float op
    mov rdi, rbx  # arg1 = dividend (op borrows it)
    mov rsi, r12  # arg2 = divisor (op borrows it)
    call float_mod  # rax = new owned float (or aborts ZeroDivisionError)
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned float pointer in rax

# ---- int_neg ------------------------------------------------------------
# Input: rdi = borrowed int. Output: rax = new owned negated int.
# -INT64_MIN does not fit: abort OverflowError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl int_neg  # export negation helper for generated code
.type int_neg, @function  # mark symbol as a function
int_neg:  # entry: rdi holds borrowed int pointer
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx holds borrowed input pointer
    mov rax, [rbx + 8]  # rax = input tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare input tag against float
    je .Lneg_float  # float input: negate the f64 payload below
    call check_intlike_rbx  # must be int-like; bools count as 1/0
    mov rax, [rbx + 16]  # rax loads int value at offset 16
    movabs rcx, 0x8000000000000000  # rcx holds INT64_MIN for overflow check
    cmp rax, rcx  # check whether value equals INT64_MIN
    je abort_overflow  # negating INT64_MIN overflows, abort OverflowError
    neg rax  # rax negates the value
    mov rdi, rax  # rdi passes negated value to boxing helper
    call int_new  # rax returns new owned int box
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned int pointer in rax
.Lneg_float:  # float negation: delegate to the float op
    mov rdi, rbx  # arg = input (op borrows it)
    call float_neg  # rax = new owned float (never aborts: negation is total)
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned float pointer in rax

# ---- int_pow (power with CPython kinds) ---------------------------------------
# `**` binds tighter than unary (`-2**2` is `-4`) and is right-associative
# (`2**3**2` is 512); both are settled in the parser, this helper only
# computes. Both int-like with a non-negative exponent: exponentiation by
# squaring with the overflow flag watched, so `2**63` aborts
# OverflowError instead of wrapping (`0**0` is 1, `INT64_MIN**1` is exact).
# A negative int exponent promotes to float (`2**-1` is 0.5, like CPython;
# `0**-1` aborts ZeroDivisionError first, like CPython). Any float side
# converts (rounding like CPython's float(int)) and uses libc pow: a zero
# base with a negative exponent aborts ZeroDivisionError (libc would
# return inf); a finite negative base with a finite fractional exponent
# aborts ValueError (CPython yields a complex there, which has no box
# here — math.pow raises ValueError on the same shape); an infinite
# result from finite inputs aborts OverflowError (`10.0**400`, like
# CPython), while infinities from infinite inputs (`2.0**inf`,
# `(-inf)**2`) pass through. Any other mix (lists, strs, None) aborts
# TypeError, like CPython (`[1]**2` is a TypeError, not a repeat).
.p2align 4  # align function to 16 bytes
.globl int_pow  # make int_pow visible to linker
.type int_pow, @function  # declare int_pow as a function
int_pow:  # entry, rdi rsi are borrowed numerics
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, holds the squaring result below
    push r14  # save r14, holds the squaring base below
    push r15  # save r15, holds the squaring exponent below
    sub rsp, 8  # align for libc pow below (libm uses aligned SSE moves;
                # 6 pushes leave rsp % 16 == 8, and every call in this
                # frame — pow, float_new, int_new — needs rsp % 16 == 0)
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    # Fast path first: both int-like goes straight to the squaring loop,
    # skipping the float-tag compares below.
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lpow_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Lpow_float  # left is neither: float promotion or TypeError
.Lpow_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lpow_ints  # both int-like: square below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lpow_ints  # both int-like: square below
.Lpow_float:  # a float is involved (or a non-numeric: aborts TypeError)
    call num_arith_setup  # xmm0/xmm1 = base/exp as f64 (or aborts TypeError)
    jmp .Lpow_zero_check  # base/exp are doubles now: check the zero rule
.Lpow_ints:  # both sides int-like (fast path or validated slow path)
    mov r14, [rbx + 16]  # r14 = base payload (signed)
    mov r15, [r12 + 16]  # r15 = exponent payload (signed)
    test r15, r15  # negative exponent?
    js .Lpow_neg_exp  # yes: float promotion below (2**-1 is 0.5)
    mov r13, 1  # r13 = result, the empty product (0**0 lands here as 1)
    test r15, r15  # zero exponent?
    jz .Lpow_int_done  # yes: result 1, no multiplies at all
.Lpow_loop:  # exponentiation by squaring: result *= b when e is odd,
    # then b *= b and e >>= 1 until e reaches zero (at most 63 passes)
    test r15b, 1  # exponent odd?
    jz .Lpow_even  # no: skip the result multiply
    mov rax, r13  # rax = result so far
    imul rax, r14  # result *= base, watching the overflow flag
    jo abort_overflow  # signed overflow aborts, like CPython's bigint refusal
    mov r13, rax  # keep the widened result
.Lpow_even:  # halve the exponent; square the base only while more remains
    shr r15, 1  # e >>= 1 (non-negative throughout: tested above)
    jz .Lpow_int_done  # e reached zero: result is final, skip the square
    mov rax, r14  # rax = base
    imul rax, rax  # base *= base, watching the overflow flag
    jo abort_overflow  # base overflow aborts even when the result is done
    mov r14, rax  # keep the squared base
    jmp .Lpow_loop  # next bit
.Lpow_int_done:  # r13 holds the exact power
    mov rdi, r13  # rdi gets raw power for int_new
    call int_new  # box power as new owned int
    add rsp, 8  # drop the pow-alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned int in rax
.Lpow_neg_exp:  # negative int exponent: promote to float, like CPython
    test r14, r14  # zero base (0 and False both carry payload 0)?
    jz abort_zero  # yes: ZeroDivisionError, like CPython
    cvtsi2sd xmm0, r14  # base as f64 (rounds like CPython's float(int))
    cvtsi2sd xmm1, r15  # exponent as f64 (exact: |e| fits the mantissa)
    # Fall through to the negative-base rule (base is nonzero, so the
    # zero check below passes through to the same rule).
.Lpow_zero_check:  # xmm0/xmm1 = base/exp as f64: zero base, negative exp?
    xorpd xmm2, xmm2  # xmm2 = +0.0 (-0.0 compares equal, which is wanted)
    ucomisd xmm0, xmm2  # base == 0?
    jp .Lpow_call  # NaN base: libc pow decides (nan**0 is 1.0, like CPython)
    jne .Lpow_negbase  # nonzero base: check the negative-base rule below
    ucomisd xmm1, xmm2  # zero base: exponent < 0?
    jb abort_zero  # yes: ZeroDivisionError, like CPython (NaN skips: unordered)
    jmp .Lpow_call  # 0**non-negative (0**0 is 1.0): libc pow matches CPython
.Lpow_negbase:  # nonzero base: finite negative + finite fractional exp?
    xorpd xmm2, xmm2  # xmm2 = +0.0 again
    ucomisd xmm0, xmm2  # base < 0?
    jae .Lpow_call  # no (or NaN): libc pow matches CPython
    movq rax, xmm0  # rax = base bits for the finiteness test
    movabs rcx, 0x7ff0000000000000  # exponent-all-ones mask
    and rax, rcx  # isolate the base exponent
    cmp rax, rcx  # base infinite (-inf)?
    je .Lpow_call  # yes: libc pow matches ((-inf)**2.5 is inf, like CPython)
    movq rax, xmm1  # rax = exponent bits
    and rax, rcx  # isolate the exponent's own exponent
    cmp rax, rcx  # exponent infinite or NaN?
    je .Lpow_call  # yes: libc pow matches ((-1.0)**inf is 1.0, like CPython)
    movq rax, xmm1  # rax = exponent bits again
    movabs rcx, 0x7fffffffffffffff  # sign-clear mask for the magnitude test
    and rax, rcx  # rax = |exp| bits
    movabs rcx, 0x4330000000000000  # 2**52 boundary: every double past it is integral
    cmp rax, rcx  # |exp| >= 2**52?
    jae .Lpow_call  # yes: integral, libc pow matches (overflow checked after)
    cvttsd2si rax, xmm1  # rax = truncated exponent (fits: |exp| < 2**52)
    cvtsi2sd xmm2, rax  # xmm2 = truncation as f64
    ucomisd xmm2, xmm1  # truncation == exponent?
    je .Lpow_call  # yes: integral, libc pow matches ((-8.0)**2.0 is 64.0)
    jmp abort_value  # fractional: CPython yields complex (no box), mirror math.pow
.Lpow_call:  # xmm0 = base, xmm1 = exp: libc pow, then the overflow rule
    movq r13, xmm0  # r13 keeps base bits (pow may clobber all xmm regs)
    movq r14, xmm1  # r14 keeps exp bits (same reason)
    call pow  # xmm0 = libc result (rbx/r12-r15 survive: callee-saved)
    movq rax, xmm0  # rax = result bits
    mov rcx, rax  # rcx = copy for the infinity test
    movabs rdx, 0x7fffffffffffffff  # sign-clear mask
    and rcx, rdx  # rcx = |result| bits
    movabs rdx, 0x7ff0000000000000  # +inf bits (exponent ones, zero mantissa)
    cmp rcx, rdx  # infinite result (NaN carries mantissa bits: skips)?
    jne .Lpow_box  # no: finite or NaN, box it
    movabs rdx, 0x7ff0000000000000  # exponent-all-ones mask again
    mov rax, r13  # rax = base bits
    and rax, rdx  # isolate the base exponent
    cmp rax, rdx  # base infinite or NaN?
    je .Lpow_box  # yes: pass through ((-inf)**2 is inf, like CPython)
    mov rax, r14  # rax = exp bits
    and rax, rdx  # isolate the exponent's own exponent
    cmp rax, rdx  # exp infinite or NaN?
    je .Lpow_box  # yes: pass through (2.0**inf is inf, like CPython)
    jmp abort_overflow  # finite inputs, infinite result: OverflowError (10.0**400)
.Lpow_box:  # xmm0 holds the decided result
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    add rsp, 8  # drop the pow-alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax
# A str is a 32-byte header (refcnt/type/len/data-ptr) plus an exact-size
# byte buffer. ASCII-only by frontend validation, so byte length equals
# character length and indexing needs no decoding. Buffers leak by design
# (same rule as list item buffers); 32-byte headers recycle through
# free_str_hdr.
.globl str_new  # export for generated code
.type str_new, @function  # mark symbol as a function
str_new:  # rdi = byte pointer (borrowed), rsi = byte length -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps source byte pointer
    mov r12, rsi  # r12 keeps byte length
    mov rdi, r12  # arg = exact buffer bytes (0 for the empty string)
    call alloc_raw  # rax = fresh byte buffer (or aborts MemoryError)
    mov r13, rax  # r13 keeps new buffer
    mov rsi, rbx  # rsi = copy source
    mov rdi, r13  # rdi = copy destination
    mov rcx, r12  # rcx = byte count (0 copies nothing, NULL-safe)
    cld  # copy moves forward
    rep movsb  # copy the literal bytes into the new buffer
    mov rdi, r13  # arg1 = filled buffer (adopted below)
    mov rsi, r12  # arg2 = length
    call str_from_buf  # rax = new owned str wrapping the buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

str_from_buf:  # rdi = filled byte buffer (adopted), rsi = length -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov r12, rdi  # r12 keeps adopted buffer (no copy, no free)
    mov r13, rsi  # r13 keeps length
    mov rax, [rip + free_str_hdr]  # rax = recycled 32-byte header, if any
    test rax, rax  # check whether the free list has one
    jz str_from_buf_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_str_hdr], rcx  # pop used header off the free list
    jmp str_from_buf_fill  # skip bump path, fill the recycled header
str_from_buf_bump:  # no recycled header, allocate a fresh 32-byte header
    mov rdi, 32  # arg = header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
str_from_buf_fill:  # fill reused or fresh header around the buffer
    mov qword ptr [rax], 1  # refcnt = 1: caller owns the new str
    lea rcx, [rip + type_str]  # str tag
    mov [rax + 8], rcx  # store type pointer at offset 8
    mov [rax + 16], r13  # store length at offset 16
    mov [rax + 24], r12  # store data pointer at offset 24
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.globl str_concat  # export for generated code
.type str_concat, @function  # mark symbol as a function
str_concat:  # rdi/rsi = borrowed strs -> new owned concatenation
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left str
    mov r12, rsi  # r12 keeps borrowed right str
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    cmp rax, rcx  # compare left tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    mov r13, [rbx + 16]  # r13 = left length
    add r13, [r12 + 16]  # r13 = total length
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    test r13, r13  # empty + empty needs no buffer math
    jz str_concat_empty  # canonical empty str keeps later appends valid
    mov rax, r13  # rax = total for byte math (bytes == length, ASCII)
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r14, rax  # r14 keeps new buffer base
    mov rsi, [rbx + 24]  # rsi = left data source
    mov rdi, r14  # rdi = new buffer destination
    mov rcx, [rbx + 16]  # rcx = left length (reload: each rep consumes it)
    cld  # copy moves forward
    rep movsb  # copy left bytes into the new buffer
    mov rsi, [r12 + 24]  # rsi = right data source
    mov rcx, [rbx + 16]  # rcx = left length again for the offset
    lea rdi, [r14 + rcx]  # rdi = destination after the left run
    mov rcx, [r12 + 16]  # rcx = right length
    rep movsb  # copy right bytes after the left run
    mov rdi, r14  # arg1 = filled buffer (adopted below)
    mov rsi, r13  # arg2 = total length
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_concat_ret  # header in rax, skip the empty path
str_concat_empty:  # both sides empty: canonical empty string
    xor edi, edi  # arg1 = NULL data pointer (unused at length 0)
    xor esi, esi  # arg2 = length 0
    call str_new  # rax = new owned empty str
str_concat_ret:  # rax holds the new owned str either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.globl str_repeat  # export for generated code
.type str_repeat, @function  # mark symbol as a function
str_repeat:  # rdi = borrowed str, rsi = borrowed count object -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed str
    mov rax, [rbx + 8]  # rax = str tag check at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    mov rax, [rsi + 8]  # rax = count tag at offset 8
    lea rcx, [rip + type_int]  # int counts pass
    cmp rax, rcx  # compare count tag against int
    je str_repeat_have  # plain int count, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare count tag against bool
    jne abort_type  # "x" * None is a TypeError in CPython too
str_repeat_have:  # count is int-like
    mov r12, [rsi + 16]  # r12 = raw count value
    test r12, r12  # non-positive counts repeat to nothing
    jle str_repeat_empty  # zero or negative: fresh empty str
    mov rax, [rbx + 16]  # rax = source length
    imul rax, r12  # total = len * count
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    test rax, rax  # empty source repeats to nothing
    jz str_repeat_empty  # canonical empty str, no buffer math
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r13, rax  # r13 keeps new buffer base
    xor r14d, r14d  # r14d zeroes copy index c
    jmp str_repeat_outer_test  # enter the copy nest
str_repeat_outer:  # one full source pass per trip
    xor r15d, r15d  # r15d zeroes byte index i
    jmp str_repeat_inner_test  # enter the byte loop
str_repeat_inner:  # copy source byte i into the next slot
    mov rax, [rbx + 24]  # rax reloads source data (stable, kept simple)
    mov al, [rax + r15]  # al loads source byte i
    mov rcx, [rbx + 16]  # rcx reloads source length (stable, kept simple)
    imul rcx, r14  # rcx = c * len: start of this pass in the buffer
    add rcx, r15  # rcx = buffer slot for (c, i)
    mov [r13 + rcx], al  # store byte into destination
    inc r15  # advance byte index
str_repeat_inner_test:  # loop while i < source length
    cmp r15, [rbx + 16]  # compare byte index against length
    jl str_repeat_inner  # copy the next byte of this pass
    inc r14  # advance copy index
str_repeat_outer_test:  # loop while c < count
    cmp r14, r12  # compare copy index against count
    jl str_repeat_outer  # run the next full pass
    mov rdi, r13  # arg1 = filled buffer (adopted below)
    mov rax, [rbx + 16]  # rax reloads source length
    imul rax, r12  # rax recomputes total = len * count
    mov rsi, rax  # arg2 = total length
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_repeat_ret  # header in rax, skip the empty path
str_repeat_empty:  # zero/negative count or empty source: canonical empty
    xor edi, edi  # arg1 = NULL data pointer (unused at length 0)
    xor esi, esi  # arg2 = length 0
    call str_new  # rax = new owned empty str
str_repeat_ret:  # rax holds the new owned str either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.globl str_substr  # export for generated code
.type str_substr, @function  # mark symbol as a function
str_substr:  # rdi = borrowed str, rsi/rdx = lo/hi ints (borrowed) -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed str
    mov r12, rsi  # r12 keeps borrowed lo bound
    mov r13, rdx  # r13 keeps borrowed hi bound
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = str tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = lo tag at offset 8
    cmp rax, rcx  # compare lo tag against int
    je str_substr_lo_ok_tag  # plain int bound, read its value below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_substr_lo_ok_tag:  # lo is int-like
    mov rax, [r13 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je str_substr_bounds_ok  # plain int bound, read values below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_substr_bounds_ok:  # both bounds are int-like
    mov r14, [r12 + 16]  # r14 = raw lo value
    mov r15, [r13 + 16]  # r15 = raw hi value
    mov rax, [rbx + 16]  # rax = string length for clamping
    test r14, r14  # negative lo counts from the end, like CPython
    jns str_substr_lo_ok  # non-negative lo needs no shift
    add r14, rax  # lo += len
str_substr_lo_ok:  # r14 = shifted lo, possibly still negative
    test r15, r15  # negative hi counts from the end, like CPython
    jns str_substr_hi_ok  # non-negative hi needs no shift
    add r15, rax  # hi += len
str_substr_hi_ok:  # r14/r15 = shifted bounds, now clamp into [0, len]
    test r14, r14  # lo below zero?
    jns str_substr_lo_clamped  # non-negative lo is already in range
    xor r14d, r14d  # lo clamps to 0
str_substr_lo_clamped:  # lo in [0, ...], now cap it at len
    cmp r14, rax  # compare lo against length
    cmova r14, rax  # lo above len clamps to len
    test r15, r15  # hi below zero?
    jns str_substr_hi_clamped  # non-negative hi is already in range
    xor r15d, r15d  # hi clamps to 0
str_substr_hi_clamped:  # hi in [0, ...], now cap it at len
    cmp r15, rax  # compare hi against length
    cmova r15, rax  # hi above len clamps to len
    cmp r14, r15  # empty when lo >= hi, like CPython
    jae str_substr_empty  # inverted bounds give ""
    mov rdx, r15  # rdx = hi for the length math
    sub rdx, r14  # rdx = out length (hi - lo)
    mov rdi, rdx  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov rcx, [rbx + 24]  # rcx = source data pointer
    add rcx, r14  # rcx = first copied byte (data + lo)
    mov rsi, rcx  # rsi = copy source
    mov rdi, rax  # rdi = copy destination
    mov rcx, rdx  # rcx = byte count
    cld  # copy moves forward
    rep movsb  # copy the clamped range into the new buffer
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, rdx  # arg2 = out length
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_substr_ret  # header in rax, skip the empty path
str_substr_empty:  # empty or inverted range: canonical empty string
    xor edi, edi  # arg1 = NULL data pointer (unused at length 0)
    xor esi, esi  # arg2 = length 0
    call str_new  # rax = new owned empty str
str_substr_ret:  # rax holds the new owned str either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.globl str_index  # export for generated code
.type str_index, @function  # mark symbol as a function
str_index:  # rdi = borrowed str, rsi = borrowed int -> new owned 1-char str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed str
    mov r12, rsi  # r12 keeps borrowed index object
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = str tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je str_index_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int indices are a TypeError, like CPython
str_index_have:  # index is int-like
    mov rax, [r12 + 16]  # rax = raw index value
    test rax, rax  # negative counts from the end, like CPython
    jns str_index_bound  # non-negative needs no shift
    add rax, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError
str_index_bound:  # rax = adjusted index
    cmp rax, [rbx + 16]  # compare index against length
    jae abort_index  # past-the-end is an IndexError
    mov r13, rax  # r13 keeps validated index across the call
    mov rdi, 1  # arg = exactly one byte for the single char
    call alloc_raw  # rax = fresh 1-byte buffer (or aborts MemoryError)
    mov r14, rax  # r14 keeps the byte buffer
    mov rax, [rbx + 24]  # rax = string data pointer
    mov dl, [rax + r13]  # dl loads the indexed byte
    mov [r14], dl  # store the single byte into the new buffer
    mov rdi, r14  # arg1 = filled buffer (adopted below)
    mov esi, 1  # arg2 = length 1
    call str_from_buf  # rax = new owned 1-char str
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- truthiness (shared): al = 0/1 --------------------------------------
# Input rdi = object. Output al = truth value. Clobbers rcx/rdx/xmm0/xmm1.
# None, False, 0 and empty lists/strings/dicts/ranges are false; everything else is true.
truthiness:  # entry: rdi holds borrowed object, returns 0/1 in al
    lea rcx, [rip + aython_none]  # rcx points at immortal None singleton
    cmp rdi, rcx  # check pointer identity against None
    je truth_false  # None is always false
    lea rcx, [rip + aython_false]  # rcx points at immortal False singleton
    cmp rdi, rcx  # check pointer identity against False
    je truth_false  # False is always false
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rdi, rcx  # check pointer identity against True
    je truth_true  # True is always true
    mov rcx, [rdi + 8]  # rcx loads object type pointer at offset 8
    lea rdx, [rip + type_int]  # rdx points at int type marker
    cmp rcx, rdx  # check whether object is an int
    je truth_int  # ints test their numeric value
    lea rdx, [rip + type_list]  # rdx points at list type marker
    cmp rcx, rdx  # check whether object is a list
    je truth_list  # lists test their length
    lea rdx, [rip + type_tuple]  # rdx points at tuple type marker
    cmp rcx, rdx  # check whether object is a tuple
    je truth_list  # tuples test their length too (len lives at +16)
    lea rdx, [rip + type_str]  # rdx points at str type marker
    cmp rcx, rdx  # check whether object is a str
    je truth_list  # strings test their length too (len lives at +16)
    lea rdx, [rip + type_dict]  # rdx points at dict type marker
    cmp rcx, rdx  # check whether object is a dict
    je truth_list  # dicts test their length too (len lives at +16)
    lea rdx, [rip + type_set]  # rdx points at set type marker
    cmp rcx, rdx  # check whether object is a set
    je truth_list  # sets test their used count too (used lives at +16)
    lea rdx, [rip + type_range]  # rdx points at range type marker
    cmp rcx, rdx  # check whether object is a range
    je truth_list  # ranges test their length too (len lives at +16)
    lea rdx, [rip + type_float]  # rdx points at float type marker
    cmp rcx, rdx  # check whether object is a float
    je truth_float  # floats test their f64 payload against zero
    jmp abort_type  # other types cannot be tested, abort TypeError
truth_int:  # rdi points at an int box
    cmp qword ptr [rdi + 16], 0  # compare int value at offset 16 to zero
    je truth_false  # zero int is false
    jmp truth_true  # nonzero int is true
truth_list:  # rdi points at a list/str/dict/range box: len at offset 16
    cmp qword ptr [rdi + 16], 0  # compare length at offset 16 to zero
    je truth_false  # empty container is false
truth_true:  # shared true exit for True/nonzero/nonempty
    mov al, 1  # al returns truth value 1
    ret  # return to caller, rcx/rdx clobbered
truth_false:  # shared false exit for None/False/zero/empty
    xor al, al  # al returns truth value 0
    ret  # return to caller, rcx/rdx clobbered
truth_float:  # rdi points at a float box: +/-0.0 is false, nan is true
    movq xmm0, qword ptr [rdi + 16]  # xmm0 = f64 payload bits
    xorpd xmm1, xmm1  # xmm1 = +0.0 for the comparison
    ucomisd xmm0, xmm1  # ordered compare against zero (xmm0/xmm1 clobbered too)
    jp truth_true  # unordered means nan, which is truthy like CPython
    je truth_false  # +/-0.0 compares equal to zero: falsy
    jmp truth_true  # nonzero magnitude is truthy

# ---- aython_not -----------------------------------------------------------
# Input: rdi = borrowed object. Output: rax = new owned immortal bool.
.p2align 4  # align code to 16 bytes for fast fetch
.globl aython_not  # export not helper for generated code
.type aython_not, @function  # mark symbol as a function
aython_not:  # entry: rdi holds borrowed operand
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed operand across call
    call truthiness  # al holds truth value of operand
    test al, al  # test truth value
    jnz not_is_false  # truthy input means not returns False
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp not_done  # skip False path
not_is_false:  # operand was truthy
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
not_done:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

# ---- numeric value (shared): rax = i64 -------------------------------------
# Accepts int boxes and the True/False singletons (True == 1). Anything
# else aborts TypeError. Used by ordering comparisons only.
numeric_value:  # entry: rdi holds borrowed int or bool, returns i64 in rax
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rdi, rcx  # check pointer identity against True
    je numeric_one  # True behaves as value 1
    lea rcx, [rip + aython_false]  # rcx points at immortal False singleton
    cmp rdi, rcx  # check pointer identity against False
    je numeric_zero  # False behaves as value 0
    mov rcx, [rdi + 8]  # rcx loads object type pointer at offset 8
    lea rdx, [rip + type_int]  # rdx points at int type marker
    cmp rcx, rdx  # check whether object is an int
    jne abort_type  # strict ordering aborts on non-numeric types
    mov rax, [rdi + 16]  # rax loads int value at offset 16
    ret  # return numeric value in rax
numeric_one:  # input was True singleton
    mov rax, 1  # rax returns value 1 for True
    ret  # return to caller
numeric_zero:  # input was False singleton
    xor eax, eax  # eax zeroes full rax for value 0
    ret  # return to caller

# ---- ordering comparisons: obj_lt/le/gt/ge ---------------------------------
# Borrow both, return new owned immortal bool. Ints and bools compare by
# value; anything else aborts TypeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_lt  # export less-than helper
.type obj_lt, @function  # mark symbol as a function
obj_lt:  # entry: rdi/rsi hold borrowed left/right operands
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left pointer across calls
    mov r12, rsi  # r12 keeps borrowed right pointer across calls
    # Fast path first: both int-like compares by payload, skipping the
    # sequence dispatch and both numeric_value calls (loop tests live here).
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Llt_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Llt_seqtag  # left is neither: sequence/error path
.Llt_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Llt_compute  # both int-like: compare at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Llt_compute  # both int-like: compare at once
.Llt_seqtag:  # at least one side is not int-like: float, sequence, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Llt_float  # float on the left: exact numeric compare below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Llt_float  # float on the right: exact numeric compare below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare left tag against list
    je obj_lt_seq  # lists order lexicographically below
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare left tag against tuple
    je obj_lt_seq  # tuples share the sequence path below
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare left tag against str
    je obj_lt_str  # strings order lexicographically by bytes below
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    je obj_lt_set  # sets order by subset relation below
    jmp obj_lt_numeric  # neither: numeric path below (dicts abort TypeError there)
obj_lt_seq:  # left is a list or tuple: both sides must share the tag
    mov rax, [rbx + 8]  # rax reloads left tag (no calls ran yet)
    mov rcx, [r12 + 8]  # rcx = right tag at offset 8
    cmp rax, rcx  # same sequence kind?
    jne abort_type  # list vs tuple is unorderable in CPython too
    mov rdi, rbx  # arg1 = borrowed left sequence
    mov rsi, r12  # arg2 = borrowed right sequence
    call seq_compare  # rax = -1/0/+1 with CPython lexicographic order
    cmp rax, 0  # test the sign of the comparison
    jl cmp_return_true  # negative means left is less
    jmp cmp_return_false  # zero or positive means not less
obj_lt_str:  # left is a str: both sides must be strs, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # str vs non-str is a TypeError in CPython too
    mov rdi, rbx  # arg1 = borrowed left str
    mov rsi, r12  # arg2 = borrowed right str
    call str_compare  # rax = -1/0/+1 with memcmp-style byte order
    cmp rax, 0  # test the sign of the comparison
    jl cmp_return_true  # negative means left sorts before right
    jmp cmp_return_false  # zero or positive means not less
obj_lt_numeric:  # int/bool operands: compare by numeric value
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across the second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jl cmp_return_true  # jump if left is less than right
    jmp cmp_return_false  # otherwise result is False
.Llt_compute:  # both sides int-like (fast path): payloads compare directly
    mov rax, [rbx + 16]  # rax = left payload (bool payloads are 0/1, like numeric_value)
    cmp rax, [r12 + 16]  # compare against right payload
    jl cmp_return_true  # less means True
    jmp cmp_return_false  # otherwise False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_le  # export less-or-equal helper
.type obj_le, @function  # mark symbol as a function
obj_le:  # entry: rdi/rsi hold borrowed left/right operands
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left pointer across calls
    mov r12, rsi  # r12 keeps borrowed right pointer across calls
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lle_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Lle_seqtag  # left is neither: sequence/error path
.Lle_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lle_compute  # both int-like: compare at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lle_compute  # both int-like: compare at once
.Lle_seqtag:  # at least one side is not int-like: float, sequence, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lle_float  # float on the left: exact numeric compare below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Lle_float  # float on the right: exact numeric compare below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_le_seq  # lists order lexicographically below
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_le_seq  # tuples share the sequence path below
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_le_str  # strings order lexicographically by bytes below
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    je obj_le_set  # sets order by subset relation below
    jmp obj_le_numeric  # neither: numeric path below (dicts abort TypeError there)
obj_le_seq:  # left is a list or tuple: both sides must share the tag
    mov rax, [rbx + 8]  # rax reloads left tag (no calls ran yet)
    mov rcx, [r12 + 8]  # rcx = right tag at offset 8
    cmp rax, rcx  # same sequence kind?
    jne abort_type  # list vs tuple is unorderable in CPython too
    mov rdi, rbx  # arg1 = borrowed left sequence
    mov rsi, r12  # arg2 = borrowed right sequence
    call seq_compare  # rax = -1/0/+1 with CPython lexicographic order
    cmp rax, 0  # test the sign of the comparison
    jle cmp_return_true  # non-positive means left is less or equal
    jmp cmp_return_false  # positive means not less-or-equal
obj_le_str:  # left is a str: both sides must be strs, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # str vs non-str is a TypeError in CPython too
    mov rdi, rbx  # arg1 = borrowed left str
    mov rsi, r12  # arg2 = borrowed right str
    call str_compare  # rax = -1/0/+1 with memcmp-style byte order
    cmp rax, 0  # test the sign of the comparison
    jle cmp_return_true  # non-positive means left sorts before or equal
    jmp cmp_return_false  # positive means not less-or-equal
obj_le_numeric:  # int/bool operands: compare by numeric value
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across the second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jle cmp_return_true  # jump if left is less than or equal
.Lle_compute:  # both sides int-like (fast path): payloads compare directly
    mov rax, [rbx + 16]  # rax = left payload (bool payloads are 0/1)
    cmp rax, [r12 + 16]  # compare against right payload
    jle cmp_return_true  # condition holds means True
    jmp cmp_return_false  # otherwise False
    jmp cmp_return_false  # otherwise result is False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_gt  # export greater-than helper
.type obj_gt, @function  # mark symbol as a function
obj_gt:  # entry: rdi/rsi hold borrowed left/right operands
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left pointer across calls
    mov r12, rsi  # r12 keeps borrowed right pointer across calls
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lgt_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Lgt_seqtag  # left is neither: sequence/error path
.Lgt_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lgt_compute  # both int-like: compare at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lgt_compute  # both int-like: compare at once
.Lgt_seqtag:  # at least one side is not int-like: float, sequence, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lgt_float  # float on the left: exact numeric compare below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Lgt_float  # float on the right: exact numeric compare below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_gt_seq  # lists order lexicographically below
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_gt_seq  # tuples share the sequence path below
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_gt_str  # strings order lexicographically by bytes below
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    je obj_gt_set  # sets order by subset relation below
    jmp obj_gt_numeric  # neither: numeric path below (dicts abort TypeError there)
obj_gt_seq:  # left is a list or tuple: both sides must share the tag
    mov rax, [rbx + 8]  # rax reloads left tag (no calls ran yet)
    mov rcx, [r12 + 8]  # rcx = right tag at offset 8
    cmp rax, rcx  # same sequence kind?
    jne abort_type  # list vs tuple is unorderable in CPython too
    mov rdi, rbx  # arg1 = borrowed left sequence
    mov rsi, r12  # arg2 = borrowed right sequence
    call seq_compare  # rax = -1/0/+1 with CPython lexicographic order
    cmp rax, 0  # test the sign of the comparison
    jg cmp_return_true  # positive means left is greater
    jmp cmp_return_false  # zero or negative means not greater
obj_gt_str:  # left is a str: both sides must be strs, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # str vs non-str is a TypeError in CPython too
    mov rdi, rbx  # arg1 = borrowed left str
    mov rsi, r12  # arg2 = borrowed right str
    call str_compare  # rax = -1/0/+1 with memcmp-style byte order
    cmp rax, 0  # test the sign of the comparison
    jg cmp_return_true  # positive means left sorts after right
    jmp cmp_return_false  # zero or negative means not greater
obj_gt_numeric:  # int/bool operands: compare by numeric value
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across the second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jg cmp_return_true  # jump if left is greater than right
.Lgt_compute:  # both sides int-like (fast path): payloads compare directly
    mov rax, [rbx + 16]  # rax = left payload (bool payloads are 0/1)
    cmp rax, [r12 + 16]  # compare against right payload
    jg cmp_return_true  # condition holds means True
    jmp cmp_return_false  # otherwise False
    jmp cmp_return_false  # otherwise result is False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_ge  # export greater-or-equal helper
.type obj_ge, @function  # mark symbol as a function
obj_ge:  # entry: rdi/rsi hold borrowed left/right operands
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left pointer across calls
    mov r12, rsi  # r12 keeps borrowed right pointer across calls
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lge_lint  # left is an int, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    jne .Lge_seqtag  # left is neither: sequence/error path
.Lge_lint:  # left int-like; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lge_compute  # both int-like: compare at once
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lge_compute  # both int-like: compare at once
.Lge_seqtag:  # at least one side is not int-like: float, sequence, or TypeError
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lge_float  # float on the left: exact numeric compare below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Lge_float  # float on the right: exact numeric compare below
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_ge_seq  # lists order lexicographically below
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_ge_seq  # tuples share the sequence path below
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_ge_str  # strings order lexicographically by bytes below
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare left tag against set
    je obj_ge_set  # sets order by subset relation below
    jmp obj_ge_numeric  # neither: numeric path below (dicts abort TypeError there)
obj_ge_seq:  # left is a list or tuple: both sides must share the tag
    mov rax, [rbx + 8]  # rax reloads left tag (no calls ran yet)
    mov rcx, [r12 + 8]  # rcx = right tag at offset 8
    cmp rax, rcx  # same sequence kind?
    jne abort_type  # list vs tuple is unorderable in CPython too
    mov rdi, rbx  # arg1 = borrowed left sequence
    mov rsi, r12  # arg2 = borrowed right sequence
    call seq_compare  # rax = -1/0/+1 with CPython lexicographic order
    cmp rax, 0  # test the sign of the comparison
    jge cmp_return_true  # non-negative means left is greater or equal
    jmp cmp_return_false  # negative means not greater-or-equal
obj_ge_str:  # left is a str: both sides must be strs, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare right tag against str
    jne abort_type  # str vs non-str is a TypeError in CPython too
    mov rdi, rbx  # arg1 = borrowed left str
    mov rsi, r12  # arg2 = borrowed right str
    call str_compare  # rax = -1/0/+1 with memcmp-style byte order
    cmp rax, 0  # test the sign of the comparison
    jge cmp_return_true  # non-negative means left sorts after or equal
    jmp cmp_return_false  # negative means not greater-or-equal
obj_ge_numeric:  # int/bool operands: compare by numeric value
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across the second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jge cmp_return_true  # jump if left is greater than or equal
.Lge_compute:  # both sides int-like (fast path): payloads compare directly
    mov rax, [rbx + 16]  # rax = left payload (bool payloads are 0/1)
    cmp rax, [r12 + 16]  # compare against right payload
    jge cmp_return_true  # condition holds means True
    jmp cmp_return_false  # otherwise False
    jmp cmp_return_false  # otherwise result is False
# ---- float ordering blocks (one per comparison, shared bool epilogue) --------
# Each is reached when either operand is a float: both sides must be numeric
# (int/bool/float), then the exact comparison decides. NaN is unordered, so
# every ordering test is False there, like CPython.
.Llt_float:  # either side is a float: exact compare for <
    call cmp_float_operands  # rax = -1/0/+1, rdx = unordered (aborts TypeError)
    test rdx, rdx  # nan involved?
    jnz cmp_return_false  # unordered is False, like CPython
    cmp rax, 0  # test the sign of the exact comparison
    jl cmp_return_true  # negative means left is less
    jmp cmp_return_false  # zero or positive means not less
.Lle_float:  # either side is a float: exact compare for <=
    call cmp_float_operands  # rax = -1/0/+1, rdx = unordered (aborts TypeError)
    test rdx, rdx  # nan involved?
    jnz cmp_return_false  # unordered is False, like CPython
    cmp rax, 0  # test the sign of the exact comparison
    jle cmp_return_true  # non-positive means left is less or equal
    jmp cmp_return_false  # positive means not less-or-equal
.Lgt_float:  # either side is a float: exact compare for >
    call cmp_float_operands  # rax = -1/0/+1, rdx = unordered (aborts TypeError)
    test rdx, rdx  # nan involved?
    jnz cmp_return_false  # unordered is False, like CPython
    cmp rax, 0  # test the sign of the exact comparison
    jg cmp_return_true  # positive means left is greater
    jmp cmp_return_false  # zero or negative means not greater
.Lge_float:  # either side is a float: exact compare for >=
    call cmp_float_operands  # rax = -1/0/+1, rdx = unordered (aborts TypeError)
    test rdx, rdx  # nan involved?
    jnz cmp_return_false  # unordered is False, like CPython
    cmp rax, 0  # test the sign of the exact comparison
    jge cmp_return_true  # non-negative means left is greater or equal
    jmp cmp_return_false  # negative means not greater-or-equal
# ---- set ordering: subset tests, like CPython --------------------------------
# `<` is a proper subset, `<=` a subset, `>` a proper superset, `>=` a
# superset. The right side must be a set too, else TypeError like
# CPython; set-vs-nonset equality stays lenient (False) in obj_eq.
obj_lt_set:  # left is a set: proper-subset test, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # set < non-set is a TypeError in CPython too
    mov rax, [rbx + 16]  # rax = left used count
    cmp rax, [r12 + 16]  # compare against right used count
    jae cmp_return_false  # not strictly smaller: cannot be a proper subset
    mov rdi, rbx  # arg1 = borrowed left (candidate sub)
    mov rsi, r12  # arg2 = borrowed right (candidate super)
    call set_issubset  # rax = owned True/False
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the subset test passed
    mov rdi, rax  # release the subset bool either way
    jne obj_lt_set_false  # not a subset: answer False
    call aython_decref  # release owned True from the passing test
    jmp cmp_return_true  # proper subset: answer True
obj_lt_set_false:  # subset test failed: answer False
    call aython_decref  # release owned False from the failing test
    jmp cmp_return_false  # not a subset: answer False
obj_le_set:  # left is a set: subset test, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # set <= non-set is a TypeError in CPython too
    mov rdi, rbx  # arg1 = borrowed left (candidate sub)
    mov rsi, r12  # arg2 = borrowed right (candidate super)
    call set_issubset  # rax = owned True/False
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the subset test passed
    mov rdi, rax  # release the subset bool either way
    jne obj_le_set_false  # not a subset: answer False
    call aython_decref  # release owned True from the passing test
    jmp cmp_return_true  # subset: answer True
obj_le_set_false:  # subset test failed: answer False
    call aython_decref  # release owned False from the failing test
    jmp cmp_return_false  # not a subset: answer False
obj_gt_set:  # left is a set: proper-superset test, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # set > non-set is a TypeError in CPython too
    mov rax, [rbx + 16]  # rax = left used count
    cmp rax, [r12 + 16]  # compare against right used count
    jbe cmp_return_false  # not strictly larger: cannot be a proper superset
    mov rdi, r12  # arg1 = borrowed right (candidate sub)
    mov rsi, rbx  # arg2 = borrowed left (candidate super)
    call set_issubset  # rax = owned True/False
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the subset test passed
    mov rdi, rax  # release the subset bool either way
    jne obj_gt_set_false  # not a superset: answer False
    call aython_decref  # release owned True from the passing test
    jmp cmp_return_true  # proper superset: answer True
obj_gt_set_false:  # subset test failed: answer False
    call aython_decref  # release owned False from the failing test
    jmp cmp_return_false  # not a superset: answer False
obj_ge_set:  # left is a set: superset test, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # set >= non-set is a TypeError in CPython too
    mov rdi, r12  # arg1 = borrowed right (candidate sub)
    mov rsi, rbx  # arg2 = borrowed left (candidate super)
    call set_issubset  # rax = owned True/False
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the subset test passed
    mov rdi, rax  # release the subset bool either way
    jne obj_ge_set_false  # not a superset: answer False
    call aython_decref  # release owned True from the passing test
    jmp cmp_return_true  # superset: answer True
obj_ge_set_false:  # subset test failed: answer False
    call aython_decref  # release owned False from the failing test
    jmp cmp_return_false  # not a superset: answer False
cmp_return_true:  # comparison succeeded, return True
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp cmp_ret_common  # join common return path
cmp_return_false:  # comparison failed, return False
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
cmp_ret_common:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

# ---- ordering against a raw int: obj_lt/le/gt/ge_imm -------------------------
# Same result as the matching obj_* helper with a boxed int right side,
# minus the box: rsi carries the bound as a raw i64, so the caller skips
# both the int_new call and the right-operand decref. Borrow rdi and
# return the immortal bool directly (incref would be a no-op on it, so
# the owned/borrowed distinction collapses, like everywhere immortals
# cross the boundary). Ints and bools compare by payload (bool payloads
# are 0/1, like numeric_value); anything else aborts TypeError, exactly
# like obj_* with an int right side (sequences need a same-tag partner,
# strs/dicts/ranges fail numeric_value there). Leaf functions: no frame,
# no calls on the compare path, only caller-saved registers touched, so
# rsp stays aligned and rbx/rbp/r12-r15 survive untouched.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_lt_imm  # export less-than-against-int helper
.type obj_lt_imm, @function  # mark symbol as a function
obj_lt_imm:  # entry: rdi = borrowed object, rsi = raw i64 bound
    mov rax, [rdi + 8]  # rax = object tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare tag against int
    je .Lltimm_compute  # int payload compares directly below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare tag against bool
    jne .Lltimm_float  # float left: exactness lives in the generic path
.Lltimm_float:  # float left: box the bound, delegate to generic
    push rbp  # frame for the two calls below (3 pushes keep 16-alignment)
    mov rbp, rsp  # anchor the frame
    push rbx  # save borrowed-left holder
    push r12  # save bound holder
    mov rbx, rdi  # park borrowed left (no calls ran yet)
    mov rdi, rsi  # arg = raw bound
    call int_new  # rax = owned boxed bound
    mov r12, rax  # park owned bound across the compare
    mov rsi, rax  # arg2 = boxed bound (helper borrows it)
    mov rdi, rbx  # arg1 = borrowed left
    call obj_lt  # exact generic compare, owned immortal bool out
    mov rbx, rax  # park owned bool (decref below clobbers rax)
    mov rdi, r12  # arg = owned bound to release
    call aython_decref  # drop it (no-op on cached small ints)
    mov rax, rbx  # return the owned bool
    pop r12  # restore bound holder
    pop rbx  # restore left holder
    pop rbp  # restore caller frame
    ret  # return owned bool in rax
.Lltimm_compute:  # left int-like: payload against the raw bound
    cmp qword ptr [rdi + 16], rsi  # left payload vs bound
    jl .Limm_true  # less means True
    jmp .Limm_false  # otherwise False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_le_imm  # export less-or-equal-against-int helper
.type obj_le_imm, @function  # mark symbol as a function
obj_le_imm:  # entry: rdi = borrowed object, rsi = raw i64 bound
    mov rax, [rdi + 8]  # rax = object tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare tag against int
    je .Lleimm_compute  # int payload compares directly below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare tag against bool
    jne .Lleimm_float  # float left: exactness lives in the generic path
.Lleimm_float:  # float left: box the bound, delegate to generic
    push rbp  # frame for the two calls below (3 pushes keep 16-alignment)
    mov rbp, rsp  # anchor the frame
    push rbx  # save borrowed-left holder
    push r12  # save bound holder
    mov rbx, rdi  # park borrowed left (no calls ran yet)
    mov rdi, rsi  # arg = raw bound
    call int_new  # rax = owned boxed bound
    mov r12, rax  # park owned bound across the compare
    mov rsi, rax  # arg2 = boxed bound (helper borrows it)
    mov rdi, rbx  # arg1 = borrowed left
    call obj_le  # exact generic compare, owned immortal bool out
    mov rbx, rax  # park owned bool (decref below clobbers rax)
    mov rdi, r12  # arg = owned bound to release
    call aython_decref  # drop it (no-op on cached small ints)
    mov rax, rbx  # return the owned bool
    pop r12  # restore bound holder
    pop rbx  # restore left holder
    pop rbp  # restore caller frame
    ret  # return owned bool in rax
.Lleimm_compute:  # left int-like: payload against the raw bound
    cmp qword ptr [rdi + 16], rsi  # left payload vs bound
    jle .Limm_true  # less-or-equal means True
    jmp .Limm_false  # otherwise False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_gt_imm  # export greater-than-against-int helper
.type obj_gt_imm, @function  # mark symbol as a function
obj_gt_imm:  # entry: rdi = borrowed object, rsi = raw i64 bound
    mov rax, [rdi + 8]  # rax = object tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare tag against int
    je .Lgtimm_compute  # int payload compares directly below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare tag against bool
    jne .Lgtimm_float  # float left: exactness lives in the generic path
.Lgtimm_float:  # float left: box the bound, delegate to generic
    push rbp  # frame for the two calls below (3 pushes keep 16-alignment)
    mov rbp, rsp  # anchor the frame
    push rbx  # save borrowed-left holder
    push r12  # save bound holder
    mov rbx, rdi  # park borrowed left (no calls ran yet)
    mov rdi, rsi  # arg = raw bound
    call int_new  # rax = owned boxed bound
    mov r12, rax  # park owned bound across the compare
    mov rsi, rax  # arg2 = boxed bound (helper borrows it)
    mov rdi, rbx  # arg1 = borrowed left
    call obj_gt  # exact generic compare, owned immortal bool out
    mov rbx, rax  # park owned bool (decref below clobbers rax)
    mov rdi, r12  # arg = owned bound to release
    call aython_decref  # drop it (no-op on cached small ints)
    mov rax, rbx  # return the owned bool
    pop r12  # restore bound holder
    pop rbx  # restore left holder
    pop rbp  # restore caller frame
    ret  # return owned bool in rax
.Lgtimm_compute:  # left int-like: payload against the raw bound
    cmp qword ptr [rdi + 16], rsi  # left payload vs bound
    jg .Limm_true  # greater means True
    jmp .Limm_false  # otherwise False
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_ge_imm  # export greater-or-equal-against-int helper
.type obj_ge_imm, @function  # mark symbol as a function
obj_ge_imm:  # entry: rdi = borrowed object, rsi = raw i64 bound
    mov rax, [rdi + 8]  # rax = object tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare tag against int
    je .Lgeimm_compute  # int payload compares directly below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare tag against bool
    jne .Lgeimm_float  # float left: exactness lives in the generic path
.Lgeimm_float:  # float left: box the bound, delegate to generic
    push rbp  # frame for the two calls below (3 pushes keep 16-alignment)
    mov rbp, rsp  # anchor the frame
    push rbx  # save borrowed-left holder
    push r12  # save bound holder
    mov rbx, rdi  # park borrowed left (no calls ran yet)
    mov rdi, rsi  # arg = raw bound
    call int_new  # rax = owned boxed bound
    mov r12, rax  # park owned bound across the compare
    mov rsi, rax  # arg2 = boxed bound (helper borrows it)
    mov rdi, rbx  # arg1 = borrowed left
    call obj_ge  # exact generic compare, owned immortal bool out
    mov rbx, rax  # park owned bool (decref below clobbers rax)
    mov rdi, r12  # arg = owned bound to release
    call aython_decref  # drop it (no-op on cached small ints)
    mov rax, rbx  # return the owned bool
    pop r12  # restore bound holder
    pop rbx  # restore left holder
    pop rbp  # restore caller frame
    ret  # return owned bool in rax
.Lgeimm_compute:  # left int-like: payload against the raw bound
    cmp qword ptr [rdi + 16], rsi  # left payload vs bound
    jge .Limm_true  # greater-or-equal means True
    jmp .Limm_false  # otherwise False
.Limm_true:  # shared imm-compare success path (no frame to restore)
    lea rax, [rip + aython_true]  # rax = immortal True (no incref: no-op on immortals)
    ret  # return to caller
.Limm_false:  # shared imm-compare failure path (no frame to restore)
    lea rax, [rip + aython_false]  # rax = immortal False (no incref: no-op on immortals)
    ret  # return to caller

# ---- seq_compare: lexicographic ordering for lists and tuples (internal) ----
# rdi/rsi = borrowed sequences (caller verified both share one tag). Returns rax = -1/0/+1.
# Both layouts keep length at +16 and items at +32, so one loop serves both.
# CPython rules: pairwise element compare (recursively, so nested sequences
# work), first unequal pair decides; a strict prefix is smaller.
# Mixed-type elements abort TypeError via the recursive helpers, matching
# CPython ([1] < ["a"] is an error there too). Never allocates.
seq_compare:  # rdi = a, rsi = b (both borrowed lists)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left list
    mov r12, rsi  # r12 keeps borrowed right list
    mov r13, [rbx + 16]  # r13 = left length
    mov rax, [r12 + 16]  # rax = right length
    cmp r13, rax  # which run is shorter?
    cmova r13, rax  # r13 = shared prefix length to compare
    xor r14d, r14d  # r14d zeroes pair index i
seq_compare_loop:  # compare pair i while both lists have one
    cmp r14, r13  # check index against shared length
    jae seq_compare_lengths  # prefix equal: length decides
    mov rax, [rbx + 32]  # rax reloads left items base (stable, kept simple)
    mov rdi, [rax + r14*8]  # rdi = borrowed left element
    mov rax, [r12 + 32]  # rax reloads right items base
    mov rsi, [rax + r14*8]  # rsi = borrowed right element
    call obj_eq  # rax = owned immortal bool for the pair
    lea rcx, [rip + aython_true]  # rcx = True address for the test below
    cmp rax, rcx  # check whether the pair compared equal
    mov rdi, rax  # rdi = owned bool, to release either way
    je seq_compare_next  # hmm: decref BEFORE branching (flags!)
    jmp seq_compare_ne  # unequal pair: decide by ordering
seq_compare_next:  # pair was equal: release the bool and continue
    call aython_decref  # release owned True from the equal pair
    inc r14  # advance to the next pair
    jmp seq_compare_loop  # test the next pair
seq_compare_ne:  # first unequal pair found at index r14
    call aython_decref  # release owned False from the unequal pair
    mov rax, [rbx + 32]  # rax reloads left items base (calls clobbered it)
    mov rdi, [rax + r14*8]  # rdi = borrowed left element again
    mov rax, [r12 + 32]  # rax reloads right items base
    mov rsi, [rax + r14*8]  # rsi = borrowed right element again
    call obj_lt  # rax = owned immortal bool: is left < right here?
    lea rcx, [rip + aython_true]  # rcx = True address for the test below
    cmp rax, rcx  # check the ordering answer
    mov rdi, rax  # rdi = owned bool, to release either way
    jne seq_compare_greater  # anything but True means greater here
    call aython_decref  # release owned True from the less-than answer
    mov rax, -1  # return -1: left sorts before right
    jmp seq_compare_ret  # done, no more comparisons
seq_compare_greater:  # equal was ruled out above, so this means greater
    call aython_decref  # release owned False from the less-than answer
    mov eax, 1  # return +1: left sorts after right
    jmp seq_compare_ret  # done, no more comparisons
seq_compare_lengths:  # shared prefix: the shorter list is smaller
    mov rax, [rbx + 16]  # rax reloads left length (stable, kept simple)
    cmp rax, [r12 + 16]  # compare left length against right length
    jb seq_compare_less  # shorter left means less
    ja seq_compare_greater_len  # longer left means greater
    xor eax, eax  # equal lengths with an equal prefix: identical
    jmp seq_compare_ret  # done, no more comparisons
seq_compare_less:  # prefix equal and left is shorter
    mov rax, -1  # return -1: left sorts before right
    jmp seq_compare_ret  # done, no more comparisons
seq_compare_greater_len:  # prefix equal and left is longer
    mov eax, 1  # return +1: left sorts after right
seq_compare_ret:  # rax holds -1, 0 or +1
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return the ordering in rax (no allocation involved)

# ---- str_compare: lexicographic ordering for strings (internal) ----------------
# rdi/rsi = borrowed strs (caller verified both are strs). Returns rax = -1/0/+1.
# Bytes compare unsigned (memcmp-style, ASCII-only so bytes == chars); the
# first differing byte decides, otherwise the shorter string is smaller.
# Empty strings share no buffer math: a zero shared length skips the loop
# and the length compare decides. Never allocates.
str_compare:  # rdi = a, rsi = b (both borrowed strs)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left str
    mov r12, rsi  # r12 keeps borrowed right str
    mov r13, [rbx + 16]  # r13 = left length
    mov rax, [r12 + 16]  # rax = right length
    cmp r13, rax  # which run is shorter?
    cmova r13, rax  # r13 = shared prefix length to compare
    mov r14, [rbx + 24]  # r14 = left data pointer (NULL when empty, unused)
    mov r15, [r12 + 24]  # r15 = right data pointer (NULL when empty, unused)
    xor r10d, r10d  # r10d zeroes byte index i (caller-saved: no calls in loop)
    jmp str_compare_test  # enter the byte loop
str_compare_loop:  # compare byte i unsigned
    mov al, [r14 + r10]  # al loads left byte i
    mov r11b, [r15 + r10]  # r11b loads right byte i (caller-saved: no calls)
    cmp al, r11b  # unsigned byte compare
    jb str_compare_less  # left byte smaller means less
    ja str_compare_greater  # left byte larger means greater
    inc r10  # advance to the next byte
str_compare_test:  # loop while i < shared length
    cmp r10, r13  # compare index against shared length
    jl str_compare_loop  # compare the next byte
    mov rax, [rbx + 16]  # rax reloads left length (stable, kept simple)
    cmp rax, [r12 + 16]  # compare left length against right length
    jb str_compare_less  # shorter left means less
    ja str_compare_greater  # longer left means greater
    xor eax, eax  # equal lengths with an equal prefix: identical
    jmp str_compare_ret  # done, no more comparisons
str_compare_less:  # prefix equal and left is shorter, or a smaller byte
    mov rax, -1  # return -1: left sorts before right
    jmp str_compare_ret  # done, no more comparisons
str_compare_greater:  # prefix equal and left is longer, or a larger byte
    mov eax, 1  # return +1: left sorts after right
str_compare_ret:  # rax holds -1, 0 or +1
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return the ordering in rax (no allocation involved)

# ---- obj_eq / obj_ne (lenient: never abort on mixed types) ------------------
# None == None by identity. int/bool compare by value (True == 1).
# Lists and tuples compare elementwise via recursion (length first, then
# pairs); a list never equals a tuple. Strings compare by length plus
# bytes. Dicts compare by lookup: same length, and every key of the left
# present with an equal value.
# Anything else is unequal. Each recursive call returns an owned bool
# released immediately. All loop state lives in callee-saved registers
# (rbx, r12-r15), which recursive calls preserve by contract. Nesting
# over 100 aborts RecursionError instead of overflowing the native stack
# on mutually-nested cycles, mirroring the print depth cap; dict/set
# lookups funnel through here, so `in` and subset paths share the guard.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_eq  # export equality helper
.type obj_eq, @function  # mark symbol as a function
obj_eq:  # entry: rdi/rsi hold borrowed left/right, returns owned bool
    mov rax, [rip + eq_depth]  # load current equality nesting depth
    cmp rax, 100  # compare against depth cap 100, same as print
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + eq_depth]  # count entering one deeper level
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left pointer
    mov r12, rsi  # r12 keeps borrowed right pointer
    cmp rbx, r12  # check pointer identity first
    je .Leq_ident  # identical: equal, unless a nan float (nan != nan)
    lea rcx, [rip + aython_none]  # rcx points at immortal None singleton
    cmp rbx, rcx  # check whether left is None
    je eq_false  # only None equals None, identity already failed
    cmp r12, rcx  # check whether right is None
    je eq_false  # only None equals None, identity already failed
    mov rax, [rbx + 8]  # rax loads left type pointer at offset 8
    lea rcx, [rip + type_list]  # rcx points at list type marker
    cmp rax, rcx  # check whether left is a list
    jne eq_try_tuple  # not a list: maybe a tuple, str, dict, or numeric
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a list
    jne eq_false  # list versus non-list is unequal, lenient no abort
    jmp eq_seq_setup  # same-type sequences share the element loop below
eq_try_tuple:  # left is not a list: maybe a tuple with elementwise equality
    mov rax, [rbx + 8]  # rax reloads left type pointer
    lea rcx, [rip + type_tuple]  # rcx points at tuple type marker
    cmp rax, rcx  # check whether left is a tuple
    jne eq_try_str  # not a tuple: maybe str, dict, or numeric
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a tuple
    jne eq_false  # tuple versus non-tuple is unequal, lenient no abort
eq_seq_setup:  # rbx/r12 are same-type sequences: compare lengths, then pairs
    mov rax, [rbx + 16]  # rax loads left sequence length at offset 16
    cmp rax, [r12 + 16]  # compare against right list length
    jne eq_false  # different lengths means unequal
    mov r13, [rbx + 32]  # r13 holds left item buffer pointer at offset 32
    mov r14, [r12 + 32]  # r14 holds right item buffer pointer at offset 32
    mov r12, [rbx + 16]  # r12 reuses register for loop bound length
    xor r15d, r15d  # r15d zeroes loop index i
eq_seq_loop:  # loop over element pairs at index r15
    cmp r15, r12  # compare index against sequence length
    jae eq_true  # all pairs equal means the sequences are equal
    mov rdi, [r13 + r15*8]  # rdi loads left element pointer
    mov rsi, [r14 + r15*8]  # rsi loads right element pointer
    call obj_eq  # rax returns new owned bool for pair, regs rbx/r12-r15 kept
    mov rcx, rax  # rcx keeps owned element result for testing
    lea rdx, [rip + aython_true]  # rdx points at immortal True singleton
    cmp rcx, rdx  # check whether pair compared equal
    mov rdi, rcx  # rdi passes owned pair result for release
    jne eq_elem_false  # unequal pair means whole lists unequal
    call aython_decref  # release owned True from equal pair
    inc r15  # advance loop index to next pair
    jmp eq_seq_loop  # continue loop
eq_elem_false:  # one element pair was unequal
    call aython_decref  # release owned False from unequal pair
    jmp eq_false  # whole sequence comparison returns False
eq_try_str:  # left is neither list nor tuple: maybe a str with byte equality
    mov rax, [rbx + 8]  # rax reloads left type pointer (calls clobbered it)
    lea rcx, [rip + type_str]  # rcx points at str type marker
    cmp rax, rcx  # check whether left is a str
    jne eq_try_dict  # not a str: maybe a dict, else numeric
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a str
    jne eq_false  # str versus non-str is unequal, lenient no abort
    mov rax, [rbx + 16]  # rax loads left byte length at offset 16
    cmp rax, [r12 + 16]  # compare against right length
    jne eq_false  # different lengths means unequal
    test rax, rax  # both empty?
    jz eq_true  # two empty strings are equal (repz on zero is undefined)
    mov rsi, [rbx + 24]  # rsi = left data pointer
    mov rdi, [r12 + 24]  # rdi = right data pointer
    mov rcx, rax  # rcx = shared byte count
    cld  # compare moves forward
    repe cmpsb  # ZF set iff every byte matched
    je eq_true  # identical bytes means equal
    jmp eq_false  # any differing byte means unequal
eq_try_dict:  # left is no list, tuple, or str: maybe a set, dict, or range
    mov rax, [rbx + 8]  # rax reloads left type pointer
    lea rcx, [rip + type_set]  # rcx points at set type marker
    cmp rax, rcx  # check whether left is a set
    je eq_set_path  # sets compare by content, below
    lea rcx, [rip + type_dict]  # rcx points at dict type marker
    cmp rax, rcx  # check whether left is a dict
    je eq_dict_path  # dicts compare by content, below
    lea rcx, [rip + type_range]  # rcx points at range type marker
    cmp rax, rcx  # check whether left is a range
    jne eq_try_numeric  # neither dict nor range: numeric path or unequal
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a range
    jne eq_false  # range versus non-range is unequal, lenient no abort
    mov rax, [rbx + 16]  # rax loads left length at offset 16
    cmp rax, [r12 + 16]  # compare against right length
    jne eq_false  # different lengths means unequal
    test rax, rax  # both empty?
    jz eq_true  # empty ranges are always equal
    mov rax, [rbx + 24]  # rax loads left start at offset 24
    cmp rax, [r12 + 24]  # compare against right start
    jne eq_false  # different first elements means unequal
    cmp qword ptr [rbx + 16], 1  # single-element ranges have no step to differ in
    je eq_true  # same lone element means equal whatever the step
    mov rax, [rbx + 32]  # rax loads left step at offset 32
    cmp rax, [r12 + 32]  # compare against right step
    jne eq_false  # different steps over 2+ elements means unequal
    jmp eq_true  # same length, start and step: identical sequence
eq_set_path:  # left is a set: same type, same size, every element present
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a set (rcx still holds set tag)
    jne eq_false  # set versus non-set is unequal, leniently, like CPython
    mov rax, [rbx + 16]  # rax loads left used count at offset 16
    cmp rax, [r12 + 16]  # compare against right used count
    jne eq_false  # different sizes means unequal
    mov r13, [rbx + 40]  # r13 holds left table buffer base
    xor r15d, r15d  # r15d zeroes table cursor
    jmp eq_set_test  # enter the membership walk
eq_set_loop:  # every active left entry must exist in right
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address (r13 survived: callee-saved)
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz eq_set_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # rdx = dummy marker address
    cmp rcx, rdx  # tombstone?
    je eq_set_next  # dummy: skip
    mov rsi, [rax]  # rsi = stored hash for the lookup
    mov rdi, r12  # arg1 = right set to search (helper borrows it)
    mov rdx, rcx  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz eq_false  # key missing on the right: unequal (nothing owned: no decref)
eq_set_next:  # advance the cursor
    inc r15  # advance cursor
eq_set_test:  # loop while cursor <= left mask
    cmp r15, [rbx + 32]  # compare cursor against left mask (reloaded: stable)
    jbe eq_set_loop  # test the next slot
    jmp eq_true  # all entries matched means the sets are equal
eq_dict_path:  # left is a dict: compare by content, not identity
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a dict
    jne eq_false  # dict versus non-dict is unequal, lenient no abort
    mov rax, [rbx + 16]  # rax loads left entry count at offset 16
    cmp rax, [r12 + 16]  # compare against right entry count
    jne eq_false  # different sizes means unequal
    mov r13, [rbx + 40]  # r13 holds left entry buffer base
    xor r15d, r15d  # r15d zeroes entry index i
eq_dict_loop:  # every left entry must exist in right with an equal value
    cmp r15, [rbx + 16]  # compare index against left length (reloaded: stable)
    jae eq_true  # all entries matched means dicts are equal
    mov rax, r15  # rax = entry index i
    imul rax, rax, 24  # rax = byte offset of entry i
    lea r14, [r13 + rax]  # r14 = left entry address (survives calls below)
    mov rsi, [r14]  # rsi = stored hash for the lookup
    mov rdx, [r14 + 8]  # rdx = stored key for the lookup
    mov rdi, r12  # rdi = right dict to search
    call dict_lookup  # rax = right entry address or NULL
    test rax, rax  # hit?
    jz eq_false  # key missing on the right: unequal (nothing owned: no decref)
    mov rdi, [rax + 16]  # rdi = right value (borrowed for the compare)
    mov rsi, [r14 + 16]  # rsi = left value (borrowed for the compare)
    call obj_eq  # rax = new owned bool for the value pair
    mov rcx, rax  # rcx keeps owned result for testing
    lea rdx, [rip + aython_true]  # rdx points at immortal True singleton
    cmp rcx, rdx  # check whether the values compared equal
    mov rdi, rcx  # rdi passes owned pair result for release
    jne eq_dict_elem_false  # unequal values means dicts are unequal
    call aython_decref  # release owned True from the equal pair
    inc r15  # advance to the next left entry
    jmp eq_dict_loop  # test the next pair
eq_dict_elem_false:  # one value pair was unequal
    call aython_decref  # release owned False from the unequal pair
    jmp eq_false  # whole dict comparison returns False
eq_try_numeric:  # left is no sequence: float, int/bool by value, or unequal
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Leq_float  # float on the left: exact numeric compare below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Leq_float  # float on the right: exact numeric compare below
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rbx, rcx  # check whether left is True
    je eq_num_right  # bools skip type-pointer load
    lea rcx, [rip + aython_false]  # rcx points at immortal False singleton
    cmp rbx, rcx  # check whether left is False
    je eq_num_right  # bools skip type-pointer load
    mov rax, [rbx + 8]  # rax loads left type pointer at offset 8
    lea rcx, [rip + type_int]  # rcx points at int type marker
    cmp rax, rcx  # check whether left is an int
    jne eq_false  # non-numeric left is leniently unequal
eq_num_right:  # left is numeric, validate right side
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp r12, rcx  # check whether right is True
    je eq_num_cmp  # bools skip type-pointer load
    lea rcx, [rip + aython_false]  # rcx points at immortal False singleton
    cmp r12, rcx  # check whether right is False
    je eq_num_cmp  # bools skip type-pointer load
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    lea rcx, [rip + type_int]  # rcx points at int type marker
    cmp rax, rcx  # check whether right is an int
    jne eq_false  # non-numeric right is leniently unequal
eq_num_cmp:  # both sides numeric, compare values with True==1
    mov rdi, rbx  # rdi passes borrowed left to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across second call
    mov rdi, r12  # rdi passes borrowed right to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    je eq_true  # equal values means equal
    jmp eq_false  # different values means unequal
.Leq_ident:  # identical pointers: equal, unless a nan float
    mov rax, [rbx + 8]  # rax = shared tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare tag against float
    jne eq_true  # not a float: identical means equal, like CPython
    mov rax, [rbx + 16]  # rax = f64 payload bits
    mov rcx, rax  # rcx = bits for the exponent test
    shr rcx, 52  # shift the exponent field down
    and ecx, 0x7FF  # ecx = exponent field
    cmp ecx, 0x7FF  # infinite or nan?
    jne eq_true  # finite (including +/-0.0): identical means equal
    shl rax, 12  # drop the sign and exponent fields
    shr rax, 12  # rax = mantissa
    test rax, rax  # nonzero mantissa?
    jnz eq_false  # nan: never equal, not even to itself, like CPython
    jmp eq_true  # inf: identical infinities are equal, like CPython
.Leq_float:  # either side is a float: exact compare, lenient False otherwise
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Leq_right  # left is numeric, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    je .Leq_right  # left is numeric, check the right side
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    jne eq_false  # non-numeric left is leniently unequal, like CPython
.Leq_right:  # left is numeric; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Leq_cmp  # right is numeric: compare exactly
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Leq_cmp  # right is numeric: compare exactly
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare right tag against float
    jne eq_false  # non-numeric right is leniently unequal, like CPython
.Leq_cmp:  # both sides numeric with at least one float: exact compare
    mov rdi, rbx  # arg1 = borrowed left
    mov rsi, r12  # arg2 = borrowed right
    call num_cmp  # rax = -1/0/+1, rdx = unordered (nan)
    test rdx, rdx  # unordered?
    jnz eq_false  # nan never equals, like CPython
    test rax, rax  # exact comparison result
    jz eq_true  # zero means equal
    jmp eq_false  # otherwise unequal
eq_true:  # operands are equal
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp eq_ret  # join common return path
eq_false:  # operands are unequal
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
eq_ret:  # rax holds owned immortal bool result
    dec qword ptr [rip + eq_depth]  # count leaving one level
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_ne  # export not-equal helper
.type obj_ne, @function  # mark symbol as a function
obj_ne:  # entry: rdi/rsi hold borrowed operands, returns owned bool
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    call obj_eq  # rax holds new owned eq bool, rdi/rsi still borrowed inputs
    mov rbx, rax  # rbx keeps owned eq result across incref calls
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rbx, rcx  # check whether equality returned True
    je ne_is_false  # equal inputs means not-equal returns False
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True for ne result
    mov r12, rax  # r12 keeps new owned True result
    mov rdi, rbx  # rdi passes old owned eq bool for release
    call aython_decref  # release old eq result
    mov rax, r12  # rax returns new owned ne result
    jmp ne_ret  # join common return path
ne_is_false:  # equality was true so inequality is false
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False for ne result
    mov r12, rax  # r12 keeps new owned False result
    mov rdi, rbx  # rdi passes old owned eq bool for release
    call aython_decref  # release old eq result
    mov rax, r12  # rax returns new owned ne result
ne_ret:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax
# ---- obj_contains / obj_ncontains (for `in` / `not in`) ------------------------
# Borrow needle (rdi) and container (rsi); return a new owned immortal
# bool. Lists and tuples scan with obj_eq (lenient: mixed types just
# miss); strings substring-search (a non-str needle aborts TypeError,
# like CPython); dicts hash and probe (unhashable needles abort
# TypeError, like CPython); ranges test arithmetically (a non-int needle
# is simply absent, like CPython). Anything else aborts TypeError.
# obj_ncontains calls obj_contains and flips the answer, like obj_ne.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_contains  # export membership helper for generated code
.type obj_contains, @function  # mark symbol as a function
obj_contains:  # entry: rdi = borrowed needle, rsi = borrowed container
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed needle
    mov r12, rsi  # r12 keeps borrowed container
    mov rax, [r12 + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je contains_scan  # lists scan elementwise
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je contains_scan  # tuples share the layout, scan the same way
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je contains_str  # strings substring-search
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je contains_dict  # dicts probe by hash
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je contains_set  # sets probe the table by hash, like dicts
    lea rcx, [rip + type_range]  # range tag?
    cmp rax, rcx  # compare tag against range
    je contains_range  # ranges test arithmetically
    jmp abort_type  # ints/bools/None are not containers, like CPython
contains_scan:  # list/tuple path: True on the first equal element
    mov r13, [r12 + 16]  # r13 = element count
    mov r14, [r12 + 32]  # r14 = item buffer base
    xor r15d, r15d  # r15d zeroes index i
contains_scan_loop:  # compare the needle against element i
    cmp r15, r13  # check index against count
    jae contains_false  # exhausted: absent
    mov rdi, [r14 + r15*8]  # rdi = borrowed element i
    cmp rdi, rbx  # identical pointers?
    je contains_scan_ident  # present (CPython's RichCompareBool identity rule: matters for nan)
    mov rsi, rbx  # rsi = borrowed needle
    call obj_eq  # rax = new owned immortal bool for the pair
    lea rcx, [rip + aython_true]  # rcx = True address for the test
    cmp rax, rcx  # check whether the pair compared equal
    mov rdi, rax  # rdi = owned pair result, to release either way
    je contains_scan_hit  # equal: release, then answer True
    call aython_decref  # release owned False from the unequal pair
    inc r15  # advance to the next element
    jmp contains_scan_loop  # test the next element
contains_scan_hit:  # one element matched
    call aython_decref  # release owned True from the equal pair
    jmp contains_true  # present
contains_scan_ident:  # identical pointers: present with nothing to release
    jmp contains_true  # (CPython answers True here even for nan)
contains_str:  # both sides are strings: naive substring search
    mov rax, [rbx + 8]  # rax = needle tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare needle tag against str
    jne abort_type  # 1 in "ab" is a TypeError in CPython too
    mov r13, [rbx + 16]  # r13 = needle length
    mov r14, [r12 + 16]  # r14 = haystack length
    test r13, r13  # empty needle?
    jz contains_true  # "" is in every string, like CPython
    cmp r13, r14  # needle longer than the haystack?
    ja contains_false  # cannot occur then
    mov rax, r14  # rax = haystack length for the bound math
    sub rax, r13  # rax = last start position (hlen - nlen)
    xor r15d, r15d  # r15d zeroes start position p
contains_str_loop:  # try position p while p <= hlen - nlen
    cmp r15, rax  # check position against the last start
    ja contains_false  # no position matched: absent
    mov rsi, [rbx + 24]  # rsi = needle data pointer
    mov rdi, [r12 + 24]  # rdi = haystack data pointer
    add rdi, r15  # rdi = haystack start at position p
    mov rcx, r13  # rcx = needle byte count
    cld  # compare moves forward
    repe cmpsb  # ZF set iff all needle bytes matched here
    je contains_true  # full match at p: present
    inc r15  # advance to the next start position
    jmp contains_str_loop  # try the next position
contains_dict:  # dict path: hash the needle, then probe
    mov rdi, rbx  # arg = borrowed needle for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, r12  # arg1 = borrowed dict for the lookup
    mov rdx, rbx  # arg3 = borrowed needle for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz contains_false  # empty bucket: absent
    jmp contains_true  # key present
contains_set:  # set path: hash the needle, then probe the table
    mov rdi, rbx  # arg = borrowed needle for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, r12  # arg1 = borrowed set for the lookup
    mov rdx, rbx  # arg2 = borrowed needle for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz contains_false  # NULL: absent
    jmp contains_true  # active entry: present
contains_range:  # range path: arithmetic, no allocation
    cmp qword ptr [r12 + 16], 0  # empty range?
    je contains_false  # nothing is in an empty range
    mov rax, [rbx + 8]  # rax = needle tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare needle tag against int
    je contains_range_have  # plain int needle, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare needle tag against bool
    je contains_range_have  # bool needle, read its payload below
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare needle tag against float
    jne contains_false  # non-numeric needles are absent, like CPython
    # Float needle: present iff integral (CPython: 3.0 in range(5) hits,
    # 3.5 does not). Truncate toward zero and round-trip: equality means
    # integral *and* in i64 range (out-of-range converts to INT64_MIN
    # and never round-trips; NaN takes the unordered branch below).
    movsd xmm0, [rbx + 16]  # xmm0 = needle payload
    cvttsd2si r13, xmm0  # r13 = truncated value (or INT64_MIN)
    cvtsi2sd xmm1, r13  # xmm1 = truncated value back in f64
    ucomisd xmm1, xmm0  # round-trip equal?
    jp contains_false  # NaN is never in any range, like CPython
    jne contains_false  # fractional (or out-of-range) floats are absent
    jmp contains_range_valued  # r13 already holds the exact value
contains_range_have:  # needle is int-like
    mov r13, [rbx + 16]  # r13 = needle value
contains_range_valued:  # r13 holds the exact needle value; bounds below
    mov r14, [r12 + 24]  # r14 = start value
    mov r15, [r12 + 32]  # r15 = step value
    cmp r15, 0  # which way does this range run?
    jg contains_range_pos  # positive step: start <= val < stop
    mov rax, [r12 + 40]  # rax = stop value
    cmp r13, rax  # needle <= stop?
    jle contains_false  # below the run: absent
    cmp r13, r14  # needle > start?
    jg contains_false  # above the run: absent
    mov rax, r14  # rax = start for the stride math
    sub rax, r13  # rax = start - needle (>= 0: needle <= start here)
    neg r15  # r15 = stride as u64 (wraps fine: exact, like range_new)
    jmp contains_range_div  # divide the distance by the stride
contains_range_pos:  # step > 0: member iff start <= val < stop, aligned
    cmp r13, r14  # needle < start?
    jl contains_false  # below the run: absent
    mov rax, [r12 + 40]  # rax = stop value
    cmp r13, rax  # needle >= stop?
    jge contains_false  # at or past the end: absent
    mov rax, r13  # rax = needle for the stride math
    sub rax, r14  # rax = needle - start (>= 0: needle >= start here)
contains_range_div:  # rax = non-negative distance, r15 = positive stride
    xor edx, edx  # clear high half for unsigned divide
    div r15  # rdx = distance mod stride (unsigned: always exact here)
    test rdx, rdx  # aligned?
    jnz contains_false  # lands between elements: absent
    jmp contains_true  # aligned inside the run: present
contains_true:  # needle is present
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp contains_ret  # join common return path
contains_false:  # needle is absent
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
contains_ret:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_ncontains  # export not-in helper for generated code
.type obj_ncontains, @function  # mark symbol as a function
obj_ncontains:  # entry: rdi/rsi hold borrowed needle/container, returns owned bool
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    call obj_contains  # rax holds new owned in-bool, rdi/rsi still borrowed inputs
    mov rbx, rax  # rbx keeps owned in-result across incref calls
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rbx, rcx  # check whether membership returned True
    je ncontains_is_false  # present inputs mean not-in returns False
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True for not-in result
    mov r12, rax  # r12 keeps new owned True result
    mov rdi, rbx  # rdi passes old owned in-result for release
    call aython_decref  # release old in-result
    mov rax, r12  # rax returns new owned not-in result
    jmp ncontains_ret  # join common return path
ncontains_is_false:  # membership was true so non-membership is false
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False for not-in result
    mov r12, rax  # r12 keeps new owned False result
    mov rdi, rbx  # rdi passes old owned in-result for release
    call aython_decref  # release old in-result
    mov rax, r12  # rax returns new owned not-in result
ncontains_ret:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

# ---- obj_is / obj_isnot (identity: a pointer compare) ------------------------
# Borrow both, return a new owned immortal bool. True for singletons and
# shared small ints (same address, like CPython's cache hits), else only
# when both sides are the very same object.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_is  # export identity helper for generated code
.type obj_is, @function  # mark symbol as a function
obj_is:  # entry: rdi/rsi hold borrowed left/right operands
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    cmp rdi, rsi  # same pointer?
    je is_true  # identical addresses are identical objects
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
    jmp is_ret  # join common return path
is_true:  # operands share one address
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
is_ret:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_isnot  # export not-identity helper for generated code
.type obj_isnot, @function  # mark symbol as a function
obj_isnot:  # entry: rdi/rsi hold borrowed operands, returns owned bool
    push rbp  # save old frame pointer
    mov rbp, rsp  # set new frame pointer
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    call obj_is  # rax holds new owned is-bool, rdi/rsi still borrowed inputs
    mov rbx, rax  # rbx keeps owned is-result across incref calls
    lea rcx, [rip + aython_true]  # rcx points at immortal True singleton
    cmp rbx, rcx  # check whether identity returned True
    je isnot_is_false  # identical inputs mean is-not returns False
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True for is-not result
    mov r12, rax  # r12 keeps new owned True result
    mov rdi, rbx  # rdi passes old owned is-result for release
    call aython_decref  # release old is-result
    mov rax, r12  # rax returns new owned is-not result
    jmp isnot_ret  # join common return path
isnot_is_false:  # identity was true so non-identity is false
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False for is-not result
    mov r12, rax  # r12 keeps new owned False result
    mov rdi, rbx  # rdi passes old owned is-result for release
    call aython_decref  # release old is-result
    mov rax, r12  # rax returns new owned is-not result
isnot_ret:  # rax holds owned immortal bool result
    pop r15  # restore callee-saved r15
    pop r14  # restore callee-saved r14
    pop r13  # restore callee-saved r13
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    pop rbp  # restore old frame pointer
    ret  # return owned bool pointer in rax
# ---- obj_len ---------------------------------------------------------------
# Input: rdi = borrowed list, str, or dict. Output: rax = new owned int.
# All three layouts keep the length at offset +16, so one load serves all.
.p2align 4  # align code to 16 bytes for speed
.globl obj_len  # export obj_len so user programs can call it
.type obj_len, @function  # mark obj_len as a function symbol
obj_len:  # entry: len of borrowed sized object, returns new owned int
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, we use it for the list
    push r12  # save r12, callee-saved register
    push r13  # save r13, callee-saved register
    push r14  # save r14, callee-saved register
    push r15  # save r15, callee-saved register
    mov rbx, rdi  # rbx holds borrowed object from first arg
    mov rax, [rbx + 8]  # rax holds type pointer at offset 8
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    cmp rax, rcx  # compare object type against list
    je obj_len_have  # lists have their length at offset 16
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare object type against str
    je obj_len_have  # strings have their length at offset 16
    lea rcx, [rip + type_tuple]  # rcx holds address of tuple type marker
    cmp rax, rcx  # compare object type against tuple
    je obj_len_have  # tuples have their length at offset 16
    lea rcx, [rip + type_dict]  # rcx holds address of dict type marker
    cmp rax, rcx  # compare object type against dict
    je obj_len_have  # dicts have their length at offset 16 too
    lea rcx, [rip + type_set]  # rcx holds address of set type marker
    cmp rax, rcx  # compare object type against set
    je obj_len_have  # sets have their used count at offset 16 too
    lea rcx, [rip + type_range]  # rcx holds address of range type marker
    cmp rax, rcx  # compare object type against range
    jne abort_type  # ints/bools/None have no length, like CPython
obj_len_have:  # rbx points at a sized object
    mov rdi, [rbx + 16]  # rdi holds len field at offset 16
    call int_new  # box len into a new owned int in rax
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned int in rax

# ---- list_new ----------------------------------------------------------------
# Output: rax = new owned empty list (capacity 8).
.p2align 4  # align code to 16 bytes for speed
.globl list_new  # export list_new so user programs can call it
.type list_new, @function  # mark list_new as a function symbol
list_new:  # entry: make new owned empty list with cap 8
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the new list
    push r12  # save r12, will hold the item buffer
    push r13  # save r13, callee-saved register
    push r14  # save r14, callee-saved register
    push r15  # save r15, callee-saved register
    mov rax, [rip + free_list_head]  # rax holds reused header if free list nonempty
    test rax, rax  # check if we got a recycled header
    jz listnew_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx holds next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx holds recycled list header
    jmp listnew_buf  # skip bump path, now make the buffer
listnew_bump:  # no recycled header, allocate a new 40-byte header
    mov rdi, 40  # rdi holds 40 bytes for header: refcnt type len cap items
    call alloc_raw  # rax holds fresh raw memory for header
    mov rbx, rax  # rbx holds new list header
listnew_buf:  # now allocate the 8-slot item buffer
    mov rdi, 64  # rdi holds 64 bytes for 8 item slots
    call alloc_raw  # rax holds fresh buffer for item pointers
    mov r12, rax  # r12 holds new item buffer
    mov qword ptr [rbx], 1  # refcnt is 1, caller owns the new list
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov qword ptr [rbx + 16], 0  # len is 0, list starts empty
    mov qword ptr [rbx + 24], 8  # cap is 8 slots
    mov [rbx + 32], r12  # items pointer holds new buffer address
    mov rax, rbx  # rax holds return value, new owned list
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned list in rax

# ---- list_append ---------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed item. The list keeps its own
# reference (increfs the item). Grows by doubling; old buffers leak by
# MVP design. Aborts TypeError on non-list first argument.
.p2align 4  # align code to 16 bytes for speed
.globl list_append  # export list_append so user programs can call it
.type list_append, @function  # mark list_append as a function symbol
list_append:  # entry: rdi holds borrowed list, rsi holds borrowed item
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the list
    push r12  # save r12, will hold the item
    push r13  # save r13, will hold len
    push r14  # save r14, will hold cap
    push r15  # save r15, will hold newcap while growing
    mov rbx, rdi  # rbx holds borrowed list
    mov r12, rsi  # r12 holds borrowed item, list will incref it
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    mov rax, [rbx + 8]  # rax holds type pointer of first arg
    cmp rax, rcx  # compare object type against list type
    jne abort_type  # abort TypeError if first arg is not a list
    mov r13, [rbx + 16]  # r13 holds len from header offset 16
    mov r14, [rbx + 24]  # r14 holds cap from header offset 24
    cmp r13, r14  # compare len against cap for room
    jl append_store  # len below cap means room, skip the grow path
    cld  # clear direction flag so the copy moves forward
    mov r15, r14  # r15 holds old cap for doubling
    shl r15, 1  # r15 holds newcap, old cap times 2
    mov [rbx + 24], r15  # publish new cap into header
    mov rdi, r15  # rdi holds newcap for byte-size math
    shl rdi, 3  # rdi holds newcap times 8 bytes needed
    call alloc_raw  # rax holds fresh bigger buffer
    mov r10, rax  # r10 holds new buffer
    mov r11, [rbx + 32]  # r11 holds old buffer pointer
    mov rsi, r11  # rsi holds copy source, the old buffer
    mov rdi, r10  # rdi holds copy destination, the new buffer
    mov rcx, r13  # rcx holds len pointers to copy
    rep movsq  # copy len slots from old buffer to new buffer
    mov [rbx + 32], r10  # publish new buffer, old buffer leaks by design
append_store:  # buffer has room, store the new item
    mov rax, [rbx + 32]  # rax holds current items buffer pointer
    mov [rax + r13*8], r12  # items[len] holds new item pointer
    mov rdi, r12  # rdi holds new item for ownership
    call aython_incref  # incref item, list now owns one reference
    inc qword ptr [rbx + 16]  # len grows by one
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return, no value, list keeps owned item

# ---- tuple_new / tuple_append (construction only) ------------------------------
# A tuple shares the 40-byte list header (refcnt/type/len/cap/items) and
# the same shared free list. Display code builds the value with these two
# helpers exactly like a list display; once the display finishes, nothing
# can mutate it: obj_setitem aborts TypeError on tuples, and no other
# helper writes through the items pointer. So the value is immutable from
# the program's point of view even though construction appends.
.globl tuple_new  # export for generated code
.type tuple_new, @function  # mark tuple_new as a function symbol
tuple_new:  # entry: make new owned empty tuple (capacity 8)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the new tuple
    push r12  # save r12, will hold the item buffer
    push r13  # save r13, callee-saved register
    push r14  # save r14, callee-saved register
    push r15  # save r15, callee-saved register
    mov rax, [rip + free_list_head]  # rax holds recycled header if free list nonempty
    test rax, rax  # check if we got a recycled header
    jz tuplenew_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx holds next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx holds recycled tuple header
    jmp tuplenew_buf  # skip bump path, now make the buffer
tuplenew_bump:  # no recycled header, allocate a new 40-byte header
    mov rdi, 40  # rdi holds 40 bytes for header: refcnt type len cap items
    call alloc_raw  # rax holds fresh raw memory for header
    mov rbx, rax  # rbx holds new tuple header
tuplenew_buf:  # now allocate the 8-slot item buffer
    mov rdi, 64  # rdi holds 64 bytes for 8 item slots
    call alloc_raw  # rax holds fresh buffer for item pointers
    mov r12, rax  # r12 holds new item buffer
    mov qword ptr [rbx], 1  # refcnt is 1, caller owns the new tuple
    lea rcx, [rip + type_tuple]  # rcx holds address of tuple type marker
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov qword ptr [rbx + 16], 0  # len is 0, tuple starts empty
    mov qword ptr [rbx + 24], 8  # cap is 8 slots
    mov [rbx + 32], r12  # items pointer holds new buffer address
    mov rax, rbx  # rax holds return value, new owned tuple
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned tuple in rax

.globl tuple_append  # export for generated code
.type tuple_append, @function  # mark tuple_append as a function symbol
tuple_append:  # entry: rdi holds borrowed tuple, rsi holds borrowed item
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the tuple
    push r12  # save r12, will hold the item
    push r13  # save r13, will hold len
    push r14  # save r14, will hold cap
    push r15  # save r15, will hold newcap while growing
    mov rbx, rdi  # rbx holds borrowed tuple
    mov r12, rsi  # r12 holds borrowed item, tuple will incref it
    lea rcx, [rip + type_tuple]  # rcx holds address of tuple type marker
    mov rax, [rbx + 8]  # rax holds type pointer of first arg
    cmp rax, rcx  # compare object type against tuple type
    jne abort_type  # abort TypeError if first arg is not a tuple
    mov r13, [rbx + 16]  # r13 holds len from header offset 16
    mov r14, [rbx + 24]  # r14 holds cap from header offset 24
    cmp r13, r14  # compare len against cap for room
    jl tuple_append_store  # len below cap means room, skip the grow path
    cld  # clear direction flag so the copy moves forward
    mov r15, r14  # r15 holds old cap for doubling
    shl r15, 1  # r15 holds newcap, old cap times 2
    mov [rbx + 24], r15  # publish new cap into header
    mov rdi, r15  # rdi holds newcap for byte-size math
    shl rdi, 3  # rdi holds newcap times 8 bytes needed
    call alloc_raw  # rax holds fresh bigger buffer
    mov r10, rax  # r10 holds new buffer
    mov r11, [rbx + 32]  # r11 holds old buffer pointer
    mov rsi, r11  # rsi holds copy source, the old buffer
    mov rdi, r10  # rdi holds copy destination, the new buffer
    mov rcx, r13  # rcx holds len pointers to copy
    rep movsq  # copy len slots from old buffer to new buffer
    mov [rbx + 32], r10  # publish new buffer, old buffer leaks by design
tuple_append_store:  # buffer has room, store the new item
    mov rax, [rbx + 32]  # rax holds current items buffer pointer
    mov [rax + r13*8], r12  # items[len] holds new item pointer
    mov rdi, r12  # rdi holds new item for ownership
    call aython_incref  # incref item, tuple now owns one reference
    inc qword ptr [rbx + 16]  # len grows by one
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return, no value, tuple keeps owned item

# ---- dict helpers: new, hash, lookup, insert ---------------------------------
# A dict is a 48-byte header (refcnt/type/len/cap/indices/entries) plus
# two exact-size buffers. `entries` is a dense array in INSERTION order
# (hash:i64, key:ptr, val:ptr per 24-byte slot), so printing walks it
# front to back and matches CPython exactly. `indices` maps hash buckets
# to 1-based entry slots (0 = empty) for open-addressed probing. There is
# no deletion in the MVP (no `del`), so no tombstones are ever needed and
# probing always terminates at an empty slot or a hit. Buffers leak by
# design on free (same rule as list item buffers); 48-byte headers recycle
# through free_dict_hdr.
.globl dict_new  # export for generated code
.type dict_new, @function  # mark symbol as a function
dict_new:  # no args -> new owned empty dict (cap 8)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rax, [rip + free_dict_hdr]  # rax = recycled 48-byte header, if any
    test rax, rax  # check whether the free list has one
    jz dict_new_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_dict_hdr], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header
    jmp dict_new_bufs  # skip bump path, make the buffers
dict_new_bump:  # no recycled header, allocate a fresh 48-byte header
    mov rdi, 48  # arg = header bytes: refcnt type len cap indices entries
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new dict header
dict_new_bufs:  # allocate the two starting buffers (cap 8)
    mov rdi, 64  # arg = 8 index slots times 8 bytes
    call alloc_raw  # rax = fresh index buffer (or aborts MemoryError)
    mov r12, rax  # r12 keeps index buffer (zero it below)
    mov rdi, 192  # arg = 8 entry slots times 24 bytes
    call alloc_raw  # rax = fresh entry buffer (or aborts MemoryError)
    mov r13, rax  # r13 keeps entry buffer
    mov rdi, r12  # rdi = index buffer to zero
    mov rcx, 8  # rcx = 8 slots to clear
    xor eax, eax  # zero register for stosq
    cld  # store moves forward
    rep stosq  # 0 means empty in every index slot
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new dict
    lea rcx, [rip + type_dict]  # dict tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov qword ptr [rbx + 16], 0  # len = 0, dict starts empty
    mov qword ptr [rbx + 24], 8  # cap = 8 slots
    mov [rbx + 32], r12  # store index buffer at offset 32
    mov [rbx + 40], r13  # store entry buffer at offset 40
    mov rax, rbx  # rax = new owned dict
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned dict in rax

obj_hash:  # rdi = borrowed hashable -> rax = u64 hash (aborts TypeError)
    mov rax, [rdi + 8]  # rax = ob_type at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare tag against int
    je obj_hash_int  # ints hash to their own value
    lea rcx, [rip + type_bool]  # bool tag?
    cmp rax, rcx  # compare tag against bool
    je obj_hash_bool  # True/False hash to 1/0, like CPython
    lea rcx, [rip + type_none]  # None tag?
    cmp rax, rcx  # compare tag against None
    je obj_hash_none  # None hashes to a fixed constant
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_hash_str  # strings hash by FNV-1a over their bytes
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_hash_tuple  # tuples hash by combining element hashes
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare tag against float
    je obj_hash_float  # floats hash like CPython (ints stay consistent)
    jmp abort_type  # lists, dicts, and sets are unhashable, like CPython
obj_hash_int:  # int payload is already a good hash
    mov rax, [rdi + 16]  # rax = boxed value at offset 16
    cmp rax, -1  # CPython reserves -1 as the error sentinel (never a hash)
    jne obj_hash_int_done  # any other value hashes to itself
    mov rax, -2  # hash(-1) is -2 in CPython; doubles as the set dummy guard
obj_hash_int_done:  # rax = hash
    ret  # return hash in rax
obj_hash_bool:  # bool payload is 0/1, matching CPython hash(True) == 1
    mov rax, [rdi + 16]  # rax = boxed value at offset 16
    ret  # return hash in rax
obj_hash_none:  # None hashes by CPython's pointer hash of the singleton
    mov eax, 0xfca86420  # _Py_HashPointer(&None) as pinned by CPython 3.14 here
    ret  # (non-PIE static address, stable per build; re-derive with print(hash(None)))
obj_hash_str:  # FNV-1a over the string bytes (order-sensitive, stable)
    push rbx  # save callee-saved rbx (leaf body, keeps frame aligned)
    push r12  # save callee-saved r12
    mov rbx, [rdi + 24]  # rbx = string data pointer
    mov r12, [rdi + 16]  # r12 = byte length
    movabs rax, 0xcbf29ce484222325  # FNV offset basis for 64-bit
    test r12, r12  # empty string hashes to the basis itself
    jz obj_hash_str_done  # skip the loop for ""
obj_hash_str_loop:  # one xor-multiply per byte
    xor al, [rbx]  # fold the next byte into the low byte
    mov rcx, 0x100000001b3  # FNV prime for 64-bit (wraps mod 2^64, by design)
    imul rax, rcx  # multiply by the prime
    inc rbx  # advance byte pointer
    dec r12  # count down remaining bytes
    jnz obj_hash_str_loop  # hash the next byte
obj_hash_str_done:  # rax = FNV-1a of the bytes
    cmp rax, -1  # CPython reserves -1 as the error sentinel (never a hash)
    jne obj_hash_str_ret  # any other value is the hash
    mov rax, -2  # -1 maps to -2, exactly like CPython's unicode hash
obj_hash_str_ret:  # rax = hash
    pop r12  # restore callee-saved r12
    pop rbx  # restore callee-saved rbx
    ret  # return hash in rax

obj_hash_tuple:  # rdi = borrowed tuple -> rax = u64 hash (aborts TypeError)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # pad: 6 pushes leave rsp % 16 == 8, calls need 0
    mov rbx, rdi  # rbx keeps borrowed tuple (survives the recursion below)
    mov r12, [rbx + 16]  # r12 keeps element count
    mov r13, [rbx + 32]  # r13 keeps item buffer base
    xor r14d, r14d  # r14d zeroes element index i
    movabs r15, 2870177450012600261  # acc = XXPRIME_5, like CPython tuple_hash
    jmp obj_hash_tuple_test  # enter the element loop
obj_hash_tuple_loop:  # one xxHash lane per element hash
    mov rdi, [r13 + r14*8]  # rdi = borrowed element i
    call obj_hash  # rax = lane (never -1: our hashers map it away or abort)
    movabs rcx, 14029467366897019727  # rcx = XXPRIME_2
    imul rax, rcx  # lane *= PRIME_2 (wraps mod 2^64, like C unsigned)
    add r15, rax  # acc += lane * PRIME_2
    mov rax, r15  # rax = acc for the rotate
    rol rax, 31  # acc = rotl31(acc): one instruction on x86
    movabs rcx, 11400714785074694791  # rcx = XXPRIME_1
    imul rax, rcx  # acc *= PRIME_1
    mov r15, rax  # acc updated
    inc r14  # advance to the next element
obj_hash_tuple_test:  # loop while i < count
    cmp r14, r12  # compare index against count
    jl obj_hash_tuple_loop  # hash the next element
    mov rax, r12  # rax = element count
    movabs rcx, 2870177450012600261  # rcx = XXPRIME_5
    xor rcx, 3527539  # PRIME_5 ^ 3527539 keeps the historical hash(())
    xor rax, rcx  # rax = len ^ (PRIME_5 ^ 3527539)
    add r15, rax  # acc += the mangled length
    mov rax, r15  # rax = combined hash
    cmp rax, -1  # -1 is the error sentinel, never a hash
    jne obj_hash_tuple_done  # any other value is the hash
    mov rax, 1546275796  # fixed substitute, exactly like CPython
obj_hash_tuple_done:  # rax = hash
    add rsp, 8  # drop the alignment pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return hash in rax

dict_lookup:  # rdi = borrowed dict, rsi = u64 hash, rdx = borrowed key
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] = bucket index, [rsp+8] = owned eq bool
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r14, rsi  # r14 keeps hash (survives the eq calls below)
    mov r15, rdx  # r15 keeps borrowed search key (survives the eq calls)
    mov r12, [rbx + 32]  # r12 keeps index buffer base
    mov r13, [rbx + 40]  # r13 keeps entry buffer base
    mov rax, [rbx + 24]  # rax = capacity for the mask
    dec rax  # mask = cap - 1 (cap is always a power of two)
    mov [rsp + 8], rax  # park the mask (capacity is stable: no grow mid-probe)
    and rax, r14  # rax = start bucket = hash & mask
dict_lookup_probe:  # linear probing: an empty slot ends the search
    mov [rsp], rax  # spill bucket index (the eq call below clobbers rax)
    mov rcx, [r12 + rax*8]  # rcx = index slot (0 = empty)
    test rcx, rcx  # empty bucket?
    jz dict_lookup_miss  # key is not in the dict
    dec rcx  # rcx = 0-based entry number
    imul rcx, rcx, 24  # rcx = byte offset of the entry
    lea rcx, [r13 + rcx]  # rcx = entry address
    mov rdx, [rcx + 8]  # rdx = stored key object (borrowed)
    cmp rdx, r15  # identical pointers are always equal (small-int singletons hit here, as does `for k in d: d[k]`)
    je dict_lookup_hit  # same object: skip the eq call entirely
    cmp qword ptr [rcx], r14  # compare stored hash against search hash
    jne dict_lookup_next  # different hash cannot be our key
    mov rdi, rdx  # rdi = stored key object (borrowed for eq)
    mov rsi, r15  # rsi = search key object (borrowed for eq)
    call obj_eq  # rax = owned immortal bool (eq_true/eq_false only ever return True/False singletons)
    # No decref, spill, or reload: the result is provably immortal, so
    # releasing it would be a no-op call and the pointer survives whole.
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the keys compared equal
    je dict_lookup_hit  # equal keys: the spilled bucket is ours
dict_lookup_next:  # advance one bucket, wrapping with the mask
    mov rax, [rsp]  # rax reloads spilled bucket index
    inc rax  # next bucket index
    and rax, [rsp + 8]  # wrap around the table with the parked mask
    jmp dict_lookup_probe  # test the next bucket
dict_lookup_hit:  # recompute the entry address from the spilled bucket
    mov rax, [rsp]  # rax = winning bucket index
    mov rcx, [r12 + rax*8]  # rcx = index slot value
    dec rcx  # rcx = 0-based entry number
    imul rcx, rcx, 24  # rcx = byte offset of the entry
    lea rax, [r13 + rcx]  # rax = entry address (hash/key/val run)
    jmp dict_lookup_ret  # hit: entry pointer in rax
dict_lookup_miss:  # empty bucket: key absent
    xor eax, eax  # rax = NULL signals "not found"
dict_lookup_ret:  # rax = entry address or NULL
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

dict_grow:  # rdi = borrowed dict with len == cap: double and rehash
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, [rbx + 24]  # r12 = old cap
    mov r13, [rbx + 16]  # r13 = live length (all entries move over)
    mov r14, [rbx + 32]  # r14 = old index buffer (leaked below, by design)
    mov r15, [rbx + 40]  # r15 = old entry buffer (leaked below, by design)
    shl r12, 1  # new cap = old cap * 2 (stays a power of two)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov [rbx + 24], r12  # publish new cap before any abort can strand us
    mov rdi, r12  # rdi = new cap for byte math
    shl rdi, 3  # rdi = new index bytes (cap * 8)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    call alloc_raw  # rax = fresh index buffer (or aborts MemoryError)
    mov [rbx + 32], rax  # install new index buffer at offset 32
    mov rdi, rax  # rdi = buffer to zero
    mov rcx, r12  # rcx = new cap slot count
    xor eax, eax  # zero register for stosq
    cld  # store moves forward
    rep stosq  # 0 means empty in every fresh index slot
    mov rax, r12  # rax = new cap for entry math
    imul rax, rax, 3  # rax = new cap times 3 qwords per entry
    shl rax, 3  # rax = new entry bytes (cap * 24)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact entry bytes
    call alloc_raw  # rax = fresh entry buffer (or aborts MemoryError)
    mov [rbx + 40], rax  # install new entry buffer at offset 40
    xor r12d, r12d  # r12d zeroes the rehash cursor
    jmp dict_grow_test  # enter the rehash loop
dict_grow_loop:  # move old entry r12 into the fresh tables
    mov rax, r12  # rax = entry number
    imul rax, rax, 24  # rax = byte offset in the OLD buffer
    add rax, r15  # rax = old entry address
    mov rsi, [rax]  # rsi = stored hash
    mov rdx, [rax + 8]  # rdx = stored key (borrowed for the walk below)
    mov rcx, [rax + 16]  # rcx = stored value (borrowed for the walk below)
    mov rax, [rbx + 24]  # rax reloads new cap for the mask
    dec rax  # mask = cap - 1
    and rax, rsi  # rax = start bucket in the NEW table
    mov rdi, [rbx + 32]  # rdi = new index base (no calls below, stays put)
dict_grow_probe:  # linear probe in the fresh (emptier) table
    cmp qword ptr [rdi + rax*8], 0  # empty slot?
    je dict_grow_place  # found the new home
    inc rax  # next bucket
    mov r10, [rbx + 24]  # r10 reloads new cap (caller-saved: no calls here)
    dec r10  # mask = cap - 1
    and rax, r10  # wrap around the new table
    jmp dict_grow_probe  # test the next bucket
dict_grow_place:  # write index + entry for old entry r12
    mov r10, [rbx + 40]  # r10 reloads new entry base (caller-saved: no calls)
    imul r11, r12, 24  # r11 = byte offset of slot r12
    add r11, r10  # r11 = new entry address
    mov [r11], rsi  # hash travels with its entry
    mov [r11 + 8], rdx  # key pointer moves (ownership moves with it)
    mov [r11 + 16], rcx  # value pointer moves (ownership moves with it)
    lea r10, [r12 + 1]  # 1-based slot value for the index
    mov [rdi + rax*8], r10  # publish index: bucket -> slot
    inc r12  # advance rehash cursor
dict_grow_test:  # loop while cursor < live length
    cmp r12, r13  # compare cursor against entry count
    jl dict_grow_loop  # rehash the next entry
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (dict now roomier, contents identical)

# ---- range_new: range(start, stop, step) as a lazy sequence -------------------
# A range is a 40-byte header (refcnt/type/len/start/step) with no buffer:
# elements are computed on access as start + i*step. Length follows
# CPython exactly: step 0 aborts ValueError, and a range that would run
# the wrong way is empty (len 0).
.globl range_new
.type range_new, @function
range_new:  # rdi/rsi/rdx = borrowed start/stop/step ints -> new owned range
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed start
    mov r12, rsi  # r12 keeps borrowed stop
    mov r13, rdx  # r13 keeps borrowed step
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [rbx + 8]  # rax = start tag at offset 8
    cmp rax, rcx  # compare start tag against int
    jne abort_type  # non-int range bounds are a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = stop tag at offset 8
    cmp rax, rcx  # compare stop tag against int
    jne abort_type  # non-int range bounds are a TypeError, like CPython
    mov rax, [r13 + 8]  # rax = step tag at offset 8
    cmp rax, rcx  # compare step tag against int
    jne abort_type  # non-int range bounds are a TypeError, like CPython
    mov r14, [r13 + 16]  # r14 = raw step value
    test r14, r14  # step 0 has no meaning, in CPython or here
    jz abort_value  # range() with step 0 is a ValueError
    mov rax, [r12 + 16]  # rax = raw stop value
    sub rax, [rbx + 16]  # rax = span = stop - start (may overflow: checked next)
    jo abort_overflow  # absurd spans overflow instead of wrapping
    cmp r14, 0  # which way does this range run?
    jg range_new_pos  # positive step: nonempty only when span > 0
    cmp rax, 0  # negative step: nonempty only when span < 0
    jge range_new_empty  # span >= 0 with a negative step: empty
    neg rax  # rax = -span as u64 (wraps fine: unsigned view, always exact)
    mov rcx, r14  # rcx = step for the stride below
    neg rcx  # rcx = -step as u64 stride (wraps fine: always exact)
    jmp range_new_div  # divide magnitude by stride, rounding up
range_new_pos:  # step > 0: nonempty only when span > 0
    cmp rax, 0  # span > 0?
    jle range_new_empty  # span <= 0 means an empty range
    mov rcx, r14  # rcx = positive stride (fits: step > 0 and int-like)
range_new_div:  # rax = magnitude > 0, rcx = stride >= 1: len = ceil(mag/stride)
    xor edx, edx  # clear high half for unsigned divide
    div rcx  # rax = quotient, rdx = remainder (unsigned: always exact here)
    test rdx, rdx  # exact multiple?
    jz range_new_have_len  # no remainder: quotient is the length
    inc rax  # round up: q+1 <= magnitude, so this wraps only for len 2**63
    jo abort_overflow  # a 2**63-long range does not fit i64: abort like other overflows
range_new_have_len:  # rax = element count (fits: at most the magnitude + 1)
    mov r15, rax  # r15 = length
    jmp range_new_fill  # length settled, build the header
range_new_empty:  # wrong-way range: canonical empty range
    xor r15d, r15d  # r15 = 0 elements
range_new_fill:  # r15 = element count; inputs still owned in rbx/r12/r13
    mov rax, [r12 + 16]  # rax = raw stop value (kept: stop prints verbatim)
    sub rsp, 16  # scratch slot for stop (keeps 16-byte alignment: 48+16=64)
    mov [rsp], rax  # park stop across the header allocation below
    mov rax, [rip + free_range_hdr]  # rax = recycled 48-byte header, if any
    test rax, rax  # check whether the free list has one
    jz range_new_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_range_hdr], rcx  # pop used header off the free list
    jmp range_new_box  # skip bump path, fill the recycled header
range_new_bump:  # no recycled header, allocate a fresh 48-byte header
    mov rdi, 48  # arg = header bytes: refcnt type len start stop step
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
range_new_box:  # rax = header; len in r15, stop parked, start/step in objs
    mov r12, rax  # r12 = new header (stop object dead: value is parked)
    mov qword ptr [r12], 1  # refcnt = 1: caller owns the new range
    lea rcx, [rip + type_range]  # range tag
    mov [r12 + 8], rcx  # store type pointer at offset 8
    mov [r12 + 16], r15  # store len at offset 16
    mov rax, [rbx + 16]  # rax = start value (rbx untouched since entry)
    mov [r12 + 24], rax  # store start at offset 24
    mov rax, [r13 + 16]  # rax = step value (r13 untouched since entry)
    mov [r12 + 32], rax  # store step at offset 32
    mov rax, [rsp]  # rax = parked stop value
    mov [r12 + 40], rax  # store stop at offset 40
    mov rax, r12  # rax = new owned range
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned range in rax

# ---- obj_getitem / obj_setitem: type-dispatched element access --------------
# The compiler calls these for every `a[i]` and `a[i] = v`, whatever `a`
# is. Lists and tuples bounds-check, dicts hash and look up, strings
# slice one char; anything else aborts TypeError, like CPython. Stores
# into strings, tuples, and ranges abort TypeError (immutable, like
# CPython).
obj_getitem:  # rdi = borrowed container, rsi = borrowed index/key
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed index/key
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_getitem_list  # lists index with bounds checks
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_getitem_list  # tuples share the 40-byte layout and bounds rule
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je obj_getitem_dict  # dicts hash and look up
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_getitem_str  # strings slice one char
    lea rcx, [rip + type_range]  # range tag?
    cmp rax, rcx  # compare tag against range
    je obj_getitem_range  # ranges compute start + i*step
    jmp abort_type  # ints/bools/None are not subscriptable, like CPython
obj_getitem_list:  # list path: int-like index, negative counts from the end
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je obj_getitem_list_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int list indices are a TypeError, like CPython
obj_getitem_list_have:  # index is int-like
    mov rax, [r12 + 16]  # rax = raw index value
    test rax, rax  # negative counts from the end, like CPython
    jns obj_getitem_list_bound  # non-negative needs no shift
    add rax, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError
obj_getitem_list_bound:  # rax = adjusted index
    cmp rax, [rbx + 16]  # compare index against len
    jae abort_index  # past-the-end is an IndexError
    mov rcx, [rbx + 32]  # rcx = items buffer pointer
    mov rdi, [rcx + rax*8]  # rdi = borrowed element at items[index]
    call aython_incref  # incref element, owned copy returns in rax
    jmp obj_getitem_ret  # element owned, join the exit
obj_getitem_dict:  # dict path: hash, then probe
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz abort_key  # missing key is a KeyError, like CPython
    mov rdi, [rax + 16]  # rdi = borrowed value at entry offset 16
    call aython_incref  # incref value, owned copy returns in rax
    jmp obj_getitem_ret  # value owned, join the exit
obj_getitem_str:  # str path: int index, 0 <= i < len, one-char slice
    mov rdi, rbx  # arg1 = borrowed str for str_index
    mov rsi, r12  # arg2 = borrowed index for str_index
    call str_index  # rax = new owned 1-char str (aborts IndexError/TypeError)
    jmp obj_getitem_ret  # char owned, join the exit
obj_getitem_range:  # range path: computed element, same bounds as lists
    mov rdi, rbx  # arg1 = borrowed range for range_at
    mov rsi, r12  # arg2 = borrowed index for range_at
    call range_at  # rax = new owned boxed int (aborts IndexError/TypeError)
obj_getitem_ret:  # rax = owned element either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned element in rax
.globl obj_getitem
.type obj_getitem, @function

# ---- unpack_getitem: positional element access for unpacking ------------------
# Like obj_getitem, except dicts yield their keys by position (insertion
# order) and sets their elements by table position instead of looking
# the index up as a key. Unpacking ``a, b = d`` binds dict keys in CPython too (iteration yields keys), so both the
# assignment and the for-target unpack paths call this instead of
# obj_getitem. Anything else dispatches exactly like obj_getitem.
.globl unpack_getitem  # export for generated unpacking code
.type unpack_getitem, @function  # mark symbol as a function
unpack_getitem:  # rdi = borrowed container, rsi = borrowed int index
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed index object
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je unpack_getitem_dict  # dicts yield keys by position when unpacked
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je unpack_getitem_set  # sets yield table-order elements when unpacked
    mov rdi, rbx  # arg1 = container (helper borrows it)
    mov rsi, r12  # arg2 = index (helper borrows it)
    call obj_getitem  # rax = owned element (lists/tuples/strs/ranges)
    jmp unpack_getitem_ret  # element owned, join the exit
unpack_getitem_dict:  # dict path: positional key access
    mov rdi, rbx  # arg1 = dict (helper borrows it)
    mov rsi, r12  # arg2 = index (helper borrows it)
    call dict_key_at  # rax = owned key at position i
    jmp unpack_getitem_ret  # join the exit
unpack_getitem_set:  # set path: positional table-order access
    mov rdi, rbx  # arg1 = set (helper borrows it)
    mov rsi, r12  # arg2 = index (helper borrows it)
    call set_at  # rax = owned element at table position i
unpack_getitem_ret:  # rax = owned element either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned element in rax

obj_setitem:  # rdi = container, rsi = index/key, rdx = value (all borrowed)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed index/key
    mov r13, rdx  # r13 keeps borrowed new value
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_setitem_list  # lists bounds-check and replace in place
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je obj_setitem_dict  # dicts replace or insert
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je abort_type  # tuples are immutable (like CPython), abort TypeError
    jmp abort_type  # strings and ranges are immutable (like CPython); rest unsubscriptable
obj_setitem_list:  # list path: incref-new before decref-old (self-assign safe)
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je obj_setitem_list_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int list indices are a TypeError, like CPython
obj_setitem_list_have:  # index is int-like
    mov rax, [r12 + 16]  # rax = raw index value
    test rax, rax  # negative counts from the end, like CPython
    jns obj_setitem_list_bound  # non-negative needs no shift
    add rax, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError
obj_setitem_list_bound:  # rax = adjusted index
    cmp rax, [rbx + 16]  # compare index against len
    jae abort_index  # past-the-end is an IndexError
    mov r14, [rbx + 32]  # r14 keeps items buffer pointer
    mov r15, [r14 + rax*8]  # r15 keeps old element being replaced
    mov [r14 + rax*8], r13  # items[index] holds new value pointer first
    mov rdi, r13  # arg = new value for ownership
    call aython_incref  # incref new value first, keeps self-assign safe
    mov rdi, r15  # arg = old element to release
    call aython_decref  # decref old element, frees it if last owner
    jmp obj_setitem_ret  # slot now owns the new value, join the exit
obj_setitem_dict:  # dict path: hash, grow if full, replace or insert
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov r14, rax  # r14 keeps hash (survives the calls below)
    mov rax, [rbx + 16]  # rax = current length
    cmp rax, [rbx + 24]  # full? (len == cap)
    jne obj_setitem_nogrow  # room left, no rehash needed
    mov rdi, rbx  # arg = borrowed dict to grow
    call dict_grow  # double capacity, rehash in place (no-op when empty)
obj_setitem_nogrow:  # capacity guaranteed, probe for the key
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rsi, r14  # arg2 = hash for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jnz obj_setitem_replace  # key exists: swap the value in place
    mov rdi, rbx  # arg1 = borrowed dict for the insert
    mov rsi, r14  # arg2 = hash for the insert
    mov rdx, r12  # arg3 = borrowed key (dict takes its own incref)
    mov rcx, r13  # arg4 = borrowed value (dict takes its own incref)
    call dict_insert_fresh  # insert; assumes absent with room
    jmp obj_setitem_ret  # inserted, join the exit
obj_setitem_replace:  # key exists: swap values, keep the slot
    mov r14, [rax + 16]  # r14 keeps old value being replaced
    mov [rax + 16], r13  # entry value = new value pointer first
    mov rdi, r13  # arg = new value for ownership
    call aython_incref  # dict owns one reference to the new value
    mov rdi, r14  # arg = old value to release
    call aython_decref  # decref old value, frees it if last owner
obj_setitem_ret:  # store complete, nothing returned
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)
.globl obj_setitem
.type obj_setitem, @function

dict_insert_fresh:  # rdi = dict, rsi = hash, rdx = key, rcx = val (all borrowed)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] = bucket, [rsp+8] = value (keeps 16-aligned)
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r14, rsi  # r14 keeps hash (survives everything below)
    mov r15, rdx  # r15 keeps borrowed key for the element copy
    mov [rsp + 8], rcx  # spill value: the probe loop below needs rcx
    mov r12, [rbx + 32]  # r12 keeps index buffer base
    mov r13, [rbx + 40]  # r13 keeps entry buffer base
    mov r11, [rbx + 24]  # r11 = capacity for the mask (stable: no grow here)
    dec r11  # r11 = mask (cap is always a power of two)
    mov r10, r14  # r10 = start bucket = hash & mask... (see next line)
    and r10, r11  # ...masked (r10/r11 are caller-saved but no calls in probe)
dict_insert_probe:  # linear probe for the first empty slot
    mov rax, [r12 + r10*8]  # rax = index slot (0 = empty)
    test rax, rax  # empty bucket?
    jz dict_insert_found  # absent key always terminates here
    inc r10  # next bucket index
    and r10, r11  # wrap around the table
    jmp dict_insert_probe  # test the next bucket
dict_insert_found:  # winning bucket in r10: fill the next dense slot
    mov [rsp], r10  # spill bucket (incref calls below clobber r10)
    mov rax, [rbx + 16]  # rax = entry_no = len
    imul rax, rax, 24  # rax = byte offset of the new entry
    add rax, r13  # rax = new entry address
    mov [rax], r14  # hash travels with its entry
    mov [rax + 8], r15  # key pointer (ownership taken below)
    mov rdi, r15  # arg = key for ownership
    call aython_incref  # dict owns one reference to the key
    mov rax, [rbx + 16]  # rax recomputes entry_no (calls clobbered rax)
    imul rax, rax, 24  # rax = byte offset again
    add rax, r13  # rax = new entry address again
    mov rdi, [rsp + 8]  # arg = value for ownership
    mov [rax + 16], rdi  # value pointer stored (slot was empty: safe)
    call aython_incref  # dict owns one reference to the value
    mov rax, [rbx + 16]  # rax = entry_no = len (not yet incremented)
    inc rax  # 1-based slot value for the index (0 means empty)
    mov rcx, [rsp]  # rcx = winning bucket index
    mov [r12 + rcx*8], rax  # publish index: bucket -> slot
    inc qword ptr [rbx + 16]  # len grows by one
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- dict_key_at: positional key access for iteration ----------------------------
# for k in d walks positions 0..len-1, where CPython yields keys in
# insertion order. Dense entries already sit in that order, so this is a
# bounds-checked load plus incref — no hashing, no probing.
dict_key_at:  # rdi = borrowed dict, rsi = borrowed int index -> new owned key
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, rsi  # r12 keeps borrowed index object
    lea rcx, [rip + type_dict]  # dict tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # dispatch guarantees dict, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    jne abort_type  # non-int positions are a TypeError, like CPython
    mov rax, [r12 + 16]  # rax = raw position value
    test rax, rax  # positions count from zero, like sequence indices
    js abort_index  # negative position is an IndexError
    cmp rax, [rbx + 16]  # compare position against entry count
    jae abort_index  # past-the-end is an IndexError
    imul rax, rax, 24  # rax = byte offset of the entry (3 qwords each)
    add rax, [rbx + 40]  # rax = entry address in the dense buffer
    mov rdi, [rax + 8]  # rdi = borrowed key at offset 8
    call aython_incref  # incref key, owned copy returns in rax
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned key in rax
.globl dict_key_at
.type dict_key_at, @function

# ---- range_at: computed element access, no buffer --------------------------------
# Elements are start + i*step, computed on the fly. The only stored state
# is (len, start, step) in the header; nothing is ever allocated per read.
range_at:  # rdi = borrowed range, rsi = borrowed int -> new owned int
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed range
    mov r12, rsi  # r12 keeps borrowed index object
    lea rcx, [rip + type_range]  # range tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against range
    jne abort_type  # dispatch guarantees range, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je range_at_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int indices are a TypeError, like CPython
range_at_have:  # index is int-like
    mov rax, [r12 + 16]  # rax = raw index value
    test rax, rax  # negative counts from the end, like CPython
    jns range_at_bound  # non-negative needs no shift
    add rax, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError
range_at_bound:  # rax = adjusted index
    cmp rax, [rbx + 16]  # compare index against len
    jae abort_index  # past-the-end is an IndexError
    imul rax, [rbx + 32]  # rax = index * step (jo on absurd values)
    jo abort_overflow  # absurd products overflow instead of wrapping
    add rax, [rbx + 24]  # rax = start + index * step (jo below)
    jo abort_overflow  # absurd sums overflow instead of wrapping
    mov rdi, rax  # arg = raw computed value
    call int_new  # rax = new owned boxed int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned int in rax
.globl range_at
.type range_at, @function

# ---- range_slice: r[lo:hi] with CPython clamping ----------------------------------
# Bounds clamp into [0, len] exactly like list and str slices; the result
# keeps the same step, so slicing never materializes the elements.
range_slice:  # rdi = range, rsi = lo obj, rdx = hi obj (all borrowed) -> new range
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed range
    mov r12, rsi  # r12 keeps borrowed lo
    mov r13, rdx  # r13 keeps borrowed hi
    lea rcx, [rip + type_range]  # range tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against range
    jne abort_type  # dispatch guarantees range, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = lo tag at offset 8
    cmp rax, rcx  # compare lo tag against int
    je range_slice_lo_ok_tag  # plain int bound, read its value below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_slice_lo_ok_tag:  # lo is int-like
    mov rax, [r13 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je range_slice_bounds_ok  # plain int bound, read values below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_slice_bounds_ok:  # both bounds are int-like
    mov r12, [r12 + 16]  # r12 = raw lo value
    mov r13, [r13 + 16]  # r13 = raw hi value
    mov rax, [rbx + 16]  # rax = range length for clamping
    test r12, r12  # negative lo counts from the end, like CPython
    jns range_slice_lo_ok  # non-negative lo needs no shift
    add r12, rax  # lo += len
range_slice_lo_ok:  # r12 shifted, possibly still negative
    test r13, r13  # negative hi counts from the end, like CPython
    jns range_slice_hi_ok  # non-negative hi needs no shift
    add r13, rax  # hi += len
range_slice_hi_ok:  # r12/r13 shifted, now clamp both into [0, len]
    test r12, r12  # lo below zero?
    jns range_slice_lo_clamped  # non-negative lo is already in range
    xor r12d, r12d  # lo clamps to 0
range_slice_lo_clamped:  # lo in [0, ...], now cap it at len
    cmp r12, rax  # compare lo against length
    cmova r12, rax  # lo above len clamps to len
    test r13, r13  # hi below zero?
    jns range_slice_hi_clamped  # non-negative hi is already in range
    xor r13d, r13d  # hi clamps to 0
range_slice_hi_clamped:  # hi in [0, ...], now cap it at len
    cmp r13, rax  # compare hi against length
    cmova r13, rax  # hi above len clamps to len
range_slice_compute:  # r12 = clamped lo, r13 = clamped hi, rbx = range
    mov r14, [rbx + 32]  # r14 = step (survives everything: callee-saved)
    mov rax, r12  # rax = lo for the offset math
    imul rax, r14  # rax = lo * step (jo below)
    jo abort_overflow  # absurd products overflow instead of wrapping
    add rax, [rbx + 24]  # rax = new start = start + lo * step (jo below)
    jo abort_overflow  # absurd sums overflow instead of wrapping
    mov r15, rax  # r15 = new start value
    sub r13, r12  # r13 = out count (hi - lo); may be <= 0
    cmp r13, 0  # empty when lo >= hi
    jle range_slice_empty  # inverted or empty range: stop = new start
    mov rax, r13  # rax = out count
    imul rax, r14  # rax = len * step (jo below)
    jo abort_overflow  # absurd products overflow instead of wrapping
    add rax, r15  # rax = stop = new start + len * step (jo below)
    jo abort_overflow  # absurd sums overflow instead of wrapping
    mov r12, rax  # r12 = stop value
    jmp range_slice_build  # fill a header: start=r15, len=r13, step=r14, stop=r12
range_slice_empty:  # empty or inverted range: length 0, stop = new start
    mov r12, r15  # stop = new start (CPython shows the clamped position)
    xor r13d, r13d  # r13 = 0 elements
range_slice_build:  # r15 = start, r13 = len, r14 = step, r12 = stop: box it
    sub rsp, 32  # scratch: [rsp+0]=start [rsp+8]=len [rsp+16]=step [rsp+24]=stop
    mov [rsp], r15  # park start across the alloc call
    mov [rsp + 8], r13  # park len across the alloc call
    mov [rsp + 16], r14  # park step across the alloc call
    mov [rsp + 24], r12  # park stop across the alloc call
    mov rax, [rip + free_range_hdr]  # rax = recycled 48-byte header, if any
    test rax, rax  # check whether the free list has one
    jz range_slice_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_range_hdr], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (range no longer needed below)
    jmp range_slice_fill  # skip bump path, fill the recycled header
range_slice_bump:  # no recycled header, allocate a fresh 48-byte header
    mov rdi, 48  # arg = header bytes: refcnt type len start stop step
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
range_slice_fill:  # rbx = header; everything else parked on the stack
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new range
    lea rcx, [rip + type_range]  # range tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov rax, [rsp + 8]  # rax = parked len
    mov [rbx + 16], rax  # store len at offset 16
    mov rax, [rsp]  # rax = parked start
    mov [rbx + 24], rax  # store start at offset 24
    mov rax, [rsp + 16]  # rax = parked step
    mov [rbx + 32], rax  # store step at offset 32
    mov rax, [rsp + 24]  # rax = parked stop
    mov [rbx + 40], rax  # store stop at offset 40
    mov rax, rbx  # rax = new owned sliced range
    add rsp, 32  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned range in rax
.globl range_slice
.type range_slice, @function
# ---- list_repeat / list_concat (static helpers for + and *) ------------------
# Sequence semantics, like CPython: [1,2]*3 repeats, [1]+[2] concatenates.
# list_repeat takes (list, count-object) in (rdi, rsi); the count must be
# int-like and non-positive counts yield an empty list. list_concat takes
# two borrowed lists. Both return a new owned list. Buffers are sized
# exactly (cap == len) and item buffers stay caller-managed: a zero-size
# result delegates to list_new so the capacity-8 invariant append relies
# on always holds.
list_repeat:  # rdi = borrowed list, rsi = borrowed count object
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed list
    mov rax, [rbx + 8]  # rax loads list tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # dispatch guaranteed a list, re-check defensively
    jne abort_type  # anything else is a TypeError
    mov rax, [rsi + 8]  # rax loads count tag at offset 8
    lea rcx, [rip + type_int]  # int counts pass
    cmp rax, rcx
    je repeat_have_count  # plain int count, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx
    jne abort_type  # [x] * None is a TypeError in CPython too
repeat_have_count:  # count object is int-like
    mov r12, [rsi + 16]  # r12 holds raw count value
    test r12, r12  # non-positive counts repeat to nothing
    jle repeat_empty  # zero or negative: fresh empty list
    mov rax, [rbx + 16]  # rax loads list length at offset 16
    imul rax, r12  # total slots = len * count
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov r13, rax  # r13 holds total element count
    test r13, r13  # empty source repeats to nothing
    jz repeat_empty  # same clean empty list as above
    mov rax, r13  # rax holds total for byte math
    shl rax, 3  # bytes = total * 8 slots
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r12, rax  # r12 holds new buffer base (count no longer needed)
    xor r14d, r14d  # r14d zeroes copy index c
    mov r15, [rbx + 32]  # r15 holds source item buffer (stable across calls)
repeat_copy:  # one owned incref per destination slot
    cmp r14, r13  # check copy index against total
    jae repeat_fill  # every slot written, build the header
    mov rax, r14  # rax holds flat copy index
    xor edx, edx  # clear high half for divide
    mov rcx, [rbx + 16]  # rcx reloads source length each pass
    div rcx  # rdx = copy index mod length (source position)
    mov rax, [r15 + rdx*8]  # rax loads source element pointer
    mov [r12 + r14*8], rax  # store element into destination slot
    mov rdi, rax  # arg = element (helper borrows it)
    call aython_incref  # new list owns one reference per slot
    inc r14  # advance copy index
    jmp repeat_copy  # copy next slot
repeat_fill:  # buffer complete: wrap it in a header
    mov rdi, 40  # arg = list header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov qword ptr [rax], 1  # refcnt = 1: caller owns the new list
    lea rcx, [rip + type_list]  # list tag
    mov [rax + 8], rcx  # store type pointer at offset 8
    mov [rax + 16], r13  # len = total repeated elements
    mov [rax + 24], r13  # cap = total as well (exact; append doubles cleanly)
    mov [rax + 32], r12  # items = new buffer
    jmp repeat_ret  # header in rax, skip the empty path
repeat_empty:  # zero/negative count or empty source: canonical empty list
    call list_new  # rax = new owned empty list (cap 8, append-safe)
repeat_ret:  # rax holds the new owned list either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

list_concat:  # rdi/rsi = borrowed left/right lists, returns new owned list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left list
    mov r12, rsi  # r12 keeps borrowed right list
    mov rax, [rbx + 8]  # rax loads left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # dispatch guaranteed lists, re-check defensively
    jne abort_type  # anything else is a TypeError
    mov rax, [r12 + 8]  # rax loads right tag at offset 8
    cmp rax, rcx  # compare right tag against list
    jne abort_type  # anything else is a TypeError
    mov r13, [rbx + 16]  # r13 holds left length
    add r13, [r12 + 16]  # r13 holds total length
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    test r13, r13  # empty + empty needs no buffer math
    jz concat_empty  # canonical empty list keeps append safe
    mov rax, r13  # rax holds total for byte math
    shl rax, 3  # bytes = total * 8 slots
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r14, rax  # r14 holds new buffer base
    mov rsi, [rbx + 32]  # rsi = left items source
    mov rdi, r14  # rdi = new buffer destination
    mov rax, [rbx + 16]  # rax = left length
    mov rcx, rax  # rcx = word count for the copy
    cld  # copy moves forward
    rep movsq  # copy left run into the new buffer
    mov rsi, [r12 + 32]  # rsi = right items source
    lea rdi, [r14 + rax*8]  # rdi = destination after the left run
    mov rax, [r12 + 16]  # rax = right length
    mov rcx, rax  # rcx = word count for the copy
    rep movsq  # copy right run after the left one
    mov r15, r14  # r15 holds buffer base for the incref pass
    xor r14d, r14d  # r14d zeroes slot index
concat_own:  # one owned incref per copied slot
    cmp r14, r13  # check slot index against total
    jae concat_fill  # every slot owned, build the header
    mov rdi, [r15 + r14*8]  # rdi loads copied element pointer
    call aython_incref  # new list owns one reference per slot
    inc r14  # advance slot index
    jmp concat_own  # own the next slot
concat_fill:  # buffer complete: wrap it in a header
    mov rdi, 40  # arg = list header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov qword ptr [rax], 1  # refcnt = 1: caller owns the new list
    lea rcx, [rip + type_list]  # list tag
    mov [rax + 8], rcx  # store type pointer at offset 8
    mov [rax + 16], r13  # len = total elements
    mov [rax + 24], r13  # cap = total as well (exact; append doubles cleanly)
    mov [rax + 32], r15  # items = new buffer
    jmp concat_ret  # header in rax, skip the empty path
concat_empty:  # both lists empty: canonical empty list
    call list_new  # rax = new owned empty list (cap 8, append-safe)
concat_ret:  # rax holds the new owned list either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- list_slice_store: a[lo:hi] = iterable -------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed lo int, rdx = borrowed hi int,
# rcx = borrowed iterable. All borrowed; returns void.
# Bounds clamp into [0, len] exactly like list_substr (negatives shift by
# len, out-of-range clamps, lo >= hi means an empty span). The iterable
# materializes first into a fresh temp list via list_extend (any list_extend
# kind: list/tuple/str/dict/range/set; anything else aborts TypeError there,
# like CPython refusing a non-iterable), so self-stores (a[:] = a) splice
# from an owned snapshot instead of a shifting buffer. The buffer then grows
# by doubling until the new length fits (old buffers leak by design, like
# append), the tail shifts to its final slot (backwards when growing,
# forwards when shrinking), the span fills with incref-new before
# decref-old (self-assign safe), leftover span slots release, and the temp
# list releases. Storing into a non-list aborts TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl list_slice_store  # export for generated code
.type list_slice_store, @function  # mark symbol as a function
list_slice_store:  # rdi = list, rsi = lo, rdx = hi, rcx = iterable (all borrowed)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 56  # scratch: [rsp] = tmp list, +8 = temp base, +16 = i/spill, +24 = veteran spill, +32 = newlen, +40 = overlap, +48 = hi
    mov rbx, rdi  # rbx keeps borrowed list
    mov r15, rcx  # r15 keeps borrowed iterable (no calls before materialization)
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    jne abort_type  # storing a slice into anything else is a TypeError, like CPython
    mov rax, [rsi + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je sstore_lo_ok  # plain int bound, read its value below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
sstore_lo_ok:  # lo is int-like
    mov r12, [rsi + 16]  # r12 = raw lo value
    mov rax, [rdx + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je sstore_hi_ok  # plain int bound, read its value below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
sstore_hi_ok:  # hi is int-like
    mov r13, [rdx + 16]  # r13 = raw hi value
    mov rax, [rbx + 16]  # rax = list length for clamping
    test r12, r12  # negative lo counts from the end, like CPython
    jns sstore_lo_shifted  # non-negative lo needs no shift
    add r12, rax  # lo += len
sstore_lo_shifted:  # r12 shifted, possibly still negative
    test r13, r13  # negative hi counts from the end, like CPython
    jns sstore_hi_shifted  # non-negative hi needs no shift
    add r13, rax  # hi += len
sstore_hi_shifted:  # r12/r13 shifted, now clamp both into [0, len]
    test r12, r12  # lo below zero?
    jns sstore_lo_clamped  # non-negative lo is already in range
    xor r12d, r12d  # lo clamps to 0
sstore_lo_clamped:  # lo in [0, ...], now cap it at len
    cmp r12, rax  # compare lo against length
    cmova r12, rax  # lo above len clamps to len
    test r13, r13  # hi below zero?
    jns sstore_hi_clamped  # non-negative hi is already in range
    xor r13d, r13d  # hi clamps to 0
sstore_hi_clamped:  # hi in [0, ...], now cap it at len
    cmp r13, rax  # compare hi against length
    cmova r13, rax  # hi above len clamps to len
    cmp r12, r13  # inverted when lo > hi: CPython anchors the span at lo
    jbe sstore_span_ok  # no: ordered bounds, span is hi - lo
    mov r13, r12  # hi = lo: empty span at lo (pure insertion there)
sstore_span_ok:  # r12 = lo, r13 = hi with lo <= hi
    mov r14, r13  # r14 = hi for the span math
    sub r14, r12  # r14 = span = hi - lo (0 when lo == hi)
    jmp sstore_span_done  # span in r14, join the materialization
sstore_span_done:  # r12 = lo, r13 = hi, r14 = span
    mov [rsp + 8], r12  # park lo (regs needed below)
    mov [rsp + 16], r13  # park hi
    mov [rsp + 24], r14  # park span
    mov [rsp + 48], r13  # park a second copy of hi (the middle fill reuses r13)
    call list_new  # rax = new owned empty temp list
    mov [rsp], rax  # park the temp (survives the calls below)
    mov rdi, rax  # arg1 = temp list (helper borrows it)
    mov rsi, r15  # arg2 = borrowed iterable
    call list_extend  # temp owns one incref per element (aborts TypeError when unsized)
    mov rax, [rsp]  # rax reloads the temp list
    mov r15, [rax + 16]  # r15 = rhs length n
    mov rax, [rbx + 16]  # rax = list length
    sub rax, [rsp + 24]  # rax = len - span (span <= len, no underflow)
    add rax, r15  # rax = newlen = len - span + n
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov [rsp + 32], rax  # park newlen
    mov r12, [rbx + 24]  # r12 = cap for the growth loop
    test r12, r12  # empty capacity?
    jnz sstore_grow_test  # no: test the fit below
    mov r12, 8  # cap 0 never happens, but start at 8 like list_new
    mov [rbx + 24], r12  # publish the defensive cap
sstore_grow_test:  # loop while cap < newlen
    cmp r12, [rsp + 32]  # compare cap against newlen
    jae sstore_grow_done  # room for the splice, skip the grow path
    shl r12, 1  # double the cap, like append
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov [rbx + 24], r12  # publish new cap into the header
    mov rdi, r12  # rdi = newcap for byte-size math
    shl rdi, 3  # rdi = newcap times 8 bytes
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    call alloc_raw  # rax = fresh bigger buffer (or aborts MemoryError)
    mov r10, rax  # r10 keeps the new buffer (no calls before publish)
    mov r11, [rbx + 32]  # r11 keeps the old buffer pointer
    mov rsi, r11  # copy source: the old buffer
    mov rdi, r10  # copy destination: the new buffer
    mov rcx, [rbx + 16]  # copy the live length (len is untouched by growth)
    cld  # copy moves forward
    rep movsq  # copy every live slot into the new buffer
    mov [rbx + 32], r10  # publish new buffer, old buffer leaks by design
    jmp sstore_grow_test  # test the doubled cap again
sstore_grow_done:  # buffer fits newlen: shift the tail into place
    mov r12, [rsp + 8]  # r12 = clamped lo
    mov r13, [rsp + 16]  # r13 = clamped hi
    mov r14, [rsp + 24]  # r14 = span
    mov rax, [rsp]  # rax reloads the temp list
    mov rax, [rax + 32]  # rax = temp items base
    mov [rsp + 8], rax  # repurpose the lo slot: temp items base (lo dead from here)
    cmp r15, r14  # compare rhs length n against span
    ja sstore_shift_right  # more newcomers than veterans: tail slides up first
    jmp sstore_mid  # fewer or equal: fill the middle before moving the tail
sstore_shift_right:  # more newcomers: tail slides up toward lo+n
    mov r10, [rbx + 32]  # r10 = main items base (stable: no calls in the shift)
    lea rsi, [r10 + r13*8]  # rsi = tail source: &items[hi]
    lea rdi, [r10 + r12*8]  # rdi = &items[lo] for the destination math
    lea rdi, [rdi + r15*8]  # rdi = tail destination: &items[lo+n]
    mov rcx, [rbx + 16]  # rcx = list length for the tail math
    sub rcx, r13  # rcx = tail count = len - hi
    jz sstore_mid  # no tail to move, join the fill path
sstore_shr_loop:  # one pointer copy per tail slot, back to front
    dec rcx  # j = tail - 1 first, down to 0
    mov r11, [rsi + rcx*8]  # r11 = tail element at hi+j
    mov [rdi + rcx*8], r11  # items[lo+n+j] takes it (no refcount move)
    test rcx, rcx  # last slot moved?
    jnz sstore_shr_loop  # move the next slot down
    jmp sstore_mid  # tail placed, join the fill path
sstore_mid:  # tail placed (or still in place): fill the middle with the temp's elements
    mov rax, [rsp]  # rax reloads the temp list
    mov r13, [rax + 32]  # r13 = temp items base (hi dead: reuse r13)
    mov [rsp + 8], r13  # repark it where the calls below cannot clobber it
    mov rcx, r14  # rcx = span for the overlap math
    cmp rcx, r15  # compare span against n
    cmova rcx, r15  # rcx = overlap = min(span, n)
    mov [rsp + 40], rcx  # park the overlap (rcx dies in the calls below)
    mov qword ptr [rsp + 16], 0  # i = 0 in the repurposed hi slot
    jmp sstore_mid_test  # enter the overlap fill
sstore_mid_loop:  # one incref-new/decref-old swap per overlap slot
    mov r10, [rbx + 32]  # r10 reloads the main base (calls clobber r10)
    mov rax, [rsp + 16]  # rax = i
    mov r13, [rsp + 8]  # r13 reloads the temp base (calls clobber r13)
    mov r11, [r13 + rax*8]  # r11 = newcomer = temp[i]
    lea r10, [r10 + r12*8]  # r10 = &items[lo] for the slot math
    mov rdi, [r10 + rax*8]  # rdi = veteran = items[lo+i]
    mov [rsp + 24], rdi  # spill the veteran (span slot now free)
    mov [r10 + rax*8], r11  # items[lo+i] holds the newcomer first
    mov rdi, r11  # arg = newcomer for ownership
    call aython_incref  # incref newcomer first, keeps self-assign safe
    mov rdi, [rsp + 24]  # arg = veteran to release
    call aython_decref  # decref veteran, frees it if last owner
    inc qword ptr [rsp + 16]  # next overlap slot
sstore_mid_test:  # loop while i < overlap
    mov rax, [rsp + 16]  # rax = i
    cmp rax, [rsp + 40]  # compare i against the parked overlap
    jb sstore_mid_loop  # fill the next slot
    cmp r14, r15  # compare span against n
    jbe sstore_extra_new  # span <= n: no veterans left to drop
    mov rax, r15  # extra veterans start where the newcomers end
    mov [rsp + 16], rax  # i = n in the repurposed hi slot
    jmp sstore_eo_test  # enter the veteran release
sstore_eo_loop:  # one decref per leftover span slot
    mov r10, [rbx + 32]  # r10 reloads the main base (calls clobber r10)
    mov rax, [rsp + 16]  # rax = i
    lea r10, [r10 + r12*8]  # r10 = &items[lo] for the slot math
    mov rdi, [r10 + rax*8]  # rdi = leftover veteran at items[lo+i]
    call aython_decref  # the list drops its reference
    inc qword ptr [rsp + 16]  # next leftover slot
sstore_eo_test:  # loop while i < span
    mov rax, [rsp + 16]  # rax = i
    cmp rax, r14  # compare i against span
    jb sstore_eo_loop  # release the next slot
    cmp r15, r14  # compare n against span: is the tail still in place?
    jb sstore_shift_left  # shrink: move the tail down only after the veterans die
    jmp sstore_len  # equal: nothing left to move, join the exit
sstore_shift_left:  # fewer newcomers: tail slides down toward lo+n
    mov r13, [rsp + 48]  # r13 = clamped hi (the middle fill reused r13)
    mov r10, [rbx + 32]  # r10 = main items base (stable: no calls in the shift)
    lea rsi, [r10 + r13*8]  # rsi = tail source: &items[hi]
    lea rdi, [r10 + r12*8]  # rdi = &items[lo] for the destination math
    lea rdi, [rdi + r15*8]  # rdi = tail destination: &items[lo+n]
    mov rcx, [rbx + 16]  # rcx = list length for the tail math
    sub rcx, r13  # rcx = tail count = len - hi
    xor eax, eax  # rax = j = 0, first tail slot
    jmp sstore_shl_test  # enter the forward copy
sstore_shl_loop:  # one pointer copy per tail slot, front to back
    mov r11, [rsi + rax*8]  # r11 = tail element at hi+j
    mov [rdi + rax*8], r11  # items[lo+n+j] takes it (no refcount move)
    inc rax  # advance to the next tail slot
sstore_shl_test:  # loop while j < tail
    cmp rax, rcx  # compare j against the tail count
    jb sstore_shl_loop  # move the next slot up
    jmp sstore_len  # tail placed, join the exit
sstore_extra_new:  # span <= n: leftover newcomers start where veterans end
    cmp r15, r14  # compare n against span
    jbe sstore_len  # equal: nothing left to place
    mov rax, r14  # extra newcomers start where the veterans end
    mov [rsp + 16], rax  # i = span in the repurposed hi slot
    jmp sstore_en_test  # enter the newcomer placement
sstore_en_loop:  # one incref per leftover temp slot
    mov r13, [rsp + 8]  # r13 reloads the temp base (calls clobber r13)
    mov rax, [rsp + 16]  # rax = i
    mov r11, [r13 + rax*8]  # r11 = newcomer = temp[i]
    mov r10, [rbx + 32]  # r10 reloads the main base
    lea r10, [r10 + r12*8]  # r10 = &items[lo] for the slot math
    mov [r10 + rax*8], r11  # items[lo+i] takes it (slot held a dead tail dup)
    mov rdi, r11  # arg = newcomer for ownership
    call aython_incref  # the list owns one reference per placed slot
    inc qword ptr [rsp + 16]  # next leftover slot
sstore_en_test:  # loop while i < n
    mov rax, [rsp + 16]  # rax = i
    cmp rax, r15  # compare i against n
    jb sstore_en_loop  # place the next slot
sstore_len:  # splice complete: publish the length and release the temp
    mov rax, [rsp + 32]  # rax = newlen
    mov [rbx + 16], rax  # len grows or shrinks to newlen
    mov rdi, [rsp]  # arg = temp list to release
    call aython_decref  # release the temp (frees its elements, recycles the header)
    add rsp, 56  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- tuple_repeat / tuple_concat (helpers for + and *) ----------------------
# Tuple semantics match CPython: (1,2)*3 repeats, (1,)+(2,) concatenates.
# tuple_repeat takes (tuple, count-object) in (rdi, rsi); the count must be
# int-like and non-positive counts yield an empty tuple. tuple_concat
# takes two borrowed tuples. Both return a new owned tuple. Buffers are
# sized exactly (cap == len) and item buffers stay caller-managed: a
# zero-size result delegates to tuple_new so the capacity-8 invariant
# display code relies on always holds.
tuple_repeat:  # rdi = borrowed tuple, rsi = borrowed count object
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed tuple
    mov rax, [rbx + 8]  # rax loads tuple tag at offset 8
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # dispatch guaranteed a tuple, re-check defensively
    jne abort_type  # anything else is a TypeError
    mov rax, [rsi + 8]  # rax loads count tag at offset 8
    lea rcx, [rip + type_int]  # int counts pass
    cmp rax, rcx
    je tuple_repeat_have  # plain int count, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx
    jne abort_type  # (x,) * None is a TypeError in CPython too
tuple_repeat_have:  # count object is int-like
    mov r12, [rsi + 16]  # r12 holds raw count value
    test r12, r12  # non-positive counts repeat to nothing
    jle tuple_repeat_empty  # zero or negative: fresh empty tuple
    mov rax, [rbx + 16]  # rax loads tuple length at offset 16
    imul rax, r12  # total slots = len * count
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov r13, rax  # r13 holds total element count
    test r13, r13  # empty source repeats to nothing
    jz tuple_repeat_empty  # same clean empty tuple as above
    mov rax, r13  # rax holds total for byte math
    shl rax, 3  # bytes = total * 8 slots
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r12, rax  # r12 holds new buffer base (count no longer needed)
    xor r14d, r14d  # r14d zeroes copy index c
    mov r15, [rbx + 32]  # r15 holds source item buffer (stable across calls)
tuple_repeat_copy:  # one owned incref per destination slot
    cmp r14, r13  # check copy index against total
    jae tuple_repeat_fill  # every slot written, build the header
    mov rax, r14  # rax holds flat copy index
    xor edx, edx  # clear high half for divide
    mov rcx, [rbx + 16]  # rcx reloads source length each pass
    div rcx  # rdx = copy index mod length (source position)
    mov rax, [r15 + rdx*8]  # rax loads source element pointer
    mov [r12 + r14*8], rax  # store element into destination slot
    mov rdi, rax  # arg = element (helper borrows it)
    call aython_incref  # new tuple owns one reference per slot
    inc r14  # advance copy index
    jmp tuple_repeat_copy  # copy next slot
tuple_repeat_fill:  # buffer complete: wrap it in a header
    mov rdi, 40  # arg = tuple header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov qword ptr [rax], 1  # refcnt = 1: caller owns the new tuple
    lea rcx, [rip + type_tuple]  # tuple tag
    mov [rax + 8], rcx  # store type pointer at offset 8
    mov [rax + 16], r13  # len = total repeated elements
    mov [rax + 24], r13  # cap = total as well (exact; display appends never run here)
    mov [rax + 32], r12  # items = new buffer
    jmp tuple_repeat_ret  # header in rax, skip the empty path
tuple_repeat_empty:  # zero/negative count or empty source: canonical empty tuple
    lea rdi, [rip + empty_tuple]  # arg = shared empty tuple singleton
    call aython_incref  # own a shared ref (no-op inside, kept for uniformity)
tuple_repeat_ret:  # rax holds the new owned tuple either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned tuple in rax

tuple_concat:  # rdi/rsi = borrowed left/right tuples, returns new owned tuple
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed left tuple
    mov r12, rsi  # r12 keeps borrowed right tuple
    mov rax, [rbx + 8]  # rax loads left tag at offset 8
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # dispatch guaranteed tuples, re-check defensively
    jne abort_type  # anything else is a TypeError
    mov rax, [r12 + 8]  # rax loads right tag at offset 8
    cmp rax, rcx  # compare right tag against tuple
    jne abort_type  # anything else is a TypeError
    mov r13, [rbx + 16]  # r13 holds left length
    add r13, [r12 + 16]  # r13 holds total length
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    test r13, r13  # empty + empty needs no buffer math
    jz tuple_concat_empty  # canonical empty tuple keeps display safe
    mov rax, r13  # rax holds total for byte math
    shl rax, 3  # bytes = total * 8 slots
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r14, rax  # r14 holds new buffer base
    mov rsi, [rbx + 32]  # rsi = left items source
    mov rdi, r14  # rdi = new buffer destination
    mov rax, [rbx + 16]  # rax = left length
    mov rcx, rax  # rcx = word count for the copy
    cld  # copy moves forward
    rep movsq  # copy left run into the new buffer
    mov rsi, [r12 + 32]  # rsi = right items source
    lea rdi, [r14 + rax*8]  # rdi = destination after the left run
    mov rax, [r12 + 16]  # rax = right length
    mov rcx, rax  # rcx = word count for the copy
    rep movsq  # copy right run after the left one
    mov r15, r14  # r15 holds buffer base for the incref pass
    xor r14d, r14d  # r14d zeroes slot index
tuple_concat_own:  # one owned incref per copied slot
    cmp r14, r13  # check slot index against total
    jae tuple_concat_fill  # every slot owned, build the header
    mov rdi, [r15 + r14*8]  # rdi loads copied element pointer
    call aython_incref  # new tuple owns one reference per slot
    inc r14  # advance slot index
    jmp tuple_concat_own  # own the next slot
tuple_concat_fill:  # buffer complete: wrap it in a header
    mov rdi, 40  # arg = tuple header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov qword ptr [rax], 1  # refcnt = 1: caller owns the new tuple
    lea rcx, [rip + type_tuple]  # tuple tag
    mov [rax + 8], rcx  # store type pointer at offset 8
    mov [rax + 16], r13  # len = total elements
    mov [rax + 24], r13  # cap = total as well (exact)
    mov [rax + 32], r15  # items = new buffer
    jmp tuple_concat_ret  # header in rax, skip the empty path
tuple_concat_empty:  # both tuples empty: canonical empty tuple
    lea rdi, [rip + empty_tuple]  # arg = shared empty tuple singleton
    call aython_incref  # own a shared ref (no-op inside, kept for uniformity)
tuple_concat_ret:  # rax holds the new owned tuple either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned tuple in rax

# ---- list_substr: a[lo:hi] with CPython clamping ---------------------------------
# Inputs: rdi = borrowed list, rsi = lo obj, rdx = hi obj (all borrowed).
# Negative bounds shift by the length and everything clamps into
# [0, len], exactly like CPython slicing; an empty or inverted range
# yields a fresh empty list. The slice holds its own increfs, so later
# mutation of either list is independent.
list_substr:  # rdi = list, rsi = lo, rdx = hi (all borrowed) -> new owned list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed list
    mov r14, rsi  # r14 keeps borrowed lo object
    mov r15, rdx  # r15 keeps borrowed hi object
    mov rax, [rbx + 8]  # rax = list tag check at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    jne abort_type  # dispatch guarantees list, re-check defensively
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je list_substr_lo_ok_tag  # plain int bound, read its value below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_substr_lo_ok_tag:  # lo is int-like
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je list_substr_bounds_ok  # plain int bound, read values below
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_substr_bounds_ok:  # both bounds are int-like
    mov r12, [r14 + 16]  # r12 = raw lo value
    mov r13, [r15 + 16]  # r13 = raw hi value
    mov rax, [rbx + 16]  # rax = list length for clamping
    test r12, r12  # negative lo counts from the end, like CPython
    jns list_substr_lo_ok  # non-negative lo needs no shift
    add r12, rax  # lo += len
list_substr_lo_ok:  # r12 = shifted lo, possibly still negative
    test r13, r13  # negative hi counts from the end, like CPython
    jns list_substr_hi_ok  # non-negative hi needs no shift
    add r13, rax  # hi += len
list_substr_hi_ok:  # r12/r13 shifted, now clamp both into [0, len]
    test r12, r12  # lo below zero?
    jns list_substr_lo_clamped  # non-negative lo is already in range
    xor r12d, r12d  # lo clamps to 0
list_substr_lo_clamped:  # lo in [0, ...], now cap it at len
    cmp r12, rax  # compare lo against length
    cmova r12, rax  # lo above len clamps to len
    test r13, r13  # hi below zero?
    jns list_substr_hi_clamped  # non-negative hi is already in range
    xor r13d, r13d  # hi clamps to 0
list_substr_hi_clamped:  # hi in [0, ...], now cap it at len
    cmp r13, rax  # compare hi against length
    cmova r13, rax  # hi above len clamps to len
    cmp r12, r13  # empty when lo >= hi, like CPython
    jae list_substr_empty  # inverted or empty range gives []
    mov r14, r13  # r14 = hi bound for the byte math below
    sub r14, r12  # r14 = out element count (hi - lo)
    mov rax, r14  # rax = out count for byte math
    shl rax, 3  # rax = out bytes (count * 8)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r15, rax  # r15 keeps new item buffer
    mov rax, [rbx + 32]  # rax = source items pointer
    lea rsi, [rax + r12*8]  # rsi = copy source at items[lo]
    mov rdi, r15  # rdi = new buffer destination
    mov rcx, r14  # rcx = element count to copy
    cld  # copy moves forward
    rep movsq  # copy the clamped range into the new buffer
    xor r12d, r12d  # r12d zeroes slot index for the incref pass
list_substr_own:  # one owned incref per copied slot
    cmp r12, r14  # compare index against out count
    jae list_substr_fill  # every slot owned, wrap it in a header
    mov rdi, [r15 + r12*8]  # rdi loads copied element pointer
    call aython_incref  # new list owns one reference per slot
    inc r12  # advance slot index
    jmp list_substr_own  # own the next slot
list_substr_fill:  # buffer complete: wrap it in a header
    mov rax, [rip + free_list_head]  # rax = recycled 40-byte header, if any
    test rax, rax  # check whether the free list has one
    jz list_substr_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (list no longer needed below)
    jmp list_substr_box  # skip bump path, fill the recycled header
list_substr_bump:  # no recycled header, allocate a fresh 40-byte header
    mov rdi, 40  # arg = header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
list_substr_box:  # fill reused or fresh header around the buffer
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new list
    lea rcx, [rip + type_list]  # list tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov [rbx + 16], r14  # store out length at offset 16
    mov [rbx + 24], r14  # cap = out count as well (exact; append doubles cleanly)
    mov [rbx + 32], r15  # store items pointer at offset 32
    mov rax, rbx  # rax = new owned sliced list
    jmp list_substr_ret  # header in rax, skip the empty path
list_substr_empty:  # empty or inverted range: canonical empty list
    call list_new  # rax = new owned empty list (cap 8, append-safe)
list_substr_ret:  # rax holds the new owned list either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- tuple_substr: t[lo:hi] with CPython clamping -------------------------------
# Same clamped slicing as lists, but the result is a tuple (like CPython:
# slicing a tuple yields a tuple). Inputs: rdi = borrowed tuple,
# rsi = lo obj, rdx = hi obj (all borrowed).
tuple_substr:  # rdi = tuple, rsi = lo, rdx = hi (all borrowed) -> new owned tuple
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed tuple
    mov r14, rsi  # r14 keeps borrowed lo object
    mov r15, rdx  # r15 keeps borrowed hi object
    mov rax, [rbx + 8]  # rax = tuple tag check at offset 8
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    jne abort_type  # dispatch guarantees tuple, re-check defensively
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    jne abort_type  # non-int bounds are a TypeError, like CPython
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    cmp rax, rcx  # compare hi tag against int (rcx still holds int tag)
    jne abort_type  # non-int bounds are a TypeError, like CPython
    mov r12, [r14 + 16]  # r12 = raw lo value
    mov r13, [r15 + 16]  # r13 = raw hi value
    mov rax, [rbx + 16]  # rax = tuple length for clamping
    test r12, r12  # negative lo counts from the end, like CPython
    jns tuple_substr_lo_ok  # non-negative lo needs no shift
    add r12, rax  # lo += len
tuple_substr_lo_ok:  # r12 = shifted lo, possibly still negative
    test r13, r13  # negative hi counts from the end, like CPython
    jns tuple_substr_hi_ok  # non-negative hi needs no shift
    add r13, rax  # hi += len
tuple_substr_hi_ok:  # r12/r13 shifted, now clamp both into [0, len]
    test r12, r12  # lo below zero?
    jns tuple_substr_lo_clamped  # non-negative lo is already in range
    xor r12d, r12d  # lo clamps to 0
tuple_substr_lo_clamped:  # lo in [0, ...], now cap it at len
    cmp r12, rax  # compare lo against length
    cmova r12, rax  # lo above len clamps to len
    test r13, r13  # hi below zero?
    jns tuple_substr_hi_clamped  # non-negative hi is already in range
    xor r13d, r13d  # hi clamps to 0
tuple_substr_hi_clamped:  # hi in [0, ...], now cap it at len
    cmp r13, rax  # compare hi against length
    cmova r13, rax  # hi above len clamps to len
    cmp r12, r13  # empty when lo >= hi, like CPython
    jae tuple_substr_empty  # inverted or empty range gives ()
    mov r14, r13  # r14 = hi bound for the byte math below
    sub r14, r12  # r14 = out element count (hi - lo)
    mov rax, r14  # rax = out count for byte math
    shl rax, 3  # rax = out bytes (count * 8)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r15, rax  # r15 keeps new item buffer
    mov rax, [rbx + 32]  # rax = source items pointer
    lea rsi, [rax + r12*8]  # rsi = copy source at items[lo]
    mov rdi, r15  # rdi = new buffer destination
    mov rcx, r14  # rcx = element count to copy
    cld  # copy moves forward
    rep movsq  # copy the clamped range into the new buffer
    xor r12d, r12d  # r12d zeroes slot index for the incref pass
tuple_substr_own:  # one owned incref per copied slot
    cmp r12, r14  # compare index against out count
    jae tuple_substr_fill  # every slot owned, wrap it in a header
    mov rdi, [r15 + r12*8]  # rdi loads copied element pointer
    call aython_incref  # new tuple owns one reference per slot
    inc r12  # advance slot index
    jmp tuple_substr_own  # own the next slot
tuple_substr_fill:  # buffer complete: wrap it in a header
    mov rax, [rip + free_list_head]  # rax = recycled 40-byte header, if any
    test rax, rax  # check whether the free list has one
    jz tuple_substr_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (tuple no longer needed below)
    jmp tuple_substr_box  # skip bump path, fill the recycled header
tuple_substr_bump:  # no recycled header, allocate a fresh 40-byte header
    mov rdi, 40  # arg = header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
tuple_substr_box:  # fill reused or fresh header around the buffer
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new tuple
    lea rcx, [rip + type_tuple]  # tuple tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov [rbx + 16], r14  # store out length at offset 16
    mov [rbx + 24], r14  # cap = out count as well (exact)
    mov [rbx + 32], r15  # store items pointer at offset 32
    mov rax, rbx  # rax = new owned sliced tuple
    jmp tuple_substr_ret  # header in rax, skip the empty path
tuple_substr_empty:  # empty or inverted range: canonical empty tuple
    lea rdi, [rip + empty_tuple]  # arg = shared empty tuple singleton
    call aython_incref  # own a shared ref (no-op inside, kept for uniformity)
tuple_substr_ret:  # rax holds the new owned tuple either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned tuple in rax

# ---- obj_slice: type-dispatched a[lo:hi] -----------------------------------------
# Inputs: rdi = container, rsi = lo obj, rdx = hi obj (all borrowed).
# Lists slice elementwise, tuples elementwise into a fresh tuple, and
# strings bytewise, all with CPython clamping; anything else aborts
# TypeError (dicts cannot slice, like CPython where a slice is unhashable).
obj_slice:  # rdi = container, rsi = lo, rdx = hi (all borrowed) -> new owned
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed lo bound
    mov r13, rdx  # r13 keeps borrowed hi bound
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare tag against list
    je obj_slice_list  # lists slice elementwise
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare tag against tuple
    je obj_slice_tuple  # tuples slice elementwise into a fresh tuple
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je obj_slice_str  # strings slice bytewise
    lea rcx, [rip + type_range]  # range tag?
    cmp rax, rcx  # compare tag against range
    je obj_slice_range  # ranges slice into a new range
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je abort_key  # a slice is a hashable key CPython never finds here: dicts only ever hold int/bool/None/str keys (no slice values are constructible), so CPython always raises KeyError on d[a:b]
    jmp abort_type  # anything else is a TypeError, like CPython
obj_slice_list:  # list path: bounds-checked slice into a fresh list
    mov rdi, rbx  # arg1 = borrowed list
    mov rsi, r12  # arg2 = borrowed lo
    mov rdx, r13  # arg3 = borrowed hi
    call list_substr  # rax = new owned sliced list
    jmp obj_slice_ret  # slice complete, join the exit
obj_slice_tuple:  # tuple path: bounds-checked slice into a fresh tuple
    mov rdi, rbx  # arg1 = borrowed tuple
    mov rsi, r12  # arg2 = borrowed lo
    mov rdx, r13  # arg3 = borrowed hi
    call tuple_substr  # rax = new owned sliced tuple
    jmp obj_slice_ret  # slice complete, join the exit
obj_slice_str:  # str path: bounds-checked slice into a fresh str
    mov rdi, rbx  # arg1 = borrowed str
    mov rsi, r12  # arg2 = borrowed lo
    mov rdx, r13  # arg3 = borrowed hi
    call str_substr  # rax = new owned sliced str
    jmp obj_slice_ret  # slice complete, join the exit
obj_slice_range:  # range path: new range with the same step
    mov rdi, rbx  # arg1 = borrowed range
    mov rsi, r12  # arg2 = borrowed lo
    mov rdx, r13  # arg3 = borrowed hi
    call range_slice  # rax = new owned sliced range
obj_slice_ret:  # rax holds the new owned slice either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned slice in rax
.globl obj_slice
.type obj_slice, @function

# ---- list_slice_step: a[lo:hi:step] with CPython stride semantics ----------------
# Inputs: rdi = borrowed list, rsi = lo or None, rdx = hi or None,
# rcx = borrowed step int (all borrowed). Returns new owned list.
# None bounds pick direction-dependent defaults (0/len for step>0,
# len-1/-1 for step<0). A zero step aborts ValueError. Empty-direction
# slices yield a fresh empty list (cap 8, like list_new).
.p2align 4  # align code to 16 bytes for fast fetch
.globl list_slice_step  # export for generated code and obj_slice_step
.type list_slice_step, @function  # mark symbol as a function
list_slice_step:  # rdi = list, rsi = lo/None, rdx = hi/None, rcx = step
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed list
    mov r14, rsi  # r14 keeps borrowed lo (or None)
    mov r15, rdx  # r15 keeps borrowed hi (or None)
    mov r12, rcx  # r12 keeps borrowed step object
    lea rcx, [rip + type_list]  # list tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against list
    jne abort_type  # dispatch guarantees list, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = step tag at offset 8
    cmp rax, rcx  # compare step tag against int
    je list_step_have  # plain int step, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare step tag against bool
    jne abort_type  # non-int steps are a TypeError, like CPython
list_step_have:  # step is int-like
    mov r12, [r12 + 16]  # r12 = raw step value
    test r12, r12  # step 0 has no meaning, in CPython or here
    jz abort_value  # slice step 0 is a ValueError
    mov r13, [rbx + 16]  # r13 = list length for clamping
    cmp r12, 0  # which way does this slice run?
    jg list_step_pos  # positive stride: defaults 0/len
    jmp list_step_neg  # negative stride: defaults len-1/-1
list_step_pos:  # step > 0: clamp both bounds into [0, len]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je list_step_pos_lo_def  # None means 0 for a positive stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je list_step_pos_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_step_pos_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns list_step_pos_lo_nn  # non-negative needs no shift
    add r14, r13  # lo += len
    jns list_step_pos_lo_done  # shifted into range, keep it
    xor r14d, r14d  # still negative clamps to 0
    jmp list_step_pos_lo_done  # done with lo
list_step_pos_lo_nn:  # lo >= 0, cap it at len
    cmp r14, r13  # compare lo against length
    cmova r14, r13  # lo above len clamps to len
    jmp list_step_pos_lo_done  # done with lo
list_step_pos_lo_def:  # omitted lo with positive stride
    xor r14d, r14d  # start at 0
list_step_pos_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je list_step_pos_hi_def  # None means len for a positive stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je list_step_pos_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_step_pos_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns list_step_pos_hi_nn  # non-negative needs no shift
    add r15, r13  # hi += len
    jns list_step_pos_hi_done  # shifted into range, keep it
    xor r15d, r15d  # still negative clamps to 0
    jmp list_step_pos_hi_done  # done with hi
list_step_pos_hi_nn:  # hi >= 0, cap it at len
    cmp r15, r13  # compare hi against length
    cmova r15, r13  # hi above len clamps to len
    jmp list_step_pos_hi_done  # done with hi
list_step_pos_hi_def:  # omitted hi with positive stride
    mov r15, r13  # stop at len
list_step_pos_hi_done:  # r14 = start, r15 = stop, r12 = step > 0
    mov rax, r15  # rax = stop for the length math
    sub rax, r14  # rax = span = stop - start (may be <= 0)
    jle list_step_empty  # empty when start >= stop, like CPython
    dec rax  # rax = span - 1 (span >= 1, no underflow)
    xor edx, edx  # clear high half for unsigned divide
    div r12  # rax = (span - 1) / step (step > 0, exact)
    inc rax  # rax = out length = (span - 1) // step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp list_step_alloc  # allocate and fill
list_step_neg:  # step < 0: clamp both bounds into [-1, len-1]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je list_step_neg_lo_def  # None means len-1 for a negative stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je list_step_neg_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_step_neg_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns list_step_neg_lo_nn  # non-negative: cap at len-1
    add r14, r13  # lo += len
    jns list_step_neg_lo_done  # shifted into range, keep it
    mov r14, -1  # still negative clamps to -1 (before the start)
    jmp list_step_neg_lo_done  # done with lo
list_step_neg_lo_nn:  # lo >= 0, cap it at len-1
    cmp r14, r13  # compare lo against length
    jl list_step_neg_lo_done  # lo < len, keep it
    mov r14, r13  # lo >= len clamps to len-1
    dec r14  # (may be -1 when len is 0, which is correct)
    jmp list_step_neg_lo_done  # done with lo
list_step_neg_lo_def:  # omitted lo with negative stride
    mov r14, r13  # start at len-1
    dec r14  # (may be -1 when len is 0, which is correct)
list_step_neg_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je list_step_neg_hi_def  # None means -1 for a negative stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je list_step_neg_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
list_step_neg_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns list_step_neg_hi_nn  # non-negative: cap at len-1
    add r15, r13  # hi += len
    jns list_step_neg_hi_done  # shifted into range, keep it
    mov r15, -1  # still negative clamps to -1
    jmp list_step_neg_hi_done  # done with hi
list_step_neg_hi_nn:  # hi >= 0, cap it at len-1
    cmp r15, r13  # compare hi against length
    jl list_step_neg_hi_done  # hi < len, keep it
    mov r15, r13  # hi >= len clamps to len-1
    dec r15  # (may be -1 when len is 0, which is correct)
    jmp list_step_neg_hi_done  # done with hi
list_step_neg_hi_def:  # omitted hi with negative stride
    mov r15, -1  # stop before the start
list_step_neg_hi_done:  # r14 = start, r15 = stop, r12 = step < 0
    mov rax, r14  # rax = start for the length math
    sub rax, r15  # rax = span = start - stop (may be <= 0)
    jle list_step_empty  # empty when start <= stop, like CPython
    movabs rcx, 0x8000000000000000  # INT64_MIN: -step would overflow
    cmp r12, rcx  # is the stride the most negative int?
    je list_step_one  # huge stride visits one element when non-empty
    mov rcx, rax  # rcx = span (> 0)
    dec rcx  # rcx = span - 1 (span >= 1, no underflow)
    mov rax, rcx  # rax = dividend = span - 1
    mov r10, r12  # r10 = step for the stride below
    neg r10  # r10 = -step (> 0, exact: MIN ruled out above)
    xor edx, edx  # clear high half for unsigned divide
    div r10  # rax = (span - 1) / -step (unsigned: always exact here)
    inc rax  # rax = out length = (span - 1) // -step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp list_step_alloc  # allocate and fill
list_step_one:  # stride INT64_MIN: one element when non-empty
    mov r13, 1  # r13 = out length 1
    jmp list_step_alloc  # allocate and fill
list_step_empty:  # empty or inverted range: canonical empty list
    call list_new  # rax = new owned empty list (cap 8, append-safe)
    jmp list_step_ret  # header in rax, skip the fill path
list_step_alloc:  # r13 = out length (> 0), r14 = start, r12 = step
    test r13, r13  # empty?
    jz list_step_empty  # zero length: canonical empty list
    mov rax, r13  # rax = out count for byte math
    shl rax, 3  # rax = out bytes (count * 8)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r15, rax  # r15 = dest cursor, starts at the base
    sub rsp, 16  # scratch: [rsp] = base, [rsp+8] = out length (keeps 16-aligned)
    mov [rsp], r15  # park base (cursor advances, base stays for the header)
    mov [rsp + 8], r13  # park out length for the header below
    jmp list_step_test  # enter the fill loop
list_step_loop:  # one owned incref per destination slot
    mov rax, [rbx + 32]  # rax reloads source items base (stable, kept simple)
    mov rdi, [rax + r14*8]  # rdi = borrowed source element at cur
    mov [r15], rdi  # dest slot = element pointer first
    call aython_incref  # new list owns one reference per slot
    add r15, 8  # advance dest cursor by one slot
    add r14, r12  # cur += step (wraps fine: next cur stays in range or loop ends)
    dec r13  # one fewer remaining
list_step_test:  # loop while remaining > 0
    cmp r13, 0  # any slots left?
    jg list_step_loop  # fill the next slot
    mov r15, [rsp]  # r15 = true base for the header below
    mov r13, [rsp + 8]  # r13 = out length for the header below
    add rsp, 16  # drop the scratch slots
    mov rax, [rip + free_list_head]  # rax = recycled 40-byte header, if any
    test rax, rax  # check whether the free list has one
    jz list_step_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (list no longer needed below)
    jmp list_step_box  # skip bump path, fill the recycled header
list_step_bump:  # no recycled header, allocate a fresh 40-byte header
    mov rdi, 40  # arg = header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
list_step_box:  # fill reused or fresh header around the buffer
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new list
    lea rcx, [rip + type_list]  # list tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov [rbx + 16], r13  # store out length at offset 16
    mov [rbx + 24], r13  # cap = out count as well (exact; append doubles cleanly)
    mov [rbx + 32], r15  # store items pointer at offset 32
    mov rax, rbx  # rax = new owned sliced list
    jmp list_step_ret  # header in rax, skip the empty path
list_step_ret:  # rax holds the new owned list either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- tuple_slice_step: t[lo:hi:step] with CPython stride semantics ----------------
# Inputs: rdi = borrowed tuple, rsi = lo or None, rdx = hi or None,
# rcx = borrowed step int (all borrowed). Returns new owned tuple.
# Tuples share the 40-byte list layout (len +16, items +32), so the
# bound math and the fill loop match list_slice_step exactly; only the
# header is boxed type_tuple (cap = length, exact: display appends
# never run on a slice) and the empty case returns the empty_tuple
# singleton instead of a fresh list.
.p2align 4  # align code to 16 bytes for fast fetch
.globl tuple_slice_step  # export for generated code and obj_slice_step
.type tuple_slice_step, @function  # mark symbol as a function
tuple_slice_step:  # rdi = tuple, rsi = lo/None, rdx = hi/None, rcx = step
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed tuple
    mov r14, rsi  # r14 keeps borrowed lo (or None)
    mov r15, rdx  # r15 keeps borrowed hi (or None)
    mov r12, rcx  # r12 keeps borrowed step object
    lea rcx, [rip + type_tuple]  # tuple tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against tuple
    jne abort_type  # dispatch guarantees tuple, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = step tag at offset 8
    cmp rax, rcx  # compare step tag against int
    je tup_step_have  # plain int step, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare step tag against bool
    jne abort_type  # non-int steps are a TypeError, like CPython
tup_step_have:  # step is int-like
    mov r12, [r12 + 16]  # r12 = raw step value
    test r12, r12  # step 0 has no meaning, in CPython or here
    jz abort_value  # slice step 0 is a ValueError
    mov r13, [rbx + 16]  # r13 = tuple length for clamping
    cmp r12, 0  # which way does this slice run?
    jg tup_step_pos  # positive stride: defaults 0/len
    jmp tup_step_neg  # negative stride: defaults len-1/-1
tup_step_pos:  # step > 0: clamp both bounds into [0, len]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je tup_step_pos_lo_def  # None means 0 for a positive stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je tup_step_pos_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
tup_step_pos_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns tup_step_pos_lo_nn  # non-negative needs no shift
    add r14, r13  # lo += len
    jns tup_step_pos_lo_done  # shifted into range, keep it
    xor r14d, r14d  # still negative clamps to 0
    jmp tup_step_pos_lo_done  # done with lo
tup_step_pos_lo_nn:  # lo >= 0, cap it at len
    cmp r14, r13  # compare lo against length
    cmova r14, r13  # lo above len clamps to len
    jmp tup_step_pos_lo_done  # done with lo
tup_step_pos_lo_def:  # omitted lo with positive stride
    xor r14d, r14d  # start at 0
tup_step_pos_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je tup_step_pos_hi_def  # None means len for a positive stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je tup_step_pos_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
tup_step_pos_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns tup_step_pos_hi_nn  # non-negative needs no shift
    add r15, r13  # hi += len
    jns tup_step_pos_hi_done  # shifted into range, keep it
    xor r15d, r15d  # still negative clamps to 0
    jmp tup_step_pos_hi_done  # done with hi
tup_step_pos_hi_nn:  # hi >= 0, cap it at len
    cmp r15, r13  # compare hi against length
    cmova r15, r13  # hi above len clamps to len
    jmp tup_step_pos_hi_done  # done with hi
tup_step_pos_hi_def:  # omitted hi with positive stride
    mov r15, r13  # stop at len
tup_step_pos_hi_done:  # r14 = start, r15 = stop, r12 = step > 0
    mov rax, r15  # rax = stop for the length math
    sub rax, r14  # rax = span = stop - start (may be <= 0)
    jle tup_step_empty  # empty when start >= stop, like CPython
    dec rax  # rax = span - 1 (span >= 1, no underflow)
    xor edx, edx  # clear high half for unsigned divide
    div r12  # rax = (span - 1) / step (step > 0, exact)
    inc rax  # rax = out length = (span - 1) // step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp tup_step_alloc  # allocate and fill
tup_step_neg:  # step < 0: clamp both bounds into [-1, len-1]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je tup_step_neg_lo_def  # None means len-1 for a negative stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je tup_step_neg_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
tup_step_neg_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns tup_step_neg_lo_nn  # non-negative: cap at len-1
    add r14, r13  # lo += len
    jns tup_step_neg_lo_done  # shifted into range, keep it
    mov r14, -1  # still negative clamps to -1 (before the start)
    jmp tup_step_neg_lo_done  # done with lo
tup_step_neg_lo_nn:  # lo >= 0, cap it at len-1
    cmp r14, r13  # compare lo against length
    jl tup_step_neg_lo_done  # lo < len, keep it
    mov r14, r13  # lo >= len clamps to len-1
    dec r14  # (may be -1 when len is 0, which is correct)
    jmp tup_step_neg_lo_done  # done with lo
tup_step_neg_lo_def:  # omitted lo with negative stride
    mov r14, r13  # start at len-1
    dec r14  # (may be -1 when len is 0, which is correct)
tup_step_neg_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je tup_step_neg_hi_def  # None means -1 for a negative stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je tup_step_neg_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
tup_step_neg_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns tup_step_neg_hi_nn  # non-negative: cap at len-1
    add r15, r13  # hi += len
    jns tup_step_neg_hi_done  # shifted into range, keep it
    mov r15, -1  # still negative clamps to -1
    jmp tup_step_neg_hi_done  # done with hi
tup_step_neg_hi_nn:  # hi >= 0, cap at len-1
    cmp r15, r13  # compare hi against length
    jl tup_step_neg_hi_done  # hi < len, keep it
    mov r15, r13  # hi >= len clamps to len-1
    dec r15  # (may be -1 when len is 0, which is correct)
    jmp tup_step_neg_hi_done  # done with hi
tup_step_neg_hi_def:  # omitted hi with negative stride
    mov r15, -1  # stop before the start
tup_step_neg_hi_done:  # r14 = start, r15 = stop, r12 = step < 0
    mov rax, r14  # rax = start for the length math
    sub rax, r15  # rax = span = start - stop (may be <= 0)
    jle tup_step_empty  # empty when start <= stop, like CPython
    movabs rcx, 0x8000000000000000  # INT64_MIN: -step would overflow
    cmp r12, rcx  # is the stride the most negative int?
    je tup_step_one  # huge stride visits one element when non-empty
    mov rcx, rax  # rcx = span (> 0)
    dec rcx  # rcx = span - 1 (span >= 1, no underflow)
    mov rax, rcx  # rax = dividend = span - 1
    mov r10, r12  # r10 = step for the stride below
    neg r10  # r10 = -step (> 0, exact: MIN ruled out above)
    xor edx, edx  # clear high half for unsigned divide
    div r10  # rax = (span - 1) / -step (unsigned: always exact here)
    inc rax  # rax = out length = (span - 1) // -step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp tup_step_alloc  # allocate and fill
tup_step_one:  # stride INT64_MIN: one element when non-empty
    mov r13, 1  # r13 = out length 1
    jmp tup_step_alloc  # allocate and fill
tup_step_empty:  # empty or inverted range: canonical empty tuple
    lea rdi, [rip + empty_tuple]  # arg = shared empty tuple singleton
    call aython_incref  # own a shared ref (no-op inside, kept for uniformity)
    lea rax, [rip + empty_tuple]  # rax = owned empty tuple either way
    jmp tup_step_ret  # header in rax, skip the fill path
tup_step_alloc:  # r13 = out length (> 0), r14 = start, r12 = step
    test r13, r13  # empty?
    jz tup_step_empty  # zero length: canonical empty tuple
    mov rax, r13  # rax = out count for byte math
    shl rax, 3  # rax = out bytes (count * 8)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh item buffer (or aborts MemoryError)
    mov r15, rax  # r15 = dest cursor, starts at the base
    sub rsp, 16  # scratch: [rsp] = base, [rsp+8] = out length (keeps 16-aligned)
    mov [rsp], r15  # park base (cursor advances, base stays for the header)
    mov [rsp + 8], r13  # park out length for the header below
    jmp tup_step_test  # enter the fill loop
tup_step_loop:  # one owned incref per destination slot
    mov rax, [rbx + 32]  # rax reloads source items base (stable, kept simple)
    mov rdi, [rax + r14*8]  # rdi = borrowed source element at cur
    mov [r15], rdi  # dest slot = element pointer first
    call aython_incref  # new tuple owns one reference per slot
    add r15, 8  # advance dest cursor by one slot
    add r14, r12  # cur += step (wraps fine: next cur stays in range or loop ends)
    dec r13  # one fewer remaining
tup_step_test:  # loop while remaining > 0
    cmp r13, 0  # any slots left?
    jg tup_step_loop  # fill the next slot
    mov r15, [rsp]  # r15 = true base for the header below
    mov r13, [rsp + 8]  # r13 = out length for the header below
    add rsp, 16  # drop the scratch slots
    mov rax, [rip + free_list_head]  # rax = recycled 40-byte header, if any
    test rax, rax  # check whether the free list has one
    jz tup_step_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_list_head], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (tuple no longer needed below)
    jmp tup_step_box  # skip bump path, fill the recycled header
tup_step_bump:  # no recycled header, allocate a fresh 40-byte header
    mov rdi, 40  # arg = header bytes
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
tup_step_box:  # fill reused or fresh header around the buffer
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new tuple
    lea rcx, [rip + type_tuple]  # tuple tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov [rbx + 16], r13  # store out length at offset 16
    mov [rbx + 24], r13  # cap = out count as well (exact; display appends never run here)
    mov [rbx + 32], r15  # store items pointer at offset 32
    mov rax, rbx  # rax = new owned sliced tuple
    jmp tup_step_ret  # header in rax, skip the empty path
tup_step_ret:  # rax holds the new owned tuple either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned tuple in rax

# ---- str_slice_step: s[lo:hi:step] with CPython stride semantics -------------------
# Inputs: rdi = borrowed str, rsi = lo or None, rdx = hi or None,
# rcx = borrowed step int (all borrowed). Returns new owned str.
# Defaults, clamping, and empty rules match list_slice_step bytewise.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_slice_step  # export for generated code and obj_slice_step
.type str_slice_step, @function  # mark symbol as a function
str_slice_step:  # rdi = str, rsi = lo/None, rdx = hi/None, rcx = step
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed str
    mov r14, rsi  # r14 keeps borrowed lo (or None)
    mov r15, rdx  # r15 keeps borrowed hi (or None)
    mov r12, rcx  # r12 keeps borrowed step object
    lea rcx, [rip + type_str]  # str tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # dispatch guarantees str, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = step tag at offset 8
    cmp rax, rcx  # compare step tag against int
    je str_step_have  # plain int step, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare step tag against bool
    jne abort_type  # non-int steps are a TypeError, like CPython
str_step_have:  # step is int-like
    mov r12, [r12 + 16]  # r12 = raw step value
    test r12, r12  # step 0 has no meaning, in CPython or here
    jz abort_value  # slice step 0 is a ValueError
    mov r13, [rbx + 16]  # r13 = string length for clamping
    cmp r12, 0  # which way does this slice run?
    jg str_step_pos  # positive stride: defaults 0/len
    jmp str_step_neg  # negative stride: defaults len-1/-1
str_step_pos:  # step > 0: clamp both bounds into [0, len]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je str_step_pos_lo_def  # None means 0 for a positive stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je str_step_pos_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_step_pos_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns str_step_pos_lo_nn  # non-negative needs no shift
    add r14, r13  # lo += len
    jns str_step_pos_lo_done  # shifted into range, keep it
    xor r14d, r14d  # still negative clamps to 0
    jmp str_step_pos_lo_done  # done with lo
str_step_pos_lo_nn:  # lo >= 0, cap it at len
    cmp r14, r13  # compare lo against length
    cmova r14, r13  # lo above len clamps to len
    jmp str_step_pos_lo_done  # done with lo
str_step_pos_lo_def:  # omitted lo with positive stride
    xor r14d, r14d  # start at 0
str_step_pos_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je str_step_pos_hi_def  # None means len for a positive stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je str_step_pos_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_step_pos_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns str_step_pos_hi_nn  # non-negative needs no shift
    add r15, r13  # hi += len
    jns str_step_pos_hi_done  # shifted into range, keep it
    xor r15d, r15d  # still negative clamps to 0
    jmp str_step_pos_hi_done  # done with hi
str_step_pos_hi_nn:  # hi >= 0, cap it at len
    cmp r15, r13  # compare hi against length
    cmova r15, r13  # hi above len clamps to len
    jmp str_step_pos_hi_done  # done with hi
str_step_pos_hi_def:  # omitted hi with positive stride
    mov r15, r13  # stop at len
str_step_pos_hi_done:  # r14 = start, r15 = stop, r12 = step > 0
    mov rax, r15  # rax = stop for the length math
    sub rax, r14  # rax = span = stop - start (may be <= 0)
    jle str_step_empty  # empty when start >= stop, like CPython
    dec rax  # rax = span - 1 (span >= 1, no underflow)
    xor edx, edx  # clear high half for unsigned divide
    div r12  # rax = (span - 1) / step (step > 0, exact)
    inc rax  # rax = out length = (span - 1) // step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp str_step_alloc  # allocate and fill
str_step_neg:  # step < 0: clamp both bounds into [-1, len-1]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je str_step_neg_lo_def  # None means len-1 for a negative stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je str_step_neg_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_step_neg_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns str_step_neg_lo_nn  # non-negative: cap at len-1
    add r14, r13  # lo += len
    jns str_step_neg_lo_done  # shifted into range, keep it
    mov r14, -1  # still negative clamps to -1 (before the start)
    jmp str_step_neg_lo_done  # done with lo
str_step_neg_lo_nn:  # lo >= 0, cap it at len-1
    cmp r14, r13  # compare lo against length
    jl str_step_neg_lo_done  # lo < len, keep it
    mov r14, r13  # lo >= len clamps to len-1
    dec r14  # (may be -1 when len is 0, which is correct)
    jmp str_step_neg_lo_done  # done with lo
str_step_neg_lo_def:  # omitted lo with negative stride
    mov r14, r13  # start at len-1
    dec r14  # (may be -1 when len is 0, which is correct)
str_step_neg_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je str_step_neg_hi_def  # None means -1 for a negative stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je str_step_neg_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
str_step_neg_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns str_step_neg_hi_nn  # non-negative: cap at len-1
    add r15, r13  # hi += len
    jns str_step_neg_hi_done  # shifted into range, keep it
    mov r15, -1  # still negative clamps to -1
    jmp str_step_neg_hi_done  # done with hi
str_step_neg_hi_nn:  # hi >= 0, cap it at len-1
    cmp r15, r13  # compare hi against length
    jl str_step_neg_hi_done  # hi < len, keep it
    mov r15, r13  # hi >= len clamps to len-1
    dec r15  # (may be -1 when len is 0, which is correct)
    jmp str_step_neg_hi_done  # done with hi
str_step_neg_hi_def:  # omitted hi with negative stride
    mov r15, -1  # stop before the start
str_step_neg_hi_done:  # r14 = start, r15 = stop, r12 = step < 0
    mov rax, r14  # rax = start for the length math
    sub rax, r15  # rax = span = start - stop (may be <= 0)
    jle str_step_empty  # empty when start <= stop, like CPython
    movabs rcx, 0x8000000000000000  # INT64_MIN: -step would overflow
    cmp r12, rcx  # is the stride the most negative int?
    je str_step_one  # huge stride visits one byte when non-empty
    mov rcx, rax  # rcx = span (> 0)
    dec rcx  # rcx = span - 1 (span >= 1, no underflow)
    mov rax, rcx  # rax = dividend = span - 1
    mov r10, r12  # r10 = step for the stride below
    neg r10  # r10 = -step (> 0, exact: MIN ruled out above)
    xor edx, edx  # clear high half for unsigned divide
    div r10  # rax = (span - 1) / -step (unsigned: always exact here)
    inc rax  # rax = out length = (span - 1) // -step + 1
    mov r13, rax  # r13 = out length (len no longer needed below)
    jmp str_step_alloc  # allocate and fill
str_step_one:  # stride INT64_MIN: one byte when non-empty
    mov r13, 1  # r13 = out length 1
    jmp str_step_alloc  # allocate and fill
str_step_empty:  # empty or inverted range: canonical empty string
    xor edi, edi  # arg1 = NULL data pointer (unused at length 0)
    xor esi, esi  # arg2 = length 0
    call str_new  # rax = new owned empty str
    jmp str_step_ret  # header in rax, skip the fill path
str_step_alloc:  # r13 = out length (> 0), r14 = start, r12 = step
    test r13, r13  # empty?
    jz str_step_empty  # zero length: canonical empty str
    mov rdi, r13  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r15, rax  # r15 = dest cursor, starts at the base
    sub rsp, 16  # scratch: [rsp] = base, [rsp+8] = out length (keeps 16-aligned)
    mov [rsp], r15  # park base (cursor advances, base stays for the wrap below)
    mov [rsp + 8], r13  # park out length for the wrap below
    jmp str_step_test  # enter the fill loop
str_step_loop:  # one byte per destination slot (no calls inside)
    mov rax, [rbx + 24]  # rax reloads source data pointer (stable, kept simple)
    mov al, [rax + r14]  # al loads source byte at cur
    mov [r15], al  # store byte into the next dest slot
    inc r15  # advance dest cursor by one byte
    add r14, r12  # cur += step (wraps fine: next cur stays in range or loop ends)
    dec r13  # one fewer remaining
str_step_test:  # loop while remaining > 0
    cmp r13, 0  # any bytes left?
    jg str_step_loop  # copy the next byte
    mov rdi, [rsp]  # arg1 = filled buffer (adopted below)
    mov rsi, [rsp + 8]  # arg2 = out length
    add rsp, 16  # drop the scratch slots
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_step_ret  # header in rax, skip the empty path
str_step_ret:  # rax holds the new owned str either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- range_slice_step: r[lo:hi:step] with CPython stride composition ---------------
# Inputs: rdi = borrowed range, rsi = lo or None, rdx = hi or None,
# rcx = borrowed step int (all borrowed). Returns a new owned range.
# Index clamping matches list/str (over the range length); the result
# composes strides: new_step = orig_step * step, new_start/stop shift
# by the clamped indices. A zero step aborts ValueError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl range_slice_step  # export for generated code and obj_slice_step
.type range_slice_step, @function  # mark symbol as a function
range_slice_step:  # rdi = range, rsi = lo/None, rdx = hi/None, rcx = step
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed range
    mov r14, rsi  # r14 keeps borrowed lo (or None)
    mov r15, rdx  # r15 keeps borrowed hi (or None)
    mov r12, rcx  # r12 keeps borrowed step object
    lea rcx, [rip + type_range]  # range tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against range
    jne abort_type  # dispatch guarantees range, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = step tag at offset 8
    cmp rax, rcx  # compare step tag against int
    je range_step_have  # plain int step, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare step tag against bool
    jne abort_type  # non-int steps are a TypeError, like CPython
range_step_have:  # step is int-like
    mov r12, [r12 + 16]  # r12 = raw step value
    test r12, r12  # step 0 has no meaning, in CPython or here
    jz abort_value  # slice step 0 is a ValueError
    mov r13, [rbx + 16]  # r13 = range length for clamping
    cmp r12, 0  # which way does this slice run?
    jg range_step_pos  # positive stride: defaults 0/len
    jmp range_step_neg  # negative stride: defaults len-1/-1
range_step_pos:  # step > 0: clamp both bounds into [0, len]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je range_step_pos_lo_def  # None means 0 for a positive stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je range_step_pos_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_step_pos_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns range_step_pos_lo_nn  # non-negative needs no shift
    add r14, r13  # lo += len
    jns range_step_pos_lo_done  # shifted into range, keep it
    xor r14d, r14d  # still negative clamps to 0
    jmp range_step_pos_lo_done  # done with lo
range_step_pos_lo_nn:  # lo >= 0, cap it at len
    cmp r14, r13  # compare lo against length
    cmova r14, r13  # lo above len clamps to len
    jmp range_step_pos_lo_done  # done with lo
range_step_pos_lo_def:  # omitted lo with positive stride
    xor r14d, r14d  # start at 0
range_step_pos_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je range_step_pos_hi_def  # None means len for a positive stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je range_step_pos_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_step_pos_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns range_step_pos_hi_nn  # non-negative needs no shift
    add r15, r13  # hi += len
    jns range_step_pos_hi_done  # shifted into range, keep it
    xor r15d, r15d  # still negative clamps to 0
    jmp range_step_pos_hi_done  # done with hi
range_step_pos_hi_nn:  # hi >= 0, cap it at len
    cmp r15, r13  # compare hi against length
    cmova r15, r13  # hi above len clamps to len
    jmp range_step_pos_hi_done  # done with hi
range_step_pos_hi_def:  # omitted hi with positive stride
    mov r15, r13  # stop at len
range_step_pos_hi_done:  # r14 = start, r15 = stop, r12 = step > 0
    mov rax, r15  # rax = stop for the length math
    sub rax, r14  # rax = span = stop - start (may be <= 0)
    jle range_step_zero  # empty when start >= stop, like CPython
    dec rax  # rax = span - 1 (span >= 1, no underflow)
    xor edx, edx  # clear high half for unsigned divide
    div r12  # rax = (span - 1) / step (step > 0, exact)
    inc rax  # rax = out length = (span - 1) // step + 1
    mov r13, rax  # r13 = out length (length no longer needed as bound)
    jmp range_step_build  # compose the new range
range_step_zero:  # empty with positive stride
    xor r13d, r13d  # r13 = out length 0
    jmp range_step_build  # compose the new range (start/stop still shift)
range_step_neg:  # step < 0: clamp both bounds into [-1, len-1]
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r14, rax  # lo omitted?
    je range_step_neg_lo_def  # None means len-1 for a negative stride
    mov rax, [r14 + 8]  # rax = lo tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare lo tag against int
    je range_step_neg_lo_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare lo tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_step_neg_lo_int:  # lo is int-like
    mov r14, [r14 + 16]  # r14 = raw lo value
    test r14, r14  # negative lo counts from the end, like CPython
    jns range_step_neg_lo_nn  # non-negative: cap at len-1
    add r14, r13  # lo += len
    jns range_step_neg_lo_done  # shifted into range, keep it
    mov r14, -1  # still negative clamps to -1 (before the start)
    jmp range_step_neg_lo_done  # done with lo
range_step_neg_lo_nn:  # lo >= 0, cap it at len-1
    cmp r14, r13  # compare lo against length
    jl range_step_neg_lo_done  # lo < len, keep it
    mov r14, r13  # lo >= len clamps to len-1
    dec r14  # (may be -1 when len is 0, which is correct)
    jmp range_step_neg_lo_done  # done with lo
range_step_neg_lo_def:  # omitted lo with negative stride
    mov r14, r13  # start at len-1
    dec r14  # (may be -1 when len is 0, which is correct)
range_step_neg_lo_done:  # r14 = clamped start
    lea rax, [rip + aython_none]  # None address for omitted checks
    cmp r15, rax  # hi omitted?
    je range_step_neg_hi_def  # None means -1 for a negative stride
    mov rax, [r15 + 8]  # rax = hi tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare hi tag against int
    je range_step_neg_hi_int  # plain int bound, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare hi tag against bool
    jne abort_type  # non-int bounds are a TypeError, like CPython
range_step_neg_hi_int:  # hi is int-like
    mov r15, [r15 + 16]  # r15 = raw hi value
    test r15, r15  # negative hi counts from the end, like CPython
    jns range_step_neg_hi_nn  # non-negative: cap at len-1
    add r15, r13  # hi += len
    jns range_step_neg_hi_done  # shifted into range, keep it
    mov r15, -1  # still negative clamps to -1
    jmp range_step_neg_hi_done  # done with hi
range_step_neg_hi_nn:  # hi >= 0, cap it at len-1
    cmp r15, r13  # compare hi against length
    jl range_step_neg_hi_done  # hi < len, keep it
    mov r15, r13  # hi >= len clamps to len-1
    dec r15  # (may be -1 when len is 0, which is correct)
    jmp range_step_neg_hi_done  # done with hi
range_step_neg_hi_def:  # omitted hi with negative stride
    mov r15, -1  # stop before the start
range_step_neg_hi_done:  # r14 = start, r15 = stop, r12 = step < 0
    mov rax, r14  # rax = start for the length math
    sub rax, r15  # rax = span = start - stop (may be <= 0)
    jle range_step_zero_neg  # empty when start <= stop, like CPython
    movabs rcx, 0x8000000000000000  # INT64_MIN: -step would overflow
    cmp r12, rcx  # is the stride the most negative int?
    je range_step_one  # huge stride visits one element when non-empty
    mov rcx, rax  # rcx = span (> 0)
    dec rcx  # rcx = span - 1 (span >= 1, no underflow)
    mov rax, rcx  # rax = dividend = span - 1
    mov r10, r12  # r10 = step for the stride below
    neg r10  # r10 = -step (> 0, exact: MIN ruled out above)
    xor edx, edx  # clear high half for unsigned divide
    div r10  # rax = (span - 1) / -step (unsigned: always exact here)
    inc rax  # rax = out length = (span - 1) // -step + 1
    mov r13, rax  # r13 = out length
    jmp range_step_build  # compose the new range
range_step_zero_neg:  # empty with negative stride
    xor r13d, r13d  # r13 = out length 0
    jmp range_step_build  # compose the new range (start/stop still shift)
range_step_one:  # stride INT64_MIN: one element when non-empty
    mov r13, 1  # r13 = out length 1
    jmp range_step_build  # compose the new range
range_step_build:  # r14 = start idx, r15 = stop idx, r12 = step, r13 = out len
    mov rax, [rbx + 32]  # rax = orig step (rbx untouched since entry)
    imul rax, r12  # rax = new step = orig_step * step
    jo abort_overflow  # absurd products overflow instead of wrapping
    mov r12, rax  # r12 = new step value (orig step no longer needed below)
    mov rax, r14  # rax = start idx for the offset math
    imul rax, [rbx + 32]  # rax = start * orig_step
    jo abort_overflow  # absurd products overflow instead of wrapping
    add rax, [rbx + 24]  # rax = new start = orig_start + start * orig_step
    jo abort_overflow  # absurd sums overflow instead of wrapping
    mov r14, rax  # r14 = new start value
    mov rax, r15  # rax = stop idx for the offset math
    imul rax, [rbx + 32]  # rax = stop * orig_step
    jo abort_overflow  # absurd products overflow instead of wrapping
    add rax, [rbx + 24]  # rax = new stop = orig_start + stop * orig_step
    jo abort_overflow  # absurd sums overflow instead of wrapping
    mov r15, rax  # r15 = new stop value
    sub rsp, 32  # scratch: [rsp]=start [rsp+8]=len [rsp+16]=step [rsp+24]=stop
    mov [rsp], r14  # park new start across the header allocation below
    mov [rsp + 8], r13  # park out length across the header allocation below
    mov [rsp + 16], r12  # park new step across the header allocation below
    mov [rsp + 24], r15  # park new stop across the header allocation below
    mov rax, [rip + free_range_hdr]  # rax = recycled 48-byte header, if any
    test rax, rax  # check whether the free list has one
    jz range_step_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in len slot
    mov [rip + free_range_hdr], rcx  # pop used header off the free list
    mov rbx, rax  # rbx keeps recycled header (range no longer needed below)
    jmp range_step_fill  # skip bump path, fill the recycled header
range_step_bump:  # no recycled header, allocate a fresh 48-byte header
    mov rdi, 48  # arg = header bytes: refcnt type len start stop step
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx keeps new header
range_step_fill:  # rbx = header; everything else parked on the stack
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new range
    lea rcx, [rip + type_range]  # range tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov rax, [rsp + 8]  # rax = parked len
    mov [rbx + 16], rax  # store len at offset 16
    mov rax, [rsp]  # rax = parked start
    mov [rbx + 24], rax  # store start at offset 24
    mov rax, [rsp + 16]  # rax = parked step
    mov [rbx + 32], rax  # store step at offset 32
    mov rax, [rsp + 24]  # rax = parked stop
    mov [rbx + 40], rax  # store stop at offset 40
    mov rax, rbx  # rax = new owned sliced range
    add rsp, 32  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned range in rax

# ---- obj_slice_step: type-dispatched a[lo:hi:step] ----------------------------------
# Inputs: rdi = container, rsi = lo or None, rdx = hi or None,
# rcx = step object (all borrowed). Lists slice elementwise, strings
# bytewise, ranges compose strides; anything else aborts TypeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_slice_step  # export stepped slice for generated code
.type obj_slice_step, @function  # mark symbol as a function
obj_slice_step:  # rdi = container, rsi = lo/None, rdx = hi/None, rcx = step
    mov rax, [rdi + 8]  # rax = container tag at offset 8
    lea r10, [rip + type_list]  # list tag? (r10 keeps flags live: no call yet)
    cmp rax, r10  # compare tag against list
    je list_slice_step  # lists slice elementwise with a stride loop
    lea r10, [rip + type_str]  # str tag?
    cmp rax, r10  # compare tag against str
    je str_slice_step  # strings slice bytewise with a stride loop
    lea r10, [rip + type_range]  # range tag?
    cmp rax, r10  # compare tag against range
    je range_slice_step  # ranges compose strides into a new range
    lea r10, [rip + type_tuple]  # tuple tag?
    cmp rax, r10  # compare tag against tuple
    je tuple_slice_step  # tuples slice elementwise into a fresh tuple
    lea r10, [rip + type_dict]  # dict tag?
    cmp rax, r10  # compare tag against dict
    je abort_key  # same KeyError rule as obj_slice: a slice key is never present
    jmp abort_type  # anything else is a TypeError, like CPython


# ---- fixed-word prints ---------------------------------------------------------------
.p2align 4  # align code to 16 bytes for fast fetch
.globl aython_print_space  # export helper so generated prog.s can call it
.type aython_print_space, @function  # mark symbol as a function for the linker
aython_print_space:  # entry: print one space separator
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rdi, 1  # fd 1 stdout for write_all
    lea rsi, [rip + ch_space]  # point at single space character
    mov rdx, 1  # one byte to write
    call write_all  # write space via helper loop
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

.p2align 4  # align code to 16 bytes for fast fetch
.globl aython_print_newline  # export helper so generated prog.s can call it
.type aython_print_newline, @function  # mark symbol as a function for the linker
aython_print_newline:  # entry: print one newline
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rdi, 1  # fd 1 stdout for write_all
    lea rsi, [rip + ch_nl]  # point at newline character
    mov rdx, 1  # one byte to write
    call write_all  # write newline via helper loop
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- print_int_value (shared): rdi = i64 ----------------------------------------------
# Spells the number in decimal. INT64_MIN cannot be negated, so it is
# written from a fixed string. Other negatives print '-' then digits.
print_int_value:  # entry: rdi holds signed 64-bit value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # keep number in callee-saved rbx
    movabs rcx, 0x8000000000000000  # load INT64_MIN which cannot be negated
    cmp rbx, rcx  # check for that edge case
    jne piv_normal  # skip fixed-string path if different
    mov rdi, 1  # stdout fd for INT64_MIN write
    lea rsi, [rip + str_int64min]  # point at pre-spelled minus 9223372036854775808
    mov rdx, 20  # that spelling is 20 bytes long
    call write_all  # write the edge-case digits
    jmp piv_ret  # skip normal path to cleanup
piv_normal:  # handle all values except INT64_MIN
    test rbx, rbx  # check for zero
    jnz piv_nonzero  # nonzero needs minus or digit logic
    sub rsp, 16  # scratch slot keeps stack 16-byte aligned
    mov byte ptr [rsp], 48  # 48 is ASCII 0 for the zero case
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at that 0 byte on stack
    mov rdx, 1  # write one byte
    call write_all  # print 0
    add rsp, 16  # release scratch slot
    jmp piv_ret  # done with zero case
piv_nonzero:  # value is nonzero here
    test rbx, rbx  # check sign of value
    jns piv_digits  # non-negative jumps straight to digits
    sub rsp, 16  # scratch slot for minus sign
    mov byte ptr [rsp], 45  # 45 is ASCII dash for negatives
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at dash byte on stack
    mov rdx, 1  # write one byte
    call write_all  # print minus sign first
    add rsp, 16  # release scratch slot
    neg rbx  # make negative positive for digit loop
piv_digits:  # build decimal digits backwards
    sub rsp, 32  # reserve 32 bytes, more than max 20 digits
    lea r12, [rsp + 32]  # r12 starts at buffer end, moves backwards
    mov rax, rbx  # dividend for divide-by-10 loop
piv_dloop:  # one digit per loop trip
    xor edx, edx  # clear high half for 128-by-64 divide
    mov ecx, 10  # divisor 10 for decimal
    div rcx  # rax quotient, rdx remainder digit
    add dl, 48  # turn 0-9 remainder into ASCII 0-9
    dec r12  # step buffer pointer backwards
    mov [r12], dl  # store newest digit
    test rax, rax  # check if quotient is done
    jnz piv_dloop  # loop until no digits left
    lea rdx, [rsp + 32]  # point at buffer end for length math
    sub rdx, r12  # length equals end minus start
    mov rdi, 1  # stdout fd
    mov rsi, r12  # start of digit string
    call write_all  # write digits, rdx already holds length
    add rsp, 32  # release digit buffer
piv_ret:  # common exit for all number paths
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- aython_print_obj --------------------------------------------------------------------
# Input: rdi = borrowed object. Writes it with no trailing newline.
# Top-level spelling (``str()`` rules): strings print bare, containers
# print their elements in REPR mode via print_repr (like CPython, where
# str([x]) joins repr(x)). Lists recurse with ", " separators and dicts
# with ": " pairs in insertion order; depth over 100 aborts instead of
# overflowing the native stack on a self-referential nest.
.p2align 4  # align code to 16 bytes for fast fetch
.globl aython_print_obj  # export printer for generated code to call
.type aython_print_obj, @function  # mark symbol as a function for the linker
aython_print_obj:  # entry: rdi holds borrowed object pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # keep object in callee-saved rbx
    lea rcx, [rip + aython_none]  # load immortal None address
    cmp rbx, rcx  # identity check before type dispatch
    je po_none  # print None word if same object
    lea rcx, [rip + aython_true]  # load immortal True address
    cmp rbx, rcx  # identity check for True
    je po_true  # spells True, not 1
    lea rcx, [rip + aython_false]  # load immortal False address
    cmp rbx, rcx  # identity check for False
    je po_false  # spells False, not 0
    mov rax, [rbx + 8]  # load ob_type at offset 8
    lea rcx, [rip + type_int]  # int type marker address
    cmp rax, rcx  # is it an int box
    je po_int  # jump to int payload path
    lea rcx, [rip + type_float]  # float type marker address
    cmp rax, rcx  # is it a float box
    je po_float  # jump to float payload path
    lea rcx, [rip + type_list]  # list type marker address
    cmp rax, rcx  # is it a list box
    je po_list  # jump to list path
    lea rcx, [rip + type_tuple]  # tuple type marker address
    cmp rax, rcx  # is it a tuple box
    je po_tuple  # jump to tuple path
    lea rcx, [rip + type_str]  # str type marker address
    cmp rax, rcx  # is it a str box
    je po_str  # jump to str spelling path
    lea rcx, [rip + type_dict]  # dict type marker address
    cmp rax, rcx  # is it a dict box
    je po_dict  # jump to dict path
    lea rcx, [rip + type_set]  # set type marker address
    cmp rax, rcx  # is it a set box
    je po_set  # jump to set path
    lea rcx, [rip + type_range]  # range type marker address
    cmp rax, rcx  # is it a range box
    je po_range  # jump to range path
    jmp abort_type  # unknown type aborts with error
po_none:  # None spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_none]  # point at None spelling
    mov rdx, 4  # None is 4 bytes
    call write_all  # write the word
    jmp po_ret  # skip other cases
po_true:  # True spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_true]  # point at True spelling
    mov rdx, 4  # True is 4 bytes
    call write_all  # write the word
    jmp po_ret  # skip other cases
po_false:  # False spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_false]  # point at False spelling
    mov rdx, 5  # False is 5 bytes
    call write_all  # write the word
    jmp po_ret  # skip other cases
po_int:  # int payload path
    mov rdi, [rbx + 16]  # load ob_value at offset 16
    call print_int_value  # spell decimal digits
    jmp po_ret  # skip list path
po_float:  # float payload path (same spelling in str and repr mode)
    mov rdi, rbx  # arg = borrowed float object
    call print_float  # spell shortest round-trip repr bytes
    jmp po_ret  # skip list path
po_str:  # str spelling path (top level: bare bytes, no quotes)
    mov rsi, [rbx + 24]  # rsi = string data pointer
    mov rdx, [rbx + 16]  # rdx = byte length
    mov rdi, 1  # stdout fd
    call write_all  # write the raw bytes (empty str writes nothing)
    jmp po_ret  # skip remaining cases
po_dict:  # dict display path: {k: v, ...} in insertion order
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load entry count (dense length)
    mov r13, [rbx + 40]  # load dense entry buffer base
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrace]  # point at open brace
    mov rdx, 1  # one byte
    call write_all  # write opening brace
po_dict_loop:  # loop over entries in insertion order
    cmp r14, r12  # check if index reached count
    jae po_dict_end  # done when all entries printed
    test r14, r14  # check if first entry
    jz po_dict_no_comma  # no separator before entry 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
po_dict_no_comma:  # print one key: value pair, both in repr mode
    imul rax, r14, 24  # rax = byte offset of entry i
    add rax, r13  # rax = entry address (hash/key/val run)
    mov rdi, [rax + 8]  # rdi = key object (borrowed)
    call print_repr  # spell the key in repr mode (strings quoted)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_colon]  # point at colon-space spelling
    mov rdx, 2  # colon-space is 2 bytes
    call write_all  # write separator
    imul rax, r14, 24  # rax recomputes entry offset (calls clobbered it)
    add rax, r13  # rax = entry address again
    mov rdi, [rax + 16]  # rdi = value object (borrowed)
    call print_repr  # spell the value in repr mode
    inc r14  # advance to next entry
    jmp po_dict_loop  # check next entry
po_dict_end:  # dict tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrace]  # point at close brace
    mov rdx, 1  # one byte
    call write_all  # write closing brace
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp po_ret  # skip list path below
po_list:  # list bracketing path (elements print in repr mode)
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load ob_len list length
    mov r13, [rbx + 32]  # load ob_items element pointer array
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrack]  # point at open bracket
    mov rdx, 1  # one byte
    call write_all  # write opening bracket
po_loop:  # loop over elements
    cmp r14, r12  # check if index reached length
    jae po_end  # done when all elements printed
    test r14, r14  # check if first element
    jz po_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
po_no_comma:  # print one element in repr mode
    mov rdi, [r13 + r14*8]  # load element pointer items[i]
    call print_repr  # repr, not str: strings print quoted inside containers
    inc r14  # advance to next index
    jmp po_loop  # check next element
po_end:  # list tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrack]  # point at close bracket
    mov rdx, 1  # one byte
    call write_all  # write closing bracket
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp po_ret  # skip the tuple path below
po_tuple:  # tuple bracketing path: (a, b), (a,) for one, () for empty
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load ob_len tuple length
    mov r13, [rbx + 32]  # load ob_items element pointer array
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_oparen]  # point at open parenthesis
    mov rdx, 1  # one byte
    call write_all  # write opening parenthesis
po_tuple_loop:  # loop over elements
    cmp r14, r12  # check if index reached length
    jae po_tuple_end  # done when all elements printed
    test r14, r14  # check if first element
    jz po_tuple_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
po_tuple_no_comma:  # print one element in repr mode
    mov rdi, [r13 + r14*8]  # load element pointer items[i]
    call print_repr  # repr, not str: strings print quoted inside containers
    inc r14  # advance to next index
    jmp po_tuple_loop  # check next element
po_tuple_end:  # tuple tail: one-element tuples need a trailing comma
    cmp r12, 1  # exactly one element?
    jne po_tuple_close  # zero or many need no extra comma
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 1  # one byte: just the comma, like CPython's (x,)
    call write_all  # write trailing comma
po_tuple_close:  # closing parenthesis either way
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cparen]  # point at close parenthesis
    mov rdx, 1  # one byte
    call write_all  # write closing parenthesis
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp po_ret  # skip the range path below
po_range:  # range display path: range(...) in constructor spelling
    mov rdi, rbx  # arg = borrowed range
    call print_range_contents  # spell range(start, stop[, step])
    jmp po_ret  # skip the set path below
po_set:  # set display path: {e, ...} in table order, set() when empty
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load used count (active entries)
    test r12, r12  # empty set?
    jz po_set_empty  # CPython spells it set(), never {}
    mov r13, [rbx + 40]  # load table buffer base
    mov r14, [rbx + 32]  # load mask for the slot bound
    xor r15d, r15d  # r15d zeroes the table cursor
    xor r12d, r12d  # r12d = printed-anything-yet flag (comma after the first)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrace]  # point at open brace
    mov rdx, 1  # one byte
    call write_all  # write opening brace
po_set_loop:  # loop over table slots in order, skipping virgin/dummy ones
    cmp r15, r14  # check if cursor passed the mask
    ja po_set_end  # done when every slot visited
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    add rax, r13  # rax = entry address
    mov rdi, [rax + 8]  # rdi = stored key (borrowed)
    test rdi, rdi  # virgin?
    jz po_set_next  # NULL key: skip
    lea rcx, [rip + set_dummy]  # dummy marker address
    cmp rdi, rcx  # tombstone?
    je po_set_next  # dummy: skip
    test r12, r12  # check if this is the first printed element
    jz po_set_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
po_set_no_comma:  # print one element in repr mode
    mov rax, r15  # rax recomputes the offset (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    add rax, r13  # rax = entry address again (r13 survived: callee-saved)
    mov rdi, [rax + 8]  # rdi = stored key (borrowed)
    call print_repr  # repr, not str: strings print quoted inside containers
    mov r12d, 1  # an element printed: later ones need the separator
po_set_next:  # advance to the next slot
    inc r15  # advance cursor
    jmp po_set_loop  # check next slot
po_set_end:  # set tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrace]  # point at close brace
    mov rdx, 1  # one byte
    call write_all  # write closing brace
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp po_ret  # skip the empty-set spelling below
po_set_empty:  # empty set spells set(), like CPython
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_set_empty]  # point at set() spelling
    mov rdx, 5  # set() is 5 bytes
    call write_all  # write the word
    dec qword ptr [rip + print_depth]  # count leaving one level
po_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- print_repr: CPython repr() spelling, used inside containers --------
# Same values as print_obj, except strings print quoted with CPython's
# quote choice and backslash escapes (like CPython repr). Containers nest
# in repr mode.
.p2align 4  # align code to 16 bytes for fast fetch
.globl print_repr  # export repr printer (containers call it for elements)
.type print_repr, @function  # mark symbol as a function for the linker
print_repr:  # entry: rdi holds borrowed object pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # keep object in callee-saved rbx
    lea rcx, [rip + aython_none]  # load immortal None address
    cmp rbx, rcx  # identity check before type dispatch
    je pr_none  # None spells the same either way
    lea rcx, [rip + aython_true]  # load immortal True address
    cmp rbx, rcx  # identity check for True
    je pr_true  # True spells the same either way
    lea rcx, [rip + aython_false]  # load immortal False address
    cmp rbx, rcx  # identity check for False
    je pr_false  # False spells the same either way
    mov rax, [rbx + 8]  # load ob_type at offset 8
    lea rcx, [rip + type_int]  # int type marker address
    cmp rax, rcx  # is it an int box
    je pr_int  # ints spell the same either way
    lea rcx, [rip + type_float]  # float type marker address
    cmp rax, rcx  # is it a float box
    je pr_float  # floats spell the same either way
    lea rcx, [rip + type_str]  # str type marker address
    cmp rax, rcx  # is it a str box
    je pr_str  # strings print QUOTED in repr mode
    lea rcx, [rip + type_list]  # list type marker address
    cmp rax, rcx  # is it a list box
    je pr_list  # lists recurse in repr mode
    lea rcx, [rip + type_tuple]  # tuple type marker address
    cmp rax, rcx  # is it a tuple box
    je pr_tuple  # tuples recurse in repr mode
    lea rcx, [rip + type_dict]  # dict type marker address
    cmp rax, rcx  # is it a dict box
    je pr_dict  # dicts recurse in repr mode
    lea rcx, [rip + type_set]  # set type marker address
    cmp rax, rcx  # is it a set box
    je pr_set  # sets recurse in repr mode
    lea rcx, [rip + type_range]  # range type marker address
    cmp rax, rcx  # is it a range box
    je pr_range  # ranges spell like their constructor
    jmp abort_type  # unknown type aborts with error
pr_none:  # None spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_none]  # point at None spelling
    mov rdx, 4  # None is 4 bytes
    call write_all  # write the word
    jmp pr_ret  # skip other cases
pr_true:  # True spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_true]  # point at True spelling
    mov rdx, 4  # True is 4 bytes
    call write_all  # write the word
    jmp pr_ret  # skip other cases
pr_false:  # False spelling path
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_false]  # point at False spelling
    mov rdx, 5  # False is 5 bytes
    call write_all  # write the word
    jmp pr_ret  # skip other cases
pr_int:  # int payload path
    mov rdi, [rbx + 16]  # load ob_value at offset 16
    call print_int_value  # spell decimal digits
    jmp pr_ret  # skip remaining cases
pr_float:  # float payload path (same spelling in str and repr mode)
    mov rdi, rbx  # arg = borrowed float object
    call print_float  # spell shortest round-trip repr bytes
    jmp pr_ret  # skip remaining cases
pr_str:  # quoted str path
    mov rdi, rbx  # arg = borrowed str
    call print_quoted  # write '...' with backslash escapes
    jmp pr_ret  # skip remaining cases
pr_list:  # list bracketing path, elements in repr mode
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load ob_len list length
    mov r13, [rbx + 32]  # load ob_items element pointer array
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrack]  # point at open bracket
    mov rdx, 1  # one byte
    call write_all  # write opening bracket
pr_list_loop:  # loop over elements
    cmp r14, r12  # check if index reached length
    jae pr_list_end  # done when all elements printed
    test r14, r14  # check if first element
    jz pr_list_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
pr_list_no_comma:  # print one element in repr mode
    mov rdi, [r13 + r14*8]  # load element pointer items[i]
    call print_repr  # recurse in repr mode (strings stay quoted)
    inc r14  # advance to next index
    jmp pr_list_loop  # check next element
pr_list_end:  # list tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrack]  # point at close bracket
    mov rdx, 1  # one byte
    call write_all  # write closing bracket
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp pr_ret  # skip tuple path below
pr_tuple:  # tuple bracketing path, elements in repr mode
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load ob_len tuple length
    mov r13, [rbx + 32]  # load ob_items element pointer array
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_oparen]  # point at open parenthesis
    mov rdx, 1  # one byte
    call write_all  # write opening parenthesis
pr_tuple_loop:  # loop over elements
    cmp r14, r12  # check if index reached length
    jae pr_tuple_end  # done when all elements printed
    test r14, r14  # check if first element
    jz pr_tuple_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
pr_tuple_no_comma:  # print one element in repr mode
    mov rdi, [r13 + r14*8]  # load element pointer items[i]
    call print_repr  # recurse in repr mode (strings stay quoted)
    inc r14  # advance to next index
    jmp pr_tuple_loop  # check next element
pr_tuple_end:  # tuple tail: one-element tuples need a trailing comma
    cmp r12, 1  # exactly one element?
    jne pr_tuple_close  # zero or many need no extra comma
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 1  # one byte: just the comma, like CPython's (x,)
    call write_all  # write trailing comma
pr_tuple_close:  # closing parenthesis either way
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cparen]  # point at close parenthesis
    mov rdx, 1  # one byte
    call write_all  # write closing parenthesis
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp pr_ret  # skip dict path below
pr_dict:  # dict display path, keys and values in repr mode
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load entry count (dense length)
    mov r13, [rbx + 40]  # load dense entry buffer base
    xor r14d, r14d  # index i starts at 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrace]  # point at open brace
    mov rdx, 1  # one byte
    call write_all  # write opening brace
pr_dict_loop:  # loop over entries in insertion order
    cmp r14, r12  # check if index reached count
    jae pr_dict_end  # done when all entries printed
    test r14, r14  # check if first entry
    jz pr_dict_no_comma  # no separator before entry 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
pr_dict_no_comma:  # print one key: value pair, both in repr mode
    imul rax, r14, 24  # rax = byte offset of entry i
    add rax, r13  # rax = entry address (hash/key/val run)
    mov rdi, [rax + 8]  # rdi = key object (borrowed)
    call print_repr  # spell the key in repr mode
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_colon]  # point at colon-space spelling
    mov rdx, 2  # colon-space is 2 bytes
    call write_all  # write separator
    imul rax, r14, 24  # rax recomputes entry offset (calls clobbered it)
    add rax, r13  # rax = entry address again
    mov rdi, [rax + 16]  # rdi = value object (borrowed)
    call print_repr  # spell the value in repr mode
    inc r14  # advance to next entry
    jmp pr_dict_loop  # check next entry
pr_dict_end:  # dict tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrace]  # point at close brace
    mov rdx, 1  # one byte
    call write_all  # write closing brace
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp pr_ret  # skip the range path below
pr_range:  # range display path: constructor spelling, same in both modes
    mov rdi, rbx  # arg = borrowed range
    call print_range_contents  # spell range(start, stop[, step])
    jmp pr_ret  # skip the set path below
pr_set:  # set display path in repr mode: same table-order walk as printing
    mov rax, [rip + print_depth]  # load current nesting depth
    cmp rax, 100  # compare against depth cap 100
    jae abort_recursion  # abort instead of overflowing native stack
    inc qword ptr [rip + print_depth]  # count entering one deeper level
    mov r12, [rbx + 16]  # load used count (active entries)
    test r12, r12  # empty set?
    jz pr_set_empty  # CPython spells it set(), never {}
    mov r13, [rbx + 40]  # load table buffer base
    mov r14, [rbx + 32]  # load mask for the slot bound
    xor r15d, r15d  # r15d zeroes the table cursor
    xor r12d, r12d  # r12d = printed-anything-yet flag (comma after the first)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_obrace]  # point at open brace
    mov rdx, 1  # one byte
    call write_all  # write opening brace
pr_set_loop:  # loop over table slots in order, skipping virgin/dummy ones
    cmp r15, r14  # check if cursor passed the mask
    ja pr_set_end  # done when every slot visited
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    add rax, r13  # rax = entry address
    mov rdi, [rax + 8]  # rdi = stored key (borrowed)
    test rdi, rdi  # virgin?
    jz pr_set_next  # NULL key: skip
    lea rcx, [rip + set_dummy]  # dummy marker address
    cmp rdi, rcx  # tombstone?
    je pr_set_next  # dummy: skip
    test r12, r12  # check if this is the first printed element
    jz pr_set_no_comma  # no separator before element 0
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space spelling
    mov rdx, 2  # comma-space is 2 bytes
    call write_all  # write separator
pr_set_no_comma:  # print one element in repr mode
    mov rax, r15  # rax recomputes the offset (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    add rax, r13  # rax = entry address again (r13 survived: callee-saved)
    mov rdi, [rax + 8]  # rdi = stored key (borrowed)
    call print_repr  # recurse in repr mode (strings stay quoted)
    mov r12d, 1  # an element printed: later ones need the separator
pr_set_next:  # advance to the next slot
    inc r15  # advance cursor
    jmp pr_set_loop  # check next slot
pr_set_end:  # set tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrace]  # point at close brace
    mov rdx, 1  # one byte
    call write_all  # write closing brace
    dec qword ptr [rip + print_depth]  # count leaving one level
    jmp pr_ret  # skip the empty-set spelling below
pr_set_empty:  # empty set spells set(), like CPython
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_set_empty]  # point at set() spelling
    mov rdx, 5  # set() is 5 bytes
    call write_all  # write the word
    dec qword ptr [rip + print_depth]  # count leaving one level
pr_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- print_range_contents: range(start, stop[, step]) --------------------------
# Minimal constructor spelling, like CPython repr: two args when the step
# is 1, three otherwise; stop is recomputed as start + len * step. Ranges
# are leaves (nothing nests inside), so no depth guard is needed.
print_range_contents:  # rdi = borrowed range
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed range
    mov r12, [rbx + 24]  # r12 = start value
    mov r13, [rbx + 32]  # r13 = step value
    mov r15, [rbx + 40]  # r15 = stored stop value (verbatim, like CPython)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + word_range]  # point at the word "range"
    mov rdx, 5  # five bytes, no parenthesis yet
    call write_all  # write range
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_oparen]  # point at open parenthesis
    mov rdx, 1  # one byte
    call write_all  # write (
    mov rdi, r12  # arg = raw start value
    call print_int_value  # spell the start digits
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space separator
    mov rdx, 2  # two bytes
    call write_all  # write ", "
    mov rdi, r15  # arg = raw stop value
    call print_int_value  # spell the stop digits
    cmp r13, 1  # default step?
    je print_range_close  # step 1 stays implicit
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_comma]  # point at comma-space separator
    mov rdx, 2  # two bytes
    call write_all  # write a second ", "
    mov rdi, r13  # arg = raw step value
    call print_int_value  # spell the step digits
print_range_close:  # argument list complete
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cparen]  # point at close parenthesis
    mov rdx, 1  # one byte
    call write_all  # write )
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- print_quoted: one str in quotes with backslash escapes ----------------
# CPython repr rules for ASCII, shared with repr_quoted_new: a string
# holding a single quote but no double quote wraps in double quotes,
# everything else wraps in single quotes. Backslash and the wrapping
# quote double up with a backslash, \n \r \t use letter escapes, other
# bytes below 32 or at/over 127 use \xNN, everything else prints bare
# (the non-wrapping quote included).
print_quoted:  # rdi = borrowed str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: 4-byte escape buffer at [rsp] (keeps 16-aligned)
    mov rbx, rdi  # rbx keeps borrowed str
    mov r12, [rbx + 24]  # r12 = string data pointer
    mov r13, [rbx + 16]  # r13 = byte length
    xor r15d, r15d  # r15d = quote flags (bit 0: holds ', bit 1: holds ")
    xor ecx, ecx  # ecx zeroes the scan index (no calls in the scan)
print_quoted_scan:  # one byte per trip, recording which quotes occur
    cmp rcx, r13  # check index against length
    jae print_quoted_chose  # done when every byte is seen
    mov al, [r12 + rcx]  # al loads source byte i
    cmp al, 39  # single quote?
    jne print_quoted_not_sq  # skip the flag when different
    or r15d, 1  # record the single quote
print_quoted_not_sq:  # check the double quote next
    cmp al, 34  # double quote?
    jne print_quoted_not_dq  # skip the flag when different
    or r15d, 2  # record the double quote
print_quoted_not_dq:  # advance to the next byte
    inc rcx  # advance scan index
    jmp print_quoted_scan  # check the next byte
print_quoted_chose:  # pick the wrapping quote from the flags
    cmp r15d, 1  # holds ' but no "?
    jne print_quoted_single  # anything else keeps single quotes
    mov r15b, 34  # holds ' but no ": wrap in double quotes, like CPython
    jmp print_quoted_have  # quote chosen
print_quoted_single:  # default wrapping quote
    mov r15b, 39  # single quotes (a fresh byte write: no flag bits survive)
print_quoted_have:  # r15b = wrapping quote byte
    mov byte ptr [rsp], r15b  # scratch byte 0 = the opening quote
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at scratch byte
    mov rdx, 1  # one byte
    call write_all  # write the opening quote
    xor r14d, r14d  # r14d zeroes byte index i
print_quoted_loop:  # one output chunk per input byte
    cmp r14, r13  # check byte index against length
    jae print_quoted_end  # done when all bytes spelled
    mov al, [r12 + r14]  # al loads source byte i
    cmp al, 92  # backslash?
    je print_quoted_bs  # double it
    cmp al, r15b  # wrapping quote? (the other quote spells bare)
    je print_quoted_sq  # backslash it
    cmp al, 10  # newline?
    je print_quoted_nl  # letter escape
    cmp al, 13  # carriage return?
    je print_quoted_cr  # letter escape
    cmp al, 9  # tab?
    je print_quoted_tab  # letter escape
    cmp al, 32  # below printable space?
    jb print_quoted_hex  # hex escape
    cmp al, 127  # DEL and above?
    jae print_quoted_hex  # hex escape
    mov [rsp], al  # scratch byte 0 = the bare byte
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at scratch byte
    mov rdx, 1  # one byte
    call write_all  # write the bare byte
    jmp print_quoted_next  # advance to the next byte
print_quoted_bs:  # backslash doubles to two backslashes
    mov word ptr [rsp], 0x5c5c  # scratch = "\\" (little-endian pair)
    jmp print_quoted_two  # write both scratch bytes
print_quoted_sq:  # wrapping quote gains a backslash
    mov byte ptr [rsp], 92  # scratch[0] = backslash
    mov byte ptr [rsp + 1], r15b  # scratch[1] = the wrapping quote
    jmp print_quoted_two  # write both scratch bytes
print_quoted_nl:  # newline spells as backslash-n
    mov word ptr [rsp], 0x6e5c  # scratch = "\n" letters
    jmp print_quoted_two  # write both scratch bytes
print_quoted_cr:  # carriage return spells as backslash-r
    mov word ptr [rsp], 0x725c  # scratch = "\r" letters
    jmp print_quoted_two  # write both scratch bytes
print_quoted_tab:  # tab spells as backslash-t
    mov word ptr [rsp], 0x745c  # scratch = "\t" letters
print_quoted_two:  # common 2-byte escape exit
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at scratch pair
    mov rdx, 2  # two bytes
    call write_all  # write the escape
    jmp print_quoted_next  # advance to the next byte
print_quoted_hex:  # \xNN for control bytes and DEL
    mov dl, al  # dl keeps the byte while al computes digits
    mov byte ptr [rsp], 92  # scratch[0] = backslash
    mov byte ptr [rsp + 1], 120  # scratch[1] = 'x'
    mov al, dl  # al reloads the byte for nibble math
    shr al, 4  # al = high nibble 0..15
    cmp al, 10  # hex digit or letter?
    jb print_quoted_hex_hi_d  # 0-9 spells directly
    add al, 87  # 10..15 spells as 'a'..'f' (97 - 10)
    jmp print_quoted_hex_hi_done  # store the high digit
print_quoted_hex_hi_d:  # high nibble is a decimal digit
    add al, 48  # 0..9 spells as '0'..'9'
print_quoted_hex_hi_done:  # al = high hex digit
    mov [rsp + 2], al  # scratch[2] = high digit
    mov al, dl  # al reloads the byte for the low nibble
    and al, 15  # al = low nibble 0..15
    cmp al, 10  # hex digit or letter?
    jb print_quoted_hex_lo_d  # 0-9 spells directly
    add al, 87  # 10..15 spells as 'a'..'f'
    jmp print_quoted_hex_lo_done  # store the low digit
print_quoted_hex_lo_d:  # low nibble is a decimal digit
    add al, 48  # 0..9 spells as '0'..'9'
print_quoted_hex_lo_done:  # al = low hex digit
    mov [rsp + 3], al  # scratch[3] = low digit
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at scratch "\xNN"
    mov rdx, 4  # four bytes
    call write_all  # write the hex escape
print_quoted_next:  # advance to the next source byte
    inc r14  # advance byte index
    jmp print_quoted_loop  # spell the next byte
print_quoted_end:  # all bytes spelled: close the quote
    mov byte ptr [rsp], r15b  # scratch byte 0 = the closing quote
    mov rdi, 1  # stdout fd
    mov rsi, rsp  # point at scratch byte
    mov rdx, 1  # one byte
    call write_all  # write the closing quote
    add rsp, 16  # drop the scratch buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- repr_of: CPython repr() as a new owned str ---------------------------------
# Input: rdi = borrowed object. Output: rax = new owned str spelling it.
# Scalars spell exactly like printing (ints decimal incl. INT64_MIN, floats
# shortest round-trip via ryu_d2d plus format_float, True/False/None by
# word), except strings, which print bare but quote here with CPython's
# quote choice: a string holding a single quote but no double quote wraps
# in double quotes, everything else wraps in single quotes; backslash and
# the wrapping quote double up with a backslash, tab/newline/carriage
# return use letter escapes, and every other byte below 32 or at/above 127
# uses lowercase \xNN (other letter escapes like \a never appear, like
# CPython). Lists, tuples, dicts, and sets recurse with CPython
# separators (`[1, 2]`, `(1,)` with its trailing comma, `()`, `{'k': 1}`,
# non-empty sets in table order like printing, empty set as `set()`),
# ranges spell their constructor (`range(0, 3)`, step only when not 1),
# and class instances — plain dicts sharing the dict tag — spell their
# namespace exactly like printing (no __repr__ lookup exists: instances
# carry no class tag, so defining __repr__ stays allowed-but-never-called).
# Reference cycles terminate like CPython: a container already on the
# current repr path spells `[...]`, `(...)`, or `{...}` instead of
# recursing, tracked in a 512-entry identity stack (overflow aborts
# RecursionError defensively; exc_check resets the depth on unwind so a
# caught failure never fakes a later cycle). Ownership follows the house
# rule: the input is borrowed, every helper below returns a new owned str
# built with str_new/str_from_buf/str_concat (byte buffers leak by design,
# headers recycle), and append helpers consume the accumulator they extend.
# Bool checks run by singleton identity before the int tag, mirroring the
# isinstance bool/int asymmetry (the only bool objects are the singletons).
.equ REPR_SEEN_MAX, 512  # cycle-stack slots (4096 bytes of bss above)
.p2align 4  # align code to 16 bytes for fast fetch
.globl repr_of  # export repr builtin for generated code
.type repr_of, @function  # mark symbol as a function for the linker
repr_of:  # entry: rdi holds borrowed object pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # keep object in callee-saved rbx
    lea rcx, [rip + aython_none]  # load immortal None address
    cmp rbx, rcx  # identity check before type dispatch
    je repr_scalar  # None spells the same either way
    lea rcx, [rip + aython_true]  # load immortal True address
    cmp rbx, rcx  # identity check for True (before the int tag below)
    je repr_scalar  # True spells the same either way
    lea rcx, [rip + aython_false]  # load immortal False address
    cmp rbx, rcx  # identity check for False (before the int tag below)
    je repr_scalar  # False spells the same either way
    mov rax, [rbx + 8]  # load ob_type at offset 8
    lea rcx, [rip + type_int]  # int type marker address
    cmp rax, rcx  # is it an int box
    je repr_scalar  # ints spell the same either way
    lea rcx, [rip + type_float]  # float type marker address
    cmp rax, rcx  # is it a float box
    je repr_float  # floats spell the same either way
    lea rcx, [rip + type_str]  # str type marker address
    cmp rax, rcx  # is it a str box
    je repr_str  # strings print QUOTED in repr mode
    lea rcx, [rip + type_list]  # list type marker address
    cmp rax, rcx  # is it a list box
    je repr_cont  # lists recurse with cycle markers
    lea rcx, [rip + type_tuple]  # tuple type marker address
    cmp rax, rcx  # is it a tuple box
    je repr_cont  # tuples recurse with cycle markers
    lea rcx, [rip + type_dict]  # dict type marker address
    cmp rax, rcx  # is it a dict box (or a class instance: same tag)
    je repr_cont  # dicts recurse with cycle markers
    lea rcx, [rip + type_set]  # set type marker address
    cmp rax, rcx  # is it a set box
    je repr_cont  # sets recurse with cycle markers
    lea rcx, [rip + type_range]  # range type marker address
    cmp rax, rcx  # is it a range box
    je repr_range  # ranges spell their constructor
    jmp abort_type  # defensive: every tag above is covered
repr_scalar:  # None/True/False/int path (str() and repr() agree here)
    mov rdi, rbx  # arg = borrowed scalar (helper borrows it)
    call str_of_value  # rax = new owned word/decimal spelling
    jmp repr_ret  # join the exit
repr_float:  # float path (same shortest-round-trip bytes as printing)
    mov rdi, rbx  # arg = borrowed float (helper borrows it)
    call repr_float_new  # rax = new owned float spelling
    jmp repr_ret  # join the exit
repr_str:  # quoted str path with CPython quote choice
    mov rdi, rbx  # arg = borrowed str (helper borrows it)
    call repr_quoted_new  # rax = new owned quoted spelling
    jmp repr_ret  # join the exit
repr_range:  # range path (constructor spelling, like printing)
    mov rdi, rbx  # arg = borrowed range (helper borrows it)
    call repr_range_new  # rax = new owned range(...) spelling
    jmp repr_ret  # join the exit
repr_cont:  # container path (recursive spelling with cycle markers)
    mov rdi, rbx  # arg = borrowed container (helper borrows it)
    call repr_container  # rax = new owned recursive spelling
repr_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- internal: repr_append_cstr -------------------------------------------
# Inputs: rdi = owned acc (CONSUMED), rsi = const bytes, rdx = const len.
# Output: rax = new owned acc with the const bytes appended. The const is
# borrowed; the old acc is released inside, so callers just re-park rax.
repr_append_cstr:  # entry: owned acc plus borrowed const run
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps owned acc (consumed below)
    mov r12, rsi  # r12 keeps const pointer across the box call
    mov r13, rdx  # r13 keeps const length across the box call
    mov rdi, r12  # arg1 = const bytes (str_new copies them)
    mov rsi, r13  # arg2 = const length
    call str_new  # rax = new owned const spelling
    mov r14, rax  # r14 keeps owned const spelling
    mov rdi, rbx  # arg1 = acc (str_concat borrows it)
    mov rsi, r14  # arg2 = const spelling (str_concat borrows it)
    call str_concat  # rax = new owned extended acc
    mov r15, rax  # r15 keeps new acc across the cleanup calls
    mov rdi, rbx  # arg = old owned acc
    call aython_decref  # release it (the new acc keeps its own copy)
    mov rdi, r14  # arg = owned const spelling
    call aython_decref  # release it (same reason)
    mov rax, r15  # rax = new owned acc for our caller
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned acc in rax

# ---- internal: repr_append_repr -------------------------------------------
# Inputs: rdi = owned acc (CONSUMED), rsi = borrowed element.
# Output: rax = new owned acc with repr(element) appended. The element is
# borrowed (repr_of never consumes); the old acc is released inside.
repr_append_repr:  # entry: owned acc plus borrowed element
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps owned acc (consumed below)
    mov r12, rsi  # r12 keeps borrowed element across the spell call
    mov rdi, r12  # arg = borrowed element (repr_of borrows it)
    call repr_of  # rax = new owned element spelling (may recurse)
    mov r14, rax  # r14 keeps owned element spelling
    mov rdi, rbx  # arg1 = acc (str_concat borrows it)
    mov rsi, r14  # arg2 = element spelling (str_concat borrows it)
    call str_concat  # rax = new owned extended acc
    mov r15, rax  # r15 keeps new acc across the cleanup calls
    mov rdi, rbx  # arg = old owned acc
    call aython_decref  # release it (the new acc keeps its own copy)
    mov rdi, r14  # arg = owned element spelling
    call aython_decref  # release it (same reason)
    mov rax, r15  # rax = new owned acc for our caller
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned acc in rax

# ---- internal: repr_append_int --------------------------------------------
# Inputs: rdi = owned acc (CONSUMED), rsi = raw i64 value.
# Output: rax = new owned acc with the decimal spelling appended. Boxes
# through int_new plus str_of_value, so INT64_MIN and zero match print.
repr_append_int:  # entry: owned acc plus raw integer value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps owned acc (consumed below)
    mov r12, rsi  # r12 keeps raw value across the box call
    mov rdi, r12  # arg = raw value
    call int_new  # rax = new owned int box (immortal when small, still safe to release)
    mov r14, rax  # r14 keeps owned int box
    mov rdi, r14  # arg = borrowed box (str_of_value borrows it)
    call str_of_value  # rax = new owned decimal spelling
    mov r15, rax  # r15 keeps owned decimal spelling
    mov rdi, rbx  # arg1 = acc (str_concat borrows it)
    mov rsi, r15  # arg2 = decimal spelling (str_concat borrows it)
    call str_concat  # rax = new owned extended acc
    mov rbx, rax  # rbx keeps new acc across the cleanup calls
    mov rdi, r14  # arg = owned int box
    call aython_decref  # release it (no-op on immortal small ints)
    mov rdi, r15  # arg = owned decimal spelling
    call aython_decref  # release it (the new acc keeps its own copy)
    mov rax, rbx  # rax = new owned acc for our caller
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned acc in rax

# ---- internal: repr_container ----------------------------------------------
# Input: rdi = borrowed list/tuple/dict/set. Output: rax = new owned str.
# Pushes the container on the repr identity stack (spelling the CPython
# cycle marker when it is already there), dispatches to the per-tag
# builder, then pops. The per-tag loops borrow every element; builders
# own every intermediate they make.
repr_container:  # entry: rdi holds borrowed container pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, [rbx + 8]  # r12 keeps the tag (decides marker plus builder)
    mov r13, [rip + repr_depth]  # r13 = live stack entries
    lea r15, [rip + repr_seen]  # r15 = stack base (rip+index is illegal)
    xor r14d, r14d  # r14d zeroes the scan index
repr_scan:  # walk the live stack looking for this identity
    cmp r14, r13  # check index against live count
    jae repr_nocycle  # miss: push and build below
    mov rax, [r15 + r14*8]  # rax = stacked identity at index
    cmp rax, rbx  # same object?
    je repr_cycle  # hit: spell the CPython marker, no recursion
    inc r14  # advance to the next stacked identity
    jmp repr_scan  # check the next slot
repr_nocycle:  # container not on the path: push it and build
    cmp r13, REPR_SEEN_MAX  # room for one more?
    jae abort_recursion  # full: defensive RecursionError, like the print cap
    mov [r15 + r13*8], rbx  # stack[depth] = this identity
    inc qword ptr [rip + repr_depth]  # one more live entry
    lea rcx, [rip + type_list]  # list tag?
    cmp r12, rcx  # compare saved tag against list
    je repr_do_list  # build the bracketed spelling
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp r12, rcx  # compare saved tag against tuple
    je repr_do_tuple  # build the parenthesized spelling
    lea rcx, [rip + type_dict]  # dict tag (instances share it)?
    cmp r12, rcx  # compare saved tag against dict
    je repr_do_dict  # build the braced spelling
    mov rdi, rbx  # only the set tag is left: arg = borrowed set
    call repr_build_set  # rax = new owned set spelling
    jmp repr_popped  # pop the stack and exit
repr_do_list:  # list builder dispatch
    mov rdi, rbx  # arg = borrowed list (builder borrows it)
    call repr_build_list  # rax = new owned list spelling
    jmp repr_popped  # pop the stack and exit
repr_do_tuple:  # tuple builder dispatch
    mov rdi, rbx  # arg = borrowed tuple (builder borrows it)
    call repr_build_tuple  # rax = new owned tuple spelling
    jmp repr_popped  # pop the stack and exit
repr_do_dict:  # dict builder dispatch (instances spell the same way)
    mov rdi, rbx  # arg = borrowed dict (builder borrows it)
    call repr_build_dict  # rax = new owned dict spelling
repr_popped:  # builders return here with the owned spelling in rax
    mov rbx, rax  # rbx keeps owned spelling across the pop
    dec qword ptr [rip + repr_depth]  # forget this identity
    mov rax, rbx  # rax = owned spelling for our caller
    jmp repr_cont_ret  # join the exit
repr_cycle:  # container already on the path: spell the CPython marker
    lea rcx, [rip + type_list]  # list tag?
    cmp r12, rcx  # compare saved tag against list
    je repr_cyc_list  # lists mark [...]
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp r12, rcx  # compare saved tag against tuple
    je repr_cyc_tuple  # tuples mark (...)
    lea rdi, [rip + mark_dict_cycle]  # dicts and sets mark {...}
    mov rsi, 5  # marker is five bytes
    call str_new  # rax = new owned marker spelling
    jmp repr_cont_ret  # join the exit (no push happened, no pop needed)
repr_cyc_list:  # recursive list marks [...]
    lea rdi, [rip + mark_list_cycle]  # point at [...] bytes
    mov rsi, 5  # marker is five bytes
    call str_new  # rax = new owned marker spelling
    jmp repr_cont_ret  # join the exit
repr_cyc_tuple:  # recursive tuple marks (...)
    lea rdi, [rip + mark_tuple_cycle]  # point at (...) bytes
    mov rsi, 5  # marker is five bytes
    call str_new  # rax = new owned marker spelling
repr_cont_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- internal: repr_build_list ----------------------------------------------
# Input: rdi = borrowed list (already on the repr stack). Output: rax =
# new owned `[...]` spelling, elements in repr mode with `, ` separators.
repr_build_list:  # entry: rdi holds borrowed list pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed list
    mov r12, [rbx + 16]  # r12 = ob_len list length
    mov r13, [rbx + 32]  # r13 = ob_items element pointer array
    lea rdi, [rip + ch_obrack]  # point at open bracket
    mov rsi, 1  # one byte
    call str_new  # rax = new owned "[" accumulator
    mov r14, rax  # r14 keeps owned acc (consumed by appends)
    xor r15d, r15d  # r15d zeroes element index i
repr_list_loop:  # one element per trip
    cmp r15, r12  # check index against length
    jae repr_list_end  # done when every element is spelled
    test r15, r15  # check if first element
    jz repr_list_no_sep  # no separator before element 0
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov r14, rax  # re-park the owned acc
repr_list_no_sep:  # spell one element in repr mode
    mov rsi, [r13 + r15*8]  # arg2 = borrowed element items[i]
    mov rdi, r14  # arg1 = owned acc (consumed)
    call repr_append_repr  # rax = acc plus element spelling
    mov r14, rax  # re-park the owned acc
    inc r15  # advance to the next index
    jmp repr_list_loop  # spell the next element
repr_list_end:  # list tail
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_cbrack]  # arg2 = close bracket bytes
    mov rdx, 1  # one byte
    call repr_append_cstr  # rax = final owned "[...]" spelling
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return final owned spelling in rax

# ---- internal: repr_build_tuple ----------------------------------------------
# Input: rdi = borrowed tuple (already on the repr stack). Output: rax =
# new owned `(...)` spelling: `()` when empty, `(x,)` for one element
# with CPython's trailing comma, `(x, y)` otherwise.
repr_build_tuple:  # entry: rdi holds borrowed tuple pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed tuple
    mov r12, [rbx + 16]  # r12 = ob_len tuple length
    mov r13, [rbx + 32]  # r13 = ob_items element pointer array
    lea rdi, [rip + ch_oparen]  # point at open parenthesis
    mov rsi, 1  # one byte
    call str_new  # rax = new owned "(" accumulator
    mov r14, rax  # r14 keeps owned acc (consumed by appends)
    xor r15d, r15d  # r15d zeroes element index i
repr_tuple_loop:  # one element per trip
    cmp r15, r12  # check index against length
    jae repr_tuple_end  # done when every element is spelled
    test r15, r15  # check if first element
    jz repr_tuple_no_sep  # no separator before element 0
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov r14, rax  # re-park the owned acc
repr_tuple_no_sep:  # spell one element in repr mode
    mov rsi, [r13 + r15*8]  # arg2 = borrowed element items[i]
    mov rdi, r14  # arg1 = owned acc (consumed)
    call repr_append_repr  # rax = acc plus element spelling
    mov r14, rax  # re-park the owned acc
    inc r15  # advance to the next index
    jmp repr_tuple_loop  # spell the next element
repr_tuple_end:  # tuple tail: one element needs the trailing comma
    cmp r12, 1  # exactly one element?
    jne repr_tuple_close  # zero or many need no extra comma
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma bytes (first byte only)
    mov rdx, 1  # one byte: just the comma, like CPython's (x,)
    call repr_append_cstr  # rax = acc plus trailing comma
    mov r14, rax  # re-park the owned acc
repr_tuple_close:  # closing parenthesis either way
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_cparen]  # arg2 = close parenthesis bytes
    mov rdx, 1  # one byte
    call repr_append_cstr  # rax = final owned "(...)" spelling
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return final owned spelling in rax

# ---- internal: repr_build_dict -----------------------------------------------
# Input: rdi = borrowed dict (already on the repr stack; class instances
# share this tag and spell identically). Output: rax = new owned `{...}`
# spelling in insertion order, keys and values in repr mode with `: `
# between each pair and `, ` between pairs (`{}` when empty).
repr_build_dict:  # entry: rdi holds borrowed dict pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, [rbx + 16]  # r12 = entry count (dense length)
    mov r13, [rbx + 40]  # r13 = dense entry buffer base
    lea rdi, [rip + ch_obrace]  # point at open brace
    mov rsi, 1  # one byte
    call str_new  # rax = new owned "{" accumulator
    mov r14, rax  # r14 keeps owned acc (consumed by appends)
    xor r15d, r15d  # r15d zeroes entry index i
repr_dict_loop:  # one entry per trip
    cmp r15, r12  # check index against count
    jae repr_dict_end  # done when every entry is spelled
    test r15, r15  # check if first entry
    jz repr_dict_no_sep  # no separator before entry 0
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov r14, rax  # re-park the owned acc
repr_dict_no_sep:  # spell one key: value pair, both in repr mode
    imul rax, r15, 24  # rax = byte offset of entry i
    add rax, r13  # rax = entry address (hash/key/val run)
    mov rsi, [rax + 8]  # arg2 = borrowed key object
    mov rdi, r14  # arg1 = owned acc (consumed)
    call repr_append_repr  # rax = acc plus key spelling
    mov r14, rax  # re-park the owned acc
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_colon]  # arg2 = colon-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov r14, rax  # re-park the owned acc
    imul rax, r15, 24  # rax recomputes entry offset (calls clobbered it)
    add rax, r13  # rax = entry address again
    mov rsi, [rax + 16]  # arg2 = borrowed value object
    mov rdi, r14  # arg1 = owned acc (consumed)
    call repr_append_repr  # rax = acc plus value spelling
    mov r14, rax  # re-park the owned acc
    inc r15  # advance to the next entry
    jmp repr_dict_loop  # spell the next entry
repr_dict_end:  # dict tail
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_cbrace]  # arg2 = close brace bytes
    mov rdx, 1  # one byte
    call repr_append_cstr  # rax = final owned "{...}" spelling
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return final owned spelling in rax

# ---- internal: repr_build_set -------------------------------------------------
# Input: rdi = borrowed set (already on the repr stack). Output: rax =
# new owned `{...}` spelling walking the table in slot order exactly
# like printing (virgin and dummy slots skipped), `set()` when empty.
repr_build_set:  # entry: rdi holds borrowed set pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed set
    mov rax, [rbx + 16]  # rax = used count (active entries)
    test rax, rax  # empty set?
    jnz repr_set_walk  # CPython spells it set(), never {}
    lea rdi, [rip + word_set_empty]  # point at set() spelling
    mov rsi, 5  # set() is five bytes
    call str_new  # rax = new owned empty-set spelling
    jmp repr_set_ret  # join the exit (no stack entry was built here)
repr_set_walk:  # non-empty set: brace walk in table order
    mov r12, [rbx + 40]  # r12 = table buffer base
    mov r13, [rbx + 32]  # r13 = mask for the slot bound
    lea rdi, [rip + ch_obrace]  # point at open brace
    mov rsi, 1  # one byte
    call str_new  # rax = new owned "{" accumulator
    mov r14, rax  # r14 keeps owned acc (consumed by appends)
    xor r15d, r15d  # r15d zeroes the table cursor
    xor ebx, ebx  # ebx = printed-anything-yet flag (set no longer needed)
repr_set_loop:  # loop over table slots in order, skipping holes
    cmp r15, r13  # check if cursor passed the mask
    ja repr_set_end  # done when every slot visited
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    add rax, r12  # rax = entry address
    mov rsi, [rax + 8]  # rsi = stored key (borrowed)
    test rsi, rsi  # virgin?
    jz repr_set_next  # NULL key: skip
    lea rcx, [rip + set_dummy]  # dummy marker address
    cmp rsi, rcx  # tombstone?
    je repr_set_next  # dummy: skip
    test ebx, ebx  # check if this is the first printed element
    jz repr_set_no_sep  # no separator before element 0
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov r14, rax  # re-park the owned acc
repr_set_no_sep:  # spell one element in repr mode
    mov rax, r15  # rax recomputes the offset (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    add rax, r12  # rax = entry address again (r12 survived: callee-saved)
    mov rsi, [rax + 8]  # arg2 = borrowed stored key
    mov rdi, r14  # arg1 = owned acc (consumed)
    call repr_append_repr  # rax = acc plus element spelling
    mov r14, rax  # re-park the owned acc
    mov ebx, 1  # an element printed: later ones need the separator
repr_set_next:  # advance to the next slot
    inc r15  # advance cursor
    jmp repr_set_loop  # check the next slot
repr_set_end:  # set tail
    mov rdi, r14  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_cbrace]  # arg2 = close brace bytes
    mov rdx, 1  # one byte
    call repr_append_cstr  # rax = final owned "{...}" spelling
repr_set_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return final owned spelling in rax

# ---- internal: repr_float_new --------------------------------------------------
# Input: rdi = borrowed float. Output: rax = new owned str with the
# shortest round-trip spelling, byte-identical to printing (ryu_d2d plus
# format_float for finite nonzero, fixed `0.0`/`-0.0`, `inf`/`-inf`,
# `nan` with the sign dropped like CPython).
repr_float_new:  # entry: rdi holds borrowed float pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed float
    mov rax, [rbx + 16]  # rax = f64 payload bits
    mov r12, rax  # r12 = bits for the sign math
    shr r12, 63  # r12d = sign (0/1, zero-extended)
    mov rcx, rax  # rcx = bits for the exponent math
    shr rcx, 52  # shift the exponent field down
    and ecx, 0x7FF  # ecx = biased exponent field
    cmp ecx, 0x7FF  # infinite or nan?
    je repr_float_special  # spelled by kind below
    test ecx, ecx  # zero exponent field?
    jnz repr_float_ryu  # normal: Ryu digits below
    mov rdx, rax  # subnormal or zero: isolate the mantissa
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = mantissa (low 52 bits)
    test rdx, rdx  # zero mantissa?
    jz repr_float_zero  # +/-0.0: fixed "0.0" spelling below
repr_float_ryu:  # finite nonzero: shortest digits plus CPython formatting
    movabs rdx, 0x7fffffffffffffff  # rdx = absolute-value mask
    and rax, rdx  # rax = abs bits (ryu_d2d takes the magnitude)
    sub rsp, 32  # output buffer (scientific max is 24 bytes)
    mov rdi, rax  # rdi = abs bits for the digit core
    call ryu_d2d  # rax = M, rdx = e (r12d sign survives: callee-saved)
    mov rsi, rsp  # rsi = output buffer
    call format_float  # rax = byte length (M/e in rax/rdx, sign in r12d)
    mov rsi, rax  # arg2 = byte length
    mov rdi, rsp  # arg1 = output buffer
    jmp repr_float_box  # box the buffer and exit
repr_float_zero:  # signed zero: "-" plus "0.0", like CPython
    sub rsp, 32  # output buffer (4 bytes used)
    mov rsi, rsp  # rsi = buffer cursor
    test r12d, r12d  # negative?
    jz repr_float_zp  # no: plain "0.0"
    mov byte ptr [rsi], 45  # '-' sign, like CPython's "-0.0"
    inc rsi  # advance past the sign
repr_float_zp:  # cursor in rsi: spell "0.0"
    mov byte ptr [rsi], 48  # '0'
    mov byte ptr [rsi + 1], 46  # '.'
    mov byte ptr [rsi + 2], 48  # '0'
    add rsi, 3  # cursor past "0.0"
    mov rdx, rsi  # rdx = end for the length math
    sub rdx, rsp  # rdx = byte length (3 or 4)
    mov rsi, rdx  # arg2 = byte length
    mov rdi, rsp  # arg1 = output buffer
    jmp repr_float_box  # box the buffer and exit
repr_float_special:  # infinite or nan: spelled by kind, like CPython
    mov rdx, rax  # rdx = bits for the mantissa test
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = mantissa (low 52 bits)
    test rdx, rdx  # nonzero mantissa?
    jnz repr_float_nan  # nan: plain "nan" below (CPython drops the sign)
    sub rsp, 32  # output buffer (4 bytes used)
    mov rsi, rsp  # rsi = buffer cursor
    test r12d, r12d  # negative?
    jz repr_float_ip  # no: plain "inf"
    mov byte ptr [rsi], 45  # '-' sign, like CPython's "-inf"
    inc rsi  # advance past the sign
repr_float_ip:  # cursor in rsi: spell "inf"
    mov byte ptr [rsi], 105  # 'i'
    mov byte ptr [rsi + 1], 110  # 'n'
    mov byte ptr [rsi + 2], 102  # 'f'
    add rsi, 3  # cursor past "inf"
    mov rdx, rsi  # rdx = end for the length math
    sub rdx, rsp  # rdx = byte length (3 or 4)
    mov rsi, rdx  # arg2 = byte length
    mov rdi, rsp  # arg1 = output buffer
    jmp repr_float_box  # box the buffer and exit
repr_float_nan:  # nan: CPython spells every nan "nan" (sign dropped)
    sub rsp, 32  # output buffer (3 bytes used)
    mov byte ptr [rsp], 110  # 'n'
    mov byte ptr [rsp + 1], 97  # 'a'
    mov byte ptr [rsp + 2], 110  # 'n'
    mov rdi, rsp  # arg1 = buffer (own stack slot)
    mov rsi, 3  # arg2 = "nan" is 3 bytes
repr_float_box:  # box the stack buffer: rdi = bytes, rsi = length
    call str_new  # rax = new owned str copying the buffer
    mov rbx, rax  # rbx keeps owned spelling (float no longer needed)
    add rsp, 32  # drop the output buffer
    mov rax, rbx  # rax = owned spelling for our caller
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- internal: repr_range_new ---------------------------------------------------
# Input: rdi = borrowed range. Output: rax = new owned `range(...)`
# spelling with the stored verbatim stop, step only when not 1 — the
# same constructor form printing uses, so repr(range(3)) is range(0, 3).
repr_range_new:  # entry: rdi holds borrowed range pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed range
    mov r12, [rbx + 24]  # r12 = start value
    mov r13, [rbx + 32]  # r13 = step value
    mov r15, [rbx + 40]  # r15 = stored stop value (verbatim, like CPython)
    lea rdi, [rip + word_range_open]  # point at the "range(" head
    mov rsi, 6  # six bytes
    call str_new  # rax = new owned accumulator
    mov rbx, rax  # rbx keeps owned acc (consumed by appends)
    mov rdi, rbx  # arg1 = owned acc (consumed)
    mov rsi, r12  # arg2 = raw start value
    call repr_append_int  # rax = acc plus start digits
    mov rbx, rax  # re-park the owned acc
    mov rdi, rbx  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov rbx, rax  # re-park the owned acc
    mov rdi, rbx  # arg1 = owned acc (consumed)
    mov rsi, r15  # arg2 = raw stop value
    call repr_append_int  # rax = acc plus stop digits
    mov rbx, rax  # re-park the owned acc
    cmp r13, 1  # default step?
    je repr_range_close  # step 1 stays implicit
    mov rdi, rbx  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_comma]  # arg2 = comma-space bytes
    mov rdx, 2  # two bytes
    call repr_append_cstr  # rax = acc plus separator
    mov rbx, rax  # re-park the owned acc
    mov rdi, rbx  # arg1 = owned acc (consumed)
    mov rsi, r13  # arg2 = raw step value
    call repr_append_int  # rax = acc plus step digits
    mov rbx, rax  # re-park the owned acc
repr_range_close:  # argument list complete
    mov rdi, rbx  # arg1 = owned acc (consumed)
    lea rsi, [rip + ch_cparen]  # arg2 = close parenthesis bytes
    mov rdx, 1  # one byte
    call repr_append_cstr  # rax = final owned "range(...)" spelling
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return final owned spelling in rax

# ---- internal: repr_quoted_new ---------------------------------------------------
# Input: rdi = borrowed str. Output: rax = new owned quoted spelling with
# CPython's quote choice: a string holding a single quote but no double
# quote wraps in double quotes, everything else wraps in single quotes.
# Backslash and the wrapping quote double up with a backslash, tab /
# newline / carriage return use letter escapes, and every other byte
# below 32 or at/above 127 uses lowercase \xHH (ASCII-only input, so no
# byte needs more). The non-wrapping quote spells bare.
repr_quoted_new:  # entry: rdi holds borrowed str pointer
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed str
    mov r12, [rbx + 24]  # r12 = string data pointer
    mov r13, [rbx + 16]  # r13 = byte length
    xor r15d, r15d  # r15d = quote flags (bit 0: holds ', bit 1: holds ")
    xor r14d, r14d  # r14d zeroes the scan index
repr_quote_scan:  # one byte per trip, recording which quotes occur
    cmp r14, r13  # check index against length
    jae repr_quote_chose  # done when every byte is seen
    mov al, [r12 + r14]  # al loads source byte i
    cmp al, 39  # single quote?
    jne repr_quote_not_sq  # skip the flag when different
    or r15d, 1  # record the single quote
repr_quote_not_sq:  # check the double quote next
    cmp al, 34  # double quote?
    jne repr_quote_not_dq  # skip the flag when different
    or r15d, 2  # record the double quote
repr_quote_not_dq:  # advance to the next byte
    inc r14  # advance scan index
    jmp repr_quote_scan  # check the next byte
repr_quote_chose:  # pick the wrapping quote from the flags
    mov al, 39  # default: single quotes
    cmp r15d, 1  # holds ' but no "?
    jne repr_quote_have  # anything else keeps single quotes
    mov al, 34  # holds ' but no ": wrap in double quotes, like CPython
repr_quote_have:  # al = wrapping quote byte
    movzx r14d, al  # r14d = wrapping quote (index dead from here on)
    mov eax, 2  # rax = output length so far (the wrapping quotes)
    xor ecx, ecx  # ecx zeroes the length index
repr_quote_len:  # one length step per input byte
    cmp rcx, r13  # check index against length
    jae repr_quote_alloc  # done when every byte is measured
    mov dl, [r12 + rcx]  # dl loads source byte i
    cmp dl, 92  # backslash?
    je repr_quote_len2  # always two bytes
    cmp dl, r14b  # wrapping quote?
    je repr_quote_len2  # doubled with a backslash
    cmp dl, 10  # newline?
    je repr_quote_len2  # letter escape, two bytes
    cmp dl, 13  # carriage return?
    je repr_quote_len2  # letter escape, two bytes
    cmp dl, 9  # tab?
    je repr_quote_len2  # letter escape, two bytes
    cmp dl, 32  # below printable space?
    jb repr_quote_len4  # hex escape, four bytes
    cmp dl, 127  # DEL and above?
    jae repr_quote_len4  # hex escape, four bytes
    inc rax  # bare byte: one output byte
    jmp repr_quote_len_next  # measure the next byte
repr_quote_len2:  # two-byte escape
    add rax, 2  # backslash plus one
    jmp repr_quote_len_next  # measure the next byte
repr_quote_len4:  # four-byte hex escape
    add rax, 4  # backslash, x, plus two digits
repr_quote_len_next:  # advance the length index
    inc rcx  # advance index
    jmp repr_quote_len  # measure the next byte
repr_quote_alloc:  # rax = total output length
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r15, rax  # r15 = buffer base
    sub rsp, 16  # park the base: [rsp] keeps it across the fill
    mov [rsp], r15  # park the buffer base
    mov rax, r15  # rax = fill cursor starting at the base
    mov byte ptr [rax], r14b  # opening wrapping quote
    inc rax  # advance past it
    xor ecx, ecx  # ecx zeroes the fill index
repr_quote_fill:  # one output chunk per input byte
    cmp rcx, r13  # check index against length
    jae repr_quote_end  # done when every byte is spelled
    mov dl, [r12 + rcx]  # dl loads source byte i
    cmp dl, 92  # backslash?
    je repr_quote_bs  # double it
    cmp dl, r14b  # wrapping quote?
    je repr_quote_esc  # backslash it (the other quote spells bare)
    cmp dl, 10  # newline?
    je repr_quote_nl  # letter escape
    cmp dl, 13  # carriage return?
    je repr_quote_cr  # letter escape
    cmp dl, 9  # tab?
    je repr_quote_tab  # letter escape
    cmp dl, 32  # below printable space?
    jb repr_quote_hex  # hex escape
    cmp dl, 127  # DEL and above?
    jae repr_quote_hex  # hex escape
    mov byte ptr [rax], dl  # bare byte
    inc rax  # advance past it
    jmp repr_quote_next  # spell the next byte
repr_quote_bs:  # backslash doubles to two backslashes
    mov byte ptr [rax], 92  # first backslash
    mov byte ptr [rax + 1], 92  # second backslash
    add rax, 2  # advance past both
    jmp repr_quote_next  # spell the next byte
repr_quote_esc:  # wrapping quote gains a backslash
    mov byte ptr [rax], 92  # backslash
    mov byte ptr [rax + 1], r14b  # the wrapping quote itself
    add rax, 2  # advance past both
    jmp repr_quote_next  # spell the next byte
repr_quote_nl:  # newline spells as backslash-n
    mov byte ptr [rax], 92  # backslash
    mov byte ptr [rax + 1], 110  # 'n'
    add rax, 2  # advance past both
    jmp repr_quote_next  # spell the next byte
repr_quote_cr:  # carriage return spells as backslash-r
    mov byte ptr [rax], 92  # backslash
    mov byte ptr [rax + 1], 114  # 'r'
    add rax, 2  # advance past both
    jmp repr_quote_next  # spell the next byte
repr_quote_tab:  # tab spells as backslash-t
    mov byte ptr [rax], 92  # backslash
    mov byte ptr [rax + 1], 116  # 't'
    add rax, 2  # advance past both
    jmp repr_quote_next  # spell the next byte
repr_quote_hex:  # \xHH for control bytes and DEL
    mov r10b, dl  # r10b keeps the byte while nibbles compute
    shr r10b, 4  # r10b = high nibble 0..15
    cmp r10b, 10  # hex digit or letter?
    jb repr_quote_hex_hi_d  # 0-9 spells directly
    add r10b, 87  # 10..15 spells as 'a'..'f' (97 - 10)
    jmp repr_quote_hex_hi_done  # store the high digit
repr_quote_hex_hi_d:  # high nibble is a decimal digit
    add r10b, 48  # 0..9 spells as '0'..'9'
repr_quote_hex_hi_done:  # r10b = high hex digit
    mov byte ptr [rax], 92  # scratch: backslash
    mov byte ptr [rax + 1], 120  # scratch: 'x'
    mov byte ptr [rax + 2], r10b  # scratch: high digit
    mov r10b, dl  # r10b reloads the byte for the low nibble
    and r10b, 15  # r10b = low nibble 0..15
    cmp r10b, 10  # hex digit or letter?
    jb repr_quote_hex_lo_d  # 0-9 spells directly
    add r10b, 87  # 10..15 spells as 'a'..'f'
    jmp repr_quote_hex_lo_done  # store the low digit
repr_quote_hex_lo_d:  # low nibble is a decimal digit
    add r10b, 48  # 0..9 spells as '0'..'9'
repr_quote_hex_lo_done:  # r10b = low hex digit
    mov byte ptr [rax + 3], r10b  # scratch: low digit
    add rax, 4  # advance past all four
repr_quote_next:  # advance to the next source byte
    inc rcx  # advance fill index
    jmp repr_quote_fill  # spell the next byte
repr_quote_end:  # all bytes spelled: close the quote and box
    mov byte ptr [rax], r14b  # closing wrapping quote
    inc rax  # cursor past it
    mov rsi, rax  # rsi = end for the length math
    sub rsi, [rsp]  # rsi = byte length (end minus base)
    mov rdi, [rsp]  # rdi = buffer base (adopted below)
    add rsp, 16  # drop the park
    call str_from_buf  # rax = new owned str wrapping the buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned quoted str in rax

# ---- Slice 3: methods pack 1 ------------------------------------------------
# str: split/join/find/replace/strip. list: extend/pop/remove.
# dict: get/pop/keys/values/items/update/setdefault. Plus obj_delitem
# for `del a[i]` / `del d[k]`. Pack 2 (further below) adds str
# lstrip/rstrip/upper/lower/startswith/endswith/splitlines/count plus the
# file_append_all helper. Ownership follows the house rule: every
# helper borrows its inputs and returns a new owned reference (void
# helpers return nothing; the generated code boxes their None).
# Methods on the wrong receiver abort TypeError (like "s".append
# already did); a method on the right receiver with a bad argument
# aborts the same kind CPython raises (empty-sep ValueError, missing
# key KeyError, empty-pop IndexError, missing-remove ValueError).
# dict.keys/values/items return fresh lists (no view objects); items
# holds 2-element [key, value] lists (no tuples in the subset). Dict
# removal (pop/del) has no tombstones: the dense entry is memmoved
# shut and the index table is rebuilt, so later probes still terminate.
# list.pop with an explicit index takes only non-negative positions
# (same MVP rule as loads and stores); pop() with no argument pops the
# last element. Negative Slice-1 indices do not exist yet.

# ---- internal: is_ws -------------------------------------------------------
# Input: al = byte (clobbered). Output: ZF set iff ASCII whitespace
# (tab..carriage-return 9-13, file/group/record/unit separators 28-31,
# or space 32). This is exactly CPython's default strip/split set over
# ASCII bytes (``str.strip()``/``split()`` with no separator): 9-13 and
# 28-32. Leaf: no calls, no stack.
is_ws:  # entry: al holds the byte to test (dead after the call)
    cmp al, 32  # space is the common case
    je is_ws_yes  # ZF set means whitespace
    cmp al, 9  # below tab?
    jb is_ws_no  # control bytes under 9 never strip (ZF clear below)
    cmp al, 13  # inside tab..carriage-return?
    jbe is_ws_yes  # ZF set means whitespace
    cmp al, 28  # below the separator block?
    jb is_ws_no  # 14-27 never strip (ZF clear below)
    cmp al, 31  # inside file/group/record/unit separators?
    jbe is_ws_yes  # ZF set means whitespace
is_ws_no:  # not whitespace: fall through with ZF clear from the last cmp
    ret  # every path above that lands here compared unequal, so ZF is clear
is_ws_yes:  # whitespace: compare equal values to set ZF
    cmp al, al  # ZF set: caller proceeds on je
    ret  # return to caller

# ---- internal: list_append_slice -------------------------------------------
# Inputs: rdi = borrowed out list, rsi = borrowed str, rdx/rdx raw lo/hi.
# Appends s[lo:hi] (already clamped) as a new owned element. Borrowed
# inputs are never consumed; the three temporaries die inside.
list_append_slice:  # entry: out, str, raw lo in rdx, raw hi in rcx
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 32  # parks: [rsp] owned lo, [rsp+8] owned hi, [rsp+16] owned word
    mov rbx, rdi  # rbx keeps borrowed out list
    mov r12, rsi  # r12 keeps borrowed str
    mov r13, rdx  # r13 keeps raw lo across the first box call
    mov r14, rcx  # r14 keeps raw hi across the first box call
    mov rdi, r13  # arg = raw lo value
    call int_new  # rax = new owned lo box
    mov [rsp], rax  # park owned lo (raw lo dead from here on)
    mov rdi, r14  # arg = raw hi value
    call int_new  # rax = new owned hi box
    mov [rsp + 8], rax  # park owned hi
    mov rdi, r12  # arg1 = borrowed str
    mov rsi, [rsp]  # arg2 = borrowed lo box
    mov rdx, [rsp + 8]  # arg3 = borrowed hi box
    call str_substr  # rax = new owned word slice
    mov [rsp + 16], rax  # park owned word
    mov rdi, rbx  # arg1 = out list (helper borrows it)
    mov rsi, [rsp + 16]  # arg2 = word (helper takes its own incref)
    call list_append  # out grows by one
    mov rdi, [rsp]  # arg = owned lo box
    call aython_decref  # release lo (substr only borrowed it)
    mov rdi, [rsp + 8]  # arg = owned hi box
    call aython_decref  # release hi
    mov rdi, [rsp + 16]  # arg = owned word
    call aython_decref  # release word (out keeps its own incref)
    add rsp, 32  # drop the parks
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- str_split ---------------------------------------------------------------
# Inputs: rdi = borrowed str, rsi = borrowed sep or None singleton.
# None means whitespace mode (runs of ASCII whitespace split, empties
# dropped, "" gives []); else the exact substring splits (empties kept,
# "" gives [""]). Empty sep aborts ValueError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_split  # export for generated code
.type str_split, @function  # mark symbol as a function
str_split:  # entry: str and sep-or-None, both borrowed -> new owned list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] word start, [rsp+8] scan position
    mov rbx, rdi  # rbx keeps borrowed str
    mov r12, rsi  # r12 keeps borrowed sep or None
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = str tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str split is a TypeError, like CPython
    call list_new  # rax = new owned empty out list
    mov r14, rax  # r14 keeps out list for the whole scan
    lea rax, [rip + aython_none]  # rax = None singleton address
    cmp r12, rax  # sep omitted (codegen passes None)?
    je str_split_ws  # whitespace mode, no separator checks
    mov rax, [r12 + 8]  # rax = sep tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # compare sep tag against str
    jne abort_type  # non-str sep is a TypeError, like CPython
    cmp qword ptr [r12 + 16], 0  # empty separator?
    je abort_value  # "".split("") is a ValueError, like CPython
    mov qword ptr [rsp], 0  # word start = 0
    mov qword ptr [rsp + 8], 0  # scan position = 0
    jmp str_split_sep_test  # enter the separator scan
str_split_sep_at:  # test for a match at the scan position
    mov rax, [rsp + 8]  # rax = scan position
    mov rcx, [r12 + 16]  # rcx = sep length
    add rax, rcx  # rax = position + seplen
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    cmp rax, [rbx + 16]  # past the end means no more matches fit
    ja str_split_sep_tail  # emit [word_start:len] and finish
    mov rsi, [rbx + 24]  # rsi = string data pointer
    add rsi, [rsp + 8]  # rsi = candidate start (data + position)
    mov rdi, [r12 + 24]  # rdi = separator data pointer
    mov rcx, [r12 + 16]  # rcx = separator length
    cld  # compare moves forward
    repe cmpsb  # ZF set iff the separator matches here
    jne str_split_sep_next  # no match: advance one byte
    mov rdi, r14  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, [rsp]  # arg3 = raw word start
    mov rcx, [rsp + 8]  # arg4 = raw scan position (match start)
    call list_append_slice  # append s[word_start:position]
    mov rax, [rsp + 8]  # rax reloads scan position
    add rax, [r12 + 16]  # skip past the separator
    mov [rsp + 8], rax  # scan position advances
    mov [rsp], rax  # word start follows it
    jmp str_split_sep_test  # test the new position
str_split_sep_next:  # no match at this position
    inc qword ptr [rsp + 8]  # advance one byte
str_split_sep_test:  # loop while another match could fit
    mov rax, [rsp + 8]  # rax = scan position
    mov rcx, [r12 + 16]  # rcx = sep length
    add rax, rcx  # rax = position + seplen
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    cmp rax, [rbx + 16]  # compare against string length
    jbe str_split_sep_at  # a match still fits: test it
str_split_sep_tail:  # no more matches: emit the tail word
    mov rdi, r14  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, [rsp]  # arg3 = raw word start
    mov rcx, [rbx + 16]  # arg4 = raw string length
    call list_append_slice  # append s[word_start:len] (maybe empty)
    jmp str_split_ret  # out list complete
str_split_ws:  # whitespace mode: skip runs, cut words, drop empties
    mov qword ptr [rsp + 8], 0  # scan position = 0
str_split_ws_next:  # find the next word and emit it
    mov rax, [rsp + 8]  # rax = scan position
    cmp rax, [rbx + 16]  # compare against string length
    jae str_split_ret  # exhausted: no more words
    mov rcx, [rbx + 24]  # rcx = string data pointer
    mov al, [rcx + rax]  # al = byte at the scan position
    call is_ws  # ZF set iff whitespace
    jne str_split_ws_word  # non-whitespace starts a word
    inc qword ptr [rsp + 8]  # whitespace: skip one byte
    jmp str_split_ws_next  # keep skipping
str_split_ws_word:  # scan position is at a word start
    mov rax, [rsp + 8]  # rax = word start
    mov [rsp], rax  # remember it for the slice below
str_split_ws_end:  # advance to the word end
    mov rax, [rsp + 8]  # rax = scan position
    cmp rax, [rbx + 16]  # compare against string length
    jae str_split_ws_emit  # end of string ends the word
    mov rcx, [rbx + 24]  # rcx = string data pointer
    mov al, [rcx + rax]  # al = byte at the scan position
    call is_ws  # ZF set iff whitespace
    je str_split_ws_emit  # whitespace ends the word
    inc qword ptr [rsp + 8]  # word byte: advance one
    jmp str_split_ws_end  # keep scanning the word
str_split_ws_emit:  # [word_start:position] is one word: emit it
    mov rdi, r14  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, [rsp]  # arg3 = raw word start
    mov rcx, [rsp + 8]  # arg4 = raw word end
    call list_append_slice  # append the word (never empty here)
    jmp str_split_ws_next  # look for the next word
str_split_ret:  # rax must hold the out list: reload it (calls clobbered rax)
    mov rax, r14  # rax = new owned out list
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- str_join ----------------------------------------------------------------
# Inputs: rdi = borrowed sep str, rsi = borrowed list of strs.
# Joins with the separator between (not after) elements. The empty
# list gives "". Non-str elements abort TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_join  # export for generated code
.type str_join, @function  # mark symbol as a function
str_join:  # entry: sep and list, both borrowed -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] out buffer, [rsp+8] fill offset
    mov rbx, rdi  # rbx keeps borrowed sep
    mov r12, rsi  # r12 keeps borrowed list
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = sep tag at offset 8
    cmp rax, rcx  # compare sep tag against str
    jne abort_type  # non-str separator is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = second tag at offset 8
    lea rcx, [rip + type_list]  # list tag
    cmp rax, rcx  # compare tag against list
    jne abort_type  # joining a non-list is a TypeError here (documented)
    mov r13, [r12 + 16]  # r13 = element count
    test r13, r13  # empty list needs no buffer math
    jz str_join_empty  # canonical empty str, like CPython
    xor r15d, r15d  # r15d zeroes element index (also reuses below)
    xor r14d, r14d  # r14d zeroes running total length... (see next: 64-bit)
    mov r14, 0  # r14 = running total length (full 64-bit clear)
str_join_size:  # first pass: total = sum(elem lens) + sep*(n-1)
    cmp r15, r13  # compare index against count
    jae str_join_alloc  # sized: allocate the exact buffer
    mov rax, [r12 + 32]  # rax reloads items base (stable: no calls in pass 1)
    mov rax, [rax + r15*8]  # rax = borrowed element
    mov rcx, [rax + 8]  # rcx = element tag at offset 8
    lea rdx, [rip + type_str]  # str tag
    cmp rcx, rdx  # compare element tag against str
    jne abort_type  # non-str element is a TypeError, like CPython
    add r14, [rax + 16]  # total grows by the element length
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    test r15, r15  # first element has no separator before it
    jz str_join_size_next  # skip the separator for element 0
    add r14, [rbx + 16]  # total grows by one separator run
    jo abort_overflow  # absurd sizes overflow instead of wrapping
str_join_size_next:  # advance to the next element
    inc r15  # advance index
    jmp str_join_size  # size the next element
str_join_alloc:  # r14 = exact total bytes
    mov rdi, r14  # arg = exact buffer bytes (0 when all empty: valid)
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov [rsp], rax  # park out buffer
    mov qword ptr [rsp + 8], 0  # fill offset = 0
    xor r15d, r15d  # r15d zeroes element index for the fill pass
str_join_fill:  # second pass: copy element, separator, element, ...
    cmp r15, r13  # compare index against count
    jae str_join_wrap  # filled: wrap the buffer in a header
    test r15, r15  # first element has no separator before it
    jz str_join_fill_elem  # skip the separator for element 0
    mov rax, [rbx + 24]  # rax = sep data source
    mov rsi, rax  # rsi = copy source
    mov rdi, [rsp]  # rdi = out buffer base
    add rdi, [rsp + 8]  # rdi = fill position
    mov rcx, [rbx + 16]  # rcx = sep length
    cld  # copy moves forward
    rep movsb  # copy one separator run
    mov rax, [rbx + 16]  # rax reloads sep length (rep consumed rcx)
    add [rsp + 8], rax  # fill offset advances past the separator
str_join_fill_elem:  # copy element r15
    mov rax, [r12 + 32]  # rax reloads items base (stable: join never mutates)
    mov rax, [rax + r15*8]  # rax = borrowed element
    mov rsi, [rax + 24]  # rsi = element data source
    mov rdi, [rsp]  # rdi = out buffer base
    add rdi, [rsp + 8]  # rdi = fill position
    mov rcx, [rax + 16]  # rcx = element length
    cld  # copy moves forward
    rep movsb  # copy the element bytes
    mov rax, [r12 + 32]  # rax reloads items base (calls? none: reload anyway)
    mov rax, [rax + r15*8]  # rax = borrowed element again
    mov rcx, [rax + 16]  # rcx reloads element length (rep consumed it)
    add [rsp + 8], rcx  # fill offset advances past the element
    inc r15  # advance index
    jmp str_join_fill  # fill the next element
str_join_wrap:  # buffer complete: wrap it
    mov rdi, [rsp]  # arg1 = filled buffer (adopted below)
    mov rsi, r14  # arg2 = total length
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_join_ret  # header in rax, skip the empty path
str_join_empty:  # empty list: canonical empty string
    xor edi, edi  # arg1 = NULL data pointer (unused at length 0)
    xor esi, esi  # arg2 = length 0
    call str_new  # rax = new owned empty str
str_join_ret:  # rax holds the new owned str either way
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- str_find ------------------------------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed sub, rdx/rcx = borrowed
# start/end ints. Bounds clamp like slices (negative shifts by len; end
# caps at len; start past len never matches), except start is NOT
# capped above: a start past the end finds nothing, like CPython. The
# empty sub matches at start when start <= end, else -1. Returns the
# first index or -1 as a new owned int.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_find  # export for generated code
.type str_find, @function  # mark symbol as a function
str_find:  # entry: s, sub, start, end (all borrowed) -> new owned int
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] slen, [rsp+8] sublen
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed sub
    mov r13, rdx  # r13 keeps borrowed start object (value read below)
    mov r14, rcx  # r14 keeps borrowed end object (value read below)
    lea rax, [rip + type_str]  # str tag
    mov rdx, [rbx + 8]  # rdx = s tag at offset 8
    cmp rdx, rax  # compare s tag against str
    jne abort_type  # non-str find is a TypeError, like CPython
    mov rdx, [r12 + 8]  # rdx = sub tag at offset 8
    cmp rdx, rax  # compare sub tag against str (rax still holds str tag)
    jne abort_type  # non-str sub is a TypeError, like CPython
    lea rax, [rip + type_int]  # int tag
    mov rdx, [r13 + 8]  # rdx = start tag at offset 8
    cmp rdx, rax  # compare start tag against int
    jne abort_type  # non-int start is a TypeError, like CPython
    mov rdx, [r14 + 8]  # rdx = end tag at offset 8
    cmp rdx, rax  # compare end tag against int (rax still holds int tag)
    jne abort_type  # non-int end is a TypeError, like CPython
    mov rax, [rbx + 16]  # rax = string length
    mov [rsp], rax  # park slen
    mov rax, [r12 + 16]  # rax = sub length
    mov [rsp + 8], rax  # park sublen
    mov r13, [r13 + 16]  # r13 = raw start value
    mov r14, [r14 + 16]  # r14 = raw end value
    test r13, r13  # negative start counts from the end, like CPython
    jns str_find_start_ok  # non-negative start needs no shift
    add r13, [rsp]  # start += len
    test r13, r13  # still negative?
    jns str_find_start_ok  # shifted into range
    xor r13d, r13d  # start clamps to 0 (never caps above: past-end finds nothing)
str_find_start_ok:  # r13 = clamped start
    mov rax, [rsp]  # rax = slen for the end clamp
    cmp r14, rax  # compare end against length
    cmovg r14, rax  # end above len clamps to len (signed: negatives shift below)
    test r14, r14  # negative end counts from the end, like CPython
    jns str_find_end_ok  # non-negative end needs no shift
    add r14, [rsp]  # end += len
    test r14, r14  # still negative?
    jns str_find_end_ok  # shifted into range
    xor r14d, r14d  # end clamps to 0
str_find_end_ok:  # r13/r14 = clamped start/end
    cmp qword ptr [rsp + 8], 0  # empty sub?
    jne str_find_scan  # non-empty: search the range
    cmp r13, r14  # empty sub matches at start iff start <= end
    ja str_find_miss  # start past end finds nothing, like CPython
    mov rdi, r13  # arg = raw start value
    call int_new  # rax = new owned int box
    jmp str_find_ret  # found at start, join the exit
str_find_scan:  # non-empty sub: last viable start is end - sublen
    mov rax, r14  # rax = clamped end
    sub rax, [rsp + 8]  # rax = limit (end - sublen, may be < 0)
    cmp r13, rax  # compare start against limit
    jg str_find_miss  # start past the limit finds nothing (signed compare)
    mov r8, [rbx + 24]  # r8 = string data pointer (stable: no calls in loop)
    mov r9, [r12 + 24]  # r9 = sub data pointer (stable: no calls in loop)
    mov r10, [rsp + 8]  # r10 = sub length (stable: no calls in loop)
str_find_loop:  # try position r13 while it fits
    cmp r13, rax  # compare cursor against limit
    jg str_find_miss  # passed the limit: miss (signed compare)
    lea rdx, [r8 + r13]  # rdx = candidate start (data + cursor)
    xor ecx, ecx  # rcx zeroes byte index j
str_find_cmp:  # compare sublen bytes at the candidate
    cmp rcx, r10  # compare j against sub length
    jae str_find_hit  # every byte matched: hit
    mov r11b, [rdx + rcx]  # r11b loads candidate byte j
    cmp r11b, [r9 + rcx]  # compare against sub byte j
    jne str_find_next  # differs: try the next position
    inc rcx  # advance byte index
    jmp str_find_cmp  # compare the next byte
str_find_next:  # no match at this position
    inc r13  # advance cursor
    jmp str_find_loop  # try the next position
str_find_hit:  # r13 = first matching position
    mov rdi, r13  # arg = raw position value
    call int_new  # rax = new owned int box
    jmp str_find_ret  # join the exit
str_find_miss:  # no match anywhere in range
    mov rdi, -1  # arg = raw -1 (sign-extended imm32, exact)
    call int_new  # rax = new owned int box
str_find_ret:  # rax holds the new owned int either way
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned int in rax

# ---- str_replace ---------------------------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed old, rdx = borrowed new,
# rcx = borrowed count int. Replaces non-overlapping occurrences left
# to right, at most count (negative or omitted-as--1 means all; 0
# means no change). Empty old interleaves: "abc" -> "-a-b-c-" (each
# gap takes one copy, capped by count the same way). Returns a new
# owned str, always a fresh box.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_replace  # export for generated code
.type str_replace, @function  # mark symbol as a function
str_replace:  # entry: s, old, new, count (all borrowed) -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 64  # scratch: slen oldlen newlen n total buf fill (8 qwords)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed old
    mov r13, rdx  # r13 keeps borrowed new
    mov r14, [rcx + 16]  # r14 = raw count value (tag checked below)
    lea rax, [rip + type_str]  # str tag
    mov rdx, [rbx + 8]  # rdx = s tag at offset 8
    cmp rdx, rax  # compare s tag against str
    jne abort_type  # non-str replace is a TypeError, like CPython
    mov rdx, [r12 + 8]  # rdx = old tag at offset 8
    cmp rdx, rax  # compare old tag against str (rax still holds str tag)
    jne abort_type  # non-str old is a TypeError, like CPython
    mov rdx, [r13 + 8]  # rdx = new tag at offset 8
    cmp rdx, rax  # compare new tag against str (rax still holds str tag)
    jne abort_type  # non-str new is a TypeError, like CPython
    lea rax, [rip + type_int]  # int tag
    mov rdx, [rcx + 8]  # rdx = count tag at offset 8
    cmp rdx, rax  # compare count tag against int
    jne abort_type  # non-int count is a TypeError, like CPython
    mov rax, [rbx + 16]  # rax = string length
    mov [rsp], rax  # park slen
    mov rax, [r12 + 16]  # rax = old length
    mov [rsp + 8], rax  # park oldlen
    mov rax, [r13 + 16]  # rax = new length
    mov [rsp + 16], rax  # park newlen
    test r14, r14  # count 0 means no change at all
    jz str_replace_copy  # return a fresh copy of s
    cmp qword ptr [rsp + 8], 0  # empty old?
    je str_replace_gap_count  # interleave mode, not search mode
    xor r15d, r15d  # r15d zeroes occurrence count n
    xor r11d, r11d  # r11d zeroes scan position pos
str_replace_count:  # pass 1: count occurrences up to the limit
    mov rax, [rsp]  # rax = slen
    sub rax, [rsp + 8]  # rax = last viable start (slen - oldlen)
    cmp r11, rax  # compare pos against the last start
    jg str_replace_size  # past it: n is final (signed: last may be < 0)
    cmp r14, 0  # limited count?
    jl str_replace_count_try  # negative means unlimited
    cmp r15, r14  # compare n against count
    jae str_replace_size  # reached the cap: n is final
str_replace_count_try:  # test for a match at pos
    mov rsi, [rbx + 24]  # rsi = string data pointer
    add rsi, r11  # rsi = candidate start (data + pos)
    mov rdi, [r12 + 24]  # rdi = old data pointer
    mov rcx, [rsp + 8]  # rcx = old length
    cld  # compare moves forward
    repe cmpsb  # ZF set iff old matches here
    jne str_replace_count_next  # no match: advance one byte
    inc r15  # one more occurrence
    add r11, [rsp + 8]  # pos skips past the match (no overlap, like CPython)
    jmp str_replace_count  # count from the new position
str_replace_count_next:  # no match at this position
    inc r11  # advance one byte
    jmp str_replace_count  # test the next position
str_replace_size:  # r15 = n: total = slen + n*(newlen - oldlen)
    mov [rsp + 24], r15  # park occurrence count n (count raw dead)
    mov rax, [rsp + 16]  # rax = new length
    sub rax, [rsp + 8]  # rax = per-match delta (newlen - oldlen)
    imul rax, r15  # rax = n * delta
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    add rax, [rsp]  # rax = total (slen + n*delta, >= 0 by construction)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov [rsp + 32], rax  # park total length
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov [rsp + 40], rax  # park out buffer
    mov qword ptr [rsp + 48], 0  # fill offset = 0
    xor r11d, r11d  # r11d zeroes read position pos
    xor r15d, r15d  # r15d zeroes replacements done
str_replace_fill:  # pass 2: copy the input, swapping matches for new
    mov rax, [rsp]  # rax = slen
    cmp r11, rax  # compare pos against slen
    jae str_replace_wrap  # input exhausted: wrap the buffer
    mov rax, [rsp + 24]  # rax = occurrence cap n
    cmp r15, rax  # compare done against n
    jae str_replace_fill_byte  # cap reached: copy bytes only
    mov rsi, [rbx + 24]  # rsi = string data pointer
    add rsi, r11  # rsi = candidate start (data + pos)
    mov rdi, [r12 + 24]  # rdi = old data pointer
    mov rcx, [rsp + 8]  # rcx = old length
    cld  # compare moves forward
    repe cmpsb  # ZF set iff old matches here
    jne str_replace_fill_byte  # no match: copy one byte
    mov rsi, [r13 + 24]  # rsi = new data source
    mov rdi, [rsp + 40]  # rdi = out buffer base
    add rdi, [rsp + 48]  # rdi = fill position
    mov rcx, [rsp + 16]  # rcx = new length
    cld  # copy moves forward
    rep movsb  # copy one replacement run
    mov rax, [rsp + 16]  # rax reloads new length (rep consumed rcx)
    add [rsp + 48], rax  # fill offset advances past the run
    add r11, [rsp + 8]  # pos skips past the matched old run
    inc r15  # one more replacement done
    jmp str_replace_fill  # continue after the replacement
str_replace_fill_byte:  # copy byte pos verbatim
    mov rax, [rbx + 24]  # rax = string data pointer
    mov cl, [rax + r11]  # cl = byte at pos
    mov rax, [rsp + 40]  # rax = out buffer base
    add rax, [rsp + 48]  # rax = fill position
    mov [rax], cl  # store the byte
    inc qword ptr [rsp + 48]  # fill offset advances by one
    inc r11  # advance read position
    jmp str_replace_fill  # continue with the next byte
str_replace_copy:  # count 0: fresh copy of s unchanged
    mov rdi, [rsp]  # arg = exact string bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov rsi, [rbx + 24]  # rsi = copy source (string data)
    mov rdi, rax  # rdi = copy destination
    mov rcx, [rsp]  # rcx = byte count
    cld  # copy moves forward
    rep movsb  # copy the string bytes verbatim
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, [rsp]  # arg2 = string length
    call str_from_buf  # rax = new owned copy
    jmp str_replace_ret  # join the exit
str_replace_gap_count:  # old is "": interleave new between every byte
    mov rax, [rsp]  # rax = slen
    inc rax  # rax = gap count (slen + 1)
    cmp r14, 0  # limited count?
    jl str_replace_gap_have  # negative means every gap
    cmp rax, r14  # compare gaps against count
    cmova rax, r14  # inserts = min(gaps, count)
str_replace_gap_have:  # rax = insert count n
    mov [rsp + 24], rax  # park n (count raw dead)
    mov r15, rax  # r15 = insert cap n for the fill below
    mov rcx, [rsp + 16]  # rcx = new length
    imul rax, rcx  # rax = n * newlen
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    add rax, [rsp]  # rax = total (slen + n*newlen)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov [rsp + 32], rax  # park total length
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov [rsp + 40], rax  # park out buffer
    mov qword ptr [rsp + 48], 0  # fill offset = 0
    xor r11d, r11d  # r11d zeroes read position pos
    xor r10d, r10d  # r10d zeroes inserts done
str_replace_gap_fill:  # for each byte: maybe new first, then the byte
    mov rax, [rsp]  # rax = slen
    cmp r11, rax  # compare pos against slen
    jae str_replace_gap_tail  # bytes done: maybe one trailing new
    cmp r10, r15  # compare done against n
    jae str_replace_gap_byte  # cap reached: bytes only from here
    mov rsi, [r13 + 24]  # rsi = new data source
    mov rdi, [rsp + 40]  # rdi = out buffer base
    add rdi, [rsp + 48]  # rdi = fill position
    mov rcx, [rsp + 16]  # rcx = new length
    cld  # copy moves forward
    rep movsb  # copy one replacement run
    mov rax, [rsp + 16]  # rax reloads new length (rep consumed rcx)
    add [rsp + 48], rax  # fill offset advances past the run
    inc r10  # one more insert done
str_replace_gap_byte:  # copy byte pos verbatim
    mov rax, [rbx + 24]  # rax = string data pointer
    mov cl, [rax + r11]  # cl = byte at pos
    mov rax, [rsp + 40]  # rax = out buffer base
    add rax, [rsp + 48]  # rax = fill position
    mov [rax], cl  # store the byte
    inc qword ptr [rsp + 48]  # fill offset advances by one
    inc r11  # advance read position
    jmp str_replace_gap_fill  # next byte
str_replace_gap_tail:  # bytes done: trailing new iff cap not reached
    cmp r10, r15  # compare done against n
    jae str_replace_gap_wrap  # cap reached: nothing trailing
    mov rsi, [r13 + 24]  # rsi = new data source
    mov rdi, [rsp + 40]  # rdi = out buffer base
    add rdi, [rsp + 48]  # rdi = fill position
    mov rcx, [rsp + 16]  # rcx = new length
    cld  # copy moves forward
    rep movsb  # copy the trailing run
    mov rax, [rsp + 16]  # rax reloads new length (rep consumed rcx)
    add [rsp + 48], rax  # fill offset advances past the run
str_replace_gap_wrap:  # interleave complete: wrap the buffer
    mov rdi, [rsp + 40]  # arg1 = filled buffer (adopted below)
    mov rsi, [rsp + 32]  # arg2 = total length
    call str_from_buf  # rax = new owned str wrapping the buffer
    jmp str_replace_ret  # join the exit
str_replace_wrap:  # search fill complete: wrap the buffer
    mov rdi, [rsp + 40]  # arg1 = filled buffer (adopted below)
    mov rsi, [rsp + 32]  # arg2 = total length
    call str_from_buf  # rax = new owned str wrapping the buffer
str_replace_ret:  # rax holds the new owned str
    add rsp, 64  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- str_strip -----------------------------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed chars or None singleton.
# None strips ASCII whitespace both ends; else strips any byte found in
# chars both ends (empty chars strips nothing, like CPython). Returns
# a new owned str.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_strip  # export for generated code
.type str_strip, @function  # mark symbol as a function
str_strip:  # entry: s and chars-or-None, both borrowed -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed chars or None
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare s tag against str
    jne abort_type  # non-str strip is a TypeError, like CPython
    lea rax, [rip + aython_none]  # rax = None singleton address
    cmp r12, rax  # chars omitted (codegen passes None)?
    je str_strip_run  # whitespace mode, no chars checks
    mov rax, [r12 + 8]  # rax = chars tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # compare chars tag against str
    jne abort_type  # non-str chars is a TypeError, like CPython
str_strip_run:  # rbx = s, r12 = chars or None: cut [lo:hi]
    xor r13d, r13d  # r13d zeroes lo
    mov r14, [rbx + 16]  # r14 = hi (starts at len)
    mov r15, [rbx + 24]  # r15 = string data pointer (stable: no calls below)
str_strip_lo:  # advance lo past strippable bytes
    cmp r13, r14  # compare lo against hi
    jae str_strip_emit  # crossed: the whole string strips away
    mov al, [r15 + r13]  # al = byte at lo
    call str_strip_test  # ZF set iff strippable
    jne str_strip_hi  # byte stays: lo is final
    inc r13  # strippable: advance lo
    jmp str_strip_lo  # test the next byte
str_strip_hi:  # retreat hi past strippable bytes
    cmp r13, r14  # compare lo against hi
    jae str_strip_emit  # crossed: nothing left
    mov rax, r14  # rax = hi
    dec rax  # rax = hi - 1
    mov al, [r15 + rax]  # al = byte at hi - 1
    call str_strip_test  # ZF set iff strippable
    jne str_strip_emit  # byte stays: hi is final
    dec r14  # strippable: retreat hi
    jmp str_strip_hi  # test the next byte
str_strip_test:  # al = byte: ZF set iff it strips (clobbers al/flags only)
    lea rcx, [rip + aython_none]  # rcx = None singleton address
    cmp r12, rcx  # whitespace mode?
    je is_ws  # tail-call the whitespace test (same ZF contract)
    push rbx  # save s register across the chars scan
    push r13  # save lo across the chars scan
    mov rbx, [r12 + 24]  # rbx = chars data pointer
    mov r13, [r12 + 16]  # r13 = chars length
    xor ecx, ecx  # rcx zeroes chars index
str_strip_test_loop:  # linear scan of the strip set
    cmp rcx, r13  # compare index against chars length
    jae str_strip_test_no  # absent: byte stays
    cmp al, [rbx + rcx]  # compare byte against chars[index]
    je str_strip_test_yes  # present: byte strips
    inc rcx  # advance chars index
    jmp str_strip_test_loop  # test the next set byte
str_strip_test_no:  # byte not in the set: restore and report ZF clear
    pop r13  # restore lo
    pop rbx  # restore s
    xor ecx, ecx  # ecx = 0 (caller-saved: free to clobber here)
    cmp ecx, 1  # 0 vs 1 never matches: ZF clear means "keep the byte"
    ret  # return to caller
str_strip_test_yes:  # byte in the set: restore and report ZF set
    pop r13  # restore lo
    pop rbx  # restore s
    cmp al, al  # ZF set: caller proceeds on je
    ret  # return to caller
str_strip_emit:  # [lo:hi] = [r13:r14]: copy it out
    mov rax, r14  # rax = hi
    sub rax, r13  # rax = out length (hi - lo, >= 0)
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov rsi, r15  # rsi = string data pointer
    add rsi, r13  # rsi = first kept byte (data + lo)
    mov rdi, rax  # rdi = copy destination
    mov rcx, r14  # rcx = hi for the length math
    sub rcx, r13  # rcx = out length
    cld  # copy moves forward
    rep movsb  # copy the kept run into the new buffer
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, r14  # arg2 = out length... (recompute: hi - lo)
    sub rsi, r13  # arg2 = hi - lo
    call str_from_buf  # rax = new owned str wrapping the buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- str_lstrip / str_rstrip ------------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed chars or None singleton.
# None strips ASCII whitespace (bytes 9-13, 28-32, the pinned is_ws set,
# exactly CPython's default over ASCII); else strips any byte found in
# chars, like str_strip (empty chars strips nothing, like CPython).
# str_lstrip cuts the left end, str_rstrip the right end. Each returns a
# new owned str. Non-str receivers or non-str chars abort TypeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_lstrip  # export for generated code
.type str_lstrip, @function  # mark symbol as a function
str_lstrip:  # entry: s and chars-or-None, both borrowed -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed chars or None
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str lstrip is a TypeError, like CPython
    lea rax, [rip + aython_none]  # rax = None singleton address
    cmp r12, rax  # chars omitted (codegen passes None)?
    je str_lstrip_run  # whitespace mode, no chars checks
    mov rax, [r12 + 8]  # rax = chars tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # compare chars tag against str
    jne abort_type  # non-str chars is a TypeError, like CPython
str_lstrip_run:  # rbx = s, r12 = chars or None: cut [lo:len]
    xor r13d, r13d  # r13d zeroes lo
    mov r14, [rbx + 16]  # r14 = hi (stays at len: right end kept)
    mov r15, [rbx + 24]  # r15 = string data pointer (stable: no calls below)
str_lstrip_loop:  # advance lo past strippable bytes
    cmp r13, r14  # compare lo against hi
    jae str_lstrip_emit  # crossed: the whole string strips away
    mov al, [r15 + r13]  # al = byte at lo
    call str_lstrip_test  # ZF set iff strippable
    jne str_lstrip_emit  # byte stays: lo is final
    inc r13  # strippable: advance lo
    jmp str_lstrip_loop  # test the next byte
str_lstrip_test:  # al = byte: ZF set iff it strips (clobbers al/flags only)
    lea rcx, [rip + aython_none]  # rcx = None singleton address
    cmp r12, rcx  # whitespace mode?
    je is_ws  # tail-call the whitespace test (same ZF contract)
    push rbx  # save s register across the chars scan
    push r13  # save lo across the chars scan
    mov rbx, [r12 + 24]  # rbx = chars data pointer
    mov r13, [r12 + 16]  # r13 = chars length
    xor ecx, ecx  # rcx zeroes chars index
str_lstrip_test_loop:  # linear scan of the strip set
    cmp rcx, r13  # compare index against chars length
    jae str_lstrip_test_no  # absent: byte stays
    cmp al, [rbx + rcx]  # compare byte against chars[index]
    je str_lstrip_test_yes  # present: byte strips
    inc rcx  # advance chars index
    jmp str_lstrip_test_loop  # test the next set byte
str_lstrip_test_no:  # byte not in the set: restore and report ZF clear
    pop r13  # restore lo
    pop rbx  # restore s
    xor ecx, ecx  # ecx = 0 (caller-saved: free to clobber here)
    cmp ecx, 1  # 0 vs 1 never matches: ZF clear means "keep the byte"
    ret  # return to caller
str_lstrip_test_yes:  # byte in the set: restore and report ZF set
    pop r13  # restore lo
    pop rbx  # restore s
    cmp al, al  # ZF set: caller proceeds on je
    ret  # return to caller
str_lstrip_emit:  # [lo:hi] = [r13:r14]: copy it out
    mov rax, r14  # rax = hi
    sub rax, r13  # rax = out length (hi - lo, >= 0)
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov rsi, r15  # rsi = string data pointer
    add rsi, r13  # rsi = first kept byte (data + lo)
    mov rdi, rax  # rdi = copy destination
    mov rcx, r14  # rcx = hi for the length math
    sub rcx, r13  # rcx = out length
    cld  # copy moves forward
    rep movsb  # copy the kept run into the new buffer
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, r14  # arg2 = out length... (recompute: hi - lo)
    sub rsi, r13  # arg2 = hi - lo
    call str_from_buf  # rax = new owned str wrapping the buffer
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl str_rstrip  # export for generated code
.type str_rstrip, @function  # mark symbol as a function
str_rstrip:  # entry: s and chars-or-None, both borrowed -> new owned str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed chars or None
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str rstrip is a TypeError, like CPython
    lea rax, [rip + aython_none]  # rax = None singleton address
    cmp r12, rax  # chars omitted (codegen passes None)?
    je str_rstrip_run  # whitespace mode, no chars checks
    mov rax, [r12 + 8]  # rax = chars tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # compare chars tag against str
    jne abort_type  # non-str chars is a TypeError, like CPython
str_rstrip_run:  # rbx = s, r12 = chars or None: cut [0:hi]
    xor r13d, r13d  # r13d zeroes lo (stays at 0: left end kept)
    mov r14, [rbx + 16]  # r14 = hi (starts at len)
    mov r15, [rbx + 24]  # r15 = string data pointer (stable: no calls below)
str_rstrip_loop:  # retreat hi past strippable bytes
    cmp r13, r14  # compare lo against hi
    jae str_rstrip_emit  # crossed: the whole string strips away
    mov rax, r14  # rax = hi
    dec rax  # rax = hi - 1
    mov al, [r15 + rax]  # al = byte at hi - 1
    call str_rstrip_test  # ZF set iff strippable
    jne str_rstrip_emit  # byte stays: hi is final
    dec r14  # strippable: retreat hi
    jmp str_rstrip_loop  # test the next byte
str_rstrip_test:  # al = byte: ZF set iff it strips (clobbers al/flags only)
    lea rcx, [rip + aython_none]  # rcx = None singleton address
    cmp r12, rcx  # whitespace mode?
    je is_ws  # tail-call the whitespace test (same ZF contract)
    push rbx  # save s register across the chars scan
    push r13  # save lo across the chars scan
    mov rbx, [r12 + 24]  # rbx = chars data pointer
    mov r13, [r12 + 16]  # r13 = chars length
    xor ecx, ecx  # rcx zeroes chars index
str_rstrip_test_loop:  # linear scan of the strip set
    cmp rcx, r13  # compare index against chars length
    jae str_rstrip_test_no  # absent: byte stays
    cmp al, [rbx + rcx]  # compare byte against chars[index]
    je str_rstrip_test_yes  # present: byte strips
    inc rcx  # advance chars index
    jmp str_rstrip_test_loop  # test the next set byte
str_rstrip_test_no:  # byte not in the set: restore and report ZF clear
    pop r13  # restore lo
    pop rbx  # restore s
    xor ecx, ecx  # ecx = 0 (caller-saved: free to clobber here)
    cmp ecx, 1  # 0 vs 1 never matches: ZF clear means "keep the byte"
    ret  # return to caller
str_rstrip_test_yes:  # byte in the set: restore and report ZF set
    pop r13  # restore lo
    pop rbx  # restore s
    cmp al, al  # ZF set: caller proceeds on je
    ret  # return to caller
str_rstrip_emit:  # [lo:hi] = [r13:r14]: copy it out
    mov rax, r14  # rax = hi
    sub rax, r13  # rax = out length (hi - lo, >= 0)
    mov rdi, rax  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov rsi, r15  # rsi = string data pointer
    add rsi, r13  # rsi = first kept byte (data + lo, lo is 0 here)
    mov rdi, rax  # rdi = copy destination
    mov rcx, r14  # rcx = hi for the length math
    sub rcx, r13  # rcx = out length
    cld  # copy moves forward
    rep movsb  # copy the kept run into the new buffer
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, r14  # arg2 = out length... (recompute: hi - lo)
    sub rsi, r13  # arg2 = hi - lo
    call str_from_buf  # rax = new owned str wrapping the buffer
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- str_upper / str_lower --------------------------------------------------
# Input: rdi = borrowed str. Maps a-z to A-Z (upper) or A-Z to a-z
# (lower), bytewise, and returns a new owned str. Bytewise is exact
# because strs are ASCII-only (non-ASCII literals are refused up front),
# so no multi-byte case mapping can occur. Non-str receivers abort
# TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_upper  # export for generated code
.type str_upper, @function  # mark symbol as a function
str_upper:  # entry: borrowed s -> new owned uppercased str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str upper is a TypeError, like CPython
    mov r12, [rbx + 16]  # r12 = length (out length matches: mapping is 1:1)
    mov rdi, r12  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r13, rax  # r13 keeps out buffer
    mov r14, [rbx + 24]  # r14 = string data pointer (stable: no calls below)
    xor ecx, ecx  # rcx zeroes byte index i
str_upper_loop:  # map byte i while i < len
    cmp rcx, r12  # compare index against length
    jae str_upper_wrap  # every byte mapped: wrap the buffer
    mov al, [r14 + rcx]  # al = byte at i
    cmp al, 97  # below 'a'?
    jb str_upper_store  # not lowercase: store unchanged
    cmp al, 122  # above 'z'?
    ja str_upper_store  # not lowercase: store unchanged
    sub al, 32  # lowercase ASCII: fold to uppercase ('a'-'A' is 32)
str_upper_store:  # al = mapped byte: store it
    mov [r13 + rcx], al  # out buffer takes the byte
    inc rcx  # advance index
    jmp str_upper_loop  # map the next byte
str_upper_wrap:  # buffer complete: wrap it
    mov rdi, r13  # arg1 = filled buffer (adopted below)
    mov rsi, r12  # arg2 = length
    call str_from_buf  # rax = new owned str wrapping the buffer
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl str_lower  # export for generated code
.type str_lower, @function  # mark symbol as a function
str_lower:  # entry: borrowed s -> new owned lowercased str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str lower is a TypeError, like CPython
    mov r12, [rbx + 16]  # r12 = length (out length matches: mapping is 1:1)
    mov rdi, r12  # arg = exact buffer bytes
    call alloc_raw  # rax = fresh buffer (or aborts MemoryError)
    mov r13, rax  # r13 keeps out buffer
    mov r14, [rbx + 24]  # r14 = string data pointer (stable: no calls below)
    xor ecx, ecx  # rcx zeroes byte index i
str_lower_loop:  # map byte i while i < len
    cmp rcx, r12  # compare index against length
    jae str_lower_wrap  # every byte mapped: wrap the buffer
    mov al, [r14 + rcx]  # al = byte at i
    cmp al, 65  # below 'A'?
    jb str_lower_store  # not uppercase: store unchanged
    cmp al, 90  # above 'Z'?
    ja str_lower_store  # not uppercase: store unchanged
    add al, 32  # uppercase ASCII: fold to lowercase ('a'-'A' is 32)
str_lower_store:  # al = mapped byte: store it
    mov [r13 + rcx], al  # out buffer takes the byte
    inc rcx  # advance index
    jmp str_lower_loop  # map the next byte
str_lower_wrap:  # buffer complete: wrap it
    mov rdi, r13  # arg1 = filled buffer (adopted below)
    mov rsi, r12  # arg2 = length
    call str_from_buf  # rax = new owned str wrapping the buffer
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

# ---- str_startswith / str_endswith ------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed prefix. Reports whether s
# starts (ends) with prefix as a new owned immortal bool. Only plain str
# prefixes are supported: a tuple prefix (which CPython accepts) aborts
# TypeError here, a documented divergence — the tag check below rejects
# every non-str prefix with the same kind. Empty prefixes match every
# string, like CPython; longer-than-s prefixes never match.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_startswith  # export for generated code
.type str_startswith, @function  # mark symbol as a function
str_startswith:  # entry: s and prefix, both borrowed -> new owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed prefix
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str startswith is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = prefix tag at offset 8
    cmp rax, rcx  # compare tag against str (rcx still holds str tag)
    jne abort_type  # non-str prefix is a TypeError (tuples refuse here)
    mov r13, [r12 + 16]  # r13 = prefix length
    cmp r13, [rbx + 16]  # compare prefix length against string length
    ja str_starts_no  # longer prefix never matches
    test r13, r13  # empty prefix?
    jz str_starts_yes  # empty matches every string, like CPython
    mov rsi, [rbx + 24]  # rsi = string data (compare starts at offset 0)
    mov rdi, [r12 + 24]  # rdi = prefix data
    mov rcx, r13  # rcx = prefix byte count
    cld  # compare moves forward
    repe cmpsb  # ZF set iff every prefix byte matched at offset 0
    jne str_starts_no  # a differing byte means no match
str_starts_yes:  # prefix matches the start
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp str_starts_ret  # join the exit
str_starts_no:  # prefix does not match the start
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
str_starts_ret:  # rax holds the owned immortal bool
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl str_endswith  # export for generated code
.type str_endswith, @function  # mark symbol as a function
str_endswith:  # entry: s and suffix, both borrowed -> new owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed suffix
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str endswith is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = suffix tag at offset 8
    cmp rax, rcx  # compare tag against str (rcx still holds str tag)
    jne abort_type  # non-str suffix is a TypeError (tuples refuse here)
    mov r13, [r12 + 16]  # r13 = suffix length
    mov r14, [rbx + 16]  # r14 = string length
    cmp r13, r14  # compare suffix length against string length
    ja str_ends_no  # longer suffix never matches
    test r13, r13  # empty suffix?
    jz str_ends_yes  # empty matches every string, like CPython
    mov rax, r14  # rax = string length
    sub rax, r13  # rax = match offset (slen - suflen, >= 0)
    mov rsi, [rbx + 24]  # rsi = string data pointer
    add rsi, rax  # rsi = match start (data + slen - suflen)
    mov rdi, [r12 + 24]  # rdi = suffix data
    mov rcx, r13  # rcx = suffix byte count
    cld  # compare moves forward
    repe cmpsb  # ZF set iff every suffix byte matched at the offset
    jne str_ends_no  # a differing byte means no match
str_ends_yes:  # suffix matches the end
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp str_ends_ret  # join the exit
str_ends_no:  # suffix does not match the end
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
str_ends_ret:  # rax holds the owned immortal bool
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

# ---- str_splitlines ----------------------------------------------------------
# Input: rdi = borrowed str. Splits on "\n" only (no keepends variant:
# the call takes no arguments) and returns a new owned list of lines.
# A trailing newline adds no empty tail (``"a\n"`` gives ``["a"]``),
# interior runs keep their empties (``"a\n\nb"`` gives ``["a", "", "b"]``),
# and ``""`` gives ``[]`` — all like CPython on newline-only input.
# Only "\n" splits: carriage returns and other Unicode boundaries stay
# in the line, a documented simplification. Non-str receivers abort
# TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_splitlines  # export for generated code
.type str_splitlines, @function  # mark symbol as a function
str_splitlines:  # entry: borrowed s -> new owned list of lines
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str splitlines is a TypeError, like CPython
    call list_new  # rax = new owned empty out list
    mov r12, rax  # r12 keeps out list for the whole scan
    mov r13, [rbx + 16]  # r13 = string length (stable: s never mutates)
    mov r15, [rbx + 24]  # r15 = string data pointer (stable: no calls in loop)
    xor r14d, r14d  # r14d zeroes scan position pos
    xor r10d, r10d  # r10d zeroes line start (caller-saved: set before calls)
    jmp str_splitlines_test  # enter the scan
str_splitlines_at:  # s[pos] is "\n": emit the line before it
    mov rdi, r12  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, r10  # arg3 = raw line start
    mov rcx, r14  # arg4 = raw scan position (the newline itself)
    call list_append_slice  # append s[start:pos] (maybe empty)
    mov r10, r14  # line start follows the newline...
    inc r10  # ...one past it (raw pos dies with the call, r10 survives)
    inc r14  # scan advances past the newline
    jmp str_splitlines_test  # test the next position
str_splitlines_cr:  # s[pos] is "\r": emit the line, swallow a following \n
    mov rdi, r12  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, r10  # arg3 = raw line start
    mov rcx, r14  # arg4 = raw scan position (the carriage return itself)
    call list_append_slice  # append s[start:pos] (maybe empty)
    mov rax, r14  # rax = break position for the length check below
    inc rax  # rax = one past the "\r" (maybe the "\n" of a pair)
    cmp rax, r13  # compare against the string length
    jae str_splitlines_cr_lone  # "\r" is last: single-char break
    cmp byte ptr [r15 + rax], 10  # next byte a newline?
    jne str_splitlines_cr_lone  # no: lone "\r" break
    mov r10, rax  # line start follows the "\r"...
    inc r10  # ...plus the swallowed newline (raw pos dies with the call)
    mov r14, r10  # scan advances past both bytes
    jmp str_splitlines_test  # test the next position
str_splitlines_cr_lone:  # lone trailing "\r": one-char break
    mov r10, r14  # line start follows the "\r"...
    inc r10  # ...one past it (raw pos dies with the call, r10 survives)
    inc r14  # scan advances past the carriage return
    jmp str_splitlines_test  # test the next position
str_splitlines_test:  # loop while pos < len
    cmp r14, r13  # compare scan position against length
    jae str_splitlines_tail  # exhausted: maybe emit the tail line
    mov al, [r15 + r14]  # al = s[pos] for boundary tests below
    cmp al, 10  # is s[pos] a line feed?
    je str_splitlines_at  # yes: emit s[start:pos], restart after it
    cmp al, 13  # is s[pos] a carriage return?
    je str_splitlines_cr  # yes: emit, swallowing a following newline
    cmp al, 0x0b  # vertical tab?
    je str_splitlines_at  # yes: same one-char break as "\n" below
    cmp al, 0x0c  # form feed?
    je str_splitlines_at  # yes: same one-char break
    cmp al, 0x1c  # file separator?
    je str_splitlines_at  # yes: same one-char break
    cmp al, 0x1d  # group separator?
    je str_splitlines_at  # yes: same one-char break
    cmp al, 0x1e  # record separator?
    je str_splitlines_at  # yes: same one-char break
    inc r14  # no: advance one byte
    jmp str_splitlines_test  # test the next position
str_splitlines_tail:  # no more newlines: emit s[start:len] unless empty
    cmp r10, r13  # compare line start against length
    jae str_splitlines_ret  # start at/past len: no tail ("" and "a\n" agree)
    mov rdi, r12  # arg1 = out list
    mov rsi, rbx  # arg2 = borrowed str
    mov rdx, r10  # arg3 = raw line start
    mov rcx, r13  # arg4 = raw string length
    call list_append_slice  # append the last line
str_splitlines_ret:  # rax must hold the out list: reload it (calls clobbered rax)
    mov rax, r12  # rax = new owned out list
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- str_count -----------------------------------------------------------------
# Inputs: rdi = borrowed s, rsi = borrowed sub. Counts non-overlapping
# occurrences of sub in s left to right and returns the count as a new
# owned int. The empty sub matches at every gap (``"aaa".count("")`` is
# 4, like CPython). Non-str receivers or subs abort TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl str_count  # export for generated code
.type str_count, @function  # mark symbol as a function
str_count:  # entry: s and sub, both borrowed -> new owned int
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps borrowed s
    mov r12, rsi  # r12 keeps borrowed sub
    lea rcx, [rip + type_str]  # str tag
    mov rax, [rbx + 8]  # rax = s tag at offset 8
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str count is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = sub tag at offset 8
    cmp rax, rcx  # compare tag against str (rcx still holds str tag)
    jne abort_type  # non-str sub is a TypeError, like CPython
    mov r13, [r12 + 16]  # r13 = sub length (stable: sub never mutates)
    test r13, r13  # empty sub?
    jz str_count_empty  # every gap matches: the answer is slen + 1
    mov r14, [rbx + 16]  # r14 = string length (stable: s never mutates)
    mov r15, [rbx + 24]  # r15 = string data pointer (stable: no calls in loop)
    mov r8, [r12 + 24]  # r8 = sub data pointer (stable: no calls in loop)
    xor r9d, r9d  # r9d zeroes occurrence count n
    xor r10d, r10d  # r10d zeroes scan position pos
    jmp str_count_test  # enter the scan
str_count_try:  # test for a match at pos
    mov rsi, r15  # rsi = string data pointer
    add rsi, r10  # rsi = candidate start (data + pos)
    mov rdi, r8  # rdi = sub data pointer
    mov rcx, r13  # rcx = sub length
    cld  # compare moves forward
    repe cmpsb  # ZF set iff sub matches here
    jne str_count_next  # no match: advance one byte
    inc r9  # one more occurrence
    add r10, r13  # pos skips past the match (no overlap, like CPython)
    jmp str_count_test  # test the new position
str_count_next:  # no match at this position
    inc r10  # advance one byte
str_count_test:  # loop while another match could fit
    mov rax, r10  # rax = scan position
    add rax, r13  # rax = position + sublen
    cmp rax, r14  # compare against string length
    jbe str_count_try  # a match still fits: test it
    mov rdi, r9  # arg = raw occurrence count
    call int_new  # rax = new owned int box
    jmp str_count_ret  # join the exit
str_count_empty:  # empty sub: slen + 1 gaps match
    mov rdi, [rbx + 16]  # rdi = raw string length
    inc rdi  # gaps outnumber bytes by one
    call int_new  # rax = new owned int box
str_count_ret:  # rax holds the new owned count
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned int in rax
# Inputs: rdi = borrowed list, rsi = borrowed iterable (list, str,
# dict, set, or range, like the `for` statement). Appends every element in
# order (dicts contribute keys, sets their table-order elements, strs
# one-char strings). Returns nothing; the generated code boxes the None.
.p2align 4  # align code to 16 bytes for fast fetch
.globl list_extend  # export for generated code
.type list_extend, @function  # mark symbol as a function
list_extend:  # entry: list and iterable, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the owned element across append
    mov rbx, rdi  # rbx keeps borrowed list
    mov r12, rsi  # r12 keeps borrowed iterable
    lea rcx, [rip + type_list]  # list tag
    mov rax, [rbx + 8]  # rax = first tag at offset 8
    cmp rax, rcx  # compare tag against list
    jne abort_type  # extending a non-list is a TypeError, like CPython
    mov rdi, r12  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    mov rax, [r12 + 8]  # rax = iterable tag at offset 8
    lea rcx, [rip + type_list]  # list tag
    cmp rax, rcx  # list iterable?
    je list_extend_list  # fast path: borrowed pointers, no boxing
    lea rcx, [rip + type_tuple]  # tuple tag (same 40-byte layout as lists)
    cmp rax, rcx  # tuple iterable?
    je list_extend_list  # same fast path: items buffer shares the layout
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # str iterable?
    je list_extend_str  # one-char strings via str_index
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict iterable?
    je list_extend_dict  # keys via dict_key_at
    lea rcx, [rip + type_range]  # range tag
    cmp rax, rcx  # range iterable?
    je list_extend_range  # computed ints via range_at
    lea rcx, [rip + type_set]  # set tag
    cmp rax, rcx  # set iterable?
    je list_extend_set  # table-order elements via set_at
    jmp abort_type  # ints/bools/None are not iterable, like CPython
list_extend_list:  # list iterable: append borrowed pointers directly
    xor r15d, r15d  # r15d zeroes element index i
    jmp list_extend_list_test  # enter the loop
list_extend_list_loop:  # append element i
    mov rax, [r12 + 32]  # rax reloads items base (appends may regrow it)
    mov rsi, [rax + r15*8]  # rsi = borrowed element
    mov rdi, rbx  # arg1 = list (helper borrows it)
    call list_append  # list takes its own incref; buffer may move
    inc r15  # advance index
list_extend_list_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl list_extend_list_loop  # append the next element
    jmp list_extend_ret  # done, join the exit
list_extend_boxed:  # shared loop for str/dict/set/range via a per-kind getter
    xor r15d, r15d  # r15d zeroes element index i
    jmp list_extend_boxed_test  # enter the loop
list_extend_boxed_loop:  # box element i, append it, release both temps
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov r14, rax  # r14 keeps owned index across the getter call
    jmp list_extend_get  # kind-specific getter below (ends at append)
list_extend_boxed_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl list_extend_boxed_loop  # box and append the next element
    jmp list_extend_ret  # done, join the exit
list_extend_str:  # str iterable: fall into the shared boxed loop
    jmp list_extend_boxed  # getter decodes the kind below
list_extend_dict:  # dict iterable: same shared loop
    jmp list_extend_boxed  # getter decodes the kind below
list_extend_range:  # range iterable: same shared loop
    jmp list_extend_boxed  # getter decodes the kind below
list_extend_set:  # set iterable: same shared loop
    jmp list_extend_boxed  # getter decodes the kind below
list_extend_get:  # box index in r14, kind in the iterable tag: fetch element
    mov rax, [r12 + 8]  # rax = iterable tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # str iterable?
    je list_extend_get_str  # one-char slice via str_index
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict iterable?
    je list_extend_get_dict  # key via dict_key_at
    lea rcx, [rip + type_set]  # set tag
    cmp rax, rcx  # set iterable?
    je list_extend_get_set  # element via set_at
    mov rdi, r12  # arg1 = borrowed range
    mov rsi, r14  # arg2 = borrowed index
    call range_at  # rax = new owned boxed int
    jmp list_extend_append  # join the shared append
list_extend_get_str:  # str element at index r14
    mov rdi, r12  # arg1 = borrowed str
    mov rsi, r14  # arg2 = borrowed index
    call str_index  # rax = new owned 1-char str
    jmp list_extend_append  # join the shared append
list_extend_get_dict:  # dict key at index r14
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp list_extend_append  # join the shared append
list_extend_get_set:  # set element at index r14 (table order)
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
    jmp list_extend_append  # join the shared append
list_extend_append:  # rax = owned element, r14 = owned index
    mov [rsp], rax  # park owned element (calls below clobber rax)
    mov rsi, rax  # arg2 = element (helper borrows it)
    mov rdi, rbx  # arg1 = list (helper borrows it)
    call list_append  # list takes its own incref of the element
    mov rdi, [rsp]  # arg = owned element, to release
    call aython_decref  # release ours (the list keeps its own incref)
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    inc r15  # advance index
    jmp list_extend_boxed_test  # test the next element
list_extend_ret:  # extension complete, nothing returned
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- list_pop_last ---------------------------------------------------------------
# Input: rdi = borrowed list. Removes and returns the last element
# (ownership transfers: the list drops its reference, the caller gains
# it, so the count is untouched). Empty list aborts IndexError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl list_pop_last  # export for generated code
.type list_pop_last, @function  # mark symbol as a function
list_pop_last:  # entry: borrowed list -> owned last element
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed list
    lea rcx, [rip + type_list]  # list tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against list
    je list_pop_last_list  # list path below
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    jne abort_type  # popping anything else is a TypeError, like CPython
    mov rdi, rbx  # arg = borrowed set
    call set_pop0  # rax = owned popped element (KeyError when empty)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned element in rax (count moved, not changed)
list_pop_last_list:  # list path: pop the last element
    mov rax, [rbx + 16]  # rax = length
    test rax, rax  # empty?
    jz abort_index  # popping [] is an IndexError, like CPython
    dec qword ptr [rbx + 16]  # len shrinks by one (slot dies with it)
    mov rcx, [rbx + 32]  # rcx = items buffer pointer
    mov rax, [rcx + rax*8 - 8]  # rax = element at old len - 1
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned element in rax (count transferred, not changed)

# ---- obj_pop -----------------------------------------------------------------------
# Inputs: rdi = borrowed list or dict, rsi = borrowed index or key.
# Lists pop the element at a non-negative index (negative aborts
# IndexError, same MVP rule as loads); dicts pop the value for the key
# (missing aborts KeyError). Anything else aborts TypeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_pop  # export for generated code
.type obj_pop, @function  # mark symbol as a function
obj_pop:  # entry: container and index/key, both borrowed -> owned value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the owned value across removal
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed index/key
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag
    cmp rax, rcx  # list pop?
    je obj_pop_list  # index path below
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict pop?
    je obj_pop_dict  # key path below
    jmp abort_type  # popping anything else is a TypeError, like CPython
obj_pop_list:  # list path: int-like index, negative counts from the end
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je obj_pop_list_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int list index is a TypeError, like CPython
obj_pop_list_have:  # index is int-like
    mov r13, [r12 + 16]  # r13 = raw index value
    test r13, r13  # negative counts from the end, like CPython
    jns obj_pop_list_bound  # non-negative needs no shift
    add r13, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError, like CPython
obj_pop_list_bound:  # r13 = adjusted index
    cmp r13, [rbx + 16]  # compare index against len
    jae abort_index  # past-the-end pop is an IndexError, like CPython
    mov rax, [rbx + 32]  # rax = items buffer pointer
    mov r14, [rax + r13*8]  # r14 = owned element (transfers to caller)
    mov r15, r13  # r15 = move cursor (first shifted slot)
    inc r15  # cursor starts one past the victim
obj_pop_shift:  # shift items[cursor..len-1] one slot down
    cmp r15, [rbx + 16]  # compare cursor against len
    jae obj_pop_shift_done  # every later slot moved
    mov rax, [rbx + 32]  # rax reloads items base (stable: no calls here)
    mov rcx, [rax + r15*8]  # rcx = next element pointer
    mov [rax + r15*8 - 8], rcx  # slot below takes it (no refcount move)
    inc r15  # advance cursor
    jmp obj_pop_shift  # shift the next slot
obj_pop_shift_done:  # tail shifted: shrink and return the victim
    dec qword ptr [rbx + 16]  # len shrinks by one
    mov rax, r14  # rax = owned element for the caller
    jmp obj_pop_ret  # join the exit
obj_pop_dict:  # dict path: pop the value for the key
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz abort_key  # missing key is a KeyError, like CPython
    mov r13, rax  # r13 parks the entry address (calls clobber rax)
    mov rdi, [rax + 16]  # rdi = borrowed value at entry offset 16
    call aython_incref  # own a copy for the caller (removal drops the other)
    mov [rsp], rax  # park owned value across the removal
    mov rax, r13  # rax = entry address again
    sub rax, [rbx + 40]  # rax = byte offset into the dense buffer
    xor edx, edx  # clear high half for the divide
    mov rcx, 24  # divisor = 24 bytes per entry
    div rcx  # rax = 0-based dense index
    mov rsi, rax  # arg2 = dense index to remove
    mov rdi, rbx  # arg1 = borrowed dict
    call dict_remove_at  # decref key, drop value ref, shift, rebuild index
    mov rax, [rsp]  # rax = owned popped value for the caller
    jmp obj_pop_ret  # join the exit
obj_pop_ret:  # rax = owned popped value
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned value in rax

# ---- internal: dict_remove_at ----------------------------------------------
# Inputs: rdi = borrowed dict, rsi = 0-based dense entry index.
# Releases the entry's key and value, memmoves later entries shut, and
# rebuilds the index table from the dense run (no tombstones, so later
# probes still terminate at an empty slot). Used by pop and `del`.
dict_remove_at:  # entry: dict and dense index -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, rsi  # r12 keeps victim dense index
    mov r13, [rbx + 40]  # r13 keeps entry buffer base
    mov r14, [rbx + 16]  # r14 keeps live length
    mov rax, r12  # rax = victim index
    imul rax, rax, 24  # rax = byte offset of the victim
    add rax, r13  # rax = victim entry address
    mov rdi, [rax + 8]  # rdi = stored key pointer
    call aython_decref  # release one owned key
    mov rax, r12  # rax recomputes the offset (calls clobbered it)
    imul rax, rax, 24  # rax = byte offset again
    add rax, r13  # rax = victim entry address again
    mov rdi, [rax + 16]  # rdi = stored value pointer
    call aython_decref  # release one owned value
    mov r15, r12  # r15 = shift cursor (first moved slot)
    inc r15  # cursor starts one past the victim
dict_remove_shift:  # move entry[cursor] down into entry[cursor-1]
    cmp r15, r14  # compare cursor against live length
    jae dict_remove_shrunk  # every later entry moved
    mov rax, r15  # rax = cursor
    imul rax, rax, 24  # rax = byte offset of the source
    add rax, r13  # rax = source entry address
    mov rcx, [rax]  # rcx = stored hash
    mov [rax - 24], rcx  # hash moves down one slot
    mov rcx, [rax + 8]  # rcx = stored key pointer
    mov [rax - 16], rcx  # key moves down one slot
    mov rcx, [rax + 16]  # rcx = stored value pointer
    mov [rax - 8], rcx  # value moves down one slot
    inc r15  # advance cursor
    jmp dict_remove_shift  # move the next entry
dict_remove_shrunk:  # dense run compacted: shrink and rebuild the index
    dec qword ptr [rbx + 16]  # len shrinks by one
    mov rdi, [rbx + 32]  # rdi = index buffer to clear
    mov rcx, [rbx + 24]  # rcx = capacity slot count
    xor eax, eax  # zero register for stosq
    cld  # store moves forward
    rep stosq  # 0 means empty in every index slot
    xor r15d, r15d  # r15d zeroes the reinsert cursor
    jmp dict_remove_test  # enter the reinsert loop
dict_remove_reinsert:  # publish entry r15 into the fresh index
    mov rax, r15  # rax = entry number
    imul rax, rax, 24  # rax = byte offset
    add rax, r13  # rax = entry address
    mov rsi, [rax]  # rsi = stored hash
    mov rax, [rbx + 24]  # rax reloads capacity for the mask
    dec rax  # mask = cap - 1 (cap is always a power of two)
    and rax, rsi  # rax = start bucket = hash & mask
    mov rdi, [rbx + 32]  # rdi = index base (no calls below: stays put)
dict_remove_probe:  # linear probe in the fresh (emptier) table
    cmp qword ptr [rdi + rax*8], 0  # empty slot?
    je dict_remove_place  # found the new home
    inc rax  # next bucket
    mov r10, [rbx + 24]  # r10 reloads capacity (caller-saved: no calls here)
    dec r10  # mask = cap - 1
    and rax, r10  # wrap around the table
    jmp dict_remove_probe  # test the next bucket
dict_remove_place:  # winning bucket in rax: publish 1-based slot
    lea r10, [r15 + 1]  # 1-based slot value for the index
    mov [rdi + rax*8], r10  # publish index: bucket -> slot
    inc r15  # advance reinsert cursor
dict_remove_test:  # loop while cursor < live length
    cmp r15, [rbx + 16]  # compare cursor against shrunk length
    jl dict_remove_reinsert  # reinsert the next entry
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- dict_pop_default ------------------------------------------------------------
# Inputs: rdi = borrowed dict, rsi = borrowed key, rdx = borrowed
# default. Hit: pop and return the value. Miss: return the default
# (owned copy). Non-dict aborts TypeError, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl dict_pop_default  # export for generated code
.type dict_pop_default, @function  # mark symbol as a function
dict_pop_default:  # entry: dict, key, default (all borrowed) -> owned value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the owned value across removal
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, rsi  # r12 keeps borrowed key
    mov r13, rdx  # r13 keeps borrowed default
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict pop is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz dict_pop_default_miss  # missing key returns the default
    mov r14, rax  # r14 parks the entry address (calls clobber rax)
    mov rdi, [rax + 16]  # rdi = borrowed value at entry offset 16
    call aython_incref  # own a copy for the caller (removal drops the other)
    mov [rsp], rax  # park owned value across the removal
    mov rax, r14  # rax = entry address again
    sub rax, [rbx + 40]  # rax = byte offset into the dense buffer
    xor edx, edx  # clear high half for the divide
    mov rcx, 24  # divisor = 24 bytes per entry
    div rcx  # rax = 0-based dense index
    mov rsi, rax  # arg2 = dense index to remove
    mov rdi, rbx  # arg1 = borrowed dict
    call dict_remove_at  # decref key, drop value ref, shift, rebuild index
    mov rax, [rsp]  # rax = owned popped value for the caller
    jmp dict_pop_default_ret  # join the exit
dict_pop_default_miss:  # missing key: the default is the answer
    mov rdi, r13  # arg = borrowed default
    call aython_incref  # own a copy for the caller
dict_pop_default_ret:  # rax = owned value either way
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned value in rax

# ---- list_remove -------------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed value. Removes the first
# element comparing equal (via obj_eq), shifting the tail down.
# Missing value aborts ValueError. Returns nothing.
.p2align 4  # align code to 16 bytes for fast fetch
.globl list_remove  # export for generated code
.type list_remove, @function  # mark symbol as a function
list_remove:  # entry: list and value, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the owned eq bool across decref
    mov rbx, rdi  # rbx keeps borrowed list
    mov r12, rsi  # r12 keeps borrowed value
    lea rcx, [rip + type_list]  # list tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against list
    jne list_remove_notlist  # maybe a set below, else a TypeError
    xor r15d, r15d  # r15d zeroes element index i
list_remove_loop:  # compare element i against the value
    cmp r15, [rbx + 16]  # compare index against len
    jae abort_value  # exhausted: missing value is a ValueError, like CPython
    mov rax, [rbx + 32]  # rax reloads items base (stable: no mutation yet)
    mov rdi, [rax + r15*8]  # rdi = borrowed element
    mov rsi, r12  # rsi = borrowed value
    call obj_eq  # rax = new owned immortal bool
    mov [rsp], rax  # park the bool (decref below clobbers rax)
    mov rdi, rax  # rdi = owned bool, to release
    call aython_decref  # release it (no-op on immortals, kept uniform)
    mov rax, [rsp]  # rax reloads the bool (untouched: immortal)
    lea rcx, [rip + aython_true]  # rcx = True address
    cmp rax, rcx  # did this pair compare equal?
    je list_remove_found  # first equal element is removed
    inc r15  # advance to the next element
    jmp list_remove_loop  # test the next pair
list_remove_found:  # element r15 goes away: release it, shift, shrink
    mov rax, [rbx + 32]  # rax reloads items base (calls clobbered it)
    mov rdi, [rax + r15*8]  # rdi = victim element to release
    call aython_decref  # the list drops its reference (caller gets nothing)
    mov r14, r15  # r14 = shift cursor (first moved slot)
    inc r14  # cursor starts one past the victim
list_remove_shift:  # shift items[cursor..len-1] one slot down
    cmp r14, [rbx + 16]  # compare cursor against len
    jae list_remove_done  # every later slot moved
    mov rax, [rbx + 32]  # rax reloads items base (stable: no calls here)
    mov rcx, [rax + r14*8]  # rcx = next element pointer
    mov [rax + r14*8 - 8], rcx  # slot below takes it (no refcount move)
    inc r14  # advance cursor
    jmp list_remove_shift  # shift the next slot
list_remove_done:  # tail shifted: shrink and return
    dec qword ptr [rbx + 16]  # len shrinks by one
list_remove_ret:  # removal complete, nothing returned
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)
list_remove_notlist:  # not a list: maybe a set, else a TypeError
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set (rax still holds the tag)
    jne abort_type  # removing from anything else is a TypeError, like CPython
    mov rdi, rbx  # arg1 = borrowed set
    mov rsi, r12  # arg2 = borrowed value
    call set_remove  # mark dummy, KeyError on a miss, like CPython
    jmp list_remove_ret  # join the exit (no length to shrink here)

# ---- dict_get ------------------------------------------------------------------------
# Inputs: rdi = borrowed dict, rsi = borrowed key, rdx = borrowed
# default. Hit: owned copy of the value. Miss: owned copy of the
# default (codegen passes None when omitted, like CPython).
.p2align 4  # align code to 16 bytes for fast fetch
.globl dict_get  # export for generated code
.type dict_get, @function  # mark symbol as a function
dict_get:  # entry: dict, key, default (all borrowed) -> owned value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, rsi  # r12 keeps borrowed key
    mov r13, rdx  # r13 keeps borrowed default
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict get is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz dict_get_miss  # missing key returns the default
    mov rdi, [rax + 16]  # rdi = borrowed value at entry offset 16
    call aython_incref  # own a copy for the caller
    jmp dict_get_ret  # join the exit
dict_get_miss:  # missing key: the default is the answer
    mov rdi, r13  # arg = borrowed default
    call aython_incref  # own a copy for the caller
dict_get_ret:  # rax = owned value either way
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned value in rax

# ---- dict_keys / dict_values / dict_items --------------------------------------
# Input: rdi = borrowed dict. Each returns a fresh owned list: keys and
# values in insertion order, items as fresh 2-element [key, value]
# lists in insertion order (no tuples or views in the subset).
.p2align 4  # align code to 16 bytes for fast fetch
.globl dict_keys  # export for generated code
.type dict_keys, @function  # mark symbol as a function
.globl dict_values  # export for generated code
.type dict_values, @function  # mark symbol as a function
.globl dict_items  # export for generated code
.type dict_items, @function  # mark symbol as a function
dict_keys:  # entry: borrowed dict -> new owned list of keys
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict keys is a TypeError, like CPython
    call list_new  # rax = new owned empty out list
    mov r14, rax  # r14 keeps out list for the whole walk
    xor r15d, r15d  # r15d zeroes dense entry index i
    jmp dict_keys_test  # enter the walk
dict_keys_loop:  # append key i
    mov rax, r15  # rax = entry number
    imul rax, rax, 24  # rax = byte offset of entry i
    add rax, [rbx + 40]  # rax = entry address in the dense buffer
    mov rsi, [rax + 8]  # rsi = borrowed key at offset 8
    mov rdi, r14  # arg1 = out list (helper borrows it)
    call list_append  # out takes its own incref of the key
    inc r15  # advance to the next entry
dict_keys_test:  # loop while i < entry count
    cmp r15, [rbx + 16]  # compare index against live length
    jl dict_keys_loop  # append the next key
    mov rax, r14  # rax = new owned out list
    jmp dict_views_ret  # join the shared exit
dict_values:  # entry: borrowed dict -> new owned list of values
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dict
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict values is a TypeError, like CPython
    call list_new  # rax = new owned empty out list
    mov r14, rax  # r14 keeps out list for the whole walk
    xor r15d, r15d  # r15d zeroes dense entry index i
    jmp dict_values_test  # enter the walk
dict_values_loop:  # append value i
    mov rax, r15  # rax = entry number
    imul rax, rax, 24  # rax = byte offset of entry i
    add rax, [rbx + 40]  # rax = entry address in the dense buffer
    mov rsi, [rax + 16]  # rsi = borrowed value at offset 16
    mov rdi, r14  # arg1 = out list (helper borrows it)
    call list_append  # out takes its own incref of the value
    inc r15  # advance to the next entry
dict_values_test:  # loop while i < entry count
    cmp r15, [rbx + 16]  # compare index against live length
    jl dict_values_loop  # append the next value
    mov rax, r14  # rax = new owned out list
    jmp dict_views_ret  # join the shared exit
dict_items:  # entry: borrowed dict -> new owned list of [key, value] pairs
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the owned pair across append
    mov rbx, rdi  # rbx keeps borrowed dict
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict items is a TypeError, like CPython
    call list_new  # rax = new owned empty out list
    mov r14, rax  # r14 keeps out list for the whole walk
    xor r15d, r15d  # r15d zeroes dense entry index i
    jmp dict_items_test  # enter the walk
dict_items_loop:  # build [key, value] for entry i, append it to out
    call list_new  # rax = new owned empty pair list
    mov [rsp], rax  # park owned pair (calls below clobber rax)
    mov rax, r15  # rax = entry number
    imul rax, rax, 24  # rax = byte offset of entry i
    add rax, [rbx + 40]  # rax = entry address in the dense buffer
    mov rsi, [rax + 8]  # rsi = borrowed key at offset 8
    mov rdi, [rsp]  # arg1 = pair list (helper borrows it)
    call list_append  # pair takes its own incref of the key
    mov rax, r15  # rax recomputes the entry number (calls clobbered it)
    imul rax, rax, 24  # rax = byte offset again
    add rax, [rbx + 40]  # rax = entry address again
    mov rsi, [rax + 16]  # rsi = borrowed value at offset 16
    mov rdi, [rsp]  # arg1 = pair list (helper borrows it)
    call list_append  # pair takes its own incref of the value
    mov rsi, [rsp]  # arg2 = pair (helper borrows it)
    mov rdi, r14  # arg1 = out list (helper borrows it)
    call list_append  # out takes its own incref of the pair
    mov rdi, [rsp]  # arg = owned pair, to release
    call aython_decref  # release ours (out keeps its own incref)
    inc r15  # advance to the next entry
dict_items_test:  # loop while i < entry count
    cmp r15, [rbx + 16]  # compare index against live length
    jl dict_items_loop  # append the next pair
    mov rax, r14  # rax = new owned out list
    add rsp, 16  # drop the scratch slot
dict_views_ret:  # rax = new owned out list
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned list in rax

# ---- dict_update -------------------------------------------------------------------
# Inputs: rdi = borrowed dst dict, rsi = borrowed src dict. Copies
# every src entry into dst (insert or replace, like repeated
# `dst[k] = v`). Anything non-dict aborts TypeError. Returns nothing.
.p2align 4  # align code to 16 bytes for fast fetch
.globl dict_update  # export for generated code
.type dict_update, @function  # mark symbol as a function
dict_update:  # entry: dst and src dicts, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed dst dict
    mov r12, rsi  # r12 keeps borrowed src dict
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against dict
    jne abort_type  # non-dict update target is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = src tag at offset 8
    cmp rax, rcx  # compare src tag against dict (rcx still holds dict tag)
    jne abort_type  # non-dict update source is a TypeError here (documented)
    mov r14, [r12 + 16]  # r14 = src entry count snapshot
    xor r15d, r15d  # r15d zeroes src entry index i
    jmp dict_update_test  # enter the copy loop
dict_update_loop:  # copy src entry i into dst
    mov rax, r15  # rax = entry number
    imul rax, rax, 24  # rax = byte offset of entry i
    add rax, [r12 + 40]  # rax = src entry address (reloaded: dst may regrow)
    mov rsi, [rax + 8]  # rsi = borrowed src key
    mov rdx, [rax + 16]  # rdx = borrowed src value... (parked below)
    mov r13, rdx  # r13 parks borrowed value (setitem takes two args)
    mov rdi, rbx  # arg1 = dst dict (helper borrows it)
    call obj_setitem  # dst[k] = v (grows and increfs as needed)
    inc r15  # advance to the next src entry
dict_update_test:  # loop while i < src count
    cmp r15, r14  # compare index against snapshot count
    jl dict_update_loop  # copy the next entry
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- dict_setdefault ---------------------------------------------------------------
# Inputs: rdi = borrowed dict, rsi = borrowed key, rdx = borrowed
# default. Hit: owned copy of the stored value. Miss: insert
# key->default (the dict takes its own increfs) and return an owned
# copy of default (codegen passes None when omitted, like CPython).
.p2align 4  # align code to 16 bytes for fast fetch
.globl dict_setdefault  # export for generated code
.type dict_setdefault, @function  # mark symbol as a function
dict_setdefault:  # entry: dict, key, default (all borrowed) -> owned value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] parks the hash across calls
    mov rbx, rdi  # rbx keeps borrowed dict
    mov r12, rsi  # r12 keeps borrowed key
    mov r13, rdx  # r13 keeps borrowed default
    lea rcx, [rip + type_dict]  # dict tag
    mov rax, [rbx + 8]  # rax = tag at offset 8
    cmp rax, rcx  # compare tag against dict
    jne abort_type  # non-dict setdefault is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov [rsp], rax  # park hash (lookup below consumes it)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz dict_setdefault_miss  # missing key gets inserted below
    mov rdi, [rax + 16]  # rdi = borrowed value at entry offset 16
    call aython_incref  # own a copy for the caller
    jmp dict_setdefault_ret  # join the exit
dict_setdefault_miss:  # missing key: grow if full, insert, return default
    mov rax, [rbx + 16]  # rax = current length
    cmp rax, [rbx + 24]  # full? (len == cap)
    jne dict_setdefault_nogrow  # room left, no rehash needed
    mov rdi, rbx  # arg = borrowed dict to grow
    call dict_grow  # double capacity, rehash in place
dict_setdefault_nogrow:  # capacity guaranteed, insert the fresh entry
    mov rdi, rbx  # arg1 = borrowed dict for the insert
    mov rsi, [rsp]  # arg2 = parked hash for the insert
    mov rdx, r12  # arg3 = borrowed key (dict takes its own incref)
    mov rcx, r13  # arg4 = borrowed default (dict takes its own incref)
    call dict_insert_fresh  # insert; assumes absent with room
    mov rdi, r13  # arg = borrowed default
    call aython_incref  # own a copy for the caller
dict_setdefault_ret:  # rax = owned value either way
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned value in rax

# ---- obj_delitem ---------------------------------------------------------------------
# Inputs: rdi = borrowed list or dict, rsi = borrowed index or key.
# Lists bounds-check, shift the tail down, and release the victim
# (negative aborts IndexError, same MVP rule as loads); dicts hash and
# remove the entry (missing aborts KeyError). Anything else aborts
# TypeError, like CPython deleting from an immutable.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_delitem  # export for generated code
.type obj_delitem, @function  # mark symbol as a function
obj_delitem:  # entry: container and index/key, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed container
    mov r12, rsi  # r12 keeps borrowed index/key
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    lea rcx, [rip + type_list]  # list tag
    cmp rax, rcx  # list delete?
    je obj_delitem_list  # index path below
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict delete?
    je obj_delitem_dict  # key path below
    jmp abort_type  # deleting from anything else is a TypeError, like CPython
obj_delitem_list:  # list path: int-like index, negative counts from the end
    lea rcx, [rip + type_int]  # int tag
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    je obj_delitem_list_have  # plain int index, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like CPython
    cmp rax, rcx  # compare index tag against bool
    jne abort_type  # non-int list index is a TypeError, like CPython
obj_delitem_list_have:  # index is int-like
    mov r13, [r12 + 16]  # r13 = raw index value
    test r13, r13  # negative counts from the end, like CPython
    jns obj_delitem_list_bound  # non-negative needs no shift
    add r13, [rbx + 16]  # idx += len
    js abort_index  # still negative is an IndexError, like CPython
obj_delitem_list_bound:  # r13 = adjusted index
    cmp r13, [rbx + 16]  # compare index against len
    jae abort_index  # past-the-end del is an IndexError, like CPython
    mov rax, [rbx + 32]  # rax = items buffer pointer
    mov rdi, [rax + r13*8]  # rdi = victim element to release
    call aython_decref  # the list drops its reference
    mov r14, r13  # r14 = shift cursor (first moved slot)
    inc r14  # cursor starts one past the victim
obj_delitem_shift:  # shift items[cursor..len-1] one slot down
    cmp r14, [rbx + 16]  # compare cursor against len
    jae obj_delitem_list_done  # every later slot moved
    mov rax, [rbx + 32]  # rax reloads items base (stable: no calls here)
    mov rcx, [rax + r14*8]  # rcx = next element pointer
    mov [rax + r14*8 - 8], rcx  # slot below takes it (no refcount move)
    inc r14  # advance cursor
    jmp obj_delitem_shift  # shift the next slot
obj_delitem_list_done:  # tail shifted: shrink and return
    dec qword ptr [rbx + 16]  # len shrinks by one
    jmp obj_delitem_ret  # join the exit
obj_delitem_dict:  # dict path: hash, probe, remove the entry
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the lookup
    mov rdi, rbx  # arg1 = borrowed dict for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call dict_lookup  # rax = entry address or NULL
    test rax, rax  # hit?
    jz abort_key  # missing key is a KeyError, like CPython
    mov r13, rax  # r13 parks the entry address (divide clobbers rax)
    mov rax, r13  # rax = entry address again
    sub rax, [rbx + 40]  # rax = byte offset into the dense buffer
    xor edx, edx  # clear high half for the divide
    mov rcx, 24  # divisor = 24 bytes per entry
    div rcx  # rax = 0-based dense index
    mov rsi, rax  # arg2 = dense index to remove
    mov rdi, rbx  # arg1 = borrowed dict
    call dict_remove_at  # decref key and value, shift, rebuild index
obj_delitem_ret:  # removal complete, nothing returned
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- Goal 3: sets (CPython's setobject.c, transliterated) --------------------
# A set is a 56-byte header (refcnt/type/used/fill/mask/table/finger) plus
# one combined table of (hash, key) entries, 16 bytes each, at mask+1
# slots. The algorithm mirrors CPython 3.14's setobject.c op for op, so
# iteration and printing (both walk table slots 0..mask, skipping virgin
# and dummy entries) land byte-identical with CPython on every element
# whose hash CPython keeps stable (int/float/bool/None/tuples thereof):
# start bucket hash & mask, runs of LINEAR_PROBES (9) consecutive entries
# then the perturbed jump i = (i*5+1+perturb) & mask with perturb >>= 5,
# virgin slots (key NULL, hash 0) ending a probe, dummy tombstones (key
# set_dummy, hash -1) probed through and reused by later inserts, growth
# when fill*5 >= mask*3 to the smallest power of two above used*4
# (used*2 past 50000 elements), and pop scanning from the finger with
# wraparound. Dicts stay insertion-ordered on both sides, so none of this
# shows for them; sets are the first hash-order-observable type, which is
# why the dict's simpler linear probe is not reused here.
# ---- set_new -----------------------------------------------------------------
# Output: rax = new owned empty set (mask 7, finger 0, zeroed table).
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_new  # export for generated display code
.type set_new, @function  # mark symbol as a function
set_new:  # no args -> new owned empty set (mask 7, finger 0)
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save rbx, holds the new set header
    push r12  # save r12, holds the new table buffer
    mov rax, [rip + free_set_hdr]  # rax = recycled 56-byte header, if any
    test rax, rax  # check whether the free list has one
    jz set_new_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx = next free header, link lives in used slot
    mov [rip + free_set_hdr], rcx  # pop used header off the free list
    mov rbx, rax  # rbx = recycled set header
    jmp set_new_buf  # skip bump path, make the table buffer
set_new_bump:  # no recycled header, allocate a fresh 56-byte header
    mov rdi, 56  # arg = header bytes: refcnt type used fill mask table finger
    call alloc_raw  # rax = fresh header (or aborts MemoryError)
    mov rbx, rax  # rbx = new set header
set_new_buf:  # allocate the 8-slot starting table (8 entries times 16 bytes)
    mov rdi, 128  # arg = table bytes for the minimum 8 slots
    call alloc_raw  # rax = fresh table buffer (or aborts MemoryError)
    mov r12, rax  # r12 = new table buffer
    mov qword ptr [rbx], 1  # refcnt = 1: caller owns the new set
    lea rcx, [rip + type_set]  # set tag
    mov [rbx + 8], rcx  # store type pointer at offset 8
    mov qword ptr [rbx + 16], 0  # used = 0, set starts empty
    mov qword ptr [rbx + 24], 0  # fill = 0, no virgin slot consumed yet
    mov qword ptr [rbx + 32], 7  # mask = 7, minimum 8 slots like CPython
    mov [rbx + 40], r12  # store table pointer at offset 40
    mov qword ptr [rbx + 48], 0  # finger = 0, first pop scans from the start
    mov rdi, r12  # rdi = table buffer to zero
    xor eax, eax  # zero register for stosq
    mov ecx, 16  # 16 qwords cover the 128-byte table
    cld  # store moves forward
    rep stosq  # virgin: every key NULL, every hash 0
    mov rax, rbx  # rax = new owned set
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

# ---- set_lookup: CPython set_lookkey, NULL on a miss -------------------------
# Inputs: rdi = borrowed set, rsi = u64 hash, rdx = borrowed key.
# Output: rax = active entry address, or NULL when the probe reaches a
# virgin slot. Dummy entries are probed through; a hash match on a live
# slot falls back to pointer identity then obj_eq, like CPython (whose
# unicode fast path is just an optimization of the same compare).
set_lookup:  # rdi = borrowed set, rsi = hash, rdx = key
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 40  # scratch: [rsp] = cursor, [rsp+8] = run end, [rsp+16] = perturb, [rsp+24] = run start
    mov rbx, rdi  # rbx keeps borrowed set
    mov r14, rsi  # r14 keeps hash (survives the eq calls below)
    mov r15, rdx  # r15 keeps borrowed search key (survives the eq calls below)
    mov r12, [rbx + 40]  # r12 keeps table buffer base
    mov r13, [rbx + 32]  # r13 keeps mask (capacity is stable: no grow mid-probe)
    mov rax, r14  # rax = hash for the start bucket
    and rax, r13  # rax = start bucket = hash & mask
    mov [rsp], rax  # park the bucket cursor
    mov [rsp + 16], r14  # park perturb = hash
    jmp set_lookup_outer  # enter the probe
set_lookup_outer:  # one probe step: a linear run, then the perturbed jump
    mov rax, [rsp]  # rax = current bucket (the run start)
    mov [rsp + 24], rax  # park the run start: the jump counts from here
    lea rcx, [rax + 9]  # rcx = bucket + LINEAR_PROBES
    cmp rcx, r13  # does the 10-entry run stay inside the table?
    ja set_lookup_one  # near the end: check this entry only, then jump
    add rax, 10  # end = bucket + 10 (entries bucket..bucket+9)
    mov [rsp + 8], rax  # park the run end
    jmp set_lookup_run  # walk the run
set_lookup_one:  # run would overrun the table: single entry, then jump
    inc rax  # end = bucket + 1
    mov [rsp + 8], rax  # park the run end
set_lookup_run:  # walk entries bucket..end-1, then take the perturbed jump
    mov rax, [rsp]  # rax = current bucket
    cmp rax, [rsp + 8]  # compare bucket against the run end
    jae set_lookup_jump  # run exhausted: jump elsewhere
    imul rax, rax, 16  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r12 + rax]  # rax = entry address
    cmp qword ptr [rax], 0  # entry hash zero?
    jne set_lookup_hash  # nonzero: active or dummy, compare below
    cmp qword ptr [rax + 8], 0  # key NULL too?
    je set_lookup_miss  # virgin slot: absent (hash-0 actives keep a key)
set_lookup_hash:  # live slot: compare the stored hash first
    cmp qword ptr [rax], r14  # compare stored hash against search hash
    jne set_lookup_next  # different hash cannot be our key (dummies are -1)
    mov rdx, [rax + 8]  # rdx = stored key object (borrowed)
    cmp rdx, r15  # identical pointers are always equal (nan hits itself)
    je set_lookup_ret  # same object: hit, rax already holds the entry
    mov rdi, rdx  # rdi = stored key object (borrowed for eq)
    mov rsi, r15  # rsi = search key object (borrowed for eq)
    call obj_eq  # rax = owned immortal bool (True/False singletons only)
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the keys compared equal
    jne set_lookup_next  # unequal keys: keep probing (bucket reloaded below)
    mov rax, [rsp]  # rax reloads the winning bucket (calls clobbered it)
    imul rax, rax, 16  # rax = byte offset of the entry
    lea rax, [r12 + rax]  # rax = entry address again
    jmp set_lookup_ret  # hit: entry pointer in rax
set_lookup_next:  # advance one bucket inside the run
    inc qword ptr [rsp]  # next bucket index
    jmp set_lookup_run  # test the next entry
set_lookup_jump:  # run exhausted: perturbed jump, CPython's (i*5+1+perturb)
    mov rax, [rsp + 16]  # rax = perturb
    shr rax, 5  # perturb >>= PERTURB_SHIFT (5), like CPython
    mov [rsp + 16], rax  # park the shifted perturb
    mov rcx, [rsp + 24]  # rcx = run START bucket (the inner walk moved the cursor)
    imul rcx, rcx, 5  # rcx = bucket * 5 (wraps mod 2^64, like C size_t)
    lea rcx, [rcx + 1]  # rcx = bucket * 5 + 1
    add rcx, rax  # rcx = bucket * 5 + 1 + perturb
    and rcx, r13  # wrap around the table with the mask
    mov [rsp], rcx  # park the next bucket
    jmp set_lookup_outer  # test the next run
set_lookup_miss:  # virgin bucket: key absent
    xor eax, eax  # rax = NULL signals "not found"
set_lookup_ret:  # rax = active entry address or NULL
    add rsp, 40  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- set_insert_clean: known-absent insert for fresh tables ------------------
# Inputs: rdi = table base, rsi = mask, rdx = hash, rcx = key (all
# borrowed). Stores without any equality check, like CPython's
# set_insert_clean: only the resize path calls it, into a virgin table.
# Makes no calls, so caller-saved registers are free to use.
set_insert_clean:  # table/mask/hash/key -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save rbx, holds the table base
    push r12  # save r12, holds the mask
    mov rbx, rdi  # rbx = table base
    mov r12, rsi  # r12 = mask
    mov r10, rdx  # r10 = hash (persistent: stored below)
    mov r11, rcx  # r11 = key to store (no calls below: r10/r11 safe)
    mov r9, rdx  # r9 = perturb, starting as the hash
    mov rax, rdx  # rax = hash for the start bucket
    and rax, r12  # rax = start bucket i = hash & mask
    jmp set_clean_probe  # enter the probe
set_clean_probe:  # find the first virgin slot from bucket i on
    mov r8, rax  # r8 = run start: the jump counts from here (no calls below)
    mov rdx, rax  # rdx = bucket for the offset math
    imul rdx, rdx, 16  # rdx = byte offset of the entry
    lea rdx, [rbx + rdx]  # rdx = entry address
    cmp qword ptr [rdx + 8], 0  # key NULL?
    je set_clean_found  # virgin: store here
    lea rcx, [rax + 9]  # rcx = bucket + LINEAR_PROBES
    cmp rcx, r12  # does the 10-entry run stay inside the table?
    ja set_clean_jump  # near the end: jump without the linear run
    mov ecx, 9  # ecx = remaining entries to scan after this one
set_clean_run:  # check the next entry in the run
    test ecx, ecx  # run exhausted?
    jz set_clean_jump  # every entry busy: jump elsewhere
    inc rax  # next bucket
    dec ecx  # one fewer to scan
    mov rdx, rax  # rdx = bucket for the offset math
    imul rdx, rdx, 16  # rdx = byte offset of the entry
    lea rdx, [rbx + rdx]  # rdx = entry address
    cmp qword ptr [rdx + 8], 0  # key NULL?
    jne set_clean_run  # busy: keep scanning
set_clean_found:  # rdx = virgin entry: store the pair
    mov [rdx], r10  # hash travels with its entry
    mov [rdx + 8], r11  # key pointer moves (ownership moves with it)
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller
set_clean_jump:  # linear run busy: perturbed jump from the run start
    shr r9, 5  # perturb >>= PERTURB_SHIFT (5)
    imul r8, r8, 5  # start * 5 (wraps mod 2^64, like C size_t)
    lea rax, [r8 + 1]  # rax = start * 5 + 1
    add rax, r9  # rax = start * 5 + 1 + perturb
    and rax, r12  # wrap around the table with the mask
    jmp set_clean_probe  # test the next run

# ---- set_table_resize: regrow and rehash, purging dummies -------------------
# Inputs: rdi = borrowed set, rsi = minimum used count the new table must
# hold. Picks the smallest power of two above minused (minimum 8, like
# CPython), allocates a virgin table, reinserts every active entry with
# the no-check probe, and publishes the new mask and table. The old
# buffer leaks by design, like the dict's old buffers. Fill drops back
# to used: no tombstones survive a resize.
set_table_resize:  # rdi = borrowed set, rsi = minused -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = newsize, [rsp+8] = oldmask, [rsp+16] unused
    mov rbx, rdi  # rbx keeps borrowed set
    mov rax, 8  # rax = candidate newsize, the CPython minimum
    jmp set_resize_size_test  # enter the doubling loop
set_resize_size_loop:  # double until the table holds minused
    shl rax, 1  # candidate times two (stays a power of two)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
set_resize_size_test:  # loop while candidate <= minused
    cmp rax, rsi  # compare candidate against minused
    jbe set_resize_size_loop  # too small: double again
    mov [rsp], rax  # park newsize across the allocation below
    mov r14, [rbx + 40]  # r14 = old table base
    mov rax, [rbx + 32]  # rax = old mask
    mov [rsp + 8], rax  # park oldmask for the rehash walk
    mov rdi, [rsp]  # arg = newsize for the byte math
    shl rdi, 4  # rdi = new table bytes (newsize entries times 16)
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    call alloc_raw  # rax = fresh table buffer (or aborts MemoryError)
    mov r12, rax  # r12 = new table base
    mov rdi, rax  # rdi = table buffer to zero
    xor eax, eax  # zero register for stosq
    mov rcx, [rsp]  # rcx = newsize
    shl rcx, 1  # rcx = qword count (newsize entries times 2)
    cld  # store moves forward
    rep stosq  # virgin: every key NULL, every hash 0
    mov rax, [rsp]  # rax = newsize
    dec rax  # new mask = newsize - 1
    mov [rbx + 32], rax  # publish new mask before any abort can strand us
    mov r13, rax  # r13 = newmask for the rehash walk
    mov [rbx + 40], r12  # install new table at offset 40
    xor r15d, r15d  # r15d zeroes the rehash cursor
    jmp set_resize_test  # enter the rehash walk
set_resize_loop:  # move old entry r15 into the fresh table
    mov rax, r15  # rax = entry number
    shl rax, 4  # rax = byte offset in the OLD table (times 16)
    add rax, r14  # rax = old entry address
    mov rsi, [rax]  # rsi = stored hash for the clean insert
    mov rdx, [rax + 8]  # rdx = stored key (borrowed for the walk below)
    lea rcx, [rip + set_dummy]  # dummy marker address
    cmp rdx, rcx  # tombstone?
    je set_resize_next  # dummies stay behind: fill drops to used
    test rdx, rdx  # virgin (cannot happen mid-table: probes stop there)?
    jz set_resize_next  # be lenient: skip NULLs rather than copying them
    mov rdi, r12  # arg1 = new table base
    mov rcx, rdx  # arg4 = key (insert takes no reference: ownership moves)
    mov rdx, rsi  # arg3 = hash
    mov rsi, r13  # arg2 = newmask
    call set_insert_clean  # store; known absent in the virgin table
set_resize_next:  # advance the rehash cursor
    inc r15  # advance cursor
set_resize_test:  # loop while cursor <= oldmask
    cmp r15, [rsp + 8]  # compare cursor against oldmask
    jbe set_resize_loop  # rehash the next old entry
    mov rax, [rbx + 16]  # rax = used (every active entry moved over)
    mov [rbx + 24], rax  # fill = used: no dummies survived
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (set roomier, contents identical)

# ---- set_add_entry: CPython set_add_entry, minus the unicode shortcut -------
# Inputs: rdi = borrowed set, rsi = u64 hash, rdx = borrowed key. Inserts
# with the set's own incref, or returns quietly when the key is already
# present (the caller's temporary is released by the caller). A virgin
# slot grows fill and used and may trigger the fill*5 >= mask*3 resize;
# a remembered dummy slot grows used only, like CPython.
set_add_entry:  # rdi = set, rsi = hash, rdx = key -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 56  # scratch: [rsp] = cursor, [rsp+8] = end, [rsp+16] = perturb, [rsp+24] = freeslot, [rsp+32] = run start
    mov rbx, rdi  # rbx keeps borrowed set
    mov r14, rsi  # r14 keeps hash (survives the eq calls below)
    mov r15, rdx  # r15 keeps borrowed key (survives the eq calls below)
    mov r12, [rbx + 40]  # r12 keeps table buffer base
    mov r13, [rbx + 32]  # r13 keeps mask (capacity is stable: no grow mid-probe)
    mov rax, r14  # rax = hash for the start bucket
    and rax, r13  # rax = start bucket = hash & mask
    mov [rsp], rax  # park the bucket index
    mov [rsp + 16], r14  # park perturb = hash
    mov qword ptr [rsp + 24], 0  # freeslot = NULL: no dummy seen yet
    jmp set_add_outer  # enter the probe
set_add_outer:  # one probe step: a linear run, then the perturbed jump
    mov rax, [rsp]  # rax = current bucket (the run start)
    mov [rsp + 32], rax  # park the run start: the jump counts from here
    lea rcx, [rax + 9]  # rcx = bucket + LINEAR_PROBES
    cmp rcx, r13  # does the 10-entry run stay inside the table?
    ja set_add_one  # near the end: check this entry only, then jump
    add rax, 10  # end = bucket + 10 (entries bucket..bucket+9)
    mov [rsp + 8], rax  # park the run end
    jmp set_add_run  # walk the run
set_add_one:  # run would overrun the table: single entry, then jump
    inc rax  # end = bucket + 1
    mov [rsp + 8], rax  # park the run end
set_add_run:  # walk entries bucket..end-1, then take the perturbed jump
    mov rax, [rsp]  # rax = current bucket
    cmp rax, [rsp + 8]  # compare bucket against the run end
    jae set_add_jump  # run exhausted: jump elsewhere
    imul rax, rax, 16  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r12 + rax]  # rax = entry address
    cmp qword ptr [rax], 0  # entry hash zero?
    jne set_add_hash  # nonzero: active or dummy, classify below
    cmp qword ptr [rax + 8], 0  # key NULL too?
    je set_add_found_slot  # virgin slot: insert here (or into a dummy)
set_add_hash:  # live slot: dummy, hit, or keep probing
    cmp qword ptr [rax], -1  # dummy tombstone?
    jne set_add_hit_test  # no: maybe the key we want
    mov [rsp + 24], rax  # remember this dummy (later ones overwrite: last wins)
    jmp set_add_next  # keep probing for the key itself
set_add_hit_test:  # active entry: compare the stored hash first
    cmp qword ptr [rax], r14  # compare stored hash against search hash
    jne set_add_next  # different hash cannot be our key
    mov rdx, [rax + 8]  # rdx = stored key object (borrowed)
    cmp rdx, r15  # identical pointers are always equal
    je set_add_ret  # same object: present, nothing to do
    mov rdi, rdx  # rdi = stored key object (borrowed for eq)
    mov rsi, r15  # rsi = search key object (borrowed for eq)
    call obj_eq  # rax = owned immortal bool (True/False singletons only)
    lea rcx, [rip + aython_true]  # rcx = immortal True
    cmp rax, rcx  # check whether the keys compared equal
    je set_add_ret  # equal keys: present, nothing to do (no decref: immortal)
    jmp set_add_next  # unequal keys: keep probing
set_add_next:  # advance one bucket inside the run
    inc qword ptr [rsp]  # next bucket index
    jmp set_add_run  # test the next entry
set_add_jump:  # run exhausted: perturbed jump, CPython's (i*5+1+perturb)
    mov rax, [rsp + 16]  # rax = perturb
    shr rax, 5  # perturb >>= PERTURB_SHIFT (5), like CPython
    mov [rsp + 16], rax  # park the shifted perturb
    mov rcx, [rsp + 32]  # rcx = run START bucket (the inner walk moved the cursor)
    imul rcx, rcx, 5  # rcx = bucket * 5 (wraps mod 2^64, like C size_t)
    lea rcx, [rcx + 1]  # rcx = bucket * 5 + 1
    add rcx, rax  # rcx = bucket * 5 + 1 + perturb
    and rcx, r13  # wrap around the table with the mask
    mov [rsp], rcx  # park the next bucket
    jmp set_add_outer  # test the next run
set_add_found_slot:  # virgin slot reached: insert here or into the dummy
    mov rax, [rsp + 24]  # rax = remembered dummy, if any
    test rax, rax  # was there a dummy?
    jnz set_add_reuse  # yes: fill stays, used grows, no resize check
    mov rax, [rsp]  # rax = virgin bucket (calls clobbered nothing yet)
    imul rax, rax, 16  # rax = byte offset of the virgin entry
    lea rax, [r12 + rax]  # rax = virgin entry address
    mov [rax], r14  # hash travels with its entry
    mov [rax + 8], r15  # key pointer stored (ownership taken below)
    mov rdi, r15  # arg = key for ownership
    call aython_incref  # set owns one reference to the key
    inc qword ptr [rbx + 16]  # used grows by one
    inc qword ptr [rbx + 24]  # fill grows by one
    mov rax, [rbx + 24]  # rax = fill for the resize test
    imul rax, rax, 5  # rax = fill * 5 (wraps, like C size_t)
    mov rcx, [rbx + 32]  # rcx = mask (stable: no calls since the probe)
    imul rcx, rcx, 3  # rcx = mask * 3 (wraps, like C size_t)
    cmp rax, rcx  # fill * 5 against mask * 3?
    jb set_add_ret  # room left: done, like CPython
    mov rax, [rbx + 16]  # rax = used for the growth size
    cmp rax, 50000  # huge tables double instead of quadrupling, like CPython
    ja set_add_double  # past 50000: minused = used * 2
    shl rax, 2  # minused = used * 4
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    jmp set_add_grow  # resize with minused
set_add_double:  # past 50000 elements: minused = used * 2
    shl rax, 1  # minused = used * 2
    jo abort_overflow  # absurd sizes overflow instead of wrapping
set_add_grow:  # rax = minused: regrow and rehash
    mov rsi, rax  # arg2 = minused for the resize
    mov rdi, rbx  # arg1 = borrowed set to regrow
    call set_table_resize  # double capacity, rehash in place
    jmp set_add_ret  # resized: join the exit
set_add_reuse:  # remembered dummy: insert without growing fill
    mov [rax], r14  # hash travels with its entry
    mov [rax + 8], r15  # key pointer stored (ownership taken below)
    mov rdi, r15  # arg = key for ownership
    call aython_incref  # set owns one reference to the key
    inc qword ptr [rbx + 16]  # used grows by one (fill unchanged: no check)
set_add_ret:  # insert complete (or key already present), nothing returned
    add rsp, 56  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- set_add / set_discard / set_remove: the mutating methods ------------------
# Inputs: rdi = borrowed set, rsi = borrowed key. set_add inserts (dupes
# are quiet, like CPython); set_discard removes when present and stays
# quiet otherwise; set_remove aborts KeyError on a miss, like CPython.
# Unhashable keys abort TypeError inside obj_hash, and methods on a
# non-set receiver abort TypeError, like every other wrong-receiver call.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_add  # export for generated display/method code
.type set_add, @function  # mark symbol as a function
set_add:  # entry: set and key, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save rbx, holds the set
    push r12  # save r12, holds the key
    mov rbx, rdi  # rbx keeps borrowed set
    mov r12, rsi  # r12 keeps borrowed key
    lea rcx, [rip + type_set]  # set tag?
    mov rax, [rbx + 8]  # rax = receiver tag at offset 8
    cmp rax, rcx  # compare tag against set
    jne abort_type  # adding to a non-set is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the insert
    mov rdi, rbx  # arg1 = borrowed set for the insert
    mov rdx, r12  # arg3 = borrowed key (insert takes its own incref)
    call set_add_entry  # insert; present keys return quietly
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_discard  # export for generated method code
.type set_discard, @function  # mark symbol as a function
set_discard:  # entry: set and key, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    mov rbx, rdi  # rbx keeps borrowed set
    mov r12, rsi  # r12 keeps borrowed key
    lea rcx, [rip + type_set]  # set tag?
    mov rax, [rbx + 8]  # rax = receiver tag at offset 8
    cmp rax, rcx  # compare tag against set
    jne abort_type  # discarding from a non-set is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov r14, rax  # r14 keeps hash (survives the lookup below)
    mov rdi, rbx  # arg1 = borrowed set for the lookup
    mov rsi, r14  # arg2 = hash for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz set_discard_ret  # missing: quiet, like CPython
    mov r13, rax  # r13 parks the entry address (calls clobber rax)
    mov rdi, [rax + 8]  # rdi = stored key to release
    call aython_decref  # set drops its reference (caller keeps its own)
    lea rcx, [rip + set_dummy]  # rcx = tombstone marker address
    mov [r13 + 8], rcx  # key becomes the dummy: probes pass through
    mov qword ptr [r13], -1  # hash becomes -1: dummy test in the probe
    dec qword ptr [rbx + 16]  # used shrinks by one (fill keeps the slot)
set_discard_ret:  # removal done (or key absent), nothing returned
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_remove  # export for the list_remove set branch
.type set_remove, @function  # mark symbol as a function
set_remove:  # entry: set and key, both borrowed -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    mov rbx, rdi  # rbx keeps borrowed set
    mov r12, rsi  # r12 keeps borrowed key
    lea rcx, [rip + type_set]  # set tag?
    mov rax, [rbx + 8]  # rax = receiver tag at offset 8
    cmp rax, rcx  # compare tag against set
    jne abort_type  # removing from a non-set is a TypeError, like CPython
    mov rdi, r12  # arg = borrowed key for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov r14, rax  # r14 keeps hash (survives the lookup below)
    mov rdi, rbx  # arg1 = borrowed set for the lookup
    mov rsi, r14  # arg2 = hash for the lookup
    mov rdx, r12  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz abort_key  # missing key is a KeyError, like CPython
    mov r13, rax  # r13 parks the entry address (calls clobber rax)
    mov rdi, [rax + 8]  # rdi = stored key to release
    call aython_decref  # set drops its reference (caller keeps its own)
    lea rcx, [rip + set_dummy]  # rcx = tombstone marker address
    mov [r13 + 8], rcx  # key becomes the dummy: probes pass through
    mov qword ptr [r13], -1  # hash becomes -1: dummy test in the probe
    dec qword ptr [rbx + 16]  # used shrinks by one (fill keeps the slot)
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- set_pop0: pop an arbitrary element, CPython's finger scan ----------------
# Input: rdi = borrowed set. Removes and returns the first active entry
# at or after the finger (wrapping around), like CPython's set_pop, and
# advances the finger past it. An empty set aborts KeyError, like
# CPython. Ownership of the key moves to the caller with no refcount
# change: the set owned it, now the caller does.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_pop0  # export for the pop-method set branch
.type set_pop0, @function  # mark symbol as a function
set_pop0:  # entry: borrowed set -> owned element
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save rbx, holds the set
    push r12  # save r12, holds the table base
    push r13  # save r13, holds the mask
    push r14  # save r14, holds the scan cursor
    mov rbx, rdi  # rbx keeps borrowed set
    lea rcx, [rip + type_set]  # set tag?
    mov rax, [rbx + 8]  # rax = receiver tag at offset 8
    cmp rax, rcx  # compare tag against set
    jne abort_type  # popping a non-set is a TypeError, like CPython
    cmp qword ptr [rbx + 16], 0  # used == 0?
    je abort_key  # popping an empty set is a KeyError, like CPython
    mov r12, [rbx + 40]  # r12 keeps table buffer base
    mov r13, [rbx + 32]  # r13 keeps mask
    mov r14, [rbx + 48]  # r14 = finger for the scan start
    and r14, r13  # start = finger & mask (finger only grows: mask it)
    jmp set_pop_scan  # enter the scan
set_pop_advance:  # this slot is virgin or dummy: move on, wrapping once
    inc r14  # next slot
    cmp r14, r13  # compare cursor against mask
    jbe set_pop_scan  # still inside: test it
    xor r14d, r14d  # wrap to the start (used > 0, so this terminates)
set_pop_scan:  # test the slot under the cursor
    mov rax, r14  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r12 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_pop_advance  # NULL key: keep scanning
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_pop_advance  # dummy: keep scanning
    mov [rax + 8], rdx  # key becomes the dummy: probes pass through
    mov qword ptr [rax], -1  # hash becomes -1: dummy test in the probe
    dec qword ptr [rbx + 16]  # used shrinks by one (fill keeps the slot)
    lea rdx, [r14 + 1]  # finger resumes just past the taken slot
    mov [rbx + 48], rdx  # publish the finger, like CPython
    mov rax, rcx  # rax = owned key for the caller (count moved, not changed)
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned element in rax

# ---- set_at: positional table-order access for iteration --------------------
# Inputs: rdi = borrowed set, rsi = borrowed int index. Counts active
# entries in table order 0..mask and returns the index-th key with its
# own reference, like dict_key_at counts dense entries in insertion
# order. Powers for-loops, unpacking, sorted/min/max/sum, and extend.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_at  # export for generated iteration code
.type set_at, @function  # mark symbol as a function
set_at:  # rdi = borrowed set, rsi = borrowed int index -> new owned key
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed set
    mov r12, rsi  # r12 keeps borrowed index object
    lea rcx, [rip + type_set]  # set tag?
    mov rax, [rbx + 8]  # rax = container tag at offset 8
    cmp rax, rcx  # compare tag against set
    jne abort_type  # dispatch guarantees set, re-check defensively
    lea rcx, [rip + type_int]  # int tag?
    mov rax, [r12 + 8]  # rax = index tag at offset 8
    cmp rax, rcx  # compare index tag against int
    jne abort_type  # non-int positions are a TypeError, like CPython
    mov rax, [r12 + 16]  # rax = raw position value
    test rax, rax  # positions count from zero, like sequence indices
    js abort_index  # negative position is an IndexError
    cmp rax, [rbx + 16]  # compare position against used count
    jae abort_index  # past-the-end is an IndexError
    mov r12, rax  # r12 = wanted active-entry number
    mov r13, [rbx + 40]  # r13 = table base
    mov r14, [rbx + 32]  # r14 = mask
    xor r15d, r15d  # r15d zeroes the table cursor
    xor r10d, r10d  # r10d counts active entries seen (no calls yet: safe)
    jmp set_at_test  # enter the scan
set_at_loop:  # count the active entry under the cursor
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_at_next  # NULL key: not counted
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_at_next  # dummy: not counted
    cmp r10, r12  # seen count reached the wanted number?
    je set_at_found  # this key is the answer
    inc r10  # count this active entry
set_at_next:  # advance the cursor
    inc r15  # next slot
set_at_test:  # loop while cursor <= mask
    cmp r15, r14  # compare cursor against mask
    jbe set_at_loop  # test the next slot
    jmp abort_index  # position >= used cannot happen: defensive, like CPython
set_at_found:  # rcx = borrowed key: incref for the caller
    mov rdi, rcx  # arg = key for ownership
    call aython_incref  # owned copy returns in rax
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned key in rax

# ---- set_issubset / set_difference: order-free and order-making set ops -----
# set_issubset takes borrowed candidate-sub and candidate-super (both
# assumed sets: callers check the right tag first) and answers with a new
# owned bool, probing every active sub entry in the super table. Powers
# the `<`/`<=`/`>`/`>=` subset tests in obj_lt/le/gt/ge. set_difference
# takes two borrowed sets and builds a fresh owned set of the left-only
# elements in left table order, powering `{1,2} - {2}` in int_sub.
.p2align 4  # align code to 16 bytes for fast fetch
set_issubset:  # rdi = sub, rsi = super (both borrowed sets) -> owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed sub set
    mov r12, rsi  # r12 keeps borrowed super set
    mov r13, [rbx + 40]  # r13 keeps sub table base
    mov r14, [rbx + 32]  # r14 keeps sub mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_sub_test  # enter the scan
set_sub_loop:  # test the active entry under the cursor
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_sub_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_sub_next  # dummy: skip
    mov rsi, [rax]  # rsi = stored hash for the lookup
    mov rdi, r12  # arg1 = borrowed super set for the lookup
    mov rdx, rcx  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz set_sub_false  # missing in super: not a subset
set_sub_next:  # advance the cursor
    inc r15  # next slot
set_sub_test:  # loop while cursor <= mask
    cmp r15, r14  # compare cursor against sub mask
    jbe set_sub_loop  # test the next slot
    lea rdi, [rip + aython_true]  # every entry hit: the answer is True
    call aython_incref  # own the immortal True for the caller
    jmp set_sub_ret  # join the exit
set_sub_false:  # one entry missed: the answer is False
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own the immortal False for the caller
set_sub_ret:  # rax holds the owned immortal bool result
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

.p2align 4  # align code to 16 bytes for fast fetch
set_difference:  # rdi/rsi = borrowed left/right sets -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # scratch: [rsp] = right set (survives the grow below)
    mov r12, rdi  # keep borrowed left FIRST: the call below clobbers rdi
    mov [rsp], rsi  # park borrowed right across the set_new call
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result for the whole walk
    mov r13, [r12 + 40]  # r13 keeps left table base
    mov r14, [r12 + 32]  # r14 keeps left mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_diff_test  # enter the scan
set_diff_loop:  # keep the active entry under the cursor when right lacks it
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_diff_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_diff_next  # dummy: skip
    mov rsi, [rax]  # rsi = stored hash for the lookup
    mov rdi, [rsp]  # arg1 = borrowed right set for the lookup
    mov rdx, rcx  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit in right?
    jnz set_diff_next  # present in right: drop it
    mov rax, r15  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    lea rax, [r13 + rax]  # rax = entry address again (r13 survived: callee-saved)
    mov rsi, [rax]  # rsi = stored hash for the insert
    mov rdx, [rax + 8]  # rdx = stored key (borrowed for the insert)
    mov rdi, rbx  # arg1 = result set for the insert
    call set_add_entry  # insert; left-only keys are all new here
set_diff_next:  # advance the cursor
    inc r15  # next slot
set_diff_test:  # loop while cursor <= left mask
    cmp r15, r14  # compare cursor against left mask
    jbe set_diff_loop  # test the next slot
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 8  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

# ---- set_union / set_intersect / set_symdiff: fresh set combinators --------
# set_union (``|``) copies left then updates with right, like CPython's
# set_or; set_intersect (``&``) iterates the smaller set (ties go right)
# and keeps hits; set_symdiff (``^``) copies right via update then toggles
# left. All reuse the existing probe/insert/discard/update paths: no new
# table machinery, just new combinations.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_union  # export for generated BinOp code
.type set_union, @function  # mark symbol as a function
set_union:  # rdi/rsi = borrowed left/right sets -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # scratch: [rsp] = right set (survives the new below)
    mov r12, rdi  # r12 keeps borrowed left (survives: set_new saves r12)
    mov [rsp], rsi  # park borrowed right across the set_new call
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = left tag at offset 8
    cmp rax, rcx  # compare left tag against set
    jne abort_type  # left non-set is a TypeError, like CPython
    mov rax, [rsp]  # rax = right set pointer
    mov rax, [rax + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set (rcx still holds set tag)
    jne abort_type  # right non-set is a TypeError, like CPython
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result (the copy-then-update target)
    mov rdi, rbx  # arg1 = result (dst for the copy)
    mov rsi, r12  # arg2 = left (src for the copy)
    call set_update  # copy left into result (merge fast paths)
    mov rdi, rbx  # arg1 = result (dst for the update)
    mov rsi, [rsp]  # arg2 = right (src for the update)
    call set_update  # add right's elements (pre-size plus fast paths)
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 8  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_intersect  # export for generated BinOp code
.type set_intersect, @function  # mark symbol as a function
set_intersect:  # rdi/rsi = borrowed left/right sets -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = right, [rsp+8] = large (probe target), [rsp+16] free
    mov r12, rdi  # r12 keeps borrowed left
    mov [rsp], rsi  # park borrowed right across the set_new call
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = left tag at offset 8
    cmp rax, rcx  # compare left tag against set
    jne abort_type  # left non-set is a TypeError, like CPython
    mov rax, [rsp]  # rax = right set pointer
    mov rax, [rax + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # right non-set is a TypeError, like CPython
    mov rax, [rsp]  # rax = right set pointer
    cmp rax, r12  # same object both sides?
    je set_isect_selfcopy  # s & s is a copy, like CPython (avoids rebuild order drift)
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result for the whole walk
    mov rax, [r12 + 16]  # rax = left used count
    mov rcx, [rsp]  # rcx = right set pointer
    mov rcx, [rcx + 16]  # rcx = right used count
    cmp rcx, rax  # right_used > left_used?
    ja set_isect_leftsmall  # larger right: iterate left (smaller), probe right
    mov rax, [rsp]  # rax = right set pointer (smaller-or-equal: iterate right)
    mov [rsp + 8], r12  # park large = left (probe target)
    mov r13, [rax + 40]  # r13 keeps small (right) table base
    mov r14, [rax + 32]  # r14 keeps small (right) mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_isect_test  # enter the scan (large in [rsp+8] below)
set_isect_leftsmall:  # left smaller: iterate left, probe right
    mov rax, [rsp]  # rax = right set pointer (large)
    mov [rsp + 8], rax  # park large = right (probe target)
    mov r13, [r12 + 40]  # r13 keeps small (left) table base
    mov r14, [r12 + 32]  # r14 keeps small (left) mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_isect_test  # enter the scan
set_isect_loop:  # keep the active small entry when the large hits it
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_isect_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_isect_next  # dummy: skip
    mov rsi, [rax]  # rsi = stored hash for the lookup
    mov rdi, [rsp + 8]  # arg1 = borrowed large set for the lookup
    mov rdx, rcx  # arg3 = borrowed key for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit in large?
    jz set_isect_next  # missing in large: drop it
    mov rax, r15  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    lea rax, [r13 + rax]  # rax = entry address again (r13 survived: callee-saved)
    mov rsi, [rax]  # rsi = stored hash for the insert
    mov rdx, [rax + 8]  # rdx = stored key (borrowed for the insert)
    mov rdi, rbx  # arg1 = result set for the insert
    call set_add_entry  # insert; small-side hits are all new here
set_isect_next:  # advance the cursor
    inc r15  # next slot
set_isect_test:  # loop while cursor <= small mask
    cmp r15, r14  # compare cursor against small mask
    jbe set_isect_loop  # test the next slot
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax
set_isect_selfcopy:  # same object both sides: copy via update (matches set_copy)
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result
    mov rdi, rbx  # arg1 = result (dst for the copy)
    mov rsi, r12  # arg2 = self (src for the copy, == right too)
    call set_update  # copy via merge fast paths (memcpy/clean)
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_symdiff  # export for generated BinOp code
.type set_symdiff, @function  # mark symbol as a function
set_symdiff:  # rdi/rsi = borrowed left/right sets -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # scratch: [rsp] = right set (survives the new below)
    mov r12, rdi  # r12 keeps borrowed left
    mov [rsp], rsi  # park borrowed right across the set_new call
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = left tag at offset 8
    cmp rax, rcx  # compare left tag against set
    jne abort_type  # left non-set is a TypeError, like CPython
    mov rax, [rsp]  # rax = right set pointer
    mov rax, [rax + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against set
    jne abort_type  # right non-set is a TypeError, like CPython
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result (update-then-toggle target)
    mov rdi, rbx  # arg1 = result (dst for the update)
    mov rsi, [rsp]  # arg2 = right (src for the update: copy right via merge)
    call set_update  # result = copy of right (fast paths preserve layout)
    mov r13, [r12 + 40]  # r13 keeps left table base (toggle source)
    mov r14, [r12 + 32]  # r14 keeps left mask for the walk end
    mov qword ptr [rsp], 0  # cursor = 0 (reuse the right slot: right copy done)
    jmp set_sym_test  # enter the toggle scan
set_sym_loop:  # toggle the active left entry: discard if present, else add
    mov rax, [rsp]  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = left entry address
    mov rcx, [rax + 8]  # rcx = left key (borrowed)
    test rcx, rcx  # virgin?
    jz set_sym_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_sym_next  # dummy: skip
    mov rsi, [rax]  # rsi = left hash for the lookup
    mov rdi, rbx  # arg1 = result set for the lookup
    mov rdx, rcx  # arg3 = borrowed left key for the lookup
    call set_lookup  # rax = entry address or NULL (read-only probe)
    test rax, rax  # present in result?
    jz set_sym_add  # missing: add it below
    mov rdi, rbx  # arg1 = result set for the discard
    mov rax, [rsp]  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the left entry again
    lea rax, [r13 + rax]  # rax = left entry address again (r13 survived)
    mov rsi, [rax + 8]  # arg2 = borrowed left key for the discard
    call set_discard  # remove it (KeyError impossible: lookup just hit)
    jmp set_sym_next  # toggled off: advance
set_sym_add:  # absent: add the left entry to the result
    mov rax, [rsp]  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the left entry again
    lea rax, [r13 + rax]  # rax = left entry address again (r13 survived)
    mov rsi, [rax]  # rsi = left hash for the insert
    mov rdx, [rax + 8]  # rdx = left key (borrowed for the insert)
    mov rdi, rbx  # arg1 = result set for the insert
    call set_add_entry  # insert (may reuse the dummy just freed above)
set_sym_next:  # advance the cursor
    inc qword ptr [rsp]  # next slot
set_sym_test:  # loop while cursor <= left mask
    mov rax, [rsp]  # rax = cursor
    cmp rax, r14  # compare cursor against left mask
    jbe set_sym_loop  # toggle the next entry
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 8  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

# ---- set_update: dict-or-set update dispatcher target ---------------------
# set_update takes a borrowed dst set plus a borrowed src (set or any
# iterable) and adds every element, like CPython's set.update. Set
# sources use the merge fast paths (big pre-size, memcpy when empty and
# same-sized with no dummies, insert_clean when empty, add_entry
# otherwise, all in src table order); generic sources use the
# list_extend-style iteration (obj_len snapshot plus per-kind positional
# fetch). Unhashable elements abort TypeError inside obj_hash; a
# non-iterable argument aborts TypeError inside obj_len; a non-set
# receiver aborts TypeError up front.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_update  # export for generated method code
.type set_update, @function  # mark symbol as a function
set_update:  # rdi = borrowed set, rsi = borrowed iterable -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = element temp, [rsp+8]/[rsp+16] for set-path state
    mov rbx, rdi  # rbx keeps borrowed dst set
    mov r12, rsi  # r12 keeps borrowed src
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against set
    jne abort_type  # updating a non-set is a TypeError, like CPython
    mov rax, [r12 + 8]  # rax = src tag at offset 8
    cmp rax, rcx  # compare src tag against set
    je set_update_setsrc  # set sources take the merge fast paths below
    mov rdi, r12  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    xor r15d, r15d  # r15d zeroes element index i
    jmp set_update_test  # enter the loop
set_update_loop:  # add element i of the iterable
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned int index box
    mov r14, rax  # r14 keeps owned index across the getter call
    mov rax, [r12 + 8]  # rax = iterable tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je set_update_dict  # dicts yield keys by position
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set (defensive: set path left early)
    je set_update_set  # sets yield table-order elements (unreachable here)
    mov rdi, r12  # arg1 = borrowed iterable
    mov rsi, r14  # arg2 = borrowed index
    call obj_getitem  # rax = new owned element (lists/tuples/strs/ranges)
    jmp set_update_have  # join the shared insert
set_update_dict:  # dict path: positional key access
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp set_update_have  # join the shared insert
set_update_set:  # set path: positional table-order access (generic fallback)
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
set_update_have:  # rax = owned element, r14 = owned index
    mov [rsp], rax  # park owned element (calls below clobber rax)
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    mov rdi, [rsp]  # arg = borrowed element for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov rsi, rax  # arg2 = hash for the insert
    mov rdi, rbx  # arg1 = borrowed dst set for the insert
    mov rdx, [rsp]  # arg3 = borrowed element (insert takes its own incref)
    call set_add_entry  # insert; present keys return quietly
    mov rdi, [rsp]  # arg = owned element, to release
    call aython_decref  # release ours (the set keeps its own incref)
    inc r15  # advance index
set_update_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl set_update_loop  # add the next element
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)
set_update_setsrc:  # src is a set: merge fast paths in src table order
    mov rax, [r12 + 8]  # rax reloads src tag (defensive: we branched on it)
    lea rcx, [rip + type_set]  # set tag (rcx clobbered by nothing yet)
    cmp rax, rcx  # re-check src tag (paranoia: same branch condition)
    jne abort_type  # unreachable: set path only
    mov rax, [r12 + 16]  # rax = src used count
    test rax, rax  # empty source?
    jz set_update_setsrc_done  # nothing to do (matches CPython's early-out)
    mov rcx, [rbx + 24]  # rcx = dst fill
    add rcx, rax  # rcx = fill + src_used (wraps mod 2^64, like C size_t)
    imul rcx, rcx, 5  # rcx = (fill + src_used) * 5 (wraps, like C)
    mov rdx, [rbx + 32]  # rdx = dst mask (stable: no calls yet)
    imul rdx, rdx, 3  # rdx = mask * 3 (wraps, like C)
    cmp rcx, rdx  # big pre-size check, like CPython's merge
    jb set_update_setsrc_nogrow  # room left: skip the pre-size
    mov rax, [rbx + 16]  # rax = dst used
    mov rsi, [r12 + 16]  # rsi = src used
    add rax, rsi  # rax = used + src_used (wraps, like C)
    shl rax, 1  # rax = minused = (used + src_used) * 2
    jo abort_overflow  # absurd sizes overflow instead of wrapping
    mov rsi, rax  # arg2 = minused for the resize
    mov rdi, rbx  # arg1 = borrowed dst to regrow
    call set_table_resize  # double capacity, rehash in place
set_update_setsrc_nogrow:  # capacity settled: pick the copy strategy
    cmp qword ptr [rbx + 24], 0  # dst fill == 0?
    jne set_update_setsrc_addloop  # non-empty dst: normal insertions below
    mov rax, [rbx + 32]  # rax = dst mask (fresh after any resize)
    cmp rax, [r12 + 32]  # same mask as src?
    jne set_update_setsrc_clean  # different size: insert_clean path below
    mov rax, [r12 + 24]  # rax = src fill
    cmp rax, [r12 + 16]  # src fill == src used (no dummies)?
    jne set_update_setsrc_clean  # dummies present: insert_clean purges them
    mov r13, [r12 + 40]  # r13 keeps src table base
    mov r14, [rbx + 40]  # r14 keeps dst table base (virgin, same size)
    mov rax, [r12 + 32]  # rax = mask for the copy loop
    mov [rsp + 8], rax  # park mask (cursor lives in [rsp+16] below)
    mov qword ptr [rsp + 16], 0  # cursor = 0 (memory: survives incref calls)
    jmp set_update_setsrc_copytest  # enter the memcpy loop
set_update_setsrc_copyloop:  # copy the active src entry position-for-position
    mov rax, [rsp + 16]  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = src entry address
    mov rcx, [rax + 8]  # rcx = src key (borrowed, never a dummy here)
    test rcx, rcx  # virgin?
    jz set_update_setsrc_copynext  # NULL key: dst slot already virgin, skip
    mov rdx, [rax]  # rdx = src hash for the copy
    mov rax, [rsp + 16]  # rax = cursor for the dst offset math
    shl rax, 4  # rax = byte offset of the dst entry
    lea rax, [r14 + rax]  # rax = dst entry address
    mov [rax], rdx  # hash travels with its entry
    mov [rax + 8], rcx  # key pointer stored (ownership taken below)
    mov rdi, rcx  # arg = key for ownership
    call aython_incref  # dst owns one reference to the key
set_update_setsrc_copynext:  # advance the cursor
    inc qword ptr [rsp + 16]  # next slot
set_update_setsrc_copytest:  # loop while cursor <= mask
    mov rax, [rsp + 16]  # rax = cursor
    cmp rax, [rsp + 8]  # compare cursor against mask
    jbe set_update_setsrc_copyloop  # copy the next slot
    mov rax, [r12 + 16]  # rax = src used (every entry copied over)
    mov [rbx + 16], rax  # dst used = src used
    mov [rbx + 24], rax  # dst fill = src used (no dummies survived)
    jmp set_update_setsrc_done  # copy complete: join the exit
set_update_setsrc_clean:  # dst empty: insert_clean path (purges dummies)
    mov rax, [r12 + 16]  # rax = src used (only actives move over)
    mov [rbx + 16], rax  # dst used = src used
    mov [rbx + 24], rax  # dst fill = src used (no dummies survive)
    mov r13, [r12 + 40]  # r13 keeps src table base
    mov r14, [rbx + 40]  # r14 keeps dst table base (fresh after any resize)
    mov r15, [rbx + 32]  # r15 keeps dst mask for the clean inserts
    mov rax, [r12 + 32]  # rax = src mask for the walk end
    mov [rsp + 8], rax  # park src mask
    mov qword ptr [rsp + 16], 0  # cursor = 0
    jmp set_update_setsrc_cleantest  # enter the walk
set_update_setsrc_cleanloop:  # move the active src entry via the no-check probe
    mov rax, [rsp + 16]  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the src entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = src entry address
    mov rcx, [rax + 8]  # rcx = src key (borrowed)
    test rcx, rcx  # virgin?
    jz set_update_setsrc_cleannext  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_update_setsrc_cleannext  # dummy: stays behind (fill already purged)
    mov rdx, [rax]  # rdx = src hash for the clean insert
    mov rsi, r15  # arg2 = dst mask for the clean insert
    mov rdi, r14  # arg1 = dst table base for the clean insert
    mov rcx, rcx  # rcx = src key (borrowed for the clean store below)
    call set_insert_clean  # store; known absent in the virgin table (leaf: no calls inside)
    mov rax, [rsp + 16]  # rax = cursor (insert_clean clobbered caller-saved regs)
    shl rax, 4  # rax = byte offset of the src entry again
    lea rax, [r13 + rax]  # rax = src entry address again (r13 survived: callee-saved)
    mov rdi, [rax + 8]  # arg = key for ownership (reloaded: calls clobbered rcx)
    call aython_incref  # dst owns one reference (store already published the pointer)
set_update_setsrc_cleannext:  # advance the cursor
    inc qword ptr [rsp + 16]  # next slot
set_update_setsrc_cleantest:  # loop while cursor <= src mask
    mov rax, [rsp + 16]  # rax = cursor
    cmp rax, [rsp + 8]  # compare cursor against src mask
    jbe set_update_setsrc_cleanloop  # move the next entry
    jmp set_update_setsrc_done  # clean copy complete: join the exit
set_update_setsrc_addloop:  # dst non-empty: normal insertions in src table order
    mov r13, [r12 + 40]  # r13 keeps src table base
    mov rax, [r12 + 32]  # rax = src mask for the walk end
    mov [rsp + 8], rax  # park src mask
    mov qword ptr [rsp + 16], 0  # cursor = 0
    jmp set_update_setsrc_addtest  # enter the walk
set_update_setsrc_addloop2:  # add the active src entry under the cursor
    mov rax, [rsp + 16]  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = src entry address
    mov rcx, [rax + 8]  # rcx = src key (borrowed)
    test rcx, rcx  # virgin?
    jz set_update_setsrc_addnext  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_update_setsrc_addnext  # dummy: skip
    mov rsi, [rax]  # rsi = src hash for the insert
    mov rdx, [rax + 8]  # rdx = src key (borrowed for the insert)
    mov rdi, rbx  # arg1 = dst set for the insert
    call set_add_entry  # insert; dupes return quietly
set_update_setsrc_addnext:  # advance the cursor
    inc qword ptr [rsp + 16]  # next slot
set_update_setsrc_addtest:  # loop while cursor <= src mask
    mov rax, [rsp + 16]  # rax = cursor
    cmp rax, [rsp + 8]  # compare cursor against src mask
    jbe set_update_setsrc_addloop2  # add the next entry
set_update_setsrc_done:  # merge complete
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_union_iter  # export for generated method code
.type set_union_iter, @function  # mark symbol as a function
set_union_iter:  # rdi = borrowed set, rsi = borrowed iterable -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # scratch: [rsp] = iterable (survives the new/copy below)
    mov r12, rdi  # r12 keeps borrowed self set
    mov [rsp], rsi  # park borrowed iterable across the set_new call
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # union on a non-set is a TypeError, like CPython
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result (copy-then-update target)
    mov rdi, rbx  # arg1 = result (dst for the copy)
    mov rsi, r12  # arg2 = self (src for the copy)
    call set_update  # copy self into result (merge fast paths)
    mov rdi, rbx  # arg1 = result (dst for the update)
    mov rsi, [rsp]  # arg2 = iterable (src for the update, any kind)
    call set_update  # add iterable's elements (set fast paths or generic loop)
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 8  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

.p2align 4  # align code to 16 bytes for fast fetch
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_intersection_iter  # export for generated method code
.type set_intersection_iter, @function  # mark symbol as a function
set_intersection_iter:  # rdi = borrowed set, rsi = borrowed iterable -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 40  # scratch: [rsp] = self, [rsp+8] = other, [rsp+16] = bool/element, [rsp+24] = count, [rsp+32] free
    mov r12, rdi  # r12 keeps borrowed self set
    mov r13, rsi  # r13 keeps borrowed other (any iterable)
    mov [rsp], r12  # park self (stable across new/len)
    mov [rsp + 8], r13  # park other (stable across new/len)
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # intersection on a non-set is a TypeError, like CPython
    cmp r12, r13  # same object both sides?
    je set_intersection_iter_selfcopy  # s.intersection(s) is a copy, like CPython
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result
    mov rdi, [rsp + 8]  # arg = other (helper borrows it)
    call obj_len  # rax = new owned other length (aborts TypeError when unsized)
    mov rcx, [rax + 16]  # rcx = other count
    mov [rsp + 24], rcx  # park other count
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; count lives on stack now
    mov rax, [r12 + 16]  # rax = self used count
    mov rcx, [rsp + 24]  # rcx = other count
    cmp rcx, rax  # other_count > self_used?
    ja set_intersection_iter_selfsmall  # self smaller: iterate self, probe other
    jmp set_intersection_iter_othersmall  # other smaller-or-equal: iterate other, probe self
set_intersection_iter_selfcopy:  # same object: copy via update (matches set_copy)
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result
    mov rdi, rbx  # arg1 = result (dst for the copy)
    mov rsi, r12  # arg2 = self (src for the copy)
    call set_update  # copy via merge fast paths
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 40  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax
set_intersection_iter_selfsmall:  # iterate self table, probe other via contains
    mov r14, [r12 + 40]  # r14 keeps self table base
    mov r15, [r12 + 32]  # r15 keeps self mask (callee-saved, stable)
    mov qword ptr [rsp + 16], 0  # cursor = 0 (bool temp reused below? use [rsp+32]? keep simple: cursor in [rsp+16], bool in [rsp+32])
    mov qword ptr [rsp + 32], 0  # cursor = 0 (use [rsp+32] for cursor, [rsp+16] for bool)
    jmp set_intersection_iter_selftest  # enter the scan
set_intersection_iter_selfloop:  # keep self entry when other contains it
    mov rax, [rsp + 32]  # rax = cursor
    shl rax, 4  # byte offset
    lea rax, [r14 + rax]  # entry address
    mov rcx, [rax + 8]  # key (borrowed)
    test rcx, rcx  # virgin?
    jz set_intersection_iter_selfnext  # skip
    lea rdx, [rip + set_dummy]  # dummy?
    cmp rcx, rdx  # tombstone?
    je set_intersection_iter_selfnext  # skip
    mov rdi, rcx  # needle = self key
    mov rsi, [rsp + 8]  # container = other
    call obj_contains  # owned bool
    mov [rsp + 16], rax  # park bool
    mov rdi, rax  # release bool
    call aython_decref  # no-op on immortals
    mov rax, [rsp + 16]  # reload bool
    lea rcx, [rip + aython_true]  # True?
    cmp rax, rcx  # contained?
    jne set_intersection_iter_selfnext  # miss: drop
    mov rax, [rsp + 32]  # cursor (calls clobbered)
    shl rax, 4  # offset
    lea rax, [r14 + rax]  # entry (r14 survived)
    mov rsi, [rax]  # hash? No: obj_contains path needs rehash via obj_hash below (generic other may be non-set; cached hash only valid for set probe, but obj_contains rehashes anyway). Use obj_hash for uniformity.
    jmp set_intersection_iter_selfadd  # add via hash below
set_intersection_iter_selfadd:  # add self entry via hash (reload key first)
    mov rax, [rsp + 32]  # cursor
    shl rax, 4  # offset
    lea rax, [r14 + rax]  # entry
    mov rcx, [rax + 8]  # key (borrowed)
    mov rdi, rcx  # hash it
    call obj_hash  # hash (aborts if unhashable; self keys always hashable)
    mov rsi, rax  # hash
    mov rdi, rbx  # result
    mov rax, [rsp + 32]  # cursor
    shl rax, 4  # offset
    lea rax, [r14 + rax]  # entry
    mov rdx, [rax + 8]  # key
    call set_add_entry  # add
set_intersection_iter_selfnext:  # advance
    inc qword ptr [rsp + 32]  # next
set_intersection_iter_selftest:  # loop while cursor <= mask
    mov rax, [rsp + 32]  # cursor
    cmp rax, r15  # vs mask
    jbe set_intersection_iter_selfloop  # next
    jmp set_intersection_iter_done  # done
set_intersection_iter_othersmall:  # iterate other generically, probe self
    mov r12, [rsp + 8]  # r12 = other (generic iterable)
    mov rax, [rsp + 24]  # rax = other count
    mov r13, rax  # r13 = count (callee-saved)
    xor r15d, r15d  # r15 = index cursor
    jmp set_intersection_iter_othertest  # enter loop
set_intersection_iter_otherloop:  # test other[i] in self, add on hit
    mov rdi, r15  # raw index
    call int_new  # index box
    mov r14, rax  # r14 = index (callee-saved)
    mov rax, [r12 + 8]  # other tag
    lea rcx, [rip + type_dict]  # dict?
    cmp rax, rcx  # dict?
    je set_intersection_iter_otherdict  # keys
    lea rcx, [rip + type_set]  # set?
    cmp rax, rcx  # set?
    je set_intersection_iter_otherset  # table order
    mov rdi, r12  # other
    mov rsi, r14  # index
    call obj_getitem  # element (lists/tuples/strs/ranges)
    jmp set_intersection_iter_otherhave  # test it
set_intersection_iter_otherdict:  # dict keys
    mov rdi, r12  # other
    mov rsi, r14  # index
    call dict_key_at  # key
    jmp set_intersection_iter_otherhave  # test it
set_intersection_iter_otherset:  # set elements
    mov rdi, r12  # other
    mov rsi, r14  # index
    call set_at  # element
set_intersection_iter_otherhave:  # rax = owned element, r14 = index
    mov [rsp + 16], rax  # park element
    mov rdi, r14  # release index
    call aython_decref  # free index
    mov rdi, [rsp + 16]  # needle = element
    mov rsi, [rsp]  # container = self
    call obj_contains  # owned bool (aborts if element unhashable and self is set? contains hashes; correct TypeError)
    mov [rsp + 32], rax  # park bool (reuse cursor slot: cursor in r15 now, safe)
    mov rdi, rax  # release bool
    call aython_decref  # no-op
    mov rax, [rsp + 32]  # reload bool
    lea rcx, [rip + aython_true]  # True?
    cmp rax, rcx  # hit?
    jne set_intersection_iter_otherdrop  # miss: release element, continue
    mov rdi, [rsp + 16]  # hash the element
    call obj_hash  # hash (already hashed in contains, but recompute: same value)
    mov rsi, rax  # hash
    mov rdi, rbx  # result
    mov rdx, [rsp + 16]  # element
    call set_add_entry  # add (dupes from other quiet: e.g. list with dupes)
set_intersection_iter_otherdrop:  # release element, advance
    mov rdi, [rsp + 16]  # element
    call aython_decref  # free ours (result keeps its own on hit)
    inc r15  # next index
set_intersection_iter_othertest:  # loop while index < count
    cmp r15, r13  # index vs count
    jl set_intersection_iter_otherloop  # next
set_intersection_iter_done:  # build complete
    mov rax, rbx  # owned result
    add rsp, 40  # drop scratch
    pop r15  # restore
    pop r14  # restore
    pop r13  # restore
    pop r12  # restore
    pop rbx  # restore
    pop rbp  # restore
    ret  # return
.globl set_difference_iter  # export for generated method code
.type set_difference_iter, @function  # mark symbol as a function
set_difference_iter:  # rdi = borrowed set, rsi = borrowed iterable -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = iterable, [rsp+8] = bool temp
    mov r12, rdi  # r12 keeps borrowed self set
    mov [rsp], rsi  # park borrowed iterable across the set_new call
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # difference on a non-set is a TypeError, like CPython
    call set_new  # rax = new owned empty result set
    mov rbx, rax  # rbx keeps owned result for the whole walk
    mov r13, [r12 + 40]  # r13 keeps self table base
    mov r14, [r12 + 32]  # r14 keeps self mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_diff_iter_test  # enter the scan
set_diff_iter_loop:  # keep the active self entry when the iterable lacks it
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_diff_iter_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_diff_iter_next  # dummy: skip
    mov rdi, rcx  # arg1 = borrowed self key (needle for the test)
    mov rsi, [rsp]  # arg2 = borrowed iterable (container for the test)
    call obj_contains  # rax = new owned immortal bool
    mov [rsp + 8], rax  # park the bool across the decref call
    mov rdi, rax  # arg = owned bool, to release
    call aython_decref  # release it (no-op on immortals, kept uniform)
    mov rax, [rsp + 8]  # rax reloads the bool (untouched: immortal)
    lea rcx, [rip + aython_true]  # rcx = immortal True address
    cmp rax, rcx  # did the iterable contain this key?
    je set_diff_iter_next  # present: drop it
    mov rax, r15  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    lea rax, [r13 + rax]  # rax = entry address again (r13 survived: callee-saved)
    mov rsi, [rax]  # rsi = stored hash for the insert
    mov rdx, [rax + 8]  # rdx = stored key (borrowed for the insert)
    mov rdi, rbx  # arg1 = result set for the insert
    call set_add_entry  # insert; self-only here so always fresh
set_diff_iter_next:  # advance the cursor
    inc r15  # next slot
set_diff_iter_test:  # loop while cursor <= self mask
    cmp r15, r14  # compare cursor against self mask
    jbe set_diff_iter_loop  # test the next slot
    mov rax, rbx  # rax = owned result set for the caller
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

.p2align 4  # align code to 16 bytes for fast fetch
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_symdiff_iter  # export for generated method code
.type set_symdiff_iter, @function  # mark symbol as a function
set_symdiff_iter:  # rdi = borrowed set, rsi = borrowed iterable -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 40  # scratch: [rsp] = self, [rsp+8] = other, [rsp+16] = cursor, [rsp+24] free, [rsp+32] free
    mov r12, rdi  # r12 keeps borrowed self set
    mov rax, rsi  # rax = borrowed other pointer
    mov [rsp], r12  # park self
    mov [rsp + 8], rax  # park other
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # self tag
    cmp rax, rcx  # set?
    jne abort_type  # symdiff on non-set is TypeError
    call set_new  # empty result
    mov rbx, rax  # rbx = result
    mov rdi, rbx  # dst = result
    mov rsi, [rsp + 8]  # src = other (any iterable)
    call set_update  # result = copy of other (fast paths or generic)
    mov r13, [r12 + 40]  # r13 = self table base (toggle source)
    mov r14, [r12 + 32]  # r14 = self mask
    mov qword ptr [rsp + 16], 0  # cursor = 0
    jmp set_symdiff_iter_test  # enter toggle scan
set_symdiff_iter_loop:  # toggle self entry: discard if present else add
    mov rax, [rsp + 16]  # cursor
    shl rax, 4  # offset
    lea rax, [r13 + rax]  # left entry
    mov rcx, [rax + 8]  # key (borrowed)
    test rcx, rcx  # virgin?
    jz set_symdiff_iter_next  # skip
    lea rdx, [rip + set_dummy]  # dummy?
    cmp rcx, rdx  # tombstone?
    je set_symdiff_iter_next  # skip
    mov rsi, [rax]  # hash for lookup
    mov rdi, rbx  # result for lookup
    mov rdx, rcx  # key
    call set_lookup  # probe result
    test rax, rax  # present?
    jz set_symdiff_iter_add  # missing: add below
    mov rdi, rbx  # result for discard
    mov rax, [rsp + 16]  # cursor (clobbered)
    shl rax, 4  # offset
    lea rax, [r13 + rax]  # entry (r13 survived)
    mov rsi, [rax + 8]  # key for discard
    call set_discard  # remove (must hit: lookup just hit)
    jmp set_symdiff_iter_next  # toggled off
set_symdiff_iter_add:  # absent: add self entry
    mov rax, [rsp + 16]  # cursor
    shl rax, 4  # offset
    lea rax, [r13 + rax]  # entry
    mov rsi, [rax]  # hash
    mov rdx, [rax + 8]  # key
    mov rdi, rbx  # result
    call set_add_entry  # add (may reuse dummy)
set_symdiff_iter_next:  # advance
    inc qword ptr [rsp + 16]  # next
set_symdiff_iter_test:  # loop while cursor <= mask
    mov rax, [rsp + 16]  # cursor
    cmp rax, r14  # vs mask
    jbe set_symdiff_iter_loop  # next
    mov rax, rbx  # owned result
    add rsp, 40  # drop scratch
    pop r15  # restore
    pop r14  # restore
    pop r13  # restore
    pop r12  # restore
    pop rbx  # restore
    pop rbp  # restore
    ret  # return
.globl set_issubset_iter  # export for generated method code
.type set_issubset_iter, @function  # mark symbol as a function
set_issubset_iter:  # rdi = borrowed set, rsi = borrowed iterable -> owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = iterable, [rsp+8] = bool temp
    mov r12, rdi  # r12 keeps borrowed self set
    mov [rsp], rsi  # park borrowed iterable (stable across the walk)
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # issubset on a non-set is a TypeError, like CPython
    mov r13, [r12 + 40]  # r13 keeps self table base
    mov r14, [r12 + 32]  # r14 keeps self mask
    xor r15d, r15d  # r15d zeroes the table cursor
    jmp set_issubset_iter_test  # enter the scan
set_issubset_iter_loop:  # every active self entry must be in the iterable
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_issubset_iter_next  # NULL key: skip
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_issubset_iter_next  # dummy: skip
    mov rdi, rcx  # arg1 = borrowed self key (needle for the test)
    mov rsi, [rsp]  # arg2 = borrowed iterable (container for the test)
    call obj_contains  # rax = new owned immortal bool (aborts TypeError on bad container)
    mov [rsp + 8], rax  # park the bool across the decref call
    mov rdi, rax  # arg = owned bool, to release
    call aython_decref  # release it (no-op on immortals, kept uniform)
    mov rax, [rsp + 8]  # rax reloads the bool (untouched: immortal)
    lea rcx, [rip + aython_true]  # rcx = immortal True address
    cmp rax, rcx  # is this self key in the iterable?
    jne set_issubset_iter_false  # missing: the answer is False
set_issubset_iter_next:  # advance the cursor
    inc r15  # next slot
set_issubset_iter_test:  # loop while cursor <= self mask
    cmp r15, r14  # compare cursor against self mask
    jbe set_issubset_iter_loop  # test the next slot
    lea rdi, [rip + aython_true]  # every entry hit: the answer is True
    call aython_incref  # own the immortal True for the caller
    jmp set_issubset_iter_ret  # join the exit
set_issubset_iter_false:  # one entry missed: the answer is False
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own the immortal False for the caller
set_issubset_iter_ret:  # rax holds the owned immortal bool result
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_issuperset_iter  # export for generated method code
.type set_issuperset_iter, @function  # mark symbol as a function
set_issuperset_iter:  # rdi = borrowed set, rsi = borrowed iterable -> owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = self, [rsp+8] = element, [rsp+16] = bool
    mov rbx, rdi  # rbx keeps borrowed self set
    mov [rsp], rbx  # park self (stable across the len and loop)
    mov r12, rsi  # r12 keeps borrowed iterable
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # issuperset on a non-set is a TypeError, like CPython
    mov rdi, r12  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    xor r15d, r15d  # r15d zeroes element index i
    jmp set_issuperset_iter_test  # enter the loop
set_issuperset_iter_loop:  # every iterable element must be in self
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned int index box
    mov r14, rax  # r14 keeps owned index across the getter call
    mov rax, [r12 + 8]  # rax = iterable tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je set_issuperset_iter_dict  # dicts yield keys by position
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je set_issuperset_iter_set  # sets yield table-order elements
    mov rdi, r12  # arg1 = borrowed iterable
    mov rsi, r14  # arg2 = borrowed index
    call obj_getitem  # rax = new owned element (lists/tuples/strs/ranges)
    jmp set_issuperset_iter_have  # join the shared test
set_issuperset_iter_dict:  # dict path: positional key access
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp set_issuperset_iter_have  # join the shared test
set_issuperset_iter_set:  # set path: positional table-order access
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
set_issuperset_iter_have:  # rax = owned element, r14 = owned index
    mov [rsp + 8], rax  # park owned element (self stays in [rsp])
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    mov rdi, [rsp + 8]  # arg1 = borrowed element (needle for the test)
    mov rsi, [rsp]  # arg2 = borrowed self set (container for the test)
    call obj_contains  # rax = new owned immortal bool (aborts TypeError if unhashable)
    mov [rsp + 16], rax  # park the bool across the decref call
    mov rdi, rax  # arg = owned bool, to release
    call aython_decref  # release it (no-op on immortals, kept uniform)
    mov rax, [rsp + 16]  # rax reloads the bool (untouched: immortal)
    lea rcx, [rip + aython_true]  # rcx = immortal True address
    cmp rax, rcx  # is this iterable element in self?
    jne set_issuperset_iter_false  # missing: the answer is False (element still parked)
    mov rdi, [rsp + 8]  # arg = owned element, to release (hit path)
    call aython_decref  # release it and continue
    inc r15  # advance index
    jmp set_issuperset_iter_testb  # test the next element
set_issuperset_iter_false:  # one element missed: the answer is False
    mov rdi, [rsp + 8]  # arg = owned element, to release (miss path)
    call aython_decref  # release it before answering
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own the immortal False for the caller
    jmp set_issuperset_iter_ret  # join the exit
set_issuperset_iter_test:  # loop while i < snapshot count (first entry)
    cmp r15, r13  # compare index against count
    jl set_issuperset_iter_loop  # test the next element
    lea rdi, [rip + aython_true]  # every element hit: the answer is True
    call aython_incref  # own the immortal True for the caller
    jmp set_issuperset_iter_ret  # join the exit
set_issuperset_iter_testb:  # loop while i < snapshot count (later entries)
    cmp r15, r13  # compare index against count
    jl set_issuperset_iter_loop  # test the next element
    lea rdi, [rip + aython_true]  # every element hit: the answer is True
    call aython_incref  # own the immortal True for the caller
set_issuperset_iter_ret:  # rax holds the owned immortal bool result
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

# ---- set finish: clear/copy/isdisjoint/in-place updates -----------------------
# set_clear empties the receiver in place (table kept, all slots virgin,
# used/fill/finger zeroed), like CPython's set.clear. set_copy builds a
# fresh owned set via set_new plus the set_update merge paths, so the
# copy preserves src table order exactly. set_isdisjoint_iter answers
# with an owned bool, iterating the other iterable (any sized kind) and
# probing self: a hit means not disjoint. The three in-place updates
# return nothing: difference_update discards every other element
# in place (slots preserved, like CPython); intersection_update rebuilds
# via the shared intersection builder then swaps tables (fresh-table
# order, like CPython); symmetric_difference_update toggles every other
# element in place. A
# self-argument clears for difference/symmetric-difference (s ^ s is
# empty) and is a no-op for intersection (every entry hits). Unhashable
# elements abort TypeError inside obj_hash/set_discard; non-set receivers
# abort TypeError up front; non-iterable others abort TypeError inside
# obj_len, like CPython.
.p2align 4  # align code to 16 bytes for fast fetch
.globl set_clear  # export for generated method code
.type set_clear, @function  # mark symbol as a function
set_clear:  # rdi = borrowed set -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    mov rbx, rdi  # rbx keeps borrowed dst set
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against set
    jne abort_type  # clearing a non-set is a TypeError, like CPython
    mov r12, [rbx + 40]  # r12 keeps table base
    mov r13, [rbx + 32]  # r13 keeps mask
    xor r14d, r14d  # r14d zeroes the table cursor
    jmp set_clear_test  # enter the scan
set_clear_loop:  # release the active entry under the cursor, then virginize
    mov rax, r14  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r12 + rax]  # rax = entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_clear_next  # NULL key: already virgin
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_clear_virgin  # dummy: holds no reference, just virginize
    mov rdi, rcx  # arg = stored key to release
    call aython_decref  # set drops its reference (caller keeps its own)
set_clear_virgin:  # entry address clobbered: recompute, then virginize
    mov rax, r14  # rax = cursor (calls clobbered it)
    shl rax, 4  # rax = byte offset of the entry again
    lea rax, [r12 + rax]  # rax = entry address again (r12 survived: callee-saved)
    mov qword ptr [rax], 0  # hash = 0: virgin
    mov qword ptr [rax + 8], 0  # key = NULL: virgin
set_clear_next:  # advance the cursor
    inc r14  # next slot
set_clear_test:  # loop while cursor <= mask
    cmp r14, r13  # compare cursor against mask
    jbe set_clear_loop  # clear the next slot
    mov qword ptr [rbx + 16], 0  # used = 0: empty
    mov qword ptr [rbx + 24], 0  # fill = 0: every slot virgin again
    mov qword ptr [rbx + 48], 0  # finger = 0: next pop scans from the start
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_copy  # export for generated method code
.type set_copy, @function  # mark symbol as a function
set_copy:  # rdi = borrowed set -> new owned set
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    mov r12, rdi  # r12 keeps borrowed src set
    lea rcx, [rip + type_set]  # set tag
    mov rax, [r12 + 8]  # rax = src tag at offset 8
    cmp rax, rcx  # compare src tag against set
    jne abort_type  # copying a non-set is a TypeError, like CPython
    call set_new  # rax = new owned empty result set (r12 survives: callee-saved)
    mov rbx, rax  # rbx keeps owned result
    mov rdi, rbx  # arg1 = result (dst for the copy)
    mov rsi, r12  # arg2 = src (src for the copy)
    call set_update  # copy via merge fast paths (order-preserving)
    mov rax, rbx  # rax = owned result set for the caller
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned set in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_isdisjoint_iter  # export for generated method code
.type set_isdisjoint_iter, @function  # mark symbol as a function
set_isdisjoint_iter:  # rdi = borrowed set, rsi = borrowed iterable -> owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = self, [rsp+8] = element, [rsp+16] = bool
    mov rbx, rdi  # rbx keeps borrowed self set
    mov [rsp], rbx  # park self (stable across the len and loop)
    mov r12, rsi  # r12 keeps borrowed other iterable
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = self tag at offset 8
    cmp rax, rcx  # compare self tag against set
    jne abort_type  # isdisjoint on a non-set is a TypeError, like CPython
    mov rdi, r12  # arg = other (helper borrows it)
    call obj_len  # rax = new owned other length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    xor r15d, r15d  # r15d zeroes element index i
    jmp set_disjoint_test  # enter the loop
set_disjoint_loop:  # test other[i] in self: a hit means not disjoint
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned int index box
    mov r14, rax  # r14 keeps owned index across the getter call
    mov rax, [r12 + 8]  # rax = other tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je set_disjoint_dict  # dicts yield keys by position
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je set_disjoint_set  # sets yield table-order elements
    mov rdi, r12  # arg1 = borrowed other
    mov rsi, r14  # arg2 = borrowed index
    call obj_getitem  # rax = new owned element (lists/tuples/strs/ranges)
    jmp set_disjoint_have  # join the shared test
set_disjoint_dict:  # dict path: positional key access
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp set_disjoint_have  # join the shared test
set_disjoint_set:  # set path: positional table-order access
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
set_disjoint_have:  # rax = owned element, r14 = owned index
    mov [rsp + 8], rax  # park owned element (self stays in [rsp])
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    mov rdi, [rsp + 8]  # arg1 = borrowed element (needle for the test)
    mov rsi, [rsp]  # arg2 = borrowed self set (container for the test)
    call obj_contains  # rax = new owned immortal bool (aborts TypeError if unhashable)
    mov [rsp + 16], rax  # park the bool across the decref call
    mov rdi, rax  # arg = owned bool, to release
    call aython_decref  # release it (no-op on immortals, kept uniform)
    mov rax, [rsp + 16]  # rax reloads the bool (untouched: immortal)
    lea rcx, [rip + aython_true]  # rcx = immortal True address
    cmp rax, rcx  # is this other element in self?
    jne set_disjoint_miss  # absent: keep scanning
    mov rdi, [rsp + 8]  # arg = owned element, to release (hit path)
    call aython_decref  # release it before answering
    lea rdi, [rip + aython_false]  # rdi = immortal False singleton
    call aython_incref  # own the immortal False for the caller
    jmp set_disjoint_ret  # join the exit
set_disjoint_miss:  # miss: release the element and continue
    mov rdi, [rsp + 8]  # arg = owned element, to release
    call aython_decref  # release it and continue
    inc r15  # advance index
set_disjoint_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl set_disjoint_loop  # test the next element
    lea rdi, [rip + aython_true]  # nothing shared: the answer is True
    call aython_incref  # own the immortal True for the caller
set_disjoint_ret:  # rax holds the owned immortal bool result
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return owned bool in rax

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_difference_update  # export for generated method code
.type set_difference_update, @function  # mark symbol as a function
set_difference_update:  # rdi = borrowed set, rsi = borrowed iterable -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 8  # scratch: [rsp] = owned element temp
    mov rbx, rdi  # rbx keeps borrowed dst set
    mov r12, rsi  # r12 keeps borrowed src iterable
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against set
    jne abort_type  # updating a non-set is a TypeError, like CPython
    cmp rbx, r12  # same object both sides?
    je set_diffupdate_self  # s.difference_update(s) empties s, like CPython
    mov rdi, r12  # arg = src (helper borrows it)
    call obj_len  # rax = new owned src length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    xor r15d, r15d  # r15d zeroes element index i
    jmp set_diffupdate_test  # enter the loop
set_diffupdate_loop:  # discard src[i] from dst
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned int index box
    mov r14, rax  # r14 keeps owned index across the getter call
    mov rax, [r12 + 8]  # rax = src tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je set_diffupdate_dict  # dicts yield keys by position
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je set_diffupdate_set  # sets yield table-order elements
    mov rdi, r12  # arg1 = borrowed src
    mov rsi, r14  # arg2 = borrowed index
    call obj_getitem  # rax = new owned element (lists/tuples/strs/ranges)
    jmp set_diffupdate_have  # join the shared discard
set_diffupdate_dict:  # dict path: positional key access
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp set_diffupdate_have  # join the shared discard
set_diffupdate_set:  # set path: positional table-order access
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
set_diffupdate_have:  # rax = owned element, r14 = owned index
    mov [rsp], rax  # park owned element (calls below clobber rax)
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    mov rdi, rbx  # arg1 = borrowed dst set for the discard
    mov rsi, [rsp]  # arg2 = borrowed element (hashes; aborts TypeError if unhashable)
    call set_discard  # remove when present, quiet otherwise
    mov rdi, [rsp]  # arg = owned element, to release
    call aython_decref  # release ours (the set keeps its own on a miss-nothing)
    inc r15  # advance index
set_diffupdate_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl set_diffupdate_loop  # discard the next element
    mov rax, [rbx + 24]  # rax = fill (virgin slots consumed, dummies included)
    sub rax, [rbx + 16]  # rax = dummies = fill - used
    mov rcx, [rbx + 32]  # rcx = mask
    shr rcx, 2  # rcx = mask/4: purge threshold, like CPython
    cmp rax, rcx  # dummies past a quarter of the table?
    jbe set_diffupdate_ret  # no: in-place discards already match CPython order
    mov rax, [rbx + 16]  # rax = used for the resize sizing
    cmp rax, 50000  # huge-set rule?
    ja set_diffupdate_big  # yes: minused = used*2, like CPython
    shl rax, 2  # minused = used*4, like CPython
    jmp set_diffupdate_resize  # share the resize call
set_diffupdate_big:  # huge sets grow by doubling instead
    shl rax, 1  # minused = used*2, like CPython
set_diffupdate_resize:  # purge dummies by rebuilding fresh
    mov rdi, rbx  # arg1 = borrowed dst set
    mov rsi, rax  # arg2 = minused
    call set_table_resize  # rebuild without dummies (order follows CPython)
    jmp set_diffupdate_ret  # join the exit
set_diffupdate_self:  # dst and src are the same object: empty it
    mov rdi, rbx  # arg = borrowed dst set
    call set_clear  # every entry released, table virginized
set_diffupdate_ret:  # update complete, nothing returned
    add rsp, 8  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_intersection_update  # export for generated method code
.type set_intersection_update, @function  # mark symbol as a function
set_intersection_update:  # rdi = borrowed set, rsi = borrowed iterable -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = dst, [rsp+8] = other, [rsp+16] = tmp
    mov rbx, rdi  # rbx keeps borrowed dst set
    mov r12, rsi  # r12 keeps borrowed other iterable
    mov [rsp], rbx  # park dst (stable across the build call)
    mov [rsp + 8], r12  # park other (stable across the build call)
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against set
    jne abort_type  # updating a non-set is a TypeError, like CPython
    cmp rbx, r12  # same object both sides?
    je set_isectupdate_done  # s.intersection_update(s) keeps everything: no-op
    mov rdi, rbx  # arg1 = borrowed dst set for the build
    mov rsi, r12  # arg2 = borrowed other for the build
    call set_intersection_iter  # rax = new owned tmp (fresh table order, like CPython)
    mov [rsp + 16], rax  # park owned tmp (calls below clobber rax)
    mov r13, [rbx + 40]  # r13 keeps dst old table base (arena-stable: no moves)
    mov r14, [rbx + 32]  # r14 keeps dst old mask
    xor r15d, r15d  # r15d zeroes the old-table cursor
    jmp set_isectupdate_test  # enter the old-key release scan
set_isectupdate_loop:  # release the active old key under the cursor
    mov rax, r15  # rax = cursor for the offset math
    shl rax, 4  # rax = byte offset of the entry (16 bytes each)
    lea rax, [r13 + rax]  # rax = old entry address
    mov rcx, [rax + 8]  # rcx = stored key (borrowed)
    test rcx, rcx  # virgin?
    jz set_isectupdate_next  # NULL key: nothing to release
    lea rdx, [rip + set_dummy]  # dummy marker address
    cmp rcx, rdx  # tombstone?
    je set_isectupdate_next  # dummy: never owned, never released
    mov rdi, rcx  # arg = stored key to release
    call aython_decref  # dst drops its reference (survivors keep tmp's own)
set_isectupdate_next:  # advance the cursor
    inc r15  # next slot
set_isectupdate_test:  # loop while cursor <= old mask
    cmp r15, r14  # compare cursor against old mask
    jbe set_isectupdate_loop  # release the next old key
    mov rax, [rsp + 16]  # rax = owned tmp for the field copy
    mov rcx, [rax + 16]  # rcx = tmp used
    mov [rbx + 16], rcx  # dst used = tmp used
    mov rcx, [rax + 24]  # rcx = tmp fill
    mov [rbx + 24], rcx  # dst fill = tmp fill
    mov rcx, [rax + 32]  # rcx = tmp mask
    mov [rbx + 32], rcx  # dst mask = tmp mask (table may shrink, like CPython)
    mov rcx, [rax + 40]  # rcx = tmp table base
    mov [rbx + 40], rcx  # dst table = tmp table (old buffer leaks by design)
    mov rcx, [rax + 48]  # rcx = tmp finger
    mov [rbx + 48], rcx  # dst finger = tmp finger
    mov rax, [rsp + 16]  # rax = tmp header to recycle (keys/table now owned by dst)
    mov rcx, [rip + free_set_hdr]  # rcx = current set free-list head
    mov [rax + 16], rcx  # link lives in the used slot, like the free path
    mov [rip + free_set_hdr], rax  # push tmp header onto the set free list
set_isectupdate_done:  # update complete, nothing returned
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

.p2align 4  # align code to 16 bytes for fast fetch
.globl set_symmetric_difference_update  # export for generated method code
.type set_symmetric_difference_update, @function  # mark symbol as a function
set_symmetric_difference_update:  # rdi = borrowed set, rsi = borrowed iterable -> void
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 24  # scratch: [rsp] = element, [rsp+8] = hash
    mov rbx, rdi  # rbx keeps borrowed dst set
    mov r12, rsi  # r12 keeps borrowed other iterable
    lea rcx, [rip + type_set]  # set tag
    mov rax, [rbx + 8]  # rax = dst tag at offset 8
    cmp rax, rcx  # compare dst tag against set
    jne abort_type  # updating a non-set is a TypeError, like CPython
    cmp rbx, r12  # same object both sides?
    je set_symdiffupdate_self  # s.symmetric_difference_update(s) empties s
    mov rdi, r12  # arg = other (helper borrows it)
    call obj_len  # rax = new owned other length (aborts TypeError when unsized)
    mov r13, [rax + 16]  # r13 = element count snapshot
    mov rdi, rax  # arg = length object, to release
    call aython_decref  # released; the count lives in r13 now
    xor r15d, r15d  # r15d zeroes element index i
    jmp set_symdiffupdate_test  # enter the loop
set_symdiffupdate_loop:  # toggle other[i]: discard on hit, add on miss
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned int index box
    mov r14, rax  # r14 keeps owned index across the getter call
    mov rax, [r12 + 8]  # rax = other tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare tag against dict
    je set_symdiffupdate_dict  # dicts yield keys by position
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare tag against set
    je set_symdiffupdate_set  # sets yield table-order elements
    mov rdi, r12  # arg1 = borrowed other
    mov rsi, r14  # arg2 = borrowed index
    call obj_getitem  # rax = new owned element (lists/tuples/strs/ranges)
    jmp set_symdiffupdate_have  # join the shared toggle
set_symdiffupdate_dict:  # dict path: positional key access
    mov rdi, r12  # arg1 = borrowed dict
    mov rsi, r14  # arg2 = borrowed index
    call dict_key_at  # rax = new owned key
    jmp set_symdiffupdate_have  # join the shared toggle
set_symdiffupdate_set:  # set path: positional table-order access
    mov rdi, r12  # arg1 = borrowed set
    mov rsi, r14  # arg2 = borrowed index
    call set_at  # rax = new owned element
set_symdiffupdate_have:  # rax = owned element, r14 = owned index
    mov [rsp], rax  # park owned element (calls below clobber rax)
    mov rdi, r14  # arg = owned index, to release
    call aython_decref  # release the index (single-use)
    mov rdi, [rsp]  # arg = borrowed element for hashing
    call obj_hash  # rax = u64 hash (aborts TypeError if unhashable)
    mov [rsp + 8], rax  # park the hash across the lookup call
    mov rdi, rbx  # arg1 = borrowed dst set for the lookup
    mov rsi, [rsp + 8]  # arg2 = hash for the lookup
    mov rdx, [rsp]  # arg3 = borrowed element for the lookup
    call set_lookup  # rax = active entry address or NULL on a miss
    test rax, rax  # hit?
    jz set_symdiffupdate_add  # missing: add below
    mov rdi, rbx  # arg1 = borrowed dst set for the discard
    mov rsi, [rsp]  # arg2 = borrowed element (must hit: lookup just hit)
    call set_discard  # remove (toggled off)
    jmp set_symdiffupdate_drop  # release and continue
set_symdiffupdate_add:  # absent: insert with the known hash
    mov rdi, rbx  # arg1 = borrowed dst set for the insert
    mov rsi, [rsp + 8]  # arg2 = known hash for the insert
    mov rdx, [rsp]  # arg3 = borrowed element (insert takes its own incref)
    call set_add_entry  # insert (may reuse a dummy slot)
set_symdiffupdate_drop:  # release our element and continue
    mov rdi, [rsp]  # arg = owned element, to release
    call aython_decref  # release ours (the set keeps its own on an add)
    inc r15  # advance index
set_symdiffupdate_test:  # loop while i < snapshot count
    cmp r15, r13  # compare index against count
    jl set_symdiffupdate_loop  # toggle the next element
    jmp set_symdiffupdate_ret  # join the exit
set_symdiffupdate_self:  # dst and other are the same object: empty it
    mov rdi, rbx  # arg = borrowed dst set
    call set_clear  # s ^ s is empty, like CPython
set_symdiffupdate_ret:  # update complete, nothing returned
    add rsp, 24  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

# ---- obj_update: dict-or-set update dispatcher --------------------------------
# Inputs: rdi = borrowed dst, rsi = borrowed src. Dict dst tail-calls
# dict_update (src must be a dict, like before); set dst tail-calls
# set_update (src may be any iterable, like CPython's set.update); anything
# else aborts TypeError. No frame: the jmp hands our return address to the
# helper, so the helper returns straight to our caller.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_update  # export for generated method code
.type obj_update, @function  # mark symbol as a function
obj_update:  # rdi = dst, rsi = src (both borrowed) -> void
    mov rax, [rdi + 8]  # rax = dst tag at offset 8
    lea rcx, [rip + type_dict]  # dict tag?
    cmp rax, rcx  # compare dst tag against dict
    je dict_update  # dict dst: existing dict-to-dict copy path
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare dst tag against set
    je set_update  # set dst: generic iterable add path above
    jmp abort_type  # anything else is a TypeError, like CPython

# ---- Goal 2: program I/O (merged side: kept in place) ----
# ---- file_read_all -------------------------------------------------------
# Input: rdi = borrowed str path. Output: rax = new owned str holding the
# whole file's bytes. Opens O_RDONLY and reads to EOF into a growing arena
# buffer, starting at 8 KiB and doubling. The path is copied to a
# NUL-terminated scratch first because aython strs carry no terminator.
# Bytes must be ASCII like all strs: any byte at or above 128 aborts
# ValueError. A failed open aborts FileNotFoundError (every errno folds
# here: ENOENT is the common case, EACCES/EISDIR land here too, because no
# OSError kind exists). A failed read after a successful open aborts
# RuntimeError. Old growth buffers leak by design, like list item buffers.
.p2align 4  # align code to 16 bytes for fast fetch
.globl file_read_all  # export file reader for generated code
.type file_read_all, @function  # mark symbol as a function
file_read_all:  # entry: rdi holds borrowed path str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, holds the fd
    push r12  # save r12, holds the data buffer
    push r13  # save r13, holds the byte count
    push r14  # save r14, holds the buffer capacity
    push r15  # save r15, holds the fresh byte count
    sub rsp, 8  # align for the libc calls below (6 pushes leave rsp % 16 == 8)
    mov rax, [rdi + 8]  # rax holds path tag at offset 8
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare path tag against str
    jne abort_type  # non-str paths are a TypeError, like CPython open()
    mov r12, rdi  # r12 keeps borrowed path across the scratch alloc
    mov rax, [r12 + 16]  # rax holds path length at offset 16
    test rax, rax  # check for an empty path
    jz abort_file  # open("") always fails: same kind, no syscall needed
    lea rdi, [rax + 1]  # arg holds path length plus one for the NUL
    call alloc_raw  # rax holds fresh scratch for the C string
    mov r15, rax  # r15 keeps the scratch pointer
    mov rsi, [r12 + 24]  # rsi holds path data source
    mov rdi, r15  # rdi holds scratch destination
    mov rcx, [r12 + 16]  # rcx holds path length to copy
    cld  # copy moves forward
    rep movsb  # copy path bytes into the scratch
    mov rax, [r12 + 16]  # rax reloads path length (rep consumed rcx, not the slot)
    mov byte ptr [r15 + rax], 0  # NUL-terminate for the open call
    mov rdi, r15  # arg1 holds NUL-terminated path
    xor esi, esi  # O_RDONLY is 0: open read-only
    xor edx, edx  # mode unused without O_CREAT
    call open  # rax holds fd, or -1 on failure (libc sets errno)
    cmp rax, -1  # libc errors return exactly -1, unlike raw -errno
    je abort_file  # every open failure folds to FileNotFoundError
    mov rbx, rax  # rbx keeps the fd (libc clobbers only caller-saved regs)
    mov rdi, 8192  # arg holds initial 8 KiB capacity
    call alloc_raw  # rax holds fresh data buffer (or aborts MemoryError)
    mov r12, rax  # r12 keeps the data buffer
    xor r13d, r13d  # r13 zeroes the byte count
    mov r14, 8192  # r14 holds the buffer capacity
file_read_loop:  # read one chunk, append it, repeat to EOF
    mov rdi, rbx  # fd to read from
    lea rsi, [rip + file_chunk]  # destination scratch in .bss
    mov edx, 8192  # read up to one chunk per pass
    call read  # rax holds byte count, 0 means EOF, -1 on failure
    cmp rax, -1  # libc read errors return exactly -1
    je abort_runtime  # a read failure is a RuntimeError (no OSError kind)
    test rax, rax  # check for EOF
    jz file_read_done  # zero bytes: close and wrap what landed
    mov rcx, r14  # rcx holds capacity for the room check
    sub rcx, r13  # rcx holds remaining room (capacity minus count)
    cmp rcx, rax  # compare room against fresh bytes
    jae file_have_room  # enough room: copy straight in
    mov r15, rax  # r15 parks the fresh count across the growth alloc
    mov rcx, r14  # rcx holds old capacity for doubling
    shl rcx, 1  # rcx holds doubled capacity
    jc abort_memory  # doubling wrapped: report MemoryError, not a wrap
    mov rdx, r13  # rdx holds current count for the fit check
    add rdx, r15  # rdx holds count plus fresh bytes
    jc abort_memory  # count math wrapped: same MemoryError report
    cmp rcx, rdx  # compare doubled capacity against needed bytes
    cmovb rcx, rdx  # doubled too small: grow exactly to what is needed
    mov r14, rcx  # publish the new capacity (alloc below aborts on failure)
    mov rdi, rcx  # arg holds new capacity bytes
    call alloc_raw  # rax holds fresh bigger buffer (old leaks by design)
    mov rsi, r12  # rsi holds old buffer source
    mov rdi, rax  # rdi holds new buffer destination
    mov r12, rax  # adopt the new buffer before the copy
    mov rcx, r13  # rcx holds current count to copy
    cld  # copy moves forward
    rep movsb  # copy old bytes forward (zero count copies nothing)
    mov rax, r15  # rax restores the fresh count for the store below
file_have_room:  # rax holds fresh bytes sitting in file_chunk
    lea rdi, [r12 + r13]  # rdi holds store address (buffer plus count)
    lea rsi, [rip + file_chunk]  # rsi holds chunk source
    mov rcx, rax  # rcx holds fresh byte count
    cld  # copy moves forward
    rep movsb  # append the chunk after the bytes already kept
    add r13, rax  # count grows by fresh bytes
    jmp file_read_loop  # chunk stored: read the next one
file_read_done:  # EOF reached with no errors
    mov rdi, rbx  # fd to close (a handler below would leak it, like other throw-path state)
    call close  # errors ignored: the bytes already landed
    xor ecx, ecx  # rcx zeroes the scan index
file_ascii_loop:  # every kept byte must read as ASCII, like str literals
    cmp rcx, r13  # compare index against count
    jae file_ascii_ok  # every byte checked: wrap the buffer
    mov al, [r12 + rcx]  # al loads byte at index
    test al, al  # check the sign bit (bytes at or above 128 set it)
    js abort_value  # non-ASCII byte: ValueError, like a bad literal value
    inc rcx  # move to the next byte index
    jmp file_ascii_loop  # check the next byte
file_ascii_ok:  # buffer holds count ASCII bytes
    mov rdi, r12  # arg1 holds filled buffer (adopted below)
    mov rsi, r13  # arg2 holds byte count
    call str_from_buf  # rax holds new owned str wrapping the buffer
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned str in rax

# ---- file_write_all ------------------------------------------------------
# Inputs: rdi = borrowed str path, rsi = borrowed str data. Output: rax =
# new owned int holding the byte count written. Opens O_WRONLY|O_CREAT|
# O_TRUNC with mode 0666 (like CPython's open(path, "w")) and streams
# the data through the write helper. The path is copied to a
# NUL-terminated scratch first because aython strs carry no terminator.
# Error folding matches file_read_all: the path must be a str
# (TypeError), an empty path or failed open aborts FileNotFoundError
# (every errno folds here), and only then is the data checked (TypeError
# for non-str, ValueError for non-ASCII bytes — the file is already
# created/truncated by then, like CPython failing the write after the
# open). A failed write after a successful open aborts RuntimeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl file_write_all  # export file writer for generated code
.type file_write_all, @function  # mark symbol as a function
file_write_all:  # entry: rdi holds borrowed path str, rsi borrowed data str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, holds the fd
    push r12  # save r12, holds the borrowed path
    push r13  # save r13, holds the borrowed data
    push r14  # save r14, holds remaining bytes
    push r15  # save r15, holds the data pointer
    sub rsp, 8  # align for the libc calls below (6 pushes leave rsp % 16 == 8)
    mov rax, [rdi + 8]  # rax holds path tag at offset 8
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare path tag against str
    jne abort_type  # non-str paths are a TypeError, like CPython open()
    mov r12, rdi  # r12 keeps borrowed path across the scratch alloc
    mov r13, rsi  # r13 keeps borrowed data across the scratch alloc
    mov rax, [r12 + 16]  # rax holds path length at offset 16
    test rax, rax  # check for an empty path
    jz abort_file  # open("") always fails: same kind, no syscall needed
    lea rdi, [rax + 1]  # arg holds path length plus one for the NUL
    call alloc_raw  # rax holds fresh scratch for the C string
    mov r15, rax  # r15 keeps the scratch pointer
    mov rsi, [r12 + 24]  # rsi holds path data source
    mov rdi, r15  # rdi holds scratch destination
    mov rcx, [r12 + 16]  # rcx holds path length to copy
    cld  # copy moves forward
    rep movsb  # copy path bytes into the scratch
    mov rax, [r12 + 16]  # rax reloads path length (rep consumed rcx, not the slot)
    mov byte ptr [r15 + rax], 0  # NUL-terminate for the open call
    mov rdi, r15  # arg1 holds NUL-terminated path
    mov esi, 577  # arg2 holds O_WRONLY|O_CREAT|O_TRUNC = 1|64|512
    mov edx, 438  # arg3 holds mode 0666 (umask applies), like open(path, "w")
    call open  # rax holds fd, or -1 on failure (libc sets errno)
    cmp rax, -1  # libc errors return exactly -1, unlike raw -errno
    je abort_file  # every open failure folds to FileNotFoundError
    mov rbx, rax  # rbx keeps the fd (libc clobbers only caller-saved regs)
    mov rax, [r13 + 8]  # rax holds data tag at offset 8
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare data tag against str
    jne abort_type  # non-str data is a TypeError (file already created, like CPython)
    mov r14, [r13 + 16]  # r14 holds remaining byte count
    mov r15, [r13 + 24]  # r15 holds current data position
    xor ecx, ecx  # rcx zeroes the ASCII scan index
    jmp file_write_ascii_test  # enter the ASCII check
file_write_ascii_loop:  # every data byte must read as ASCII, like read_file
    mov al, [r15 + rcx]  # al loads byte at index (r15 stable: no calls yet)
    test al, al  # check the sign bit (bytes at or above 128 set it)
    js abort_value  # non-ASCII byte: ValueError (file already created, like CPython)
    inc rcx  # move to the next byte index
file_write_ascii_test:  # loop while index < length
    cmp rcx, r14  # compare index against count
    jb file_write_ascii_loop  # check the next byte
    jmp file_write_loop_test  # every byte checked: stream the data out
file_write_loop:  # write one chunk, advance, repeat to zero
    mov rdi, rbx  # fd to write to
    mov rsi, r15  # current data position
    mov rdx, r14  # remaining byte count
    call write  # rax holds bytes written, or -1 on failure
    cmp rax, -1  # libc write errors return exactly -1
    je abort_runtime  # a write failure is a RuntimeError (no OSError kind)
    test rax, rax  # zero progress with bytes left?
    jz abort_runtime  # cannot happen on files: treat it like a failure
    add r15, rax  # position advances by bytes written
    sub r14, rax  # remaining count shrinks by bytes written
file_write_loop_test:  # loop while bytes remain
    test r14, r14  # check for remaining bytes
    jnz file_write_loop  # write the next chunk
    mov rdi, rbx  # fd to close (a handler below would leak it, like other throw paths)
    call close  # errors ignored: the bytes already landed
    mov rdi, [r13 + 16]  # arg holds total byte count for the return value
    call int_new  # rax holds new owned int (small values hit the cache)
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned byte count in rax

# ---- file_append_all -----------------------------------------------------
# Inputs: rdi = borrowed str path, rsi = borrowed str data. Output: rax =
# new owned int holding the byte count appended. Opens O_WRONLY|O_CREAT|
# O_APPEND with mode 0666 (like CPython's open(path, "a")) so bytes land
# after any existing content, and streams the data through the write
# helper. Every other contract matches file_write_all: the path is copied
# to a NUL-terminated scratch first, the path must be a str (TypeError),
# an empty path or failed open aborts FileNotFoundError (every errno
# folds here), and only then is the data checked (TypeError for non-str,
# ValueError for non-ASCII bytes — the file is already created by then,
# like CPython failing the write after the open). A failed write after a
# successful open aborts RuntimeError.
.p2align 4  # align code to 16 bytes for fast fetch
.globl file_append_all  # export file appender for generated code
.type file_append_all, @function  # mark symbol as a function
file_append_all:  # entry: rdi holds borrowed path str, rsi borrowed data str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, holds the fd
    push r12  # save r12, holds the borrowed path
    push r13  # save r13, holds the borrowed data
    push r14  # save r14, holds remaining bytes
    push r15  # save r15, holds the data pointer
    sub rsp, 8  # align for the libc calls below (6 pushes leave rsp % 16 == 8)
    mov rax, [rdi + 8]  # rax holds path tag at offset 8
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare path tag against str
    jne abort_type  # non-str paths are a TypeError, like CPython open()
    mov r12, rdi  # r12 keeps borrowed path across the scratch alloc
    mov r13, rsi  # r13 keeps borrowed data across the scratch alloc
    mov rax, [r12 + 16]  # rax holds path length at offset 16
    test rax, rax  # check for an empty path
    jz abort_file  # open("") always fails: same kind, no syscall needed
    lea rdi, [rax + 1]  # arg holds path length plus one for the NUL
    call alloc_raw  # rax holds fresh scratch for the C string
    mov r15, rax  # r15 keeps the scratch pointer
    mov rsi, [r12 + 24]  # rsi holds path data source
    mov rdi, r15  # rdi holds scratch destination
    mov rcx, [r12 + 16]  # rcx holds path length to copy
    cld  # copy moves forward
    rep movsb  # copy path bytes into the scratch
    mov rax, [r12 + 16]  # rax reloads path length (rep consumed rcx, not the slot)
    mov byte ptr [r15 + rax], 0  # NUL-terminate for the open call
    mov rdi, r15  # arg1 holds NUL-terminated path
    mov esi, 1089  # arg2 holds O_WRONLY|O_CREAT|O_APPEND = 1|64|1024
    mov edx, 438  # arg3 holds mode 0666 (umask applies), like open(path, "a")
    call open  # rax holds fd, or -1 on failure (libc sets errno)
    cmp rax, -1  # libc errors return exactly -1, unlike raw -errno
    je abort_file  # every open failure folds to FileNotFoundError
    mov rbx, rax  # rbx keeps the fd (libc clobbers only caller-saved regs)
    mov rax, [r13 + 8]  # rax holds data tag at offset 8
    lea rcx, [rip + type_str]  # rcx holds address of str type marker
    cmp rax, rcx  # compare data tag against str
    jne abort_type  # non-str data is a TypeError (file already created, like CPython)
    mov r14, [r13 + 16]  # r14 holds remaining byte count
    mov r15, [r13 + 24]  # r15 holds current data position
    xor ecx, ecx  # rcx zeroes the ASCII scan index
    jmp file_append_ascii_test  # enter the ASCII check
file_append_ascii_loop:  # every data byte must read as ASCII, like read_file
    mov al, [r15 + rcx]  # al loads byte at index (r15 stable: no calls yet)
    test al, al  # check the sign bit (bytes at or above 128 set it)
    js abort_value  # non-ASCII byte: ValueError (file already created, like CPython)
    inc rcx  # move to the next byte index
file_append_ascii_test:  # loop while index < length
    cmp rcx, r14  # compare index against count
    jb file_append_ascii_loop  # check the next byte
    jmp file_append_loop_test  # every byte checked: stream the data out
file_append_loop:  # write one chunk, advance, repeat to zero
    mov rdi, rbx  # fd to write to
    mov rsi, r15  # current data position
    mov rdx, r14  # remaining byte count
    call write  # rax holds bytes written, or -1 on failure
    cmp rax, -1  # libc write errors return exactly -1
    je abort_runtime  # a write failure is a RuntimeError (no OSError kind)
    test rax, rax  # zero progress with bytes left?
    jz abort_runtime  # cannot happen on files: treat it like a failure
    add r15, rax  # position advances by bytes written
    sub r14, rax  # remaining count shrinks by bytes written
file_append_loop_test:  # loop while bytes remain
    test r14, r14  # check for remaining bytes
    jnz file_append_loop  # write the next chunk
    mov rdi, rbx  # fd to close (a handler below would leak it, like other throw paths)
    call close  # errors ignored: the bytes already landed
    mov rdi, [r13 + 16]  # arg holds total byte count for the return value
    call int_new  # rax holds new owned int (small values hit the cache)
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned byte count in rax

# ---- argv_list -------------------------------------------------------------
# Output: rax = new owned list of strs, one per process argument, argv[0]
# first (the program name, like CPython's sys.argv). main stashes crt's
# argc/argv into saved_argc/saved_argv on entry, because the call frame
# below would otherwise lose them. Non-ASCII bytes
# abort ValueError, like read_file: all strs are ASCII.
.p2align 4  # align code to 16 bytes for fast fetch
.globl argv_list  # export argv reader for generated code
.type argv_list, @function  # mark symbol as a function
argv_list:  # entry: no arguments, returns new owned list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, holds the growing list
    push r12  # save r12, holds argc
    push r13  # save r13, holds argv base
    push r14  # save r14, holds the argument index
    push r15  # save r15, holds the fresh str
    call list_new  # rax holds fresh owned empty list
    mov rbx, rax  # rbx keeps the list for the whole walk
    mov r12, [rip + saved_argc]  # r12 holds argc stashed by main
    mov r13, [rip + saved_argv]  # r13 holds argv base stashed by main
    xor r14d, r14d  # r14 zeroes the argument index
argv_loop:  # wrap argv[i] and append it, until i reaches argc
    cmp r14, r12  # compare index against argc
    jae argv_done  # every argument wrapped: return the list
    mov rdi, [r13 + r14*8]  # rdi holds argv[i] C string
    xor eax, eax  # rax zeroes the length scan
argv_strlen:  # measure the NUL-terminated argument
    cmp byte ptr [rdi + rax], 0  # check byte at scan offset
    je argv_have_len  # NUL found: rax holds the length
    inc rax  # move to the next byte offset
    jmp argv_strlen  # test the next byte
argv_have_len:  # rdi holds the C string, rax its length
    mov rsi, rax  # rsi holds length for str_new and the ASCII scan
    mov rcx, rax  # rcx holds remaining bytes for the ASCII scan
    jrcxz argv_ascii_ok  # empty argument: nothing to check
argv_ascii_loop:  # every argument byte must read as ASCII
    mov al, [rdi]  # al loads the current byte (rdi advances below)
    test al, al  # check the sign bit (bytes at or above 128 set it)
    js abort_value  # non-ASCII byte: ValueError, like read_file
    inc rdi  # move to the next byte
    loop argv_ascii_loop  # count down remaining bytes
    mov rdi, [r13 + r14*8]  # rdi reloads argv[i] (the scan advanced it)
argv_ascii_ok:  # argument holds only ASCII bytes
    call str_new  # rax holds new owned str copy of argv[i]
    mov r15, rax  # r15 parks the owned str across the append call
    mov rdi, rbx  # arg1 holds list (helper borrows it)
    mov rsi, r15  # arg2 holds str (helper takes its own incref)
    call list_append  # items[len] holds str; len grows by one
    mov rdi, r15  # release our reference to the str
    call aython_decref  # the list keeps its own incref from the append
    inc r14  # move to the next argument index
    jmp argv_loop  # wrap the next argument
argv_done:  # every argument appended
    mov rax, rbx  # rax holds the finished owned list
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned argv list in rax

# ---- aython_exit -----------------------------------------------------------
# Input: rdi = borrowed int-like status. Exits the process with the low byte
# (status masked to 0..255), the way wait status folds CPython's SystemExit
# code. Never returns and never unwinds: pending locals leak (the process is
# gone) and no handler runs — not even a bare except. That matches except
# Exception, which never catches SystemExit, and diverges from bare except,
# which would catch it in CPython; core-design pins the divergence.
.p2align 4  # align code to 16 bytes for fast fetch
.globl aython_exit  # export exit helper for generated code
.type aython_exit, @function  # mark symbol as a function
aython_exit:  # entry: rdi holds borrowed status object
    mov rax, [rdi + 8]  # rax holds status tag at offset 8
    lea rcx, [rip + type_int]  # int statuses pass
    cmp rax, rcx  # compare tag against int
    je aython_exit_have  # plain int status, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like arithmetic
    cmp rax, rcx  # compare tag against bool
    jne abort_type  # anything else is a TypeError (CPython would print it)
aython_exit_have:  # status is int-like
    mov rdi, [rdi + 16]  # rdi holds raw status value
    and rdi, 255  # fold to the low byte, like wait status
    call _exit  # leave via libc, never returns (no flush needed: stdio unused)
    ud2  # trap if _exit ever returns
# ---- Goal 3: everyday builtins + value-to-str ------------------------------------
# New helpers borrow their inputs and return new owned references, like the
# rest of the runtime. Iteration uses the generic protocol the for-loop
# relies on: obj_len for the bound (aborts TypeError on non-iterables) plus
# unpack_getitem for positional access (dicts yield keys, strs yield
# one-char slices, ranges compute). Sorting and min/max reuse obj_lt/obj_gt,
# so mixed-type errors abort TypeError there, like CPython. Empty min/max
# abort ValueError; sum accumulates with int_add (TypeError/OverflowError).
# enumerate/zip/reversed materialize fresh lists (not iterators): printing
# them shows list contents, unlike CPython's <enumerate object ...> spelling.
# str_of_value spells int/bool/None/str in str() mode (bare strs, decimal
# ints, True/False/None words) and aborts TypeError otherwise; containers
# are refused on purpose (documented divergence from CPython str()).
.p2align 4  # align helper to 16 bytes for fast fetch
.globl str_of_value
.type str_of_value, @function
str_of_value:  # rdi = borrowed value -> new owned str, or TypeError
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed value
    lea rcx, [rip + aython_none]  # None singleton?
    cmp rbx, rcx  # compare pointer against None
    je str_of_none  # None spells as words below
    lea rcx, [rip + aython_true]  # True singleton?
    cmp rbx, rcx  # compare pointer against True
    je str_of_true  # True spells as words below
    lea rcx, [rip + aython_false]  # False singleton?
    cmp rbx, rcx  # compare pointer against False
    je str_of_false  # False spells as words below
    mov rax, [rbx + 8]  # rax = value tag at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    je str_of_str  # strs return an owned ref to themselves
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare tag against int
    je str_of_int  # ints spell decimal below
    jmp abort_type  # lists/dicts/tuples/ranges abort TypeError here
str_of_none:  # None -> "None"
    lea rdi, [rip + word_none]  # source bytes for None
    mov rsi, 4  # four bytes
    call str_new  # copy into a fresh str
    jmp str_of_ret  # join the exit
str_of_true:  # True -> "True"
    lea rdi, [rip + word_true]  # source bytes for True
    mov rsi, 4  # four bytes
    call str_new  # copy into a fresh str
    jmp str_of_ret  # join the exit
str_of_false:  # False -> "False"
    lea rdi, [rip + word_false]  # source bytes for False
    mov rsi, 5  # five bytes
    call str_new  # copy into a fresh str
    jmp str_of_ret  # join the exit
str_of_str:  # str input: share it with one more owner
    mov rdi, rbx  # arg = borrowed str
    call aython_incref  # owned copy returns in rax
    jmp str_of_ret  # join the exit
str_of_int:  # int input: decimal spelling into a fresh str
    mov rax, [rbx + 16]  # rax = raw int value
    movabs rcx, 0x8000000000000000  # INT64_MIN cannot be negated
    cmp rax, rcx  # check for that edge case
    je str_of_intmin  # fixed spelling below
    test rax, rax  # check for zero
    jz str_of_zero  # single "0" below
    xor r13d, r13d  # r13d = negative flag 0
    test rax, rax  # check sign of value
    jns str_of_digits_setup  # non-negative needs no negation
    mov r13d, 1  # remember the minus sign
    neg rax  # rax = absolute value (safe: not INT64_MIN)
str_of_digits_setup:  # rax = absolute value, r13d = negative flag
    sub rsp, 32  # scratch digit buffer (keeps 16-aligned: 48+32=80)
    lea r12, [rsp + 32]  # r12 = buffer end, moves backwards
str_of_digits_loop:  # one digit per trip, backwards
    xor edx, edx  # clear high half for divide
    mov ecx, 10  # divisor 10 for decimal
    div rcx  # rax quotient, rdx remainder digit
    add dl, 48  # turn 0-9 remainder into ASCII
    dec r12  # step buffer pointer backwards
    mov [r12], dl  # store newest digit
    test rax, rax  # check if quotient is done
    jnz str_of_digits_loop  # loop until no digits left
    cmp r13d, 0  # negative?
    je str_of_digits_finish  # no sign to add
    dec r12  # make room for the minus sign
    mov byte ptr [r12], 45  # 45 is ASCII dash
str_of_digits_finish:  # r12 = spelling start, [rsp+32] = end
    lea rax, [rsp + 32]  # rax = buffer end
    sub rax, r12  # rax = spelling length
    mov rsi, rax  # arg2 = length
    mov rdi, r12  # arg1 = spelling start
    call str_new  # copy into a fresh str
    add rsp, 32  # drop the scratch buffer
    jmp str_of_ret  # join the exit
str_of_intmin:  # INT64_MIN has no negation: fixed spelling
    lea rdi, [rip + str_int64min]  # source bytes for -9223372036854775808
    mov rsi, 20  # twenty bytes
    call str_new  # copy into a fresh str
    jmp str_of_ret  # join the exit
str_of_zero:  # zero spells as one byte
    sub rsp, 16  # scratch slot for the "0" byte
    mov byte ptr [rsp], 48  # 48 is ASCII 0
    mov rdi, rsp  # arg1 = scratch byte
    mov rsi, 1  # arg2 = length 1
    call str_new  # copy into a fresh str
    add rsp, 16  # drop the scratch slot
str_of_ret:  # rax holds the new owned str
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned str in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl int_abs
.type int_abs, @function
int_abs:  # rdi = borrowed int/bool/float -> new owned abs value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed value
    lea rcx, [rip + aython_true]  # True counts as 1
    cmp rbx, rcx  # compare pointer against True
    je int_abs_one  # abs(True) is int 1, not bool
    lea rcx, [rip + aython_false]  # False counts as 0
    cmp rbx, rcx  # compare pointer against False
    je int_abs_zero  # abs(False) is int 0, not bool
    mov rax, [rbx + 8]  # rax = value tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare tag against float
    je int_abs_float  # floats take fabs, like CPython abs
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare tag against int
    jne abort_type  # non-numerics abort TypeError, like CPython
    mov rax, [rbx + 16]  # rax = raw int value
    test rax, rax  # check sign
    jns int_abs_pos  # non-negative boxes directly
    movabs rcx, 0x8000000000000000  # INT64_MIN has no negation
    cmp rax, rcx  # check for that edge case
    je abort_overflow  # abs(INT64_MIN) overflows, like int_neg
    neg rax  # rax = absolute value
int_abs_pos:  # rax = non-negative absolute value
    mov rdi, rax  # arg = raw value for boxing
    call int_new  # rax = new owned int (small values hit the cache)
    jmp int_abs_ret  # join the exit
int_abs_one:  # abs(True) is int 1
    mov rdi, 1  # arg = raw value 1
    call int_new  # box as int, not bool
    jmp int_abs_ret  # join the exit
int_abs_float:  # float payload: clear the sign bit (fabs, exact, no rounding)
    mov rax, [rbx + 16]  # rax = raw f64 bits
    movabs rcx, 0x7fffffffffffffff  # mask keeps exponent and mantissa
    and rax, rcx  # sign bit cleared: -0.0 -> 0.0, -inf -> inf
    mov rdi, rax  # arg = raw double bits for boxing
    call float_new  # rax = new owned float
    jmp int_abs_ret  # join the exit
int_abs_zero:  # abs(False) is int 0
    xor edi, edi  # arg = raw value 0
    call int_new  # box as int, not bool
int_abs_ret:  # rax holds the new owned int
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned int in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl sum_of
.type sum_of, @function
sum_of:  # rdi = borrowed iterable, rsi = borrowed start -> new owned int sum
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] index, [rsp+8] element
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov r12, rsi  # r12 keeps borrowed start
    mov rdi, r12  # arg = start (helper borrows it)
    call aython_incref  # own the accumulator seed
    mov r13, rax  # r13 = owned accumulator (starts as start)
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    xor r15d, r15d  # r15d zeroes raw index i
    jmp sum_of_test  # enter the accumulation loop
sum_of_loop:  # accumulate element i
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element i (keys for dicts)
    mov [rsp + 8], rax  # park owned element
    mov rdi, r13  # arg1 = accumulator (helper borrows it)
    mov rsi, [rsp + 8]  # arg2 = element (helper borrows it)
    call int_add  # rax = new owned sum (aborts TypeError/OverflowError)
    mov r12, rax  # r12 = new accumulator
    mov rdi, r13  # arg = old accumulator, to release
    call aython_decref  # released; the sum lives in r12 now
    mov rdi, [rsp + 8]  # arg = owned element, to release
    call aython_decref  # released; the sum keeps its own value
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    mov r13, r12  # accumulator advances to the new sum
    inc r15  # advance raw index
sum_of_test:  # loop while i < count
    cmp r15, r14  # compare index against count
    jl sum_of_loop  # accumulate the next element
    mov rax, r13  # rax = owned total (start when empty)
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned int in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl min_of
.type min_of, @function
min_of:  # rdi = borrowed iterable -> new owned smallest element, or ValueError
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] index, [rsp+8] element
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    test r14, r14  # empty iterable?
    jz abort_value  # min() of empty aborts ValueError, like CPython
    xor edi, edi  # arg = raw index 0 for the seed element
    call int_new  # rax = new owned zero box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element 0 (the seed best)
    mov r13, rax  # r13 = owned best so far
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    mov r15, 1  # r15 = raw index 1 (next challenger)
    jmp min_of_test  # enter the comparison loop
min_of_loop:  # test element i against the best
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element i
    mov [rsp + 8], rax  # park owned challenger
    mov rdi, [rsp + 8]  # arg1 = challenger (helper borrows it)
    mov rsi, r13  # arg2 = best so far (helper borrows it)
    call obj_lt  # rax = owned True iff challenger < best
    lea rcx, [rip + aython_true]  # True address for the test
    cmp rax, rcx  # check whether the challenger wins
    mov rdi, rax  # arg = owned bool, to release either way
    jne min_of_keep  # not smaller: keep the old best
    call aython_decref  # release owned True from the winning compare
    mov rdi, r13  # arg = old best, to release
    call aython_decref  # released; the challenger takes its place
    mov rax, [rsp + 8]  # rax = owned challenger
    mov r13, rax  # best advances to the challenger (no extra incref)
    jmp min_of_next  # join the index cleanup
min_of_keep:  # challenger loses: drop it, keep the best
    call aython_decref  # release owned False from the losing compare
    mov rdi, [rsp + 8]  # arg = owned challenger, to release
    call aython_decref  # released; the best survives
min_of_next:  # index cleanup shared by both paths
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    inc r15  # advance raw index
min_of_test:  # loop while i < count
    cmp r15, r14  # compare index against count
    jl min_of_loop  # test the next challenger
    mov rax, r13  # rax = owned smallest element
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned element in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl max_of
.type max_of, @function
max_of:  # rdi = borrowed iterable -> new owned largest element, or ValueError
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] index, [rsp+8] element
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    test r14, r14  # empty iterable?
    jz abort_value  # max() of empty aborts ValueError, like CPython
    xor edi, edi  # arg = raw index 0 for the seed element
    call int_new  # rax = new owned zero box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element 0 (the seed best)
    mov r13, rax  # r13 = owned best so far
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    mov r15, 1  # r15 = raw index 1 (next challenger)
    jmp max_of_test  # enter the comparison loop
max_of_loop:  # test element i against the best
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element i
    mov [rsp + 8], rax  # park owned challenger
    mov rdi, [rsp + 8]  # arg1 = challenger (helper borrows it)
    mov rsi, r13  # arg2 = best so far (helper borrows it)
    call obj_gt  # rax = owned True iff challenger > best
    lea rcx, [rip + aython_true]  # True address for the test
    cmp rax, rcx  # check whether the challenger wins
    mov rdi, rax  # arg = owned bool, to release either way
    jne max_of_keep  # not greater: keep the old best
    call aython_decref  # release owned True from the winning compare
    mov rdi, r13  # arg = old best, to release
    call aython_decref  # released; the challenger takes its place
    mov rax, [rsp + 8]  # rax = owned challenger
    mov r13, rax  # best advances to the challenger (no extra incref)
    jmp max_of_next  # join the index cleanup
max_of_keep:  # challenger loses: drop it, keep the best
    call aython_decref  # release owned False from the losing compare
    mov rdi, [rsp + 8]  # arg = owned challenger, to release
    call aython_decref  # released; the best survives
max_of_next:  # index cleanup shared by both paths
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    inc r15  # advance raw index
max_of_test:  # loop while i < count
    cmp r15, r14  # compare index against count
    jl max_of_loop  # test the next challenger
    mov rax, r13  # rax = owned largest element
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned element in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl sorted_new
.type sorted_new, @function
sorted_new:  # rdi = borrowed iterable -> new owned sorted list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] index, [rsp+8] element (copy phase only)
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    call list_new  # rax = new owned empty result list
    mov r13, rax  # r13 = owned result list
    xor r15d, r15d  # r15d zeroes raw index i for the copy
    jmp sorted_copy_test  # enter the copy loop
sorted_copy_loop:  # copy element i into the result
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element i (keys for dicts)
    mov [rsp + 8], rax  # park owned element
    mov rdi, r13  # arg1 = result list (helper borrows it)
    mov rsi, [rsp + 8]  # arg2 = element (helper takes its own incref)
    call list_append  # result grows by one
    mov rdi, [rsp + 8]  # arg = owned element, to release
    call aython_decref  # released; the result keeps its own incref
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    inc r15  # advance raw index
sorted_copy_test:  # loop while i < count
    cmp r15, r14  # compare index against count
    jl sorted_copy_loop  # copy the next element
    add rsp, 16  # drop the copy scratch slots (sort needs no boxing)
    mov r12, 1  # r12 = outer index i, starting at 1
    jmp sorted_outer_test  # enter the insertion sort
sorted_outer_loop:  # insert element i into the sorted prefix
    mov rax, [r13 + 32]  # rax = items buffer base (stable: no appends now)
    mov rbx, [rax + r12*8]  # rbx = borrowed key at position i
    mov r15, r12  # r15 = inner index j, starting at i - 1
    dec r15  # j = i - 1
    jmp sorted_inner_test  # enter the shift loop
sorted_inner_loop:  # shift buf[j] right while key < buf[j]
    mov rax, [r13 + 32]  # rax = items buffer base (stable, kept simple)
    mov rsi, [rax + r15*8]  # rsi = borrowed buf[j]
    mov rdi, rbx  # arg1 = borrowed key
    call obj_lt  # rax = owned True iff key < buf[j] (aborts TypeError)
    lea rcx, [rip + aython_true]  # True address for the test
    cmp rax, rcx  # check whether the key wins
    mov rdi, rax  # arg = owned bool, to release either way
    jne sorted_inner_done_false  # not smaller: stop shifting
    call aython_decref  # release owned True from the winning compare
    mov rax, [r13 + 32]  # rax reloads items base (calls clobbered it)
    mov rcx, [rax + r15*8]  # rcx = buf[j] pointer
    mov [rax + r15*8 + 8], rcx  # buf[j+1] takes it (no refcount move)
    dec r15  # move to the next position left
    jmp sorted_inner_test  # test the next pair
sorted_inner_done_false:  # key belongs here: stop shifting
    call aython_decref  # release owned False from the losing compare
    jmp sorted_inner_done  # join the placement
sorted_inner_test:  # loop while j >= 0
    cmp r15, 0  # check inner index against zero
    jge sorted_inner_loop  # test the next pair leftwards
sorted_inner_done:  # place the key at j + 1
    mov rax, [r13 + 32]  # rax = items buffer base
    lea rcx, [r15 + 1]  # rcx = placement index j + 1
    mov [rax + rcx*8], rbx  # buf[j+1] takes the key (no refcount move)
    inc r12  # advance outer index
sorted_outer_test:  # loop while i < count
    cmp r12, r14  # compare outer index against count
    jl sorted_outer_loop  # insert the next element
    mov rax, r13  # rax = owned sorted result list
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned sorted list in rax

# ---- chr_new / ord_of / isinstance_of ---------------------------------------
# Scalar builtins over single values. chr_new boxes one ASCII code point
# as a 1-char str; ord_of reads one back; isinstance_of tests a
# compiler-built mask with one bit per admitted type name (bits twin the
# frontend/codegen tables: int 1, bool 2, float 4, str 8, list 16,
# tuple 32, set 64; dict is not testable — instances share its tag — so
# the compiler never sets it and the dict tag falls through to false).
# All three borrow their inputs and return new owned references, reusing
# the abort paths above (no new messages).
.p2align 4  # align helper to 16 bytes for fast fetch
.globl chr_new  # export for generated code
.type chr_new, @function  # mark symbol as a function
chr_new:  # rdi = borrowed int/bool -> new owned 1-char str
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed code point
    call check_intlike_rbx  # non-int args abort TypeError, like CPython
    mov rax, [rbx + 16]  # rax = raw code point (True is 1, False is 0)
    cmp rax, 0  # below the Unicode range?
    jl abort_value  # negatives abort ValueError, like CPython
    cmp rax, 0x10FFFF  # above the Unicode range?
    jg abort_value  # that end aborts ValueError too, like CPython
    cmp rax, 127  # above ASCII?
    jg abort_overflow  # 128..0x10FFFF have no bytes==chars spelling (issue #81)
    mov r12, rax  # r12 keeps the code point across the alloc call
    mov rdi, 1  # arg = one byte for the single character
    call alloc_raw  # rax = fresh byte buffer (or aborts MemoryError)
    mov byte ptr [rax], r12b  # store the character byte (0..127 fits)
    mov rdi, rax  # arg1 = filled buffer (adopted below)
    mov rsi, 1  # arg2 = length 1
    call str_from_buf  # rax = new owned str wrapping the buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned 1-char str in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl ord_of  # export for generated code
.type ord_of, @function  # mark symbol as a function
ord_of:  # rdi = borrowed str -> new owned int code point
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed string
    mov rax, [rbx + 8]  # rax = ob_type at offset 8
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare tag against str
    jne abort_type  # non-str args abort TypeError, like CPython
    cmp qword ptr [rbx + 16], 1  # exactly one character?
    jne abort_type  # empty and multi-char strs abort TypeError too, like CPython
    mov rax, [rbx + 24]  # rax = data pointer at offset 24
    movzx edi, byte ptr [rax]  # edi = the single byte (ASCII-only by construction)
    call int_new  # rax = new owned int box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned code point in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl isinstance_of  # export for generated code
.type isinstance_of, @function  # mark symbol as a function
isinstance_of:  # rdi = borrowed value, rsi = borrowed int mask -> new owned bool
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    mov rbx, rdi  # rbx keeps borrowed value
    mov r12, rsi  # r12 keeps borrowed mask
    mov rax, [r12 + 8]  # rax = mask tag at offset 8
    lea rcx, [rip + type_int]  # the compiler always passes an int mask
    cmp rax, rcx  # compare mask tag against int
    jne abort_type  # anything else aborts TypeError, defensively
    mov r13, [r12 + 16]  # r13 = raw mask bits (callee-saved across incref below)
    mov rax, [rbx + 8]  # rax = value tag at offset 8
    lea rcx, [rip + type_bool]  # bool tag?
    cmp rax, rcx  # compare value tag against bool
    je isinstance_bool  # True/False match the int bit too (bool subclasses int)
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare value tag against int
    je isinstance_int  # plain ints match only the int bit (1 is not a bool)
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare value tag against float
    je isinstance_float  # floats match only the float bit
    lea rcx, [rip + type_str]  # str tag?
    cmp rax, rcx  # compare value tag against str
    je isinstance_str  # strings match only the str bit
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx  # compare value tag against list
    je isinstance_list  # lists match only the list bit
    lea rcx, [rip + type_tuple]  # tuple tag?
    cmp rax, rcx  # compare value tag against tuple
    je isinstance_tuple  # tuples match only the tuple bit
    lea rcx, [rip + type_set]  # set tag?
    cmp rax, rcx  # compare value tag against set
    je isinstance_set  # sets match only the set bit
    jmp isinstance_false  # None, dicts (real or class instances: the tag
                          # cannot separate them, so dict is not admitted),
                          # ranges, and anything else never match
isinstance_bool:  # bool value: the int bit or the bool bit matches
    test r13, 3  # int 1 plus bool 2
    jnz isinstance_true  # either bit set: True
    jmp isinstance_false  # neither bit: False
isinstance_int:  # int value: only the int bit matches
    test r13, 1  # int 1
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_float:  # float value: only the float bit matches
    test r13, 4  # float 4
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_str:  # str value: only the str bit matches
    test r13, 8  # str 8
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_list:  # list value: only the list bit matches
    test r13, 16  # list 16
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_tuple:  # tuple value: only the tuple bit matches
    test r13, 32  # tuple 32
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_set:  # set value: only the set bit matches
    test r13, 64  # set 64
    jnz isinstance_true  # bit set: True
    jmp isinstance_false  # bit clear: False
isinstance_true:  # value matches: return the True singleton
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take a new owned ref (no-op inside, rax = True)
    jmp isinstance_ret  # join the exit
isinstance_false:  # value misses: return the False singleton
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take a new owned ref (no-op inside, rax = False)
isinstance_ret:  # rax holds the new owned bool
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned bool in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl enumerate_new
.type enumerate_new, @function
enumerate_new:  # rdi = borrowed iterable, rsi = borrowed start -> new owned list of pairs
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 32  # scratch: [rsp] pos index, [rsp+8] elem, [rsp+16] counter, [rsp+24] tuple
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov r12, rsi  # r12 keeps borrowed start
    mov rax, [r12 + 8]  # rax = start tag at offset 8
    lea rcx, [rip + type_int]  # int starts pass
    cmp rax, rcx  # compare start tag against int
    je enumerate_start_have  # plain int start, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0, like arithmetic
    cmp rax, rcx  # compare start tag against bool
    jne abort_type  # non-int starts are a TypeError, like CPython
enumerate_start_have:  # start is int-like
    mov r13, [r12 + 16]  # r13 = raw start value
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object (start dead: value lives in r13)
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    call list_new  # rax = new owned empty result list
    mov r12, rax  # r12 = owned result list
    xor r15d, r15d  # r15d zeroes raw position i
    jmp enumerate_test  # enter the pairing loop
enumerate_loop:  # pair position i with its element
    mov rdi, r15  # arg = raw position value
    call int_new  # rax = new owned position box
    mov [rsp], rax  # park owned position index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed position
    call unpack_getitem  # rax = new owned element i
    mov [rsp + 8], rax  # park owned element
    mov rax, r13  # rax = raw start value
    add rax, r15  # rax = counter = start + i
    jo abort_overflow  # absurd starts overflow instead of wrapping
    mov rdi, rax  # arg = raw counter value
    call int_new  # rax = new owned counter box
    mov [rsp + 16], rax  # park owned counter
    call tuple_new  # rax = new owned empty pair
    mov [rsp + 24], rax  # park owned pair
    mov rdi, [rsp + 24]  # arg1 = pair (helper borrows it)
    mov rsi, [rsp + 16]  # arg2 = counter (helper takes its own incref)
    call tuple_append  # pair grows to [counter]
    mov rdi, [rsp + 16]  # arg = owned counter, to release
    call aython_decref  # released; the pair keeps its own incref
    mov rdi, [rsp + 24]  # arg1 = pair (helper borrows it)
    mov rsi, [rsp + 8]  # arg2 = element (helper takes its own incref)
    call tuple_append  # pair grows to [counter, element]
    mov rdi, [rsp + 8]  # arg = owned element, to release
    call aython_decref  # released; the pair keeps its own incref
    mov rdi, r12  # arg1 = result list (helper borrows it)
    mov rsi, [rsp + 24]  # arg2 = pair (helper takes its own incref)
    call list_append  # result grows by one pair
    mov rdi, [rsp + 24]  # arg = owned pair, to release
    call aython_decref  # released; the result keeps its own incref
    mov rdi, [rsp]  # arg = owned position index, to release
    call aython_decref  # single-use index freed here
    inc r15  # advance raw position
enumerate_test:  # loop while i < count
    cmp r15, r14  # compare position against count
    jl enumerate_loop  # pair the next element
    mov rax, r12  # rax = owned list of pairs
    add rsp, 32  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned enumerate list in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl zip_new
.type zip_new, @function
zip_new:  # rdi/rsi = borrowed iterables -> new owned list of 2-tuples
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 32  # scratch: [rsp] index, [rsp+8] a-elem, [rsp+16] b-elem, [rsp+24] tuple
    mov rbx, rdi  # rbx keeps borrowed first iterable
    mov r12, rsi  # r12 keeps borrowed second iterable
    mov rdi, rbx  # arg = first iterable (helper borrows it)
    call obj_len  # rax = new owned first length (aborts TypeError)
    mov r13, rax  # r13 = owned first length object
    mov r14, [r13 + 16]  # r14 = raw first count
    mov rdi, r13  # arg = first length, to release
    call aython_decref  # released; the count lives in r14 now
    mov rdi, r12  # arg = second iterable (helper borrows it)
    call obj_len  # rax = new owned second length (aborts TypeError)
    mov r13, rax  # r13 = owned second length object
    mov rax, [r13 + 16]  # rax = raw second count
    cmp r14, rax  # which run is shorter?
    cmova r14, rax  # r14 = shared pair count (stops at the shortest)
    mov rdi, r13  # arg = second length, to release
    call aython_decref  # released; the count lives in r14 now
    call list_new  # rax = new owned empty result list
    mov r13, rax  # r13 = owned result list
    xor r15d, r15d  # r15d zeroes raw index i
    jmp zip_test  # enter the pairing loop
zip_loop:  # pair position i from both sides
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = first iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element from the first side
    mov [rsp + 8], rax  # park owned first element
    mov rdi, r12  # arg1 = second iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element from the second side
    mov [rsp + 16], rax  # park owned second element
    call tuple_new  # rax = new owned empty pair
    mov [rsp + 24], rax  # park owned pair
    mov rdi, [rsp + 24]  # arg1 = pair (helper borrows it)
    mov rsi, [rsp + 8]  # arg2 = first element (helper takes its own incref)
    call tuple_append  # pair grows to [first]
    mov rdi, [rsp + 8]  # arg = owned first element, to release
    call aython_decref  # released; the pair keeps its own incref
    mov rdi, [rsp + 24]  # arg1 = pair (helper borrows it)
    mov rsi, [rsp + 16]  # arg2 = second element (helper takes its own incref)
    call tuple_append  # pair grows to [first, second]
    mov rdi, [rsp + 16]  # arg = owned second element, to release
    call aython_decref  # released; the pair keeps its own incref
    mov rdi, r13  # arg1 = result list (helper borrows it)
    mov rsi, [rsp + 24]  # arg2 = pair (helper takes its own incref)
    call list_append  # result grows by one pair
    mov rdi, [rsp + 24]  # arg = owned pair, to release
    call aython_decref  # released; the result keeps its own incref
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    inc r15  # advance raw index
zip_test:  # loop while i < shared count
    cmp r15, r14  # compare index against count
    jl zip_loop  # pair the next position
    mov rax, r13  # rax = owned list of pairs
    add rsp, 32  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned zip list in rax

.p2align 4  # align helper to 16 bytes for fast fetch
.globl reversed_new
.type reversed_new, @function
reversed_new:  # rdi = borrowed iterable -> new owned reversed list
    push rbp  # save caller frame pointer
    mov rbp, rsp  # start our stack frame anchor
    push rbx  # save callee-saved rbx
    push r12  # save callee-saved r12
    push r13  # save callee-saved r13
    push r14  # save callee-saved r14
    push r15  # save callee-saved r15
    sub rsp, 16  # scratch: [rsp] index, [rsp+8] element
    mov rbx, rdi  # rbx keeps borrowed iterable
    mov rdi, rbx  # arg = iterable (helper borrows it)
    call obj_len  # rax = new owned length (aborts TypeError when unsized)
    mov r12, rax  # r12 = owned length object
    mov r14, [r12 + 16]  # r14 = raw element count
    mov rdi, r12  # arg = length object, to release
    call aython_decref  # released; the count lives in r14 now
    call list_new  # rax = new owned empty result list
    mov r13, rax  # r13 = owned result list
    mov r15, r14  # r15 = raw cursor starting at count
    dec r15  # cursor = count - 1 (last valid position)
    jmp reversed_test  # enter the backwards walk
reversed_loop:  # copy position cursor into the result
    mov rdi, r15  # arg = raw index value
    call int_new  # rax = new owned index box
    mov [rsp], rax  # park owned index
    mov rdi, rbx  # arg1 = iterable (helper borrows it)
    mov rsi, [rsp]  # arg2 = borrowed index
    call unpack_getitem  # rax = new owned element at cursor
    mov [rsp + 8], rax  # park owned element
    mov rdi, r13  # arg1 = result list (helper borrows it)
    mov rsi, [rsp + 8]  # arg2 = element (helper takes its own incref)
    call list_append  # result grows by one (reversed order)
    mov rdi, [rsp + 8]  # arg = owned element, to release
    call aython_decref  # released; the result keeps its own incref
    mov rdi, [rsp]  # arg = owned index, to release
    call aython_decref  # single-use index freed here
    dec r15  # move the cursor one step left
reversed_test:  # loop while cursor >= 0
    cmp r15, 0  # check cursor against zero
    jge reversed_loop  # copy the next position leftwards
    mov rax, r13  # rax = owned reversed result list (empty when input empty)
    add rsp, 16  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return new owned reversed list in rax

# ---- entry: arena_init + main ---------------------------------------------------------------
# crt calls main(argc, argv); both it and the leak probe's custom entry
# share arena_init, which stashes the args and mmaps the 64 MiB arena.
# main then calls the generated main_main and returns 0 to libc.
# main_main takes no arguments and returns nothing; generated code reads
# argv through the stashed globals instead of an argument.
.p2align 4  # align entry code
.globl arena_init  # shared entry helper, export it
.type arena_init, @function  # mark it as code for the linker
arena_init:  # entry: rdi = argc, rsi = argv (0, NULL when none)
    push rbp  # save the frame base (also aligns for mmap below)
    mov rbp, rsp  # frame base, restored before returning
    mov [rip + saved_argc], rdi  # stash argc for argv()
    mov [rip + saved_argv], rsi  # stash argv base for argv()
    xor edi, edi  # mmap hint address 0 lets libc choose
    mov rsi, 67108864  # ask for 64 MiB arena
    mov edx, 3  # prot read plus write
    mov ecx, 0x22  # private anonymous memory, no file behind it (4th libc arg)
    mov r8, -1  # no file descriptor for anonymous mmap
    xor r9d, r9d  # offset 0
    call mmap  # reserve the arena via libc; -1 (MAP_FAILED) on error
    cmp rax, -1  # libc signals failure with exactly -1, unlike raw -errno
    je abort_memory  # abort if mmap failed (noreturn: realigns itself)
    mov [rip + arena_base], rax  # remember arena start
    mov [rip + arena_ptr], rax  # bump pointer starts empty at base
    add rax, 67108864  # compute arena end as base plus size
    mov [rip + arena_end], rax  # remember arena limit
    pop rbp  # restore the caller's frame base
    ret  # back to main (or the probe entry) with the arena ready
.p2align 4  # align entry code
.globl main  # crt calls here, export it
.type main, @function  # mark entry as a function
main:  # libc entry point: rdi = argc, rsi = argv, returns the exit status
    push rbp  # save crt's frame base (entry rsp % 16 == 8, now aligned)
    mov rbp, rsp  # frame base for the program body
    call arena_init  # stash args, mmap the arena (rdi/rsi pass through)
    call main_main  # run the generated program body
    xor eax, eax  # return status 0: success, crt exits the process
    pop rbp  # restore crt's frame base
    ret  # back to crt, which exits the process

# ---- Slice: floats ---------------------------------------------------------------
# A float is a 24-byte header (refcnt/type/f64 payload), allocated from the
# 64 MiB arena with headers recycled through free_float_head (a separate
# 24-byte pool from ints, so the two never mix). Literals box the exact
# double bits; there is no small-value cache (CPython caches no floats).
#
# Promotion: every arithmetic helper below accepts borrowed int/bool/float
# operands (bools count as 1/0, like CPython). int op float and
# float op int both compute in f64 and return a float, exactly like
# CPython: 7 / 2 is 3.5, 7 // 2.0 is 3.0, True + 1.5 is 2.5. The int-only
# fast paths above run first; the float blocks validate the other side is
# numeric (a list or str on either side still aborts TypeError, like
# CPython: [1] * 2.0 and "a" * 2.0 are TypeErrors there too). Floats never
# abort OverflowError: overflow rounds to inf, like CPython (1e308 * 10).
# Zero divisors abort ZeroDivisionError, like CPython (1.0 / 0.0 raises;
# it does NOT produce inf). Comparisons across int/float are exact (no
# double-rounding in the verdict: 2**53+1 > 2.0**53 is True). Printing is
# shortest-round-trip repr via the Ryu port below, matching CPython byte
# for byte on every finite double (plus inf/-inf/nan and signed zero).
# Hashing follows CPython's _Py_HashDouble so int/float/bool keys agree:
# {1: 'a'}[1.0] hits, like CPython.
#
# What is NOT here: int()/float() conversions are refused by the frontend
# (no conversion builtins in the subset), and ** is refused with the other
# power forms. NaN hashing returns 0 (CPython 3.14 uses a pointer hash,
# which is nondeterministic across runs; ours is observable-equivalent
# because nan != nan, so lookups only hit on identical objects, which the
# dict fast path resolves by pointer before hashing).

.section .rodata  # float constants (8-byte aligned doubles)
.p2align 3  # align doubles to 8 bytes for movsd/movq loads
flt_one:  # 1.0 for the floordiv snap adjustment
    .quad 0x3ff0000000000000  # exact bits of 1.0
flt_half:  # 0.5 for the floordiv snap test (div - floor > 0.5)
    .quad 0x3fe0000000000000  # exact bits of 0.5
flt_sign:  # mask isolating the IEEE-754 sign bit
    .quad 0x8000000000000000  # bit 63 only
flt_nan:  # canonical quiet NaN for inf/nan floordiv/mod results
    .quad 0x7ff8000000000000  # sign 0, all-ones exponent, payload bit 51
flt_2p28:  # 2**28 for the float-hash mantissa fold (CPython processes 28 bits)
    .quad 0x41b0000000000000  # exact bits of 268435456.0
flt_2nm53:  # 2**-53 for subnormal hash normalization (mantissa into [0.5, 1))
    .quad 0x3ca0000000000000  # exact bits of 2**-53

# Ryu double power-of-5 split tables, taken row-for-row from ryu/d2s_full_table.h
# (ulfjack/ryu, Apache-2.0/Boost-1.0; see docs/core-design.md float printing).
# Each entry is one 128-bit factor as two u64 limbs, low first:
# SPLIT[i] scales by 5**i (e2 < 0 path), INV_SPLIT[q] divides by 5**q
# (e2 >= 0 path). To regenerate, copy each {lo, hi} pair in file order
# (SPLIT[0..325], INV_SPLIT[0..341]) into `.quad lo, hi` lines below.
.p2align 3  # 16-byte entries: two u64 limbs each, 8-byte loads stay aligned
.globl DOUBLE_POW5_SPLIT  # power table for the negative-exponent path
DOUBLE_POW5_SPLIT:  # 326 entries x 16 bytes
    .quad 0, 1152921504606846976  # 5**0 factor, limbs low/high
    .quad 0, 1441151880758558720  # 5**1 factor, limbs low/high
    .quad 0, 1801439850948198400  # 5**2 factor, limbs low/high
    .quad 0, 2251799813685248000  # 5**3 factor, limbs low/high
    .quad 0, 1407374883553280000  # 5**4 factor, limbs low/high
    .quad 0, 1759218604441600000  # 5**5 factor, limbs low/high
    .quad 0, 2199023255552000000  # 5**6 factor, limbs low/high
    .quad 0, 1374389534720000000  # 5**7 factor, limbs low/high
    .quad 0, 1717986918400000000  # 5**8 factor, limbs low/high
    .quad 0, 2147483648000000000  # 5**9 factor, limbs low/high
    .quad 0, 1342177280000000000  # 5**10 factor, limbs low/high
    .quad 0, 1677721600000000000  # 5**11 factor, limbs low/high
    .quad 0, 2097152000000000000  # 5**12 factor, limbs low/high
    .quad 0, 1310720000000000000  # 5**13 factor, limbs low/high
    .quad 0, 1638400000000000000  # 5**14 factor, limbs low/high
    .quad 0, 2048000000000000000  # 5**15 factor, limbs low/high
    .quad 0, 1280000000000000000  # 5**16 factor, limbs low/high
    .quad 0, 1600000000000000000  # 5**17 factor, limbs low/high
    .quad 0, 2000000000000000000  # 5**18 factor, limbs low/high
    .quad 0, 1250000000000000000  # 5**19 factor, limbs low/high
    .quad 0, 1562500000000000000  # 5**20 factor, limbs low/high
    .quad 0, 1953125000000000000  # 5**21 factor, limbs low/high
    .quad 0, 1220703125000000000  # 5**22 factor, limbs low/high
    .quad 0, 1525878906250000000  # 5**23 factor, limbs low/high
    .quad 0, 1907348632812500000  # 5**24 factor, limbs low/high
    .quad 0, 1192092895507812500  # 5**25 factor, limbs low/high
    .quad 0, 1490116119384765625  # 5**26 factor, limbs low/high
    .quad 4611686018427387904, 1862645149230957031  # 5**27 factor, limbs low/high
    .quad 9799832789158199296, 1164153218269348144  # 5**28 factor, limbs low/high
    .quad 12249790986447749120, 1455191522836685180  # 5**29 factor, limbs low/high
    .quad 15312238733059686400, 1818989403545856475  # 5**30 factor, limbs low/high
    .quad 14528612397897220096, 2273736754432320594  # 5**31 factor, limbs low/high
    .quad 13692068767113150464, 1421085471520200371  # 5**32 factor, limbs low/high
    .quad 12503399940464050176, 1776356839400250464  # 5**33 factor, limbs low/high
    .quad 15629249925580062720, 2220446049250313080  # 5**34 factor, limbs low/high
    .quad 9768281203487539200, 1387778780781445675  # 5**35 factor, limbs low/high
    .quad 7598665485932036096, 1734723475976807094  # 5**36 factor, limbs low/high
    .quad 274959820560269312, 2168404344971008868  # 5**37 factor, limbs low/high
    .quad 9395221924704944128, 1355252715606880542  # 5**38 factor, limbs low/high
    .quad 2520655369026404352, 1694065894508600678  # 5**39 factor, limbs low/high
    .quad 12374191248137781248, 2117582368135750847  # 5**40 factor, limbs low/high
    .quad 14651398557727195136, 1323488980084844279  # 5**41 factor, limbs low/high
    .quad 13702562178731606016, 1654361225106055349  # 5**42 factor, limbs low/high
    .quad 3293144668132343808, 2067951531382569187  # 5**43 factor, limbs low/high
    .quad 18199116482078572544, 1292469707114105741  # 5**44 factor, limbs low/high
    .quad 8913837547316051968, 1615587133892632177  # 5**45 factor, limbs low/high
    .quad 15753982952572452864, 2019483917365790221  # 5**46 factor, limbs low/high
    .quad 12152082354571476992, 1262177448353618888  # 5**47 factor, limbs low/high
    .quad 15190102943214346240, 1577721810442023610  # 5**48 factor, limbs low/high
    .quad 9764256642163156992, 1972152263052529513  # 5**49 factor, limbs low/high
    .quad 17631875447420442880, 1232595164407830945  # 5**50 factor, limbs low/high
    .quad 8204786253993389888, 1540743955509788682  # 5**51 factor, limbs low/high
    .quad 1032610780636961552, 1925929944387235853  # 5**52 factor, limbs low/high
    .quad 2951224747111794922, 1203706215242022408  # 5**53 factor, limbs low/high
    .quad 3689030933889743652, 1504632769052528010  # 5**54 factor, limbs low/high
    .quad 13834660704216955373, 1880790961315660012  # 5**55 factor, limbs low/high
    .quad 17870034976990372916, 1175494350822287507  # 5**56 factor, limbs low/high
    .quad 17725857702810578241, 1469367938527859384  # 5**57 factor, limbs low/high
    .quad 3710578054803671186, 1836709923159824231  # 5**58 factor, limbs low/high
    .quad 26536550077201078, 2295887403949780289  # 5**59 factor, limbs low/high
    .quad 11545800389866720434, 1434929627468612680  # 5**60 factor, limbs low/high
    .quad 14432250487333400542, 1793662034335765850  # 5**61 factor, limbs low/high
    .quad 8816941072311974870, 2242077542919707313  # 5**62 factor, limbs low/high
    .quad 17039803216263454053, 1401298464324817070  # 5**63 factor, limbs low/high
    .quad 12076381983474541759, 1751623080406021338  # 5**64 factor, limbs low/high
    .quad 5872105442488401391, 2189528850507526673  # 5**65 factor, limbs low/high
    .quad 15199280947623720629, 1368455531567204170  # 5**66 factor, limbs low/high
    .quad 9775729147674874978, 1710569414459005213  # 5**67 factor, limbs low/high
    .quad 16831347453020981627, 2138211768073756516  # 5**68 factor, limbs low/high
    .quad 1296220121283337709, 1336382355046097823  # 5**69 factor, limbs low/high
    .quad 15455333206886335848, 1670477943807622278  # 5**70 factor, limbs low/high
    .quad 10095794471753144002, 2088097429759527848  # 5**71 factor, limbs low/high
    .quad 6309871544845715001, 1305060893599704905  # 5**72 factor, limbs low/high
    .quad 12499025449484531656, 1631326116999631131  # 5**73 factor, limbs low/high
    .quad 11012095793428276666, 2039157646249538914  # 5**74 factor, limbs low/high
    .quad 11494245889320060820, 1274473528905961821  # 5**75 factor, limbs low/high
    .quad 532749306367912313, 1593091911132452277  # 5**76 factor, limbs low/high
    .quad 5277622651387278295, 1991364888915565346  # 5**77 factor, limbs low/high
    .quad 7910200175544436838, 1244603055572228341  # 5**78 factor, limbs low/high
    .quad 14499436237857933952, 1555753819465285426  # 5**79 factor, limbs low/high
    .quad 8900923260467641632, 1944692274331606783  # 5**80 factor, limbs low/high
    .quad 12480606065433357876, 1215432671457254239  # 5**81 factor, limbs low/high
    .quad 10989071563364309441, 1519290839321567799  # 5**82 factor, limbs low/high
    .quad 9124653435777998898, 1899113549151959749  # 5**83 factor, limbs low/high
    .quad 8008751406574943263, 1186945968219974843  # 5**84 factor, limbs low/high
    .quad 5399253239791291175, 1483682460274968554  # 5**85 factor, limbs low/high
    .quad 15972438586593889776, 1854603075343710692  # 5**86 factor, limbs low/high
    .quad 759402079766405302, 1159126922089819183  # 5**87 factor, limbs low/high
    .quad 14784310654990170340, 1448908652612273978  # 5**88 factor, limbs low/high
    .quad 9257016281882937117, 1811135815765342473  # 5**89 factor, limbs low/high
    .quad 16182956370781059300, 2263919769706678091  # 5**90 factor, limbs low/high
    .quad 7808504722524468110, 1414949856066673807  # 5**91 factor, limbs low/high
    .quad 5148944884728197234, 1768687320083342259  # 5**92 factor, limbs low/high
    .quad 1824495087482858639, 2210859150104177824  # 5**93 factor, limbs low/high
    .quad 1140309429676786649, 1381786968815111140  # 5**94 factor, limbs low/high
    .quad 1425386787095983311, 1727233711018888925  # 5**95 factor, limbs low/high
    .quad 6393419502297367043, 2159042138773611156  # 5**96 factor, limbs low/high
    .quad 13219259225790630210, 1349401336733506972  # 5**97 factor, limbs low/high
    .quad 16524074032238287762, 1686751670916883715  # 5**98 factor, limbs low/high
    .quad 16043406521870471799, 2108439588646104644  # 5**99 factor, limbs low/high
    .quad 803757039314269066, 1317774742903815403  # 5**100 factor, limbs low/high
    .quad 14839754354425000045, 1647218428629769253  # 5**101 factor, limbs low/high
    .quad 4714634887749086344, 2059023035787211567  # 5**102 factor, limbs low/high
    .quad 9864175832484260821, 1286889397367007229  # 5**103 factor, limbs low/high
    .quad 16941905809032713930, 1608611746708759036  # 5**104 factor, limbs low/high
    .quad 2730638187581340797, 2010764683385948796  # 5**105 factor, limbs low/high
    .quad 10930020904093113806, 1256727927116217997  # 5**106 factor, limbs low/high
    .quad 18274212148543780162, 1570909908895272496  # 5**107 factor, limbs low/high
    .quad 4396021111970173586, 1963637386119090621  # 5**108 factor, limbs low/high
    .quad 5053356204195052443, 1227273366324431638  # 5**109 factor, limbs low/high
    .quad 15540067292098591362, 1534091707905539547  # 5**110 factor, limbs low/high
    .quad 14813398096695851299, 1917614634881924434  # 5**111 factor, limbs low/high
    .quad 13870059828862294966, 1198509146801202771  # 5**112 factor, limbs low/high
    .quad 12725888767650480803, 1498136433501503464  # 5**113 factor, limbs low/high
    .quad 15907360959563101004, 1872670541876879330  # 5**114 factor, limbs low/high
    .quad 14553786618154326031, 1170419088673049581  # 5**115 factor, limbs low/high
    .quad 4357175217410743827, 1463023860841311977  # 5**116 factor, limbs low/high
    .quad 10058155040190817688, 1828779826051639971  # 5**117 factor, limbs low/high
    .quad 7961007781811134206, 2285974782564549964  # 5**118 factor, limbs low/high
    .quad 14199001900486734687, 1428734239102843727  # 5**119 factor, limbs low/high
    .quad 13137066357181030455, 1785917798878554659  # 5**120 factor, limbs low/high
    .quad 11809646928048900164, 2232397248598193324  # 5**121 factor, limbs low/high
    .quad 16604401366885338411, 1395248280373870827  # 5**122 factor, limbs low/high
    .quad 16143815690179285109, 1744060350467338534  # 5**123 factor, limbs low/high
    .quad 10956397575869330579, 2180075438084173168  # 5**124 factor, limbs low/high
    .quad 6847748484918331612, 1362547148802608230  # 5**125 factor, limbs low/high
    .quad 17783057643002690323, 1703183936003260287  # 5**126 factor, limbs low/high
    .quad 17617136035325974999, 2128979920004075359  # 5**127 factor, limbs low/high
    .quad 17928239049719816230, 1330612450002547099  # 5**128 factor, limbs low/high
    .quad 17798612793722382384, 1663265562503183874  # 5**129 factor, limbs low/high
    .quad 13024893955298202172, 2079081953128979843  # 5**130 factor, limbs low/high
    .quad 5834715712847682405, 1299426220705612402  # 5**131 factor, limbs low/high
    .quad 16516766677914378815, 1624282775882015502  # 5**132 factor, limbs low/high
    .quad 11422586310538197711, 2030353469852519378  # 5**133 factor, limbs low/high
    .quad 11750802462513761473, 1268970918657824611  # 5**134 factor, limbs low/high
    .quad 10076817059714813937, 1586213648322280764  # 5**135 factor, limbs low/high
    .quad 12596021324643517422, 1982767060402850955  # 5**136 factor, limbs low/high
    .quad 5566670318688504437, 1239229412751781847  # 5**137 factor, limbs low/high
    .quad 2346651879933242642, 1549036765939727309  # 5**138 factor, limbs low/high
    .quad 7545000868343941206, 1936295957424659136  # 5**139 factor, limbs low/high
    .quad 4715625542714963254, 1210184973390411960  # 5**140 factor, limbs low/high
    .quad 5894531928393704067, 1512731216738014950  # 5**141 factor, limbs low/high
    .quad 16591536947346905892, 1890914020922518687  # 5**142 factor, limbs low/high
    .quad 17287239619732898039, 1181821263076574179  # 5**143 factor, limbs low/high
    .quad 16997363506238734644, 1477276578845717724  # 5**144 factor, limbs low/high
    .quad 2799960309088866689, 1846595723557147156  # 5**145 factor, limbs low/high
    .quad 10973347230035317489, 1154122327223216972  # 5**146 factor, limbs low/high
    .quad 13716684037544146861, 1442652909029021215  # 5**147 factor, limbs low/high
    .quad 12534169028502795672, 1803316136286276519  # 5**148 factor, limbs low/high
    .quad 11056025267201106687, 2254145170357845649  # 5**149 factor, limbs low/high
    .quad 18439230838069161439, 1408840731473653530  # 5**150 factor, limbs low/high
    .quad 13825666510731675991, 1761050914342066913  # 5**151 factor, limbs low/high
    .quad 3447025083132431277, 2201313642927583642  # 5**152 factor, limbs low/high
    .quad 6766076695385157452, 1375821026829739776  # 5**153 factor, limbs low/high
    .quad 8457595869231446815, 1719776283537174720  # 5**154 factor, limbs low/high
    .quad 10571994836539308519, 2149720354421468400  # 5**155 factor, limbs low/high
    .quad 6607496772837067824, 1343575221513417750  # 5**156 factor, limbs low/high
    .quad 17482743002901110588, 1679469026891772187  # 5**157 factor, limbs low/high
    .quad 17241742735199000331, 2099336283614715234  # 5**158 factor, limbs low/high
    .quad 15387775227926763111, 1312085177259197021  # 5**159 factor, limbs low/high
    .quad 5399660979626290177, 1640106471573996277  # 5**160 factor, limbs low/high
    .quad 11361262242960250625, 2050133089467495346  # 5**161 factor, limbs low/high
    .quad 11712474920277544544, 1281333180917184591  # 5**162 factor, limbs low/high
    .quad 10028907631919542777, 1601666476146480739  # 5**163 factor, limbs low/high
    .quad 7924448521472040567, 2002083095183100924  # 5**164 factor, limbs low/high
    .quad 14176152362774801162, 1251301934489438077  # 5**165 factor, limbs low/high
    .quad 3885132398186337741, 1564127418111797597  # 5**166 factor, limbs low/high
    .quad 9468101516160310080, 1955159272639746996  # 5**167 factor, limbs low/high
    .quad 15140935484454969608, 1221974545399841872  # 5**168 factor, limbs low/high
    .quad 479425281859160394, 1527468181749802341  # 5**169 factor, limbs low/high
    .quad 5210967620751338397, 1909335227187252926  # 5**170 factor, limbs low/high
    .quad 17091912818251750210, 1193334516992033078  # 5**171 factor, limbs low/high
    .quad 12141518985959911954, 1491668146240041348  # 5**172 factor, limbs low/high
    .quad 15176898732449889943, 1864585182800051685  # 5**173 factor, limbs low/high
    .quad 11791404716994875166, 1165365739250032303  # 5**174 factor, limbs low/high
    .quad 10127569877816206054, 1456707174062540379  # 5**175 factor, limbs low/high
    .quad 8047776328842869663, 1820883967578175474  # 5**176 factor, limbs low/high
    .quad 836348374198811271, 2276104959472719343  # 5**177 factor, limbs low/high
    .quad 7440246761515338900, 1422565599670449589  # 5**178 factor, limbs low/high
    .quad 13911994470321561530, 1778206999588061986  # 5**179 factor, limbs low/high
    .quad 8166621051047176104, 2222758749485077483  # 5**180 factor, limbs low/high
    .quad 2798295147690791113, 1389224218428173427  # 5**181 factor, limbs low/high
    .quad 17332926989895652603, 1736530273035216783  # 5**182 factor, limbs low/high
    .quad 17054472718942177850, 2170662841294020979  # 5**183 factor, limbs low/high
    .quad 8353202440125167204, 1356664275808763112  # 5**184 factor, limbs low/high
    .quad 10441503050156459005, 1695830344760953890  # 5**185 factor, limbs low/high
    .quad 3828506775840797949, 2119787930951192363  # 5**186 factor, limbs low/high
    .quad 86973725686804766, 1324867456844495227  # 5**187 factor, limbs low/high
    .quad 13943775212390669669, 1656084321055619033  # 5**188 factor, limbs low/high
    .quad 3594660960206173375, 2070105401319523792  # 5**189 factor, limbs low/high
    .quad 2246663100128858359, 1293815875824702370  # 5**190 factor, limbs low/high
    .quad 12031700912015848757, 1617269844780877962  # 5**191 factor, limbs low/high
    .quad 5816254103165035138, 2021587305976097453  # 5**192 factor, limbs low/high
    .quad 5941001823691840913, 1263492066235060908  # 5**193 factor, limbs low/high
    .quad 7426252279614801142, 1579365082793826135  # 5**194 factor, limbs low/high
    .quad 4671129331091113523, 1974206353492282669  # 5**195 factor, limbs low/high
    .quad 5225298841145639904, 1233878970932676668  # 5**196 factor, limbs low/high
    .quad 6531623551432049880, 1542348713665845835  # 5**197 factor, limbs low/high
    .quad 3552843420862674446, 1927935892082307294  # 5**198 factor, limbs low/high
    .quad 16055585193321335241, 1204959932551442058  # 5**199 factor, limbs low/high
    .quad 10846109454796893243, 1506199915689302573  # 5**200 factor, limbs low/high
    .quad 18169322836923504458, 1882749894611628216  # 5**201 factor, limbs low/high
    .quad 11355826773077190286, 1176718684132267635  # 5**202 factor, limbs low/high
    .quad 9583097447919099954, 1470898355165334544  # 5**203 factor, limbs low/high
    .quad 11978871809898874942, 1838622943956668180  # 5**204 factor, limbs low/high
    .quad 14973589762373593678, 2298278679945835225  # 5**205 factor, limbs low/high
    .quad 2440964573842414192, 1436424174966147016  # 5**206 factor, limbs low/high
    .quad 3051205717303017741, 1795530218707683770  # 5**207 factor, limbs low/high
    .quad 13037379183483547984, 2244412773384604712  # 5**208 factor, limbs low/high
    .quad 8148361989677217490, 1402757983365377945  # 5**209 factor, limbs low/high
    .quad 14797138505523909766, 1753447479206722431  # 5**210 factor, limbs low/high
    .quad 13884737113477499304, 2191809349008403039  # 5**211 factor, limbs low/high
    .quad 15595489723564518921, 1369880843130251899  # 5**212 factor, limbs low/high
    .quad 14882676136028260747, 1712351053912814874  # 5**213 factor, limbs low/high
    .quad 9379973133180550126, 2140438817391018593  # 5**214 factor, limbs low/high
    .quad 17391698254306313589, 1337774260869386620  # 5**215 factor, limbs low/high
    .quad 3292878744173340370, 1672217826086733276  # 5**216 factor, limbs low/high
    .quad 4116098430216675462, 2090272282608416595  # 5**217 factor, limbs low/high
    .quad 266718509671728212, 1306420176630260372  # 5**218 factor, limbs low/high
    .quad 333398137089660265, 1633025220787825465  # 5**219 factor, limbs low/high
    .quad 5028433689789463235, 2041281525984781831  # 5**220 factor, limbs low/high
    .quad 10060300083759496378, 1275800953740488644  # 5**221 factor, limbs low/high
    .quad 12575375104699370472, 1594751192175610805  # 5**222 factor, limbs low/high
    .quad 1884160825592049379, 1993438990219513507  # 5**223 factor, limbs low/high
    .quad 17318501580490888525, 1245899368887195941  # 5**224 factor, limbs low/high
    .quad 7813068920331446945, 1557374211108994927  # 5**225 factor, limbs low/high
    .quad 5154650131986920777, 1946717763886243659  # 5**226 factor, limbs low/high
    .quad 915813323278131534, 1216698602428902287  # 5**227 factor, limbs low/high
    .quad 14979824709379828129, 1520873253036127858  # 5**228 factor, limbs low/high
    .quad 9501408849870009354, 1901091566295159823  # 5**229 factor, limbs low/high
    .quad 12855909558809837702, 1188182228934474889  # 5**230 factor, limbs low/high
    .quad 2234828893230133415, 1485227786168093612  # 5**231 factor, limbs low/high
    .quad 2793536116537666769, 1856534732710117015  # 5**232 factor, limbs low/high
    .quad 8663489100477123587, 1160334207943823134  # 5**233 factor, limbs low/high
    .quad 1605989338741628675, 1450417759929778918  # 5**234 factor, limbs low/high
    .quad 11230858710281811652, 1813022199912223647  # 5**235 factor, limbs low/high
    .quad 9426887369424876662, 2266277749890279559  # 5**236 factor, limbs low/high
    .quad 12809333633531629769, 1416423593681424724  # 5**237 factor, limbs low/high
    .quad 16011667041914537212, 1770529492101780905  # 5**238 factor, limbs low/high
    .quad 6179525747111007803, 2213161865127226132  # 5**239 factor, limbs low/high
    .quad 13085575628799155685, 1383226165704516332  # 5**240 factor, limbs low/high
    .quad 16356969535998944606, 1729032707130645415  # 5**241 factor, limbs low/high
    .quad 15834525901571292854, 2161290883913306769  # 5**242 factor, limbs low/high
    .quad 2979049660840976177, 1350806802445816731  # 5**243 factor, limbs low/high
    .quad 17558870131333383934, 1688508503057270913  # 5**244 factor, limbs low/high
    .quad 8113529608884566205, 2110635628821588642  # 5**245 factor, limbs low/high
    .quad 9682642023980241782, 1319147268013492901  # 5**246 factor, limbs low/high
    .quad 16714988548402690132, 1648934085016866126  # 5**247 factor, limbs low/high
    .quad 11670363648648586857, 2061167606271082658  # 5**248 factor, limbs low/high
    .quad 11905663298832754689, 1288229753919426661  # 5**249 factor, limbs low/high
    .quad 1047021068258779650, 1610287192399283327  # 5**250 factor, limbs low/high
    .quad 15143834390605638274, 2012858990499104158  # 5**251 factor, limbs low/high
    .quad 4853210475701136017, 1258036869061940099  # 5**252 factor, limbs low/high
    .quad 1454827076199032118, 1572546086327425124  # 5**253 factor, limbs low/high
    .quad 1818533845248790147, 1965682607909281405  # 5**254 factor, limbs low/high
    .quad 3442426662494187794, 1228551629943300878  # 5**255 factor, limbs low/high
    .quad 13526405364972510550, 1535689537429126097  # 5**256 factor, limbs low/high
    .quad 3072948650933474476, 1919611921786407622  # 5**257 factor, limbs low/high
    .quad 15755650962115585259, 1199757451116504763  # 5**258 factor, limbs low/high
    .quad 15082877684217093670, 1499696813895630954  # 5**259 factor, limbs low/high
    .quad 9630225068416591280, 1874621017369538693  # 5**260 factor, limbs low/high
    .quad 8324733676974063502, 1171638135855961683  # 5**261 factor, limbs low/high
    .quad 5794231077790191473, 1464547669819952104  # 5**262 factor, limbs low/high
    .quad 7242788847237739342, 1830684587274940130  # 5**263 factor, limbs low/high
    .quad 18276858095901949986, 2288355734093675162  # 5**264 factor, limbs low/high
    .quad 16034722328366106645, 1430222333808546976  # 5**265 factor, limbs low/high
    .quad 1596658836748081690, 1787777917260683721  # 5**266 factor, limbs low/high
    .quad 6607509564362490017, 2234722396575854651  # 5**267 factor, limbs low/high
    .quad 1823850468512862308, 1396701497859909157  # 5**268 factor, limbs low/high
    .quad 6891499104068465790, 1745876872324886446  # 5**269 factor, limbs low/high
    .quad 17837745916940358045, 2182346090406108057  # 5**270 factor, limbs low/high
    .quad 4231062170446641922, 1363966306503817536  # 5**271 factor, limbs low/high
    .quad 5288827713058302403, 1704957883129771920  # 5**272 factor, limbs low/high
    .quad 6611034641322878003, 2131197353912214900  # 5**273 factor, limbs low/high
    .quad 13355268687681574560, 1331998346195134312  # 5**274 factor, limbs low/high
    .quad 16694085859601968200, 1664997932743917890  # 5**275 factor, limbs low/high
    .quad 11644235287647684442, 2081247415929897363  # 5**276 factor, limbs low/high
    .quad 4971804045566108824, 1300779634956185852  # 5**277 factor, limbs low/high
    .quad 6214755056957636030, 1625974543695232315  # 5**278 factor, limbs low/high
    .quad 3156757802769657134, 2032468179619040394  # 5**279 factor, limbs low/high
    .quad 6584659645158423613, 1270292612261900246  # 5**280 factor, limbs low/high
    .quad 17454196593302805324, 1587865765327375307  # 5**281 factor, limbs low/high
    .quad 17206059723201118751, 1984832206659219134  # 5**282 factor, limbs low/high
    .quad 6142101308573311315, 1240520129162011959  # 5**283 factor, limbs low/high
    .quad 3065940617289251240, 1550650161452514949  # 5**284 factor, limbs low/high
    .quad 8444111790038951954, 1938312701815643686  # 5**285 factor, limbs low/high
    .quad 665883850346957067, 1211445438634777304  # 5**286 factor, limbs low/high
    .quad 832354812933696334, 1514306798293471630  # 5**287 factor, limbs low/high
    .quad 10263815553021896226, 1892883497866839537  # 5**288 factor, limbs low/high
    .quad 17944099766707154901, 1183052186166774710  # 5**289 factor, limbs low/high
    .quad 13206752671529167818, 1478815232708468388  # 5**290 factor, limbs low/high
    .quad 16508440839411459773, 1848519040885585485  # 5**291 factor, limbs low/high
    .quad 12623618533845856310, 1155324400553490928  # 5**292 factor, limbs low/high
    .quad 15779523167307320387, 1444155500691863660  # 5**293 factor, limbs low/high
    .quad 1277659885424598868, 1805194375864829576  # 5**294 factor, limbs low/high
    .quad 1597074856780748586, 2256492969831036970  # 5**295 factor, limbs low/high
    .quad 5609857803915355770, 1410308106144398106  # 5**296 factor, limbs low/high
    .quad 16235694291748970521, 1762885132680497632  # 5**297 factor, limbs low/high
    .quad 1847873790976661535, 2203606415850622041  # 5**298 factor, limbs low/high
    .quad 12684136165428883219, 1377254009906638775  # 5**299 factor, limbs low/high
    .quad 11243484188358716120, 1721567512383298469  # 5**300 factor, limbs low/high
    .quad 219297180166231438, 2151959390479123087  # 5**301 factor, limbs low/high
    .quad 7054589765244976505, 1344974619049451929  # 5**302 factor, limbs low/high
    .quad 13429923224983608535, 1681218273811814911  # 5**303 factor, limbs low/high
    .quad 12175718012802122765, 2101522842264768639  # 5**304 factor, limbs low/high
    .quad 14527352785642408584, 1313451776415480399  # 5**305 factor, limbs low/high
    .quad 13547504963625622826, 1641814720519350499  # 5**306 factor, limbs low/high
    .quad 12322695186104640628, 2052268400649188124  # 5**307 factor, limbs low/high
    .quad 16925056528170176201, 1282667750405742577  # 5**308 factor, limbs low/high
    .quad 7321262604930556539, 1603334688007178222  # 5**309 factor, limbs low/high
    .quad 18374950293017971482, 2004168360008972777  # 5**310 factor, limbs low/high
    .quad 4566814905495150320, 1252605225005607986  # 5**311 factor, limbs low/high
    .quad 14931890668723713708, 1565756531257009982  # 5**312 factor, limbs low/high
    .quad 9441491299049866327, 1957195664071262478  # 5**313 factor, limbs low/high
    .quad 1289246043478778550, 1223247290044539049  # 5**314 factor, limbs low/high
    .quad 6223243572775861092, 1529059112555673811  # 5**315 factor, limbs low/high
    .quad 3167368447542438461, 1911323890694592264  # 5**316 factor, limbs low/high
    .quad 1979605279714024038, 1194577431684120165  # 5**317 factor, limbs low/high
    .quad 7086192618069917952, 1493221789605150206  # 5**318 factor, limbs low/high
    .quad 18081112809442173248, 1866527237006437757  # 5**319 factor, limbs low/high
    .quad 13606538515115052232, 1166579523129023598  # 5**320 factor, limbs low/high
    .quad 7784801107039039482, 1458224403911279498  # 5**321 factor, limbs low/high
    .quad 507629346944023544, 1822780504889099373  # 5**322 factor, limbs low/high
    .quad 5246222702107417334, 2278475631111374216  # 5**323 factor, limbs low/high
    .quad 3278889188817135834, 1424047269444608885  # 5**324 factor, limbs low/high
    .quad 8710297504448807696, 1780059086805761106  # 5**325 factor, limbs low/high
.globl DOUBLE_POW5_INV_SPLIT  # inverse table for the non-negative path
DOUBLE_POW5_INV_SPLIT:  # 342 entries x 16 bytes
    .quad 1, 2305843009213693952  # 5**-0 factor, limbs low/high
    .quad 11068046444225730970, 1844674407370955161  # 5**-1 factor, limbs low/high
    .quad 5165088340638674453, 1475739525896764129  # 5**-2 factor, limbs low/high
    .quad 7821419487252849886, 1180591620717411303  # 5**-3 factor, limbs low/high
    .quad 8824922364862649494, 1888946593147858085  # 5**-4 factor, limbs low/high
    .quad 7059937891890119595, 1511157274518286468  # 5**-5 factor, limbs low/high
    .quad 13026647942995916322, 1208925819614629174  # 5**-6 factor, limbs low/high
    .quad 9774590264567735146, 1934281311383406679  # 5**-7 factor, limbs low/high
    .quad 11509021026396098440, 1547425049106725343  # 5**-8 factor, limbs low/high
    .quad 16585914450600699399, 1237940039285380274  # 5**-9 factor, limbs low/high
    .quad 15469416676735388068, 1980704062856608439  # 5**-10 factor, limbs low/high
    .quad 16064882156130220778, 1584563250285286751  # 5**-11 factor, limbs low/high
    .quad 9162556910162266299, 1267650600228229401  # 5**-12 factor, limbs low/high
    .quad 7281393426775805432, 2028240960365167042  # 5**-13 factor, limbs low/high
    .quad 16893161185646375315, 1622592768292133633  # 5**-14 factor, limbs low/high
    .quad 2446482504291369283, 1298074214633706907  # 5**-15 factor, limbs low/high
    .quad 7603720821608101175, 2076918743413931051  # 5**-16 factor, limbs low/high
    .quad 2393627842544570617, 1661534994731144841  # 5**-17 factor, limbs low/high
    .quad 16672297533003297786, 1329227995784915872  # 5**-18 factor, limbs low/high
    .quad 11918280793837635165, 2126764793255865396  # 5**-19 factor, limbs low/high
    .quad 5845275820328197809, 1701411834604692317  # 5**-20 factor, limbs low/high
    .quad 15744267100488289217, 1361129467683753853  # 5**-21 factor, limbs low/high
    .quad 3054734472329800808, 2177807148294006166  # 5**-22 factor, limbs low/high
    .quad 17201182836831481939, 1742245718635204932  # 5**-23 factor, limbs low/high
    .quad 6382248639981364905, 1393796574908163946  # 5**-24 factor, limbs low/high
    .quad 2832900194486363201, 2230074519853062314  # 5**-25 factor, limbs low/high
    .quad 5955668970331000884, 1784059615882449851  # 5**-26 factor, limbs low/high
    .quad 1075186361522890384, 1427247692705959881  # 5**-27 factor, limbs low/high
    .quad 12788344622662355584, 2283596308329535809  # 5**-28 factor, limbs low/high
    .quad 13920024512871794791, 1826877046663628647  # 5**-29 factor, limbs low/high
    .quad 3757321980813615186, 1461501637330902918  # 5**-30 factor, limbs low/high
    .quad 10384555214134712795, 1169201309864722334  # 5**-31 factor, limbs low/high
    .quad 5547241898389809503, 1870722095783555735  # 5**-32 factor, limbs low/high
    .quad 4437793518711847602, 1496577676626844588  # 5**-33 factor, limbs low/high
    .quad 10928932444453298728, 1197262141301475670  # 5**-34 factor, limbs low/high
    .quad 17486291911125277965, 1915619426082361072  # 5**-35 factor, limbs low/high
    .quad 6610335899416401726, 1532495540865888858  # 5**-36 factor, limbs low/high
    .quad 12666966349016942027, 1225996432692711086  # 5**-37 factor, limbs low/high
    .quad 12888448528943286597, 1961594292308337738  # 5**-38 factor, limbs low/high
    .quad 17689456452638449924, 1569275433846670190  # 5**-39 factor, limbs low/high
    .quad 14151565162110759939, 1255420347077336152  # 5**-40 factor, limbs low/high
    .quad 7885109000409574610, 2008672555323737844  # 5**-41 factor, limbs low/high
    .quad 9997436015069570011, 1606938044258990275  # 5**-42 factor, limbs low/high
    .quad 7997948812055656009, 1285550435407192220  # 5**-43 factor, limbs low/high
    .quad 12796718099289049614, 2056880696651507552  # 5**-44 factor, limbs low/high
    .quad 2858676849947419045, 1645504557321206042  # 5**-45 factor, limbs low/high
    .quad 13354987924183666206, 1316403645856964833  # 5**-46 factor, limbs low/high
    .quad 17678631863951955605, 2106245833371143733  # 5**-47 factor, limbs low/high
    .quad 3074859046935833515, 1684996666696914987  # 5**-48 factor, limbs low/high
    .quad 13527933681774397782, 1347997333357531989  # 5**-49 factor, limbs low/high
    .quad 10576647446613305481, 2156795733372051183  # 5**-50 factor, limbs low/high
    .quad 15840015586774465031, 1725436586697640946  # 5**-51 factor, limbs low/high
    .quad 8982663654677661702, 1380349269358112757  # 5**-52 factor, limbs low/high
    .quad 18061610662226169046, 2208558830972980411  # 5**-53 factor, limbs low/high
    .quad 10759939715039024913, 1766847064778384329  # 5**-54 factor, limbs low/high
    .quad 12297300586773130254, 1413477651822707463  # 5**-55 factor, limbs low/high
    .quad 15986332124095098083, 2261564242916331941  # 5**-56 factor, limbs low/high
    .quad 9099716884534168143, 1809251394333065553  # 5**-57 factor, limbs low/high
    .quad 14658471137111155161, 1447401115466452442  # 5**-58 factor, limbs low/high
    .quad 4348079280205103483, 1157920892373161954  # 5**-59 factor, limbs low/high
    .quad 14335624477811986218, 1852673427797059126  # 5**-60 factor, limbs low/high
    .quad 7779150767507678651, 1482138742237647301  # 5**-61 factor, limbs low/high
    .quad 2533971799264232598, 1185710993790117841  # 5**-62 factor, limbs low/high
    .quad 15122401323048503126, 1897137590064188545  # 5**-63 factor, limbs low/high
    .quad 12097921058438802501, 1517710072051350836  # 5**-64 factor, limbs low/high
    .quad 5988988032009131678, 1214168057641080669  # 5**-65 factor, limbs low/high
    .quad 16961078480698431330, 1942668892225729070  # 5**-66 factor, limbs low/high
    .quad 13568862784558745064, 1554135113780583256  # 5**-67 factor, limbs low/high
    .quad 7165741412905085728, 1243308091024466605  # 5**-68 factor, limbs low/high
    .quad 11465186260648137165, 1989292945639146568  # 5**-69 factor, limbs low/high
    .quad 16550846638002330379, 1591434356511317254  # 5**-70 factor, limbs low/high
    .quad 16930026125143774626, 1273147485209053803  # 5**-71 factor, limbs low/high
    .quad 4951948911778577463, 2037035976334486086  # 5**-72 factor, limbs low/high
    .quad 272210314680951647, 1629628781067588869  # 5**-73 factor, limbs low/high
    .quad 3907117066486671641, 1303703024854071095  # 5**-74 factor, limbs low/high
    .quad 6251387306378674625, 2085924839766513752  # 5**-75 factor, limbs low/high
    .quad 16069156289328670670, 1668739871813211001  # 5**-76 factor, limbs low/high
    .quad 9165976216721026213, 1334991897450568801  # 5**-77 factor, limbs low/high
    .quad 7286864317269821294, 2135987035920910082  # 5**-78 factor, limbs low/high
    .quad 16897537898041588005, 1708789628736728065  # 5**-79 factor, limbs low/high
    .quad 13518030318433270404, 1367031702989382452  # 5**-80 factor, limbs low/high
    .quad 6871453250525591353, 2187250724783011924  # 5**-81 factor, limbs low/high
    .quad 9186511415162383406, 1749800579826409539  # 5**-82 factor, limbs low/high
    .quad 11038557946871817048, 1399840463861127631  # 5**-83 factor, limbs low/high
    .quad 10282995085511086630, 2239744742177804210  # 5**-84 factor, limbs low/high
    .quad 8226396068408869304, 1791795793742243368  # 5**-85 factor, limbs low/high
    .quad 13959814484210916090, 1433436634993794694  # 5**-86 factor, limbs low/high
    .quad 11267656730511734774, 2293498615990071511  # 5**-87 factor, limbs low/high
    .quad 5324776569667477496, 1834798892792057209  # 5**-88 factor, limbs low/high
    .quad 7949170070475892320, 1467839114233645767  # 5**-89 factor, limbs low/high
    .quad 17427382500606444826, 1174271291386916613  # 5**-90 factor, limbs low/high
    .quad 5747719112518849781, 1878834066219066582  # 5**-91 factor, limbs low/high
    .quad 15666221734240810795, 1503067252975253265  # 5**-92 factor, limbs low/high
    .quad 12532977387392648636, 1202453802380202612  # 5**-93 factor, limbs low/high
    .quad 5295368560860596524, 1923926083808324180  # 5**-94 factor, limbs low/high
    .quad 4236294848688477220, 1539140867046659344  # 5**-95 factor, limbs low/high
    .quad 7078384693692692099, 1231312693637327475  # 5**-96 factor, limbs low/high
    .quad 11325415509908307358, 1970100309819723960  # 5**-97 factor, limbs low/high
    .quad 9060332407926645887, 1576080247855779168  # 5**-98 factor, limbs low/high
    .quad 14626963555825137356, 1260864198284623334  # 5**-99 factor, limbs low/high
    .quad 12335095245094488799, 2017382717255397335  # 5**-100 factor, limbs low/high
    .quad 9868076196075591040, 1613906173804317868  # 5**-101 factor, limbs low/high
    .quad 15273158586344293478, 1291124939043454294  # 5**-102 factor, limbs low/high
    .quad 13369007293925138595, 2065799902469526871  # 5**-103 factor, limbs low/high
    .quad 7005857020398200553, 1652639921975621497  # 5**-104 factor, limbs low/high
    .quad 16672732060544291412, 1322111937580497197  # 5**-105 factor, limbs low/high
    .quad 11918976037903224966, 2115379100128795516  # 5**-106 factor, limbs low/high
    .quad 5845832015580669650, 1692303280103036413  # 5**-107 factor, limbs low/high
    .quad 12055363241948356366, 1353842624082429130  # 5**-108 factor, limbs low/high
    .quad 841837113407818570, 2166148198531886609  # 5**-109 factor, limbs low/high
    .quad 4362818505468165179, 1732918558825509287  # 5**-110 factor, limbs low/high
    .quad 14558301248600263113, 1386334847060407429  # 5**-111 factor, limbs low/high
    .quad 12225235553534690011, 2218135755296651887  # 5**-112 factor, limbs low/high
    .quad 2401490813343931363, 1774508604237321510  # 5**-113 factor, limbs low/high
    .quad 1921192650675145090, 1419606883389857208  # 5**-114 factor, limbs low/high
    .quad 17831303500047873437, 2271371013423771532  # 5**-115 factor, limbs low/high
    .quad 6886345170554478103, 1817096810739017226  # 5**-116 factor, limbs low/high
    .quad 1819727321701672159, 1453677448591213781  # 5**-117 factor, limbs low/high
    .quad 16213177116328979020, 1162941958872971024  # 5**-118 factor, limbs low/high
    .quad 14873036941900635463, 1860707134196753639  # 5**-119 factor, limbs low/high
    .quad 15587778368262418694, 1488565707357402911  # 5**-120 factor, limbs low/high
    .quad 8780873879868024632, 1190852565885922329  # 5**-121 factor, limbs low/high
    .quad 2981351763563108441, 1905364105417475727  # 5**-122 factor, limbs low/high
    .quad 13453127855076217722, 1524291284333980581  # 5**-123 factor, limbs low/high
    .quad 7073153469319063855, 1219433027467184465  # 5**-124 factor, limbs low/high
    .quad 11317045550910502167, 1951092843947495144  # 5**-125 factor, limbs low/high
    .quad 12742985255470312057, 1560874275157996115  # 5**-126 factor, limbs low/high
    .quad 10194388204376249646, 1248699420126396892  # 5**-127 factor, limbs low/high
    .quad 1553625868034358140, 1997919072202235028  # 5**-128 factor, limbs low/high
    .quad 8621598323911307159, 1598335257761788022  # 5**-129 factor, limbs low/high
    .quad 17965325103354776697, 1278668206209430417  # 5**-130 factor, limbs low/high
    .quad 13987124906400001422, 2045869129935088668  # 5**-131 factor, limbs low/high
    .quad 121653480894270168, 1636695303948070935  # 5**-132 factor, limbs low/high
    .quad 97322784715416134, 1309356243158456748  # 5**-133 factor, limbs low/high
    .quad 14913111714512307107, 2094969989053530796  # 5**-134 factor, limbs low/high
    .quad 8241140556867935363, 1675975991242824637  # 5**-135 factor, limbs low/high
    .quad 17660958889720079260, 1340780792994259709  # 5**-136 factor, limbs low/high
    .quad 17189487779326395846, 2145249268790815535  # 5**-137 factor, limbs low/high
    .quad 13751590223461116677, 1716199415032652428  # 5**-138 factor, limbs low/high
    .quad 18379969808252713988, 1372959532026121942  # 5**-139 factor, limbs low/high
    .quad 14650556434236701088, 2196735251241795108  # 5**-140 factor, limbs low/high
    .quad 652398703163629901, 1757388200993436087  # 5**-141 factor, limbs low/high
    .quad 11589965406756634890, 1405910560794748869  # 5**-142 factor, limbs low/high
    .quad 7475898206584884855, 2249456897271598191  # 5**-143 factor, limbs low/high
    .quad 2291369750525997561, 1799565517817278553  # 5**-144 factor, limbs low/high
    .quad 9211793429904618695, 1439652414253822842  # 5**-145 factor, limbs low/high
    .quad 18428218302589300235, 2303443862806116547  # 5**-146 factor, limbs low/high
    .quad 7363877012587619542, 1842755090244893238  # 5**-147 factor, limbs low/high
    .quad 13269799239553916280, 1474204072195914590  # 5**-148 factor, limbs low/high
    .quad 10615839391643133024, 1179363257756731672  # 5**-149 factor, limbs low/high
    .quad 2227947767661371545, 1886981212410770676  # 5**-150 factor, limbs low/high
    .quad 16539753473096738529, 1509584969928616540  # 5**-151 factor, limbs low/high
    .quad 13231802778477390823, 1207667975942893232  # 5**-152 factor, limbs low/high
    .quad 6413489186596184024, 1932268761508629172  # 5**-153 factor, limbs low/high
    .quad 16198837793502678189, 1545815009206903337  # 5**-154 factor, limbs low/high
    .quad 5580372605318321905, 1236652007365522670  # 5**-155 factor, limbs low/high
    .quad 8928596168509315048, 1978643211784836272  # 5**-156 factor, limbs low/high
    .quad 18210923379033183008, 1582914569427869017  # 5**-157 factor, limbs low/high
    .quad 7190041073742725760, 1266331655542295214  # 5**-158 factor, limbs low/high
    .quad 436019273762630246, 2026130648867672343  # 5**-159 factor, limbs low/high
    .quad 7727513048493924843, 1620904519094137874  # 5**-160 factor, limbs low/high
    .quad 9871359253537050198, 1296723615275310299  # 5**-161 factor, limbs low/high
    .quad 4726128361433549347, 2074757784440496479  # 5**-162 factor, limbs low/high
    .quad 7470251503888749801, 1659806227552397183  # 5**-163 factor, limbs low/high
    .quad 13354898832594820487, 1327844982041917746  # 5**-164 factor, limbs low/high
    .quad 13989140502667892133, 2124551971267068394  # 5**-165 factor, limbs low/high
    .quad 14880661216876224029, 1699641577013654715  # 5**-166 factor, limbs low/high
    .quad 11904528973500979224, 1359713261610923772  # 5**-167 factor, limbs low/high
    .quad 4289851098633925465, 2175541218577478036  # 5**-168 factor, limbs low/high
    .quad 18189276137874781665, 1740432974861982428  # 5**-169 factor, limbs low/high
    .quad 3483374466074094362, 1392346379889585943  # 5**-170 factor, limbs low/high
    .quad 1884050330976640656, 2227754207823337509  # 5**-171 factor, limbs low/high
    .quad 5196589079523222848, 1782203366258670007  # 5**-172 factor, limbs low/high
    .quad 15225317707844309248, 1425762693006936005  # 5**-173 factor, limbs low/high
    .quad 5913764258841343181, 2281220308811097609  # 5**-174 factor, limbs low/high
    .quad 8420360221814984868, 1824976247048878087  # 5**-175 factor, limbs low/high
    .quad 17804334621677718864, 1459980997639102469  # 5**-176 factor, limbs low/high
    .quad 17932816512084085415, 1167984798111281975  # 5**-177 factor, limbs low/high
    .quad 10245762345624985047, 1868775676978051161  # 5**-178 factor, limbs low/high
    .quad 4507261061758077715, 1495020541582440929  # 5**-179 factor, limbs low/high
    .quad 7295157664148372495, 1196016433265952743  # 5**-180 factor, limbs low/high
    .quad 7982903447895485668, 1913626293225524389  # 5**-181 factor, limbs low/high
    .quad 10075671573058298858, 1530901034580419511  # 5**-182 factor, limbs low/high
    .quad 4371188443704728763, 1224720827664335609  # 5**-183 factor, limbs low/high
    .quad 14372599139411386667, 1959553324262936974  # 5**-184 factor, limbs low/high
    .quad 15187428126271019657, 1567642659410349579  # 5**-185 factor, limbs low/high
    .quad 15839291315758726049, 1254114127528279663  # 5**-186 factor, limbs low/high
    .quad 3206773216762499739, 2006582604045247462  # 5**-187 factor, limbs low/high
    .quad 13633465017635730761, 1605266083236197969  # 5**-188 factor, limbs low/high
    .quad 14596120828850494932, 1284212866588958375  # 5**-189 factor, limbs low/high
    .quad 4907049252451240275, 2054740586542333401  # 5**-190 factor, limbs low/high
    .quad 236290587219081897, 1643792469233866721  # 5**-191 factor, limbs low/high
    .quad 14946427728742906810, 1315033975387093376  # 5**-192 factor, limbs low/high
    .quad 16535586736504830250, 2104054360619349402  # 5**-193 factor, limbs low/high
    .quad 5849771759720043554, 1683243488495479522  # 5**-194 factor, limbs low/high
    .quad 15747863852001765813, 1346594790796383617  # 5**-195 factor, limbs low/high
    .quad 10439186904235184007, 2154551665274213788  # 5**-196 factor, limbs low/high
    .quad 15730047152871967852, 1723641332219371030  # 5**-197 factor, limbs low/high
    .quad 12584037722297574282, 1378913065775496824  # 5**-198 factor, limbs low/high
    .quad 9066413911450387881, 2206260905240794919  # 5**-199 factor, limbs low/high
    .quad 10942479943902220628, 1765008724192635935  # 5**-200 factor, limbs low/high
    .quad 8753983955121776503, 1412006979354108748  # 5**-201 factor, limbs low/high
    .quad 10317025513452932081, 2259211166966573997  # 5**-202 factor, limbs low/high
    .quad 874922781278525018, 1807368933573259198  # 5**-203 factor, limbs low/high
    .quad 8078635854506640661, 1445895146858607358  # 5**-204 factor, limbs low/high
    .quad 13841606313089133175, 1156716117486885886  # 5**-205 factor, limbs low/high
    .quad 14767872471458792434, 1850745787979017418  # 5**-206 factor, limbs low/high
    .quad 746251532941302978, 1480596630383213935  # 5**-207 factor, limbs low/high
    .quad 597001226353042382, 1184477304306571148  # 5**-208 factor, limbs low/high
    .quad 15712597221132509104, 1895163686890513836  # 5**-209 factor, limbs low/high
    .quad 8880728962164096960, 1516130949512411069  # 5**-210 factor, limbs low/high
    .quad 10793931984473187891, 1212904759609928855  # 5**-211 factor, limbs low/high
    .quad 17270291175157100626, 1940647615375886168  # 5**-212 factor, limbs low/high
    .quad 2748186495899949531, 1552518092300708935  # 5**-213 factor, limbs low/high
    .quad 2198549196719959625, 1242014473840567148  # 5**-214 factor, limbs low/high
    .quad 18275073973719576693, 1987223158144907436  # 5**-215 factor, limbs low/high
    .quad 10930710364233751031, 1589778526515925949  # 5**-216 factor, limbs low/high
    .quad 12433917106128911148, 1271822821212740759  # 5**-217 factor, limbs low/high
    .quad 8826220925580526867, 2034916513940385215  # 5**-218 factor, limbs low/high
    .quad 7060976740464421494, 1627933211152308172  # 5**-219 factor, limbs low/high
    .quad 16716827836597268165, 1302346568921846537  # 5**-220 factor, limbs low/high
    .quad 11989529279587987770, 2083754510274954460  # 5**-221 factor, limbs low/high
    .quad 9591623423670390216, 1667003608219963568  # 5**-222 factor, limbs low/high
    .quad 15051996368420132820, 1333602886575970854  # 5**-223 factor, limbs low/high
    .quad 13015147745246481542, 2133764618521553367  # 5**-224 factor, limbs low/high
    .quad 3033420566713364587, 1707011694817242694  # 5**-225 factor, limbs low/high
    .quad 6116085268112601993, 1365609355853794155  # 5**-226 factor, limbs low/high
    .quad 9785736428980163188, 2184974969366070648  # 5**-227 factor, limbs low/high
    .quad 15207286772667951197, 1747979975492856518  # 5**-228 factor, limbs low/high
    .quad 1097782973908629988, 1398383980394285215  # 5**-229 factor, limbs low/high
    .quad 1756452758253807981, 2237414368630856344  # 5**-230 factor, limbs low/high
    .quad 5094511021344956708, 1789931494904685075  # 5**-231 factor, limbs low/high
    .quad 4075608817075965366, 1431945195923748060  # 5**-232 factor, limbs low/high
    .quad 6520974107321544586, 2291112313477996896  # 5**-233 factor, limbs low/high
    .quad 1527430471115325346, 1832889850782397517  # 5**-234 factor, limbs low/high
    .quad 12289990821117991246, 1466311880625918013  # 5**-235 factor, limbs low/high
    .quad 17210690286378213644, 1173049504500734410  # 5**-236 factor, limbs low/high
    .quad 9090360384495590213, 1876879207201175057  # 5**-237 factor, limbs low/high
    .quad 18340334751822203140, 1501503365760940045  # 5**-238 factor, limbs low/high
    .quad 14672267801457762512, 1201202692608752036  # 5**-239 factor, limbs low/high
    .quad 16096930852848599373, 1921924308174003258  # 5**-240 factor, limbs low/high
    .quad 1809498238053148529, 1537539446539202607  # 5**-241 factor, limbs low/high
    .quad 12515645034668249793, 1230031557231362085  # 5**-242 factor, limbs low/high
    .quad 1578287981759648052, 1968050491570179337  # 5**-243 factor, limbs low/high
    .quad 12330676829633449412, 1574440393256143469  # 5**-244 factor, limbs low/high
    .quad 13553890278448669853, 1259552314604914775  # 5**-245 factor, limbs low/high
    .quad 3239480371808320148, 2015283703367863641  # 5**-246 factor, limbs low/high
    .quad 17348979556414297411, 1612226962694290912  # 5**-247 factor, limbs low/high
    .quad 6500486015647617283, 1289781570155432730  # 5**-248 factor, limbs low/high
    .quad 10400777625036187652, 2063650512248692368  # 5**-249 factor, limbs low/high
    .quad 15699319729512770768, 1650920409798953894  # 5**-250 factor, limbs low/high
    .quad 16248804598352126938, 1320736327839163115  # 5**-251 factor, limbs low/high
    .quad 7551343283653851484, 2113178124542660985  # 5**-252 factor, limbs low/high
    .quad 6041074626923081187, 1690542499634128788  # 5**-253 factor, limbs low/high
    .quad 12211557331022285596, 1352433999707303030  # 5**-254 factor, limbs low/high
    .quad 1091747655926105338, 2163894399531684849  # 5**-255 factor, limbs low/high
    .quad 4562746939482794594, 1731115519625347879  # 5**-256 factor, limbs low/high
    .quad 7339546366328145998, 1384892415700278303  # 5**-257 factor, limbs low/high
    .quad 8053925371383123274, 2215827865120445285  # 5**-258 factor, limbs low/high
    .quad 6443140297106498619, 1772662292096356228  # 5**-259 factor, limbs low/high
    .quad 12533209867169019542, 1418129833677084982  # 5**-260 factor, limbs low/high
    .quad 5295740528502789974, 2269007733883335972  # 5**-261 factor, limbs low/high
    .quad 15304638867027962949, 1815206187106668777  # 5**-262 factor, limbs low/high
    .quad 4865013464138549713, 1452164949685335022  # 5**-263 factor, limbs low/high
    .quad 14960057215536570740, 1161731959748268017  # 5**-264 factor, limbs low/high
    .quad 9178696285890871890, 1858771135597228828  # 5**-265 factor, limbs low/high
    .quad 14721654658196518159, 1487016908477783062  # 5**-266 factor, limbs low/high
    .quad 4398626097073393881, 1189613526782226450  # 5**-267 factor, limbs low/high
    .quad 7037801755317430209, 1903381642851562320  # 5**-268 factor, limbs low/high
    .quad 5630241404253944167, 1522705314281249856  # 5**-269 factor, limbs low/high
    .quad 814844308661245011, 1218164251424999885  # 5**-270 factor, limbs low/high
    .quad 1303750893857992017, 1949062802279999816  # 5**-271 factor, limbs low/high
    .quad 15800395974054034906, 1559250241823999852  # 5**-272 factor, limbs low/high
    .quad 5261619149759407279, 1247400193459199882  # 5**-273 factor, limbs low/high
    .quad 12107939454356961969, 1995840309534719811  # 5**-274 factor, limbs low/high
    .quad 5997002748743659252, 1596672247627775849  # 5**-275 factor, limbs low/high
    .quad 8486951013736837725, 1277337798102220679  # 5**-276 factor, limbs low/high
    .quad 2511075177753209390, 2043740476963553087  # 5**-277 factor, limbs low/high
    .quad 13076906586428298482, 1634992381570842469  # 5**-278 factor, limbs low/high
    .quad 14150874083884549109, 1307993905256673975  # 5**-279 factor, limbs low/high
    .quad 4194654460505726958, 2092790248410678361  # 5**-280 factor, limbs low/high
    .quad 18113118827372222859, 1674232198728542688  # 5**-281 factor, limbs low/high
    .quad 3422448617672047318, 1339385758982834151  # 5**-282 factor, limbs low/high
    .quad 16543964232501006678, 2143017214372534641  # 5**-283 factor, limbs low/high
    .quad 9545822571258895019, 1714413771498027713  # 5**-284 factor, limbs low/high
    .quad 15015355686490936662, 1371531017198422170  # 5**-285 factor, limbs low/high
    .quad 5577825024675947042, 2194449627517475473  # 5**-286 factor, limbs low/high
    .quad 11840957649224578280, 1755559702013980378  # 5**-287 factor, limbs low/high
    .quad 16851463748863483271, 1404447761611184302  # 5**-288 factor, limbs low/high
    .quad 12204946739213931940, 2247116418577894884  # 5**-289 factor, limbs low/high
    .quad 13453306206113055875, 1797693134862315907  # 5**-290 factor, limbs low/high
    .quad 3383947335406624054, 1438154507889852726  # 5**-291 factor, limbs low/high
    .quad 16482362180876329456, 2301047212623764361  # 5**-292 factor, limbs low/high
    .quad 9496540929959153242, 1840837770099011489  # 5**-293 factor, limbs low/high
    .quad 11286581558709232917, 1472670216079209191  # 5**-294 factor, limbs low/high
    .quad 5339916432225476010, 1178136172863367353  # 5**-295 factor, limbs low/high
    .quad 4854517476818851293, 1885017876581387765  # 5**-296 factor, limbs low/high
    .quad 3883613981455081034, 1508014301265110212  # 5**-297 factor, limbs low/high
    .quad 14174937629389795797, 1206411441012088169  # 5**-298 factor, limbs low/high
    .quad 11611853762797942306, 1930258305619341071  # 5**-299 factor, limbs low/high
    .quad 5600134195496443521, 1544206644495472857  # 5**-300 factor, limbs low/high
    .quad 15548153800622885787, 1235365315596378285  # 5**-301 factor, limbs low/high
    .quad 6430302007287065643, 1976584504954205257  # 5**-302 factor, limbs low/high
    .quad 16212288050055383484, 1581267603963364205  # 5**-303 factor, limbs low/high
    .quad 12969830440044306787, 1265014083170691364  # 5**-304 factor, limbs low/high
    .quad 9683682259845159889, 2024022533073106183  # 5**-305 factor, limbs low/high
    .quad 15125643437359948558, 1619218026458484946  # 5**-306 factor, limbs low/high
    .quad 8411165935146048523, 1295374421166787957  # 5**-307 factor, limbs low/high
    .quad 17147214310975587960, 2072599073866860731  # 5**-308 factor, limbs low/high
    .quad 10028422634038560045, 1658079259093488585  # 5**-309 factor, limbs low/high
    .quad 8022738107230848036, 1326463407274790868  # 5**-310 factor, limbs low/high
    .quad 9147032156827446534, 2122341451639665389  # 5**-311 factor, limbs low/high
    .quad 11006974540203867551, 1697873161311732311  # 5**-312 factor, limbs low/high
    .quad 5116230817421183718, 1358298529049385849  # 5**-313 factor, limbs low/high
    .quad 15564666937357714594, 2173277646479017358  # 5**-314 factor, limbs low/high
    .quad 1383687105660440706, 1738622117183213887  # 5**-315 factor, limbs low/high
    .quad 12174996128754083534, 1390897693746571109  # 5**-316 factor, limbs low/high
    .quad 8411947361780802685, 2225436309994513775  # 5**-317 factor, limbs low/high
    .quad 6729557889424642148, 1780349047995611020  # 5**-318 factor, limbs low/high
    .quad 5383646311539713719, 1424279238396488816  # 5**-319 factor, limbs low/high
    .quad 1235136468979721303, 2278846781434382106  # 5**-320 factor, limbs low/high
    .quad 15745504434151418335, 1823077425147505684  # 5**-321 factor, limbs low/high
    .quad 16285752362063044992, 1458461940118004547  # 5**-322 factor, limbs low/high
    .quad 5649904260166615347, 1166769552094403638  # 5**-323 factor, limbs low/high
    .quad 5350498001524674232, 1866831283351045821  # 5**-324 factor, limbs low/high
    .quad 591049586477829062, 1493465026680836657  # 5**-325 factor, limbs low/high
    .quad 11540886113407994219, 1194772021344669325  # 5**-326 factor, limbs low/high
    .quad 18673707743239135, 1911635234151470921  # 5**-327 factor, limbs low/high
    .quad 14772334225162232601, 1529308187321176736  # 5**-328 factor, limbs low/high
    .quad 8128518565387875758, 1223446549856941389  # 5**-329 factor, limbs low/high
    .quad 1937583260394870242, 1957514479771106223  # 5**-330 factor, limbs low/high
    .quad 8928764237799716840, 1566011583816884978  # 5**-331 factor, limbs low/high
    .quad 14521709019723594119, 1252809267053507982  # 5**-332 factor, limbs low/high
    .quad 8477339172590109297, 2004494827285612772  # 5**-333 factor, limbs low/high
    .quad 17849917782297818407, 1603595861828490217  # 5**-334 factor, limbs low/high
    .quad 6901236596354434079, 1282876689462792174  # 5**-335 factor, limbs low/high
    .quad 18420676183650915173, 2052602703140467478  # 5**-336 factor, limbs low/high
    .quad 3668494502695001169, 1642082162512373983  # 5**-337 factor, limbs low/high
    .quad 10313493231639821582, 1313665730009899186  # 5**-338 factor, limbs low/high
    .quad 9122891541139893884, 2101865168015838698  # 5**-339 factor, limbs low/high
    .quad 14677010862395735754, 1681492134412670958  # 5**-340 factor, limbs low/high
    .quad 673562245690857633, 1345193707530136767  # 5**-341 factor, limbs low/high


.section .text  # float helpers live in the executable section again

# ---- float_new ----------------------------------------------------------
# Input: rdi = raw f64 bits. Output: rax = new owned float.
.p2align 4  # align function to 16 bytes
.globl float_new  # make float_new visible to generated code
.type float_new, @function  # declare float_new as a function
float_new:  # entry, rdi holds raw double bits
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds bits (two pushes keep 16-alignment)
    mov rbx, rdi  # rbx keeps bits across alloc
    mov rax, [rip + free_float_head]  # rax gets float free list head
    test rax, rax  # check if a recycled header is waiting
    jz floatnew_bump  # bump-allocate when the free list is empty
    mov rcx, [rax + 16]  # rcx gets next free link from payload slot
    mov [rip + free_float_head], rcx  # pop the head off the free list
    jmp floatnew_fill  # skip bump path, fill the recycled block
floatnew_bump:  # bump path for fresh 24 bytes
    mov rdi, 24  # rdi gets 24 byte float size
    call alloc_raw  # get fresh bytes from arena
floatnew_fill:  # fill reused or fresh block
    mov qword ptr [rax], 1  # set refcnt 1, one owned reference
    lea rcx, [rip + type_float]  # rcx gets address of float tag
    mov [rax + 8], rcx  # store float type at offset 8
    mov [rax + 16], rbx  # store f64 payload bits at offset 16
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

# ---- num_arith_setup (shared): operands to f64 --------------------------------
# Inputs: rbx/r12 = borrowed numeric operands. Outputs: xmm0 = left as f64,
# xmm1 = right as f64. Aborts TypeError unless both sides are int-like or
# float. Leaf: no pushes, clobbers rax/rcx/xmm0/xmm1 only (rbx/r12 survive).
num_arith_setup:  # entry: rbx/r12 hold borrowed operands
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lnmath_li  # plain int: convert below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    je .Lnmath_li  # bool: convert below (payload is 0/1)
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lnmath_lf  # float: move bits below
    jmp abort_type  # anything else aborts TypeError, like CPython
.Lnmath_li:  # left is int-like: exact-or-rounded convert, like float(int)
    cvtsi2sd xmm0, qword ptr [rbx + 16]  # rounds to nearest, like CPython
    jmp .Lnmath_right  # left done, convert the right side
.Lnmath_lf:  # left is a float: payload already f64
    movq xmm0, qword ptr [rbx + 16]  # xmm0 = left value
.Lnmath_right:  # same classification for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lnmath_ri  # plain int: convert below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lnmath_ri  # bool: convert below
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare right tag against float
    je .Lnmath_rf  # float: move bits below
    jmp abort_type  # anything else aborts TypeError, like CPython
.Lnmath_ri:  # right is int-like
    cvtsi2sd xmm1, qword ptr [r12 + 16]  # rounds to nearest, like CPython
    ret  # xmm0/xmm1 ready, rbx/r12 untouched
.Lnmath_rf:  # right is a float
    movq xmm1, qword ptr [r12 + 16]  # xmm1 = right value
    ret  # xmm0/xmm1 ready, rbx/r12 untouched

# ---- float_add / float_sub / float_mul / float_div / float_neg ----------------
# Each takes borrowed numerics (rdi/rsi, rdi only for neg) and returns a new
# owned float. Plain IEEE ops, correctly rounded like CPython; overflow goes
# to inf (never aborts); zero divisors abort ZeroDivisionError (bit-tested,
# so nan divisors pass through to nan results, like CPython fmod paths).
.p2align 4  # align function to 16 bytes
.globl float_add  # used by int_add promotion (same file; exported for symmetry)
.type float_add, @function  # declare float_add as a function
float_add:  # entry: rdi/rsi hold borrowed numerics
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    call num_arith_setup  # xmm0/xmm1 = operands as f64 (or aborts TypeError)
    addsd xmm0, xmm1  # correctly-rounded add, like CPython
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl float_sub  # used by int_sub promotion (same file; exported for symmetry)
.type float_sub, @function  # declare float_sub as a function
float_sub:  # entry: rdi/rsi hold borrowed numerics
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    call num_arith_setup  # xmm0/xmm1 = operands as f64 (or aborts TypeError)
    subsd xmm0, xmm1  # correctly-rounded subtract, like CPython
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl float_mul  # used by int_mul promotion (same file; exported for symmetry)
.type float_mul, @function  # declare float_mul as a function
float_mul:  # entry: rdi/rsi hold borrowed numerics
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    call num_arith_setup  # xmm0/xmm1 = operands as f64 (or aborts TypeError)
    mulsd xmm0, xmm1  # correctly-rounded multiply, like CPython
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl float_div  # true division for generated code (also int/int -> float)
.type float_div, @function  # declare float_div as a function
float_div:  # entry: rdi/rsi hold borrowed numerics
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds left operand
    push r12  # save r12, holds right operand
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps left borrowed object
    mov r12, rsi  # r12 keeps right borrowed object
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Ldiv_sse  # float on the left: double division below
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx  # compare right tag against float (rcx still holds float tag)
    je .Ldiv_sse  # float on the right: double division below
    call check_intlike_rbx_r12  # both int-like (or abort TypeError, like CPython)
    mov rdi, rbx  # arg1 = dividend (exact path borrows it)
    mov rsi, r12  # arg2 = divisor (exact path borrows it)
    call int_true_div_exact  # rax = new owned float, correctly rounded (or aborts)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax
.Ldiv_sse:  # a float is involved: convert (rounding like CPython) and divide
    call num_arith_setup  # xmm0/xmm1 = operands as f64 (or aborts TypeError)
    movq rax, xmm1  # rax = divisor bits for the zero test
    add rax, rax  # shift out the sign: +/-0.0 becomes integer 0 (nan stays nonzero)
    jz abort_zero  # zero divisor aborts ZeroDivisionError, like CPython
    divsd xmm0, xmm1  # correctly-rounded divide, like CPython
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

# ---- int_true_div_exact: correctly-rounded int/int division -------------------------
# Inputs: rdi/rsi = borrowed int-like (int/bool) operands. Output: rax = new
# owned float. CPython's long_true_divide computes the correctly-rounded TRUE
# quotient with integer arithmetic (NOT double division of rounded operands:
# 98 / -1407745727517588099 is ...948, while the doubles divide to ...947).
# This port does the same with 64/128-bit integer ops: absolute values,
# quotient/remainder, a 54-bit window (53 mantissa + round) plus sticky,
# round-half-even, and direct bit construction. int/int quotients never
# underflow (min |a/b| = 1/(2**63-1)) and never overflow (max 2**63-1), so
# every result is a normal double and no FP ops are needed at all.
int_true_div_exact:  # entry: rdi/rsi hold borrowed int-like operands
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds dividend object
    push r12  # save r12, holds divisor object
    push r13  # save r13, holds the sign below
    push r14  # save r14, holds |a| below
    push r15  # save r15, keeps stack aligned (holds |b| below)
    mov rbx, rdi  # rbx keeps borrowed dividend
    mov r12, rsi  # r12 keeps borrowed divisor
    mov rax, [r12 + 16]  # rax = divisor payload (int-like: validated by caller)
    test rax, rax  # zero divisor?
    jz abort_zero  # abort ZeroDivisionError, like CPython (False counts as 0)
    mov r14, [rbx + 16]  # r14 = dividend payload (signed)
    test r14, r14  # zero dividend?
    jnz .Ltd_nonzero  # no: exact division below
    test rax, rax  # yes: signed zero takes the divisor's sign, like CPython
    jns .Ltd_pos_zero  # b > 0: +0.0
    movabs rdi, 0x8000000000000000  # b < 0: -0.0 bits
    call float_new  # rax = new owned -0.0 float
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax
.Ltd_pos_zero:  # +0.0 result
    xor edi, edi  # rdi = +0.0 bits
    call float_new  # rax = new owned +0.0 float
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax
.Ltd_nonzero:  # both sides nonzero: work with magnitudes, sign at the end
    mov r15, rax  # r15 = divisor payload (signed)
    xor r13d, r13d  # r13d = sign flag 0 (positive)
    test r14, r14  # dividend negative?
    jns .Ltd_ua_ok  # no: magnitude is the payload
    neg r14  # yes: |a| (INT64_MIN wraps to 2^63, the correct u64 magnitude)
    xor r13d, 1  # flip the sign
.Ltd_ua_ok:  # r14 = |a| > 0
    test r15, r15  # divisor negative?
    jns .Ltd_ub_ok  # no: magnitude is the payload
    neg r15  # yes: |b| (wraps correctly like |a| above)
    xor r13d, 1  # flip the sign
.Ltd_ub_ok:  # r14 = ua > 0, r15 = ub > 0, r13d = sign (0/1)
    mov rax, r14  # rax = ua for the divide
    xor edx, edx  # clear high half for the 64-bit divide
    div r15  # rax = q0 = ua/ub, rdx = r0 = ua%ub (ub >= 1: never overflows)
    test rax, rax  # zero quotient (ua < ub)?
    jz .Ltd_case_C  # yes: result below 1, counted out below
    bsr rcx, rax  # rcx = top bit index of q0 (q0 != 0: safe)
    inc rcx  # rcx = n = bit length of q0 (1..64)
    cmp rcx, 54  # wide quotient?
    jae .Ltd_case_A  # yes: round the top 54 bits of q0
    jmp .Ltd_case_B  # no: 1..53 bits, extend with fraction bits
.Ltd_case_A:  # n >= 54: V = top 54 bits of q0, sticky covers the rest
    lea r10, [rcx - 1]  # r10 = E = n - 1 (result in [2^E, 2^(E+1)))
    mov r8, rax  # r8 = q0 saved for the dropped-bits test
    mov r9, rdx  # r9 = r0 saved (caller-saved: no calls until float_new)
    sub rcx, 54  # rcx = shift = n - 54 (0..10)
    shr rax, cl  # rax = V (54 bits, top set)
    mov rsi, 1  # mask = (1 << shift) - 1 for the dropped low bits
    shl rsi, cl  # (shift <= 10: always valid)
    dec rsi  # (shift = 0 gives mask 0: nothing dropped)
    and rsi, r8  # rsi = dropped bits of q0
    xor edx, edx  # edx = sticky 0 until proven nonzero
    test rsi, rsi  # dropped bits nonzero?
    jnz .Ltd_sticky1  # yes: sticky
    test r9, r9  # r0 != 0?
    jnz .Ltd_sticky1  # yes: sticky (some lower bit is set)
    jmp .Ltd_round  # rax = V, rdx = sticky, r10 = E, r13d = sign
.Ltd_sticky1:  # sticky bit set
    mov edx, 1  # edx = sticky 1
    jmp .Ltd_round  # round with the sticky bit set
.Ltd_case_B:  # 1 <= n < 54: q0 needs k = 54 - n fraction bits from the loop
    lea r10d, [rcx - 1]  # r10d = E = n - 1 (E >= 0 here; zero-extended below)
    movsxd r10, r10d  # r10 = E (caller-saved: no calls until float_new)
    mov r8, rax  # r8 = q0 saved for the window below
    mov r9, rdx  # r9 = r (loop remainder, starts at r0 < ub)
    neg rcx  # k = 54 - n via -(n) + 54
    add rcx, 54  # rcx = k (1..53)
    mov esi, ecx  # esi = k saved (ecx dies in the loop)
    xor r11d, r11d  # r11 = frac = 0 accumulator
.Ltd_bitloop_B:  # exact bit-by-bit expansion: bit = (2r >= ub), overflow-safe
    test ecx, ecx  # bits left?
    jz .Ltd_bits_B  # no: window complete
    mov rax, r9  # rax = r for the doubling test
    shl rax, 1  # CF = old top bit (2r may exceed 64 bits: CF catches it)
    setc bl  # bl = CF (definitely bit 1 when set)
    cmp rax, r15  # 2r (mod 2^64) >= ub? (only meaningful when CF = 0)
    setae bh  # bh = compare result (or-ed away when CF = 1)
    or bl, bh  # bl = bit (CF = 1 forces 1, like the true comparison would)
    movzx ebx, bl  # ebx = bit 0/1
    shl r11, 1  # frac <<= 1
    or r11, rbx  # frac takes the new bit
    mov r9, rax  # r = 2r (mod 2^64: exact when CF = 0, wraps when CF = 1)
    test bl, bl  # bit set?
    jz .Ltd_nosub_B  # no: remainder just doubled (no overflow: 2r < ub < 2^64)
    sub r9, r15  # yes: r -= ub (wraps correctly when CF was 1, per the proof)
.Ltd_nosub_B:  # next bit
    dec ecx  # one fewer left
    jmp .Ltd_bitloop_B  # expand the next bit
.Ltd_bits_B:  # window complete: V = (q0 << k) | frac, sticky = (r != 0)
    mov rax, r8  # rax = q0
    mov ecx, esi  # ecx = k
    shl rax, cl  # q0 << k (q0 < 2^n, n + k = 54: fits, top set)
    or rax, r11  # rax = V (54 bits, top set)
    test r9, r9  # final remainder nonzero?
    setnz dl  # dl = sticky (some lower bit is set)
    movzx edx, dl  # edx = sticky 0/1
    jmp .Ltd_round  # rax = V, rdx = sticky, r10 = E, r13d = sign
.Ltd_case_C:  # q0 == 0 (ua < ub): skip leading zeros, then 54 bits + sticky
    mov r9, rdx  # r9 = r = ua (loop remainder, < ub)
    xor r8d, r8d  # r8d = lz = leading-zero fractional-bit count
.Ltd_lz_loop:  # find the first 1-bit without overflowing (r stays < ub)
    mov rax, r9  # rax = r for the doubling test
    shl rax, 1  # CF = old top bit
    setc bl  # bl = CF
    cmp rax, r15  # 2r (mod 2^64) >= ub?
    setae bh  # (or-ed away when CF = 1)
    or bl, bh  # bl = (2r >= ub), overflow-safe
    test bl, bl  # first significant bit reached?
    jnz .Ltd_lz_done  # yes: E = -(lz+1), expand below (r not doubled here)
    shl r9, 1  # no: r *= 2 (exact: 2r < ub < 2^64, no overflow)
    inc r8d  # lz += 1
    jmp .Ltd_lz_loop  # test the next position
.Ltd_lz_done:  # r holds the pre-bit remainder, lz counted: E = -(lz+1)
    mov r10d, r8d  # r10d = lz
    inc r10d  # lz + 1
    neg r10d  # E = -(lz+1) (E <= -1: result below 1)
    movsxd r10, r10d  # r10 = E sign-extended
    xor r11d, r11d  # r11 = V = 0 accumulator (first generated bit is the 1)
    mov ecx, 54  # 54 significant bits (53 mantissa + round)
.Ltd_bitloop_C:  # same exact expansion as case B (r < ub invariant holds)
    mov rax, r9  # rax = r for the doubling test
    shl rax, 1  # CF = old top bit
    setc bl  # bl = CF
    cmp rax, r15  # 2r (mod 2^64) >= ub?
    setae bh  # (or-ed away when CF = 1)
    or bl, bh  # bl = bit
    movzx ebx, bl  # ebx = bit 0/1
    shl r11, 1  # V <<= 1
    or r11, rbx  # V takes the new bit
    mov r9, rax  # r = 2r (mod 2^64: exact when CF = 0, wraps when CF = 1)
    test bl, bl  # bit set?
    jz .Ltd_nosub_C  # no: remainder just doubled
    sub r9, r15  # yes: r -= ub (wraps correctly when CF was 1)
.Ltd_nosub_C:  # next bit
    dec ecx  # one fewer left
    jnz .Ltd_bitloop_C  # expand the next bit
    mov rax, r11  # rax = V (54 bits, top set: the first bit was the 1)
    test r9, r9  # final remainder nonzero?
    setnz dl  # dl = sticky
    movzx edx, dl  # edx = sticky 0/1
    jmp .Ltd_round  # rax = V, rdx = sticky, r10 = E, r13d = sign
.Ltd_round:  # shared round-half-even: V (54 bits, top set), sticky, E, sign
    mov rbx, rax  # rbx = V for the split below
    shr rbx, 1  # rbx = m (53-bit mantissa candidate)
    test rax, 1  # round bit set?
    jz .Ltd_no_round  # no: truncate
    test rdx, rdx  # sticky set?
    jnz .Ltd_do_round  # yes: round up
    test rbx, 1  # tie: mantissa odd (round-half-even)?
    jz .Ltd_no_round  # no: truncate to even
.Ltd_do_round:  # round the mantissa up
    inc rbx  # m += 1
    movabs rsi, 0x20000000000000  # rsi = 2^53 (carry boundary)
    cmp rbx, rsi  # mantissa overflow?
    jne .Ltd_no_carry  # no: exponent stands
    shr rbx, 1  # yes: m = 2^52 (renormalize)
    inc r10  # E += 1
    jmp .Ltd_no_round  # build the bits below
.Ltd_no_carry:  # (rounded without carry: fall into the bit builder)
.Ltd_no_round:  # rbx = m, r10 = E: construct the normal double bits directly
    mov rax, r10  # rax = E (int/int quotients are always normal: E in [-64, 63])
    add rax, 1023  # biased exponent (959..1086: always valid here)
    shl rax, 52  # exponent field in place
    mov rsi, rbx  # rsi = m for the mantissa mask
    shl rsi, 12  # drop the top 12 bits (m < 2^53: keeps the low 52)
    shr rsi, 12  # rsi = mantissa field
    or rax, rsi  # rax = magnitude bits
    test r13d, r13d  # negative?
    jz .Ltd_box  # no: magnitude is final
    movabs rsi, 0x8000000000000000  # rsi = sign bit
    or rax, rsi  # set the sign
.Ltd_box:  # rax = result f64 bits
    mov rdi, rax  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl float_neg  # used by int_neg promotion (same file; exported for symmetry)
.type float_neg, @function  # declare float_neg as a function
float_neg:  # entry: rdi holds one borrowed numeric
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds operand
    push r12  # save r12, scratch saved
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps borrowed operand
    mov rax, [rbx + 8]  # rax = operand tag at offset 8
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare tag against float
    jne abort_type  # int_neg only delegates floats here; anything else is a bug
    movq xmm0, qword ptr [rbx + 16]  # xmm0 = f64 payload
    movq xmm1, [rip + flt_sign]  # xmm1 = sign-bit mask (8-byte load, no alignment need)
    xorpd xmm0, xmm1  # flip the sign bit: -(-0.0) is +0.0, like CPython
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

# ---- float_floordiv / float_mod (CPython _float_div_mod, exactly) ----------------
# Both take borrowed numerics in rdi/rsi and return a new owned float. The
# algorithm mirrors CPython's _float_div_mod op for op: mod = fmod(vx, wx)
# (exact, via x87 FPREM below, so no libm link is needed), then the sign
# adjustment with the div -= 1.0 compensation for //, then the floor snap
# with the > 0.5 correction and the signed-zero copysign rules. Every step
# is the same IEEE op in the same order, so results are bit-identical,
# including inf // 1.0 = nan, -1.0 // inf = -1.0, and -0.0 // 1.0 = -0.0.
.p2align 4  # align function to 16 bytes
.globl float_floordiv  # used by int_floordiv promotion (same file)
.type float_floordiv, @function  # declare float_floordiv as a function
float_floordiv:  # entry: rdi/rsi hold borrowed dividend/divisor
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds dividend object
    push r12  # save r12, holds divisor object
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps borrowed dividend
    mov r12, rsi  # r12 keeps borrowed divisor
    call num_arith_setup  # xmm0 = vx, xmm1 = wx (or aborts TypeError)
    movq rax, xmm1  # rax = divisor bits for the zero test
    add rax, rax  # shift out the sign: +/-0.0 becomes integer 0 (nan/inf stay nonzero)
    jz abort_zero  # zero divisor aborts ZeroDivisionError, like CPython
    movq rax, xmm0  # rax = dividend bits for the specials test
    shr rax, 52  # shift the exponent field down
    and eax, 0x7FF  # eax = dividend exponent field
    cmp eax, 0x7FF  # infinite or nan dividend?
    je .Lff_mod_nan  # fprem cannot reduce those: mod is nan, like fmod
    sub rsp, 24  # scratch: [rsp] = vx, [rsp+8] = wx, [rsp+16] = drop slot
    movsd [rsp], xmm0  # park vx for the x87 load
    movsd [rsp + 8], xmm1  # park wx for the x87 load
    fld qword ptr [rsp + 8]  # ST0 = wx (the divisor goes on first)
    fld qword ptr [rsp]  # ST0 = vx, ST1 = wx (fprem needs the dividend on top)
.Lff_prem:  # partial-remainder loop: exact, like glibc fmod
    fprem  # ST0 = ST0 REM ST1 = vx REM wx (exact remainder, may need repeats)
    fstsw ax  # ax = x87 status word (C2 incomplete bit lands in PF via sahf)
    sahf  # flags = AH: PF set means the reduction is incomplete
    jp .Lff_prem  # C2 set: run another pass
    fstp qword ptr [rsp + 8]  # pop the remainder into the wx slot (ST0 = vx left)
    fstp qword ptr [rsp + 16]  # pop and drop the leftover vx (stack balanced)
    movsd xmm3, [rsp + 8]  # xmm3 = mod (exact f64 remainder)
    add rsp, 24  # drop the scratch slots
    jmp .Lff_adjust  # mod ready, adjust by sign below
.Lff_mod_nan:  # infinite/nan dividend: fmod gives nan, like CPython
    movq xmm3, [rip + flt_nan]  # xmm3 = canonical quiet nan
.Lff_adjust:  # xmm3 = mod: CPython `if (mod)` with nan counting as nonzero
    xorpd xmm2, xmm2  # xmm2 = +0.0 for the zero test
    ucomisd xmm3, xmm2  # ordered compare mod against zero
    jp .Lff_mod_nz  # unordered (nan) counts as nonzero, like C
    jne .Lff_mod_nz  # ordered nonzero: adjust below
    movq rax, xmm1  # zero remainder: mod = copysign(0.0, wx)
    movabs rdx, 0x8000000000000000  # rdx = sign-bit mask
    and rax, rdx  # rax = sign of wx, magnitude zero
    movq xmm3, rax  # xmm3 = signed zero with the divisor's sign
    movapd xmm4, xmm0  # xmm4 = div = (vx - mod) / wx (no -1.0 here)
    subsd xmm4, xmm3  # xmm4 = vx - mod
    divsd xmm4, xmm1  # xmm4 = div
    jmp .Lff_snap  # snap the quotient below
.Lff_mod_nz:  # nonzero mod: div from the unadjusted mod first, like CPython
    movapd xmm4, xmm0  # xmm4 = div = (vx - mod) / wx (mod still unadjusted)
    subsd xmm4, xmm3  # xmm4 = vx - mod
    divsd xmm4, xmm1  # xmm4 = div
    movq rax, xmm1  # rax = wx bits for the sign test
    movq rdx, xmm3  # rdx = mod bits for the sign test
    xor rax, rdx  # sign bit set means the signs disagree
    jns .Lff_snap  # same sign: div and mod are both final
    addsd xmm3, xmm1  # mod += wx (takes the divisor's sign)
    subsd xmm4, [rip + flt_one]  # div -= 1.0 (the mod moved by one wx)
    jmp .Lff_snap  # snap the compensated quotient below
.Lff_snap:  # xmm4 = div: CPython `if (div)` with nan counting as nonzero
    xorpd xmm2, xmm2  # xmm2 = +0.0 for the zero test
    ucomisd xmm4, xmm2  # ordered compare div against zero
    jp .Lff_floor  # unordered (nan) takes the floor path, like C
    jne .Lff_floor  # ordered nonzero: floor and maybe correct
    divsd xmm0, xmm1  # div is zero: floordiv = copysign(0.0, vx/wx)
    movq rax, xmm0  # rax = quotient bits (sign is what matters)
    movabs rdx, 0x8000000000000000  # rdx = sign-bit mask
    and rax, rdx  # rax = sign of the true quotient, magnitude zero
    movq xmm0, rax  # xmm0 = signed zero result
    jmp .Lff_box  # done, box it below
.Lff_floor:  # snap the quotient to the nearest integral value
    movapd xmm5, xmm4  # xmm5 = div
    roundsd xmm5, xmm5, 1  # xmm5 = floor(div) (imm 1 floors; SSE4.1)
    movapd xmm6, xmm4  # xmm6 = div - floor(div)
    subsd xmm6, xmm5  # (nan-safe: nan comparisons are false below)
    ucomisd xmm6, [rip + flt_half]  # compare the fraction against 0.5
    ja .Lff_inc  # fraction above one half: the floor was one low
    movapd xmm0, xmm5  # xmm0 = floordiv
    jmp .Lff_box  # done, box it below
.Lff_inc:  # inexact division straddled an integer: correct upward by one
    movapd xmm0, xmm5  # xmm0 = floor(div)
    addsd xmm0, [rip + flt_one]  # xmm0 = floordiv + 1.0
.Lff_box:  # xmm0 = result f64
    movq rdi, xmm0  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

.p2align 4  # align function to 16 bytes
.globl float_mod  # used by int_mod promotion (same file)
.type float_mod, @function  # declare float_mod as a function
float_mod:  # entry: rdi/rsi hold borrowed dividend/divisor
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds dividend object
    push r12  # save r12, holds divisor object
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps borrowed dividend
    mov r12, rsi  # r12 keeps borrowed divisor
    call num_arith_setup  # xmm0 = vx, xmm1 = wx (or aborts TypeError)
    movq rax, xmm1  # rax = divisor bits for the zero test
    add rax, rax  # shift out the sign: +/-0.0 becomes integer 0 (nan stays nonzero)
    jz abort_zero  # zero divisor aborts ZeroDivisionError, like CPython
    movq rax, xmm0  # rax = dividend bits for the specials test
    shr rax, 52  # shift the exponent field down
    and eax, 0x7FF  # eax = dividend exponent field
    cmp eax, 0x7FF  # infinite or nan dividend?
    je .Lfm_mod_nan  # fprem cannot reduce those: mod is nan, like fmod
    sub rsp, 24  # scratch: [rsp] = vx, [rsp+8] = wx, [rsp+16] = drop slot
    movsd [rsp], xmm0  # park vx for the x87 load
    movsd [rsp + 8], xmm1  # park wx for the x87 load
    fld qword ptr [rsp + 8]  # ST0 = wx (the divisor goes on first)
    fld qword ptr [rsp]  # ST0 = vx, ST1 = wx (fprem needs the dividend on top)
.Lfm_prem:  # partial-remainder loop: exact, like glibc fmod
    fprem  # ST0 = ST0 REM ST1 = vx REM wx (exact remainder, may need repeats)
    fstsw ax  # ax = x87 status word (C2 incomplete bit lands in PF via sahf)
    sahf  # flags = AH: PF set means the reduction is incomplete
    jp .Lfm_prem  # C2 set: run another pass
    fstp qword ptr [rsp + 8]  # pop the remainder into the wx slot (ST0 = vx left)
    fstp qword ptr [rsp + 16]  # pop and drop the leftover vx (stack balanced)
    movsd xmm3, [rsp + 8]  # xmm3 = mod (exact f64 remainder)
    add rsp, 24  # drop the scratch slots
    jmp .Lfm_adjust  # mod ready, adjust by sign below
.Lfm_mod_nan:  # infinite/nan dividend: fmod gives nan, like CPython
    movq xmm3, [rip + flt_nan]  # xmm3 = canonical quiet nan
.Lfm_adjust:  # xmm3 = mod: CPython `if (mod)` with nan counting as nonzero
    xorpd xmm2, xmm2  # xmm2 = +0.0 for the zero test
    ucomisd xmm3, xmm2  # ordered compare mod against zero
    jp .Lfm_mod_nz  # unordered (nan) counts as nonzero, like C
    jne .Lfm_mod_nz  # ordered nonzero: adjust below
    movq rax, xmm1  # zero remainder: mod = copysign(0.0, wx)
    movabs rdx, 0x8000000000000000  # rdx = sign-bit mask
    and rax, rdx  # rax = sign of wx, magnitude zero
    movq xmm3, rax  # xmm3 = signed zero with the divisor's sign
    jmp .Lfm_box  # done, box it below
.Lfm_mod_nz:  # nonzero mod: same sign as the denominator, like CPython
    movq rax, xmm1  # rax = wx bits
    movq rdx, xmm3  # rdx = mod bits
    xor rax, rdx  # sign bit set means the signs disagree
    jns .Lfm_box  # same sign: mod is final
    addsd xmm3, xmm1  # mod += wx (takes the divisor's sign)
.Lfm_box:  # xmm3 = result f64
    movq rdi, xmm3  # rdi gets raw f64 bits for boxing
    call float_new  # rax = new owned float box
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return new owned float in rax

# ---- num_cmp (shared): exact numeric comparison ----------------------------------
# Inputs: rdi/rsi = borrowed numerics (int/bool/float). Outputs: rax = -1/0/+1
# with rdx = 0 (ordered), or rax = 0 with rdx = 1 when a nan is involved.
# int-vs-float is decided exactly (CPython compares exactly too: 2**53+1 is
# greater than 2.0**53 even though both round to the same double). The rule:
# nan is unordered; infinities exceed every int; otherwise an exponent test
# shrinks the problem (huge |d| decides by sign, tiny |d| decides by the int
# against zero) and the remaining range truncates exactly, comparing the
# leftover fraction when the integer parts tie. Leaf: clobbers
# rax/rcx/rdx/r8-r11/xmm0/xmm1, preserves everything else.
num_cmp:  # entry: rdi/rsi hold borrowed left/right operands
    mov rax, [rdi + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lcmp_li  # plain int: payload below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    je .Lcmp_li  # bool: payload below (0/1, exactly representable)
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lcmp_lf  # float: bits below
    jmp abort_type  # non-numeric left cannot be compared here
.Lcmp_li:  # left is int-like
    mov r9, [rdi + 16]  # r9 = left i64 value
    xor r8d, r8d  # r8d = left kind 0 (int-like)
    jmp .Lcmp_class_right  # classify the right side
.Lcmp_lf:  # left is a float
    mov r9, [rdi + 16]  # r9 = left f64 bits
    mov r8d, 1  # r8d = left kind 1 (float)
.Lcmp_class_right:  # same classification for the right operand
    mov rax, [rsi + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lcmp_ri  # plain int: payload below
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lcmp_ri  # bool: payload below
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare right tag against float
    je .Lcmp_rf  # float: bits below
    jmp abort_type  # non-numeric right cannot be compared here
.Lcmp_ri:  # right is int-like
    mov r11, [rsi + 16]  # r11 = right i64 value
    xor r10d, r10d  # r10d = right kind 0 (int-like)
    jmp .Lcmp_have  # both sides classified
.Lcmp_rf:  # right is a float
    mov r11, [rsi + 16]  # r11 = right f64 bits
    mov r10d, 1  # r10d = right kind 1 (float)
.Lcmp_have:  # kinds in r8d/r10d, payloads in r9/r11
    test r8d, r8d  # left a float?
    jnz .Lcmp_left_float  # yes: float-float or mixed below
    test r10d, r10d  # left int-like; right a float?
    jnz .Lcmp_int_float  # yes: mixed compare below
    cmp r9, r11  # both int-like: plain signed compare
    jl .Lcmp_neg  # left smaller (r8d is 0: no negation)
    jg .Lcmp_pos  # left greater (r8d is 0: no negation)
    xor eax, eax  # equal values
    xor edx, edx  # ordered
    ret  # return (0, ordered) in rax/rdx
.Lcmp_left_float:  # left is a float
    test r10d, r10d  # right a float too?
    jnz .Lcmp_float_float  # yes: direct f64 compare below
    mov rax, r11  # mixed: i = right int value
    mov rdx, r9  # mixed: d bits = left float
    mov r8d, 1  # negate at the end (operands are swapped)
    jmp .Lcmp_mixed  # decide (i, d), then flip
.Lcmp_int_float:  # left int-like, right float: natural order
    mov rax, r9  # rax = i (int value)
    mov rdx, r11  # rdx = d bits (float value)
    xor r8d, r8d  # no negation (r8d already 0, kept explicit)
.Lcmp_mixed:  # rax = i, rdx = d bits, r8d = negate flag
    mov r9, rdx  # r9 = d bits for the mantissa math
    shl r9, 12  # drop the sign and exponent fields
    shr r9, 12  # r9 = mantissa M (low 52 bits)
    mov rcx, rdx  # rcx = d bits for the exponent math
    shr rcx, 52  # shift the exponent field down
    and ecx, 0x7FF  # ecx = E2 (biased exponent field)
    cmp ecx, 0x7FF  # infinite or nan?
    je .Lcmp_inf_nan  # decide by kind below
    test ecx, ecx  # zero exponent field?
    jnz .Lcmp_normal_exp  # no: normal range below
    test r9, r9  # subnormal or zero?
    jz .Lcmp_d_zero  # zero: compare i against zero
    jmp .Lcmp_e_neg  # nonzero subnormal: |d| < 1, exponent path below
.Lcmp_inf_nan:  # E2 all ones: nan is unordered, inf exceeds every int
    test r9, r9  # mantissa nonzero?
    jnz .Lcmp_unordered  # nan: unordered, like CPython
    test rdx, rdx  # sign bit of d (rdx still holds d bits)
    jns .Lcmp_neg  # d = +inf: every int is smaller
    jmp .Lcmp_pos  # d = -inf: every int is greater
.Lcmp_d_zero:  # d is +/-0.0: equal only to int zero
    cmp rax, 0  # test the int against zero
    je .Lcmp_eq  # i == 0: equal (signed zeroes compare equal)
    jg .Lcmp_pos  # i > 0: int is greater
    jmp .Lcmp_neg  # i < 0: int is smaller
.Lcmp_normal_exp:  # normal d: E = E2 - 1023, the true binary exponent
    sub ecx, 1023  # ecx = E (floor(log2(|d|)))
    cmp ecx, 63  # huge magnitude?
    jge .Lcmp_e_big  # |d| >= 2^63 exceeds every int
    cmp ecx, 0  # tiny magnitude?
    jl .Lcmp_e_neg  # |d| < 1: int decides, below
    movq xmm0, rdx  # xmm0 = d for truncation
    cvttsd2si r9, xmm0  # r9 = trunc(d), exact (fits: |d| < 2^63)
    cmp rax, r9  # compare the int against the truncated double
    jl .Lcmp_neg  # int is smaller
    jg .Lcmp_pos  # int is greater
    cvtsi2sd xmm1, r9  # xmm1 = (double)j, exact (truncation only clears bits)
    movq xmm0, rdx  # xmm0 = d again
    subsd xmm0, xmm1  # xmm0 = leftover fraction f (finite: no nan here)
    xorpd xmm1, xmm1  # xmm1 = +0.0
    ucomisd xmm0, xmm1  # ordered compare of the fraction
    jp .Lcmp_unordered  # unreachable for finite inputs, kept defensive
    je .Lcmp_eq  # zero fraction: exactly equal
    ja .Lcmp_neg  # positive fraction: d is greater, so i is smaller
    jmp .Lcmp_pos  # negative fraction: d is smaller, so i is greater
.Lcmp_e_big:  # E >= 63: |d| >= 2^63, beyond every int64
    test rdx, rdx  # sign bit of d (rdx still holds d bits)
    jns .Lcmp_neg  # d > 0: every int is smaller
    jmp .Lcmp_pos  # d < 0: every int is greater
.Lcmp_e_neg:  # E < 0: |d| < 1 (d nonzero: zero took its own path)
    cmp rax, 0  # test the int against zero
    je .Lcmp_e_neg_zero  # i == 0: the sign of d decides
    jg .Lcmp_pos  # i >= 1 exceeds d
    jmp .Lcmp_neg  # i <= -1 trails d
.Lcmp_e_neg_zero:  # i == 0 with tiny nonzero d: order by the sign of d
    test rdx, rdx  # sign bit of d (rdx still holds d bits)
    jns .Lcmp_neg  # d > 0: int zero is smaller
    jmp .Lcmp_pos  # d < 0: int zero is greater
.Lcmp_float_float:  # both sides float: one ordered hardware compare
    movq xmm0, r9  # xmm0 = left f64
    movq xmm1, r11  # xmm1 = right f64
    ucomisd xmm0, xmm1  # -0.0 == +0.0 here; nan sets all three flags
    jp .Lcmp_unordered  # nan involved: unordered, like CPython
    je .Lcmp_eq_raw  # equal (r8d is 1 here: must NOT negate)
    ja .Lcmp_pos_raw  # left greater (likewise raw)
    mov rax, -1  # left smaller (likewise raw; mov rax keeps all 64 bits)
    xor edx, edx  # ordered
    ret  # return (-1, ordered) in rax/rdx
.Lcmp_eq_raw:  # float-float equal: never negated
    xor eax, eax  # equal
    xor edx, edx  # ordered
    ret  # return (0, ordered) in rax/rdx
.Lcmp_pos_raw:  # float-float greater: never negated
    mov eax, 1  # greater
    xor edx, edx  # ordered
    ret  # return (+1, ordered) in rax/rdx
.Lcmp_pos:  # (i, d)-order says +1: honor the mixed-order negate flag
    test r8d, r8d  # swapped operands (float on the left)?
    jnz .Lcmp_neg_raw  # yes: flip to -1
    mov eax, 1  # greater
    xor edx, edx  # ordered
    ret  # return (+1, ordered) in rax/rdx
.Lcmp_neg:  # (i, d)-order says -1: honor the mixed-order negate flag
    test r8d, r8d  # swapped operands (float on the left)?
    jnz .Lcmp_plus  # yes: flip to +1
    mov rax, -1  # smaller (mov rax keeps all 64 bits: -1, not 2**32-1)
    xor edx, edx  # ordered
    ret  # return (-1, ordered) in rax/rdx
.Lcmp_plus:  # raw +1 for the flipped mixed case (a separate label because
    mov eax, 1  # jumping into .Lcmp_pos would re-test the flag and loop
    xor edx, edx  # ordered
    ret  # return (+1, ordered) in rax/rdx
.Lcmp_eq:  # exact equality (negation-proof: -0 == +0 either way)
    xor eax, eax  # equal
    xor edx, edx  # ordered
    ret  # return (0, ordered) in rax/rdx
.Lcmp_unordered:  # nan involved: unordered
    xor eax, eax  # no order to report
    mov edx, 1  # unordered flag set
    ret  # return (0, unordered) in rax/rdx
.Lcmp_neg_raw:  # negated -1 for the swapped mixed case
    mov rax, -1  # smaller (mov rax keeps all 64 bits: -1, not 2**32-1)
    xor edx, edx  # ordered
    ret  # return (-1, ordered) in rax/rdx

# ---- cmp_float_operands (shared): validate, then num_cmp ---------------------------
# Inputs: rbx/r12 = borrowed operands, at least one a float. Validates both
# are numeric (int/bool/float, else TypeError like CPython: 1.5 < "a"
# raises), then tail-calls num_cmp. Leaf-shaped: no pushes of its own.
cmp_float_operands:  # entry: rbx/r12 hold borrowed operands
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare left tag against int
    je .Lcf_right  # left is numeric, check the right side
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare left tag against bool
    je .Lcf_right  # left is numeric, check the right side
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare left tag against float
    je .Lcf_right  # left is numeric, check the right side
    jmp abort_type  # non-numeric left with a float right: TypeError, like CPython
.Lcf_right:  # left is numeric; same test for the right operand
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    lea rcx, [rip + type_int]  # int boxes pass
    cmp rax, rcx  # compare right tag against int
    je .Lcf_go  # right is numeric: compare exactly
    lea rcx, [rip + type_bool]  # True/False carry int payloads too
    cmp rax, rcx  # compare right tag against bool
    je .Lcf_go  # right is numeric: compare exactly
    lea rcx, [rip + type_float]  # float tag?
    cmp rax, rcx  # compare right tag against float
    je .Lcf_go  # right is numeric: compare exactly
    jmp abort_type  # non-numeric right with a float left: TypeError, like CPython
.Lcf_go:  # both sides numeric: exact compare
    mov rdi, rbx  # arg1 = borrowed left
    mov rsi, r12  # arg2 = borrowed right
    jmp num_cmp  # tail call: its ret resumes our caller (leaf: no stack use)

# ---- obj_hash_float: CPython _Py_HashDouble, exactly --------------------------------
# Input: rdi = borrowed float. Output: rax = u64 hash. Leaf (no calls).
# frexp splits the value (bit ops, identical to C frexp), then the mantissa
# folds 28 bits at a time with a 61-bit rotate (P = 2**61 - 1), matching
# CPython op for op. Integral floats hash like their int, so {1: 'a'}[1.0]
# hits and True maps with 1.0, like CPython. NaN hashes to 0 (CPython 3.14
# uses a nondeterministic pointer hash instead; observably equivalent here
# because nan != nan, so only identical objects hit, via the identity fast
# path before hashing, and distinct objects miss either way).
obj_hash_float:  # entry: rdi holds borrowed float pointer
    mov rax, [rdi + 16]  # rax = f64 payload bits
    mov rcx, rax  # rcx = bits for the exponent math
    shr rcx, 52  # shift the exponent field down
    and ecx, 0x7FF  # ecx = biased exponent field E2
    cmp ecx, 0x7FF  # infinite or nan?
    je .Lhash_special  # hash those by kind below
    test ecx, ecx  # zero exponent field?
    jnz .Lhash_normal  # no: normal range below
    mov rdx, rax  # E2 == 0: subnormal or zero; isolate the mantissa
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = M (low 52 bits)
    test rdx, rdx  # zero mantissa?
    jz .Lhash_zero  # +/-0.0 hashes to 0, like CPython (hash(0.0) == 0)
    bsr rcx, rdx  # rcx = index of the top set bit (0..51)
    mov r8d, 52  # r8d = shift to normalize M into [2^52, 2^53)
    sub r8d, ecx  # r8d = s = 52 - bsr
    mov r9, rdx  # r9 = M for the shift
    mov ecx, r8d  # cl = s for the variable shift
    shl r9, cl  # r9 = m_int in [2^52, 2^53)
    cvtsi2sd xmm0, r9  # exact: m_int < 2^53 fits a double
    mulsd xmm0, [rip + flt_2nm53]  # m = m_int * 2^-53 in [0.5, 1), exact
    mov eax, -1021  # frexp exponent base for subnormals
    sub eax, r8d  # eax = e = -1021 - s (min case: -1073, like frexp)
    jmp .Lhash_sign  # m in xmm0, e in eax: split the sign below
.Lhash_normal:  # E2 in [1, 0x7FE]: e = E2 - 1022, m = M scaled into [0.5, 1)
    mov edx, ecx  # edx = E2
    sub edx, 1022  # edx = frexp exponent e (0.5 <= m < 1)
    mov rcx, rax  # rcx = bits for the mantissa math
    shl rcx, 12  # drop the sign and exponent fields
    shr rcx, 12  # rcx = M (low 52 bits)
    mov rax, 0x3FE  # frexp mantissa exponent (0.5 base)
    shl rax, 52  # shift it into the exponent field
    or rcx, rax  # rcx = m bits (0.5 + fraction)
    movq xmm0, rcx  # xmm0 = m, exact by construction
    mov eax, edx  # eax = e
    jmp .Lhash_sign  # m in xmm0, e in eax: split the sign below
.Lhash_zero:  # zero hash (also the nan hash: documented above)
    xor eax, eax  # rax = 0
    ret  # return 0 in rax
.Lhash_special:  # E2 all ones: inf hashes to +/-314159, nan to 0
    mov rdx, rax  # rdx = bits for the mantissa test
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = M (low 52 bits)
    test rdx, rdx  # nonzero mantissa?
    jnz .Lhash_zero  # nan: 0 (documented above)
    test rax, rax  # sign bit of the infinity
    jns .Lhash_inf_pos  # +inf: 314159
    mov rax, -314159  # -inf: -314159, like CPython (full 64-bit negative)
    ret  # return -314159 in rax
.Lhash_inf_pos:  # +inf hash
    mov eax, 314159  # +inf: 314159, like CPython
    ret  # return 314159 in rax
.Lhash_sign:  # xmm0 = m (magnitude in [0.5, 1]), eax = e: sign from the payload
    mov r11, [rdi + 16]  # r11 = f64 payload bits (rdi survived: only rax/rcx/rdx used above)
    shr r11, 63  # r11d = sign flag: 1 when the input was negative (m folds as magnitude either way)
.Lhash_fold:  # fold loop: `while (m)` in C, 28 bits per pass over the mantissa
    xor r10d, r10d  # r10 = x = 0 running hash (C starts at zero)
    xorpd xmm1, xmm1  # xmm1 = +0.0 for the zero test
    ucomisd xmm0, xmm1  # ordered compare m against zero
    je .Lhash_adjust  # m == 0 (e.g. integral input): skip the fold
.Lhash_fold_loop:  # one 28-bit fold per pass (at most 3 passes for doubles)
    mov rdx, r10  # rdx = x for the 61-bit rotate: ((x << 28) & P) | (x >> 33)
    shl rdx, 28  # x << 28 (wraps mod 2^64, like C unsigned)
    movabs rcx, 0x1fffffffffffffff  # rcx = P = 2**61 - 1
    and rdx, rcx  # & P
    shr r10, 33  # x >> (61 - 28)
    or rdx, r10  # rotated x
    mov r10, rdx  # x = rotl61(x, 28)
    movsd xmm1, [rip + flt_2p28]  # xmm1 = 2**28
    mulsd xmm0, xmm1  # m *= 2**28 (exact: power-of-two scaling)
    sub eax, 28  # e -= 28
    cvttsd2si rdx, xmm0  # rdx = y = integer part (fits: m * 2**28 < 2**28)
    cvtsi2sd xmm1, rdx  # xmm1 = (double)y, exact
    subsd xmm0, xmm1  # m -= y (matches C op-for-op)
    add r10, rdx  # x += y
    movabs rcx, 0x1fffffffffffffff  # rcx = P again
    cmp r10, rcx  # x >= P?
    jb .Lhash_fold_test  # no: next pass
    sub r10, rcx  # yes: x -= P (C keeps x < P here)
.Lhash_fold_test:  # loop while m != 0
    xorpd xmm1, xmm1  # xmm1 = +0.0 for the zero test
    ucomisd xmm0, xmm1  # ordered compare m against zero
    jne .Lhash_fold_loop  # nonzero: fold the next 28 bits
.Lhash_adjust:  # C: e = e>=0 ? e%61 : 61-1-((-1-e)%61), i.e. rotl amount mod 61
    cmp eax, 0  # negative exponent?
    jge .Lhash_emod  # no: e % 61 below
    not eax  # eax = ~e = -1-e (>= 0: e stays above -1100 here)
    xor edx, edx  # clear high half for the divide
    mov ecx, 61  # divisor 61 (prime modulus bits)
    div ecx  # edx = (-1-e) % 61
    mov eax, 60  # C computes 61-1-remainder
    sub eax, edx  # eax = 60 - ((-1-e) % 61), in [0, 60]
    jmp .Lhash_rot  # rotate below
.Lhash_emod:  # e >= 0: reduce mod 61
    xor edx, edx  # clear high half for the divide
    mov ecx, 61  # divisor 61
    div ecx  # edx = e % 61
    mov eax, edx  # eax = e % 61, in [0, 60]
.Lhash_rot:  # x = ((x << e) & P) | (x >> (61 - e)): 61-bit rotate by e
    mov r9d, eax  # r9d saves e (rax is needed for P below; r9 is dead now)
    mov ecx, eax  # ecx = e
    mov rdx, r10  # rdx = x
    shl rdx, cl  # x << e (wraps mod 2^64, like C unsigned)
    movabs rax, 0x1fffffffffffffff  # rax = P
    and rdx, rax  # & P
    mov ecx, 61  # 61 - e for the right shift
    sub ecx, r9d  # (e = 0 gives 61: x < 2^61, so the shift yields 0, correct)
    shr r10, cl  # x >> (61 - e)
    or rdx, r10  # rotated x
    mov r10, rdx  # x = rotl61(x, e)
    test r11d, r11d  # negative input?
    jz .Lhash_nosign  # no: x is final
    neg r10  # yes: x = -x mod 2^64 (C multiplies the unsigned x by -1)
.Lhash_nosign:  # r10 = signed hash: -1 becomes -2, like CPython
    mov rax, r10  # rax = hash value
    cmp rax, -1  # the reserved error sentinel?
    jne .Lhash_done  # no: done
    mov rax, -2  # yes: -2 instead (CPython never returns -1 from a hash)
.Lhash_done:  # rax = hash
    ret  # return hash in rax

# ---- mulShift64 / mulShiftAll64 (Ryu 128-bit scale, no libm) -----------------------
# mulShift64(m, table, j) = floor(m * MUL / 2^j) with MUL the 128-bit table
# value. x86 mul gives the full 128-bit product directly, and shrd folds the
# final shift into one instruction. mulShiftAll64 evaluates the mv/mp/mm
# bounds (4m, 4m+2, 4m-1-mmShift) with three products.
mulShift64:  # rdi = m, rsi = limb pointer, edx = j -> rax = scaled value
    mov ecx, edx  # ecx = j (mul preserves rcx)
    mov rax, rdi  # rax = m for the low-limb product
    mul qword ptr [rsi]  # rdx:rax = m * limb0 (b0)
    mov r8, rdx  # r8 = b0hi (b0lo is unused: only b0 >> 64 matters)
    mov rax, rdi  # rax = m for the high-limb product
    mul qword ptr [rsi + 8]  # rdx:rax = m * limb1 (b2)
    add rax, r8  # lo = b2lo + b0hi
    adc rdx, 0  # hi = b2hi + carry (rdx:rax is the 128-bit sum)
    sub ecx, 64  # s = j - 64 (always in [1, 63] here)
    shrd rax, rdx, cl  # rax = sum >> s (low 64 bits: exactly the C shift)
    ret  # return scaled value in rax
mulShiftAll64:  # rdi = m2, rsi = entry, edx = j, r8d = mmShift
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds m2
    push r12  # save r12, holds table entry
    push r13  # save r13, holds j
    push r14  # save r14, holds vr
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx = m2 (< 2^53, so 4m fits easily)
    mov r12, rsi  # r12 = table entry pointer
    mov r13d, edx  # r13d = j
    mov r15d, r8d  # r15d = mmShift
    lea rdi, [rbx*4]  # rdi = 4m (mv)
    mov rsi, r12  # rsi = table entry
    mov edx, r13d  # edx = j
    call mulShift64  # rax = vr
    mov r14, rax  # r14 = vr
    lea rdi, [rbx*4+2]  # rdi = 4m+2 (mp: the upper bound)
    mov rsi, r12  # rsi = table entry
    mov edx, r13d  # edx = j
    call mulShift64  # rax = vp
    mov r11, rax  # r11 = vp (mulShift64 never touches r11: leaf uses rax/rcx/rdx/r8)
    mov rdi, rbx  # rdi = m2 for the lower bound
    shl rdi, 2  # rdi = 4m
    dec rdi  # rdi = 4m-1
    sub rdi, r15  # rdi = 4m-1-mmShift (mm, 64-bit: no borrow issue)
    mov rsi, r12  # rsi = table entry
    mov edx, r13d  # edx = j
    call mulShift64  # rax = vm
    mov rcx, rax  # rcx = vm
    mov rdx, r11  # rdx = vp
    mov rax, r14  # rax = vr
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return (vr, vp, vm) in rax/rdx/rcx

# ---- pow5_factor_ge / pow2_factor_ge (Ryu trailing-zero tests) ------------------
# Both are leaves used by the digit loop. pow5Factor multiplies by the modular
# inverse of 5 (wraps mod 2^64, exactly like C unsigned) and counts how long
# the product stays small; the count is the exponent of 5 dividing the value.
# pow5_factor_ge preserves r8/r9/r10: callers keep digit-loop flags there.
pow5_factor_ge:  # rdi = value (!= 0), esi = p -> eax = (5^p divides value)
    push r8  # save r8 (digit-loop scratch in callers; leaf: no alignment need)
    push r9  # save r9 (vmIsTrailingZeros flag in callers)
    push r10  # save r10 (vrIsTrailingZeros flag in callers)
    mov r8, rdi  # r8 = running value
    movabs r9, 14757395258967641293  # r9 = modular inverse of 5 mod 2^64
    movabs r10, 3689348814741910323  # r10 = floor(2^64 / 5) threshold
    xor ecx, ecx  # ecx = factor count
.Lpf5_loop:  # one multiply per factor of 5
    mov rax, r8  # rax = value for the multiply
    mul r9  # rdx:rax = value * inv5 (low 64 bits wrap, like C unsigned)
    mov r8, rax  # value = value * inv5 mod 2^64
    cmp r8, r10  # still small?
    ja .Lpf5_done  # no: counted every factor there is
    inc ecx  # one more factor of 5
    jmp .Lpf5_loop  # test the reduced value
.Lpf5_done:  # ecx = exponent of 5 dividing the input
    cmp ecx, esi  # count >= p?
    setae al  # al = 1 when divisible by 5^p
    movzx eax, al  # zero-extend the answer
    pop r10  # restore r10
    pop r9  # restore r9
    pop r8  # restore r8
    ret  # return 1/0 in eax
pow2_factor_ge:  # rdi = value (!= 0), esi = p (< 64) -> eax = (2^p divides value)
    mov ecx, esi  # ecx = p
    mov rax, 1  # 1 << p needs the 1 in rax
    shl rax, cl  # rax = 2^p (p < 64: always valid)
    dec rax  # rax = mask of the low p bits (p = 0 gives 0: always true)
    test rdi, rax  # any low bit set?
    setz al  # al = 1 when all p low bits are zero
    movzx eax, al  # zero-extend the answer
    ret  # return 1/0 in eax

# ---- ryu_d2d (Ryu shortest-digits core, ported from ryu/d2s.c) -------------------
# Input: rdi = abs bits of a nonzero finite double. Output: rax = M, rdx = e
# with value = M * 10^e, the shortest decimal that round-trips (matching
# CPython repr digits exactly; formatting happens in print_float). The port
# follows d2d() op for op: decode, power-of-5/10 scaling through the split
# tables, the q<=21 / q<=1 / q<63 trailing-zero refinements, then the digit
# loop (general ~0.7% path plus the specialized two-at-a-time fast path).
# All arithmetic is integer (mul/div/shift); doubles never appear here.
ryu_d2d:  # entry: rdi holds abs bits (nonzero, finite)
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds mmShift below
    push r12  # save r12, holds q below
    push r13  # save r13, holds e2 below
    push r14  # save r14, holds m2 below
    push r15  # save r15, keeps stack aligned (holds acceptBounds below)
    sub rsp, 64  # scratch: [rsp]=vr [rsp+8]=vp [rsp+16]=vm [rsp+24]=e10
                 # [rsp+32]=removed [rsp+40]=lastRemoved [rsp+48]=div temp
    mov rax, rdi  # rax = bits for the exponent math
    shr rax, 52  # shift the exponent field down
    and eax, 0x7FF  # eax = biased exponent field
    mov r12, rdi  # r12 = bits for the mantissa math (reused as q later)
    shl r12, 12  # drop the sign and exponent fields
    shr r12, 12  # r12 = mantissa
    test eax, eax  # zero exponent field?
    jnz .Lryu_normal  # no: normal range below
    mov r13d, -1076  # e2 for subnormals (1 - 1023 - 52 - 2)
    mov r14, r12  # m2 = mantissa (no implicit bit below 2^52)
    jmp .Lryu_decoded  # decode done
.Lryu_normal:  # exponent field in [1, 0x7FE]: implicit leading bit set
    mov r13d, eax  # r13d = exponent field
    sub r13d, 1077  # r13d = e2 = exp - 1023 - 52 - 2
    mov r14, r12  # r14 = mantissa for the bit set below
    bts r14, 52  # m2 |= 2^52 (the implicit leading bit)
.Lryu_decoded:  # r13d = e2, r14 = m2, r12 = mantissa, eax = exp field
    xor r15d, r15d  # acceptBounds = 0 until proven even
    test r14b, 1  # lowest bit of m2?
    setz r15b  # acceptBounds = (m2 is even)
    xor ebx, ebx  # ebx = mmShift = 0 until proven 1
    test r12, r12  # nonzero mantissa?
    jnz .Lryu_mm1  # yes: mmShift = 1
    cmp eax, 1  # exponent field <= 1?
    jg .Lryu_scale  # no (normal, integral mantissa): mmShift stays 0
.Lryu_mm1:  # subnormal, or normal with a fractional mantissa
    mov ebx, 1  # mmShift = 1
.Lryu_scale:  # e2 in r13d: pick the decimal scaling direction
    cmp r13d, 0  # which way does this value scale?
    jl .Lryu_neg  # negative: multiply by 5^-e2, divide by 10^q
    mov eax, r13d  # eax = e2 for log10Pow2: (e2 * 78913) >> 18
    imul eax, eax, 78913  # fits 32 bits: e2 <= 971 here
    shr eax, 18  # eax = floor(log10(2^e2))
    cmp r13d, 3  # tiny exponent?
    jle .Lryu_q0  # q needs no shave for e2 <= 3
    dec eax  # q = log10Pow2(e2) - 1
.Lryu_q0:  # eax = q (decimal exponent of the scale)
    mov r12d, eax  # r12d = q (callee-saved: survives the table call)
    mov [rsp + 24], r12  # e10 = q (zero-extended: q >= 0 here)
    mov eax, r12d  # eax = q for pow5bits: ((q * 1217359) >> 19) + 1
    imul eax, eax, 1217359  # fits 32 bits: q <= 292 here
    shr eax, 19  # floor(log2(5^q))
    inc eax  # pow5bits(q)
    add eax, 124  # k = 125 + pow5bits(q) - 1
    mov ecx, r12d  # ecx = q for the shift math
    sub ecx, r13d  # ecx = q - e2
    add ecx, eax  # ecx = i = -e2 + q + k
    lea rsi, [rip + DOUBLE_POW5_INV_SPLIT]  # rsi = inverse-power table base
    mov eax, r12d  # rax = q for the entry math
    shl rax, 4  # 16 bytes per entry (two u64 limbs)
    add rsi, rax  # rsi = table entry for q
    mov rdi, r14  # rdi = m2
    mov edx, ecx  # edx = i (the mulShift distance)
    mov r8d, ebx  # r8d = mmShift
    call mulShiftAll64  # rax = vr, rdx = vp, rcx = vm
    mov [rsp], rax  # vr parked
    mov [rsp + 8], rdx  # vp parked
    mov [rsp + 16], rcx  # vm parked
    xor r9d, r9d  # vmIsTrailingZeros = false (set below when proven)
    xor r10d, r10d  # vrIsTrailingZeros = false (set below when proven)
    cmp r12d, 21  # small q?
    ja .Lryu_digits  # no: no refinement available, like C
    mov rax, r14  # rax = m2 for mv = 4 * m2
    shl rax, 2  # rax = mv (m2 < 2^53: no overflow)
    mov rcx, rax  # rcx = mv saved (div clobbers rax/rdx only)
    xor edx, edx  # clear high half for the divide
    mov rdi, 5  # divisor 5 (rdi dead since decode: safe scratch)
    div rdi  # rax = mv/5, rdx = mv%5 = mvMod5 (same value as C's mv-5*div5)
    test rdx, rdx  # mv a multiple of 5?
    jnz .Lryu_mod5nz  # no: acceptBounds decides below
    mov rdi, rcx  # yes: rdi = mv for the divisibility test
    mov esi, r12d  # esi = q
    call pow5_factor_ge  # eax = (5^q divides mv)
    mov r10b, al  # vrIsTrailingZeros = result (vmIs stays false)
    jmp .Lryu_digits  # refinement done
.Lryu_mod5nz:  # mv not a multiple of 5: acceptBounds picks the refinement
    test r15d, r15d  # even m2 (accept the closer bound)?
    jz .Lryu_vp_adj  # no: shrink vp below
    mov rdi, rcx  # rdi = mv for the divisibility test
    dec rdi  # mv - 1 ...
    sub rdi, rbx  # ... minus mmShift (64-bit: no borrow issue)
    mov esi, r12d  # esi = q
    call pow5_factor_ge  # eax = (5^q divides mv-1-mmShift)
    mov r9b, al  # vmIsTrailingZeros = result (vrIs stays false)
    jmp .Lryu_digits  # refinement done
.Lryu_vp_adj:  # odd m2: vp shrinks by 0 or 1, like C's `vp -= multipleOf...`
    mov rdi, rcx  # rdi = mv for the divisibility test
    add rdi, 2  # mv + 2 (mp without the x4: same divisibility)
    mov esi, r12d  # esi = q
    call pow5_factor_ge  # eax = (5^q divides mv+2)
    movzx eax, al  # eax = 0/1
    sub [rsp + 8], rax  # vp -= result
    jmp .Lryu_digits  # refinement done (both flags stay false)
.Lryu_neg:  # e2 < 0: q = log10Pow5(-e2) - (-e2 > 1)
    mov eax, r13d  # eax = e2 (negative)
    neg eax  # eax = -e2 in [1, 1076]
    imul eax, eax, 732923  # fits 32 bits: 1076 * 732923 < 2^31
    shr eax, 20  # eax = floor(log10(5^-e2))
    cmp r13d, -1  # -e2 > 1?
    jge .Lryu_q1  # e2 == -1: no shave
    dec eax  # q = log10Pow5(-e2) - 1
.Lryu_q1:  # eax = q
    mov r12d, eax  # r12d = q (callee-saved: survives the table call)
    mov eax, r12d  # eax = q for e10 = q + e2 (signed)
    add eax, r13d  # (q and e2 are small: no overflow)
    movsxd rdx, eax  # sign-extend e10 (may be negative)
    mov [rsp + 24], rdx  # e10 parked
    mov eax, r13d  # eax = e2
    neg eax  # eax = -e2
    sub eax, r12d  # eax = i = -e2 - q
    mov ecx, eax  # ecx = i saved (imul clobbers eax)
    imul eax, eax, 1217359  # pow5bits(i): i <= 325 here, fits 32 bits
    shr eax, 19  # floor(log2(5^i))
    inc eax  # pow5bits(i)
    sub eax, 125  # k = pow5bits(i) - 125
    mov edx, r12d  # edx = q
    sub edx, eax  # edx = j = q - k
    lea rsi, [rip + DOUBLE_POW5_SPLIT]  # rsi = power table base
    movsxd rax, ecx  # rax = i for the entry math
    shl rax, 4  # 16 bytes per entry
    add rsi, rax  # rsi = table entry for i
    mov rdi, r14  # rdi = m2
    mov r8d, ebx  # r8d = mmShift
    call mulShiftAll64  # rax = vr, rdx = vp, rcx = vm (edx = j above)
    mov [rsp], rax  # vr parked
    mov [rsp + 8], rdx  # vp parked
    mov [rsp + 16], rcx  # vm parked
    xor r9d, r9d  # vmIsTrailingZeros = false (set below when proven)
    xor r10d, r10d  # vrIsTrailingZeros = false (set below when proven)
    cmp r12d, 1  # tiny q?
    ja .Lryu_q63  # no: check the q < 63 case below
    mov r10b, 1  # vrIsTrailingZeros = true (mv has 2+ trailing zero bits)
    test r15d, r15d  # acceptBounds?
    jz .Lryu_vp_dec  # no: shrink vp below
    mov r9b, bl  # yes: vmIsTrailingZeros = (mmShift == 1), like C
    jmp .Lryu_digits  # refinement done
.Lryu_vp_dec:  # odd m2 with tiny q: vp shrinks by one, like C's `--vp`
    sub qword ptr [rsp + 8], 1  # --vp
    jmp .Lryu_digits  # refinement done (both flags: vrIs true, vmIs false)
.Lryu_q63:  # q in [2, ...): test the binary trailing zeros of mv
    cmp r12d, 63  # q < 63?
    jae .Lryu_digits  # no: no refinement available, like C
    mov rax, r14  # rax = m2 for mv = 4 * m2
    shl rax, 2  # rax = mv
    mov rdi, rax  # rdi = mv for the divisibility test
    mov esi, r12d  # esi = q
    call pow2_factor_ge  # eax = (2^q divides mv)
    mov r10b, al  # vrIsTrailingZeros = result (vmIs stays false)
.Lryu_digits:  # vr/vp/vm parked, flags in r9b/r10b: strip shortest digits
    mov qword ptr [rsp + 32], 0  # removed = 0
    mov qword ptr [rsp + 40], 0  # lastRemoved = 0
    test r9b, r9b  # vm trailing zeros?
    jnz .Lryu_general  # yes: general path below
    test r10b, r10b  # vr trailing zeros?
    jnz .Lryu_general  # yes: general path below
    mov rdi, 100  # specialized path: rdi = 100 for the div100 steps
    mov rax, [rsp + 8]  # rax = vp for div100
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vpDiv100
    mov r11, rax  # r11 = vpDiv100 saved (div clobbers rax/rdx only)
    mov rax, [rsp + 16]  # rax = vm for div100
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vmDiv100
    mov [rsp + 48], rax  # vmDiv100 parked
    cmp r11, rax  # vpDiv100 > vmDiv100?
    jbe .Lryu_spec_loop  # no: skip the two-at-a-time step
    mov rax, [rsp]  # rax = vr for div100
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vrDiv100, rdx = vrMod100
    cmp rdx, 50  # roundUp = (vrMod100 >= 50)
    setae r10b  # r10b = roundUp (flags repurposed: trailing-zero flags are false here)
    mov [rsp], rax  # vr = vrDiv100
    mov rax, [rsp + 48]  # rax = vmDiv100
    mov [rsp + 16], rax  # vm = vmDiv100
    mov [rsp + 8], r11  # vp = vpDiv100
    add qword ptr [rsp + 32], 2  # removed += 2
.Lryu_spec_loop:  # one digit at a time while the bounds stay separated
    mov rax, [rsp + 8]  # rax = vp for div10
    xor edx, edx  # clear high half for the divide
    mov rdi, 10  # divisor 10
    div rdi  # rax = vpDiv10
    mov r11, rax  # r11 = vpDiv10 saved
    mov rax, [rsp + 16]  # rax = vm for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vmDiv10
    mov [rsp + 48], rax  # vmDiv10 parked
    cmp r11, rax  # vpDiv10 > vmDiv10?
    jbe .Lryu_spec_done  # no: bounds met, digits are final
    mov rax, [rsp]  # rax = vr for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vrDiv10, rdx = vrMod10
    cmp rdx, 5  # roundUp = (vrMod10 >= 5)
    setae r10b  # r10b = roundUp
    mov [rsp], rax  # vr = vrDiv10
    mov [rsp + 8], r11  # vp = vpDiv10
    mov rax, [rsp + 48]  # rax = vmDiv10
    mov [rsp + 16], rax  # vm = vmDiv10
    add qword ptr [rsp + 32], 1  # removed += 1
    jmp .Lryu_spec_loop  # test the tightened bounds
.Lryu_spec_done:  # output = vr + (vr == vm || roundUp)
    mov rax, [rsp]  # rax = vr
    cmp rax, [rsp + 16]  # vr == vm?
    je .Lryu_spec_add  # yes: round up (the bound is inclusive)
    test r10b, r10b  # roundUp?
    jz .Lryu_out  # no: vr is final
.Lryu_spec_add:  # take vr + 1
    inc rax  # output = vr + 1
.Lryu_out:  # rax = output mantissa M
    mov rdx, [rsp + 24]  # rdx = e10
    add rdx, [rsp + 32]  # rdx = e = e10 + removed
    jmp .Lryu_ret  # digits done
.Lryu_general:  # general path: digit loop with trailing-zero tracking
    mov rdi, 10  # rdi = 10 for every div10 below (div preserves rdi)
.Lryu_gen_loop1:  # strip while the bounds stay separated
    mov rax, [rsp + 8]  # rax = vp for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vpDiv10
    mov r11, rax  # r11 = vpDiv10 saved (div clobbers rax/rdx only)
    mov rax, [rsp + 16]  # rax = vm for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vmDiv10, rdx = vmMod10
    mov [rsp + 48], rax  # vmDiv10 parked
    mov r8, rdx  # r8 = vmMod10 saved (caller-saved: no calls in this loop)
    cmp r11, rax  # vpDiv10 > vmDiv10?
    jbe .Lryu_gen_after1  # no: first loop is done
    mov rax, [rsp]  # rax = vr for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vrDiv10, rdx = vrMod10
    test r8, r8  # vmMod10 == 0?
    setz cl  # cl = (vmMod10 == 0)
    and r9b, cl  # vmIsTrailingZeros &= (vmMod10 == 0)
    cmp qword ptr [rsp + 40], 0  # lastRemoved == 0?
    setz cl  # cl = (lastRemoved == 0)
    and r10b, cl  # vrIsTrailingZeros &= (lastRemoved == 0)
    mov [rsp + 40], rdx  # lastRemoved = vrMod10
    mov [rsp], rax  # vr = vrDiv10
    mov [rsp + 8], r11  # vp = vpDiv10
    mov rax, [rsp + 48]  # rax = vmDiv10
    mov [rsp + 16], rax  # vm = vmDiv10
    add qword ptr [rsp + 32], 1  # removed += 1
    jmp .Lryu_gen_loop1  # test the tightened bounds
.Lryu_gen_after1:  # first loop done: maybe strip zeros while vm stays round
    test r9b, r9b  # vmIsTrailingZeros?
    jz .Lryu_gen_even  # no: skip the second loop
.Lryu_gen_loop2:  # strip while vm stays a multiple of 10
    mov rax, [rsp + 16]  # rax = vm for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vmDiv10, rdx = vmMod10
    test rdx, rdx  # vmMod10 == 0?
    jnz .Lryu_gen_even  # no: second loop is done
    mov [rsp + 48], rax  # vmDiv10 parked
    mov rax, [rsp + 8]  # rax = vp for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vpDiv10
    mov r11, rax  # r11 = vpDiv10 saved
    mov rax, [rsp]  # rax = vr for div10
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = vrDiv10, rdx = vrMod10
    cmp qword ptr [rsp + 40], 0  # lastRemoved == 0?
    setz cl  # cl = (lastRemoved == 0)
    and r10b, cl  # vrIsTrailingZeros &= (lastRemoved == 0)
    mov [rsp + 40], rdx  # lastRemoved = vrMod10
    mov [rsp], rax  # vr = vrDiv10
    mov [rsp + 8], r11  # vp = vpDiv10
    mov rax, [rsp + 48]  # rax = vmDiv10
    mov [rsp + 16], rax  # vm = vmDiv10
    add qword ptr [rsp + 32], 1  # removed += 1
    jmp .Lryu_gen_loop2  # test the next multiple
.Lryu_gen_even:  # round-half-even for exact .....50..0: lastRemoved 5 -> 4
    test r10b, r10b  # vrIsTrailingZeros?
    jz .Lryu_gen_out  # no: no adjustment
    cmp qword ptr [rsp + 40], 5  # lastRemoved == 5?
    jne .Lryu_gen_out  # no: no adjustment
    test qword ptr [rsp], 1  # vr odd?
    jnz .Lryu_gen_out  # odd: round up (the 5 stays)
    mov qword ptr [rsp + 40], 4  # even: round down (the 5 becomes 4)
.Lryu_gen_out:  # output = vr + ((vr == vm && (!accept || !vmIsTz)) || last >= 5)
    mov rax, [rsp]  # rax = vr
    cmp rax, [rsp + 16]  # vr == vm?
    jne .Lryu_gen_round  # no: only the lastRemoved rule can add
    test r15d, r15d  # acceptBounds?
    jz .Lryu_gen_add  # no: the inclusive bound takes vr + 1
    test r9b, r9b  # vmIsTrailingZeros?
    jz .Lryu_gen_add  # no: the inclusive bound takes vr + 1
    jmp .Lryu_gen_round  # accept and round: only the lastRemoved rule can add
.Lryu_gen_round:  # lastRemoved >= 5?
    cmp qword ptr [rsp + 40], 5  # compare lastRemoved against 5
    jae .Lryu_gen_add  # yes: round up
    jmp .Lryu_out  # no: vr is final
.Lryu_gen_add:  # take vr + 1
    inc rax  # output = vr + 1
    jmp .Lryu_out  # join the shared exit (e10 + removed below)

.Lryu_ret:  # rax = M, rdx = e
    add rsp, 64  # drop the scratch slots
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return (M, e) in rax/rdx

# ---- print_float: shortest round-trip float spelling --------------------------------
# Input: rdi = borrowed float. Writes CPython repr bytes (print uses str(),
# which agrees with repr() for floats). Handles sign, signed zero, inf/nan,
# then delegates finite nonzero values to ryu_d2d plus the CPython formatter
# below. Output matches CPython byte for byte on every finite double.
print_float:  # entry: rdi holds borrowed float pointer
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds float object
    push r12  # save r12, holds sign bit below
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
    mov rbx, rdi  # rbx keeps borrowed float
    mov rax, [rbx + 16]  # rax = f64 payload bits
    mov r12, rax  # r12 = bits for the sign math
    shr r12, 63  # r12d = sign (0/1, zero-extended)
    mov rcx, rax  # rcx = bits for the exponent math
    shr rcx, 52  # shift the exponent field down
    and ecx, 0x7FF  # ecx = biased exponent field E2
    cmp ecx, 0x7FF  # infinite or nan?
    je .Lpf_special  # spelled by kind below
    test ecx, ecx  # zero exponent field?
    jnz .Lpf_ryu  # normal: Ryu digits below
    mov rdx, rax  # subnormal or zero: isolate the mantissa
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = M (low 52 bits)
    test rdx, rdx  # zero mantissa?
    jz .Lpf_zero  # +/-0.0: fixed "0.0" spelling below
.Lpf_ryu:  # finite nonzero: shortest digits plus CPython formatting
    movabs rdx, 0x7fffffffffffffff  # rdx = absolute-value mask
    and rax, rdx  # rax = abs bits (ryu_d2d takes the magnitude)
    sub rsp, 32  # output buffer (scientific max is 24 bytes: sign + digit + dot + 16 + e + sign + 3)
    mov rdi, rax  # rdi = abs bits for the digit core
    call ryu_d2d  # rax = M, rdx = e (r12d sign survives: callee-saved)
    mov rsi, rsp  # rsi = output buffer
    call format_float  # rax = byte length (M/e in rax/rdx, sign in r12d)
    mov rdx, rax  # rdx = length for the write
    mov rsi, rsp  # rsi = buffer for the write
    mov rdi, 1  # stdout fd for write_all
    call write_all  # write the repr bytes
    add rsp, 32  # drop the output buffer
    jmp .Lpf_ret  # done
.Lpf_zero:  # signed zero: "-" plus "0.0", like CPython
    sub rsp, 32  # output buffer (4 bytes used)
    mov rsi, rsp  # rsi = buffer cursor
    test r12d, r12d  # negative?
    jz .Lpf_zp  # no: plain "0.0"
    mov byte ptr [rsi], 45  # '-' sign, like CPython's "-0.0"
    inc rsi  # advance past the sign
.Lpf_zp:  # cursor in rsi: spell "0.0"
    mov byte ptr [rsi], 48  # '0'
    mov byte ptr [rsi + 1], 46  # '.'
    mov byte ptr [rsi + 2], 48  # '0'
    add rsi, 3  # cursor past "0.0"
    mov rdx, rsi  # rdx = end for the length math
    sub rdx, rsp  # rdx = byte length (3 or 4)
    mov rsi, rsp  # rsi = buffer for the write
    mov rdi, 1  # stdout fd for write_all
    call write_all  # write the zero spelling
    add rsp, 32  # drop the output buffer
    jmp .Lpf_ret  # done
.Lpf_special:  # infinite or nan: spelled by kind, like CPython
    mov rdx, rax  # rdx = bits for the mantissa test
    shl rdx, 12  # drop the sign and exponent fields
    shr rdx, 12  # rdx = M (low 52 bits)
    test rdx, rdx  # nonzero mantissa?
    jnz .Lpf_nan  # nan: plain "nan" below (CPython drops the nan sign)
    sub rsp, 32  # output buffer (4 bytes used)
    mov rsi, rsp  # rsi = buffer cursor
    test r12d, r12d  # negative?
    jz .Lpf_ip  # no: plain "inf"
    mov byte ptr [rsi], 45  # '-' sign, like CPython's "-inf"
    inc rsi  # advance past the sign
.Lpf_ip:  # cursor in rsi: spell "inf"
    mov byte ptr [rsi], 105  # 'i'
    mov byte ptr [rsi + 1], 110  # 'n'
    mov byte ptr [rsi + 2], 102  # 'f'
    add rsi, 3  # cursor past "inf"
    mov rdx, rsi  # rdx = end for the length math
    sub rdx, rsp  # rdx = byte length (3 or 4)
    mov rsi, rsp  # rsi = buffer for the write
    mov rdi, 1  # stdout fd for write_all
    call write_all  # write the inf spelling
    add rsp, 32  # drop the output buffer
    jmp .Lpf_ret  # done
.Lpf_nan:  # nan: CPython spells every nan "nan" (sign dropped)
    sub rsp, 32  # output buffer (3 bytes used)
    mov byte ptr [rsp], 110  # 'n'
    mov byte ptr [rsp + 1], 97  # 'a'
    mov byte ptr [rsp + 2], 110  # 'n'
    mov rdi, 1  # stdout fd for write_all
    lea rsi, [rsp]  # rsi = buffer (own stack slot)
    mov rdx, 3  # "nan" is 3 bytes
    call write_all  # write the nan spelling
    add rsp, 32  # drop the output buffer
.Lpf_ret:  # repr bytes written
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # return to caller

# ---- format_float: CPython repr formatting for Ryu digits --------------------------
# Inputs: rax = M (mantissa, >= 1), rdx = e (signed decimal exponent,
# value = M * 10^e), r12d = sign (0/1), rsi = output buffer (>= 32 bytes).
# Output: rax = byte length. Fixed notation when -4 < decpt <= 16 where
# decpt = e + digits(M) (like CPython: 1e15 is "1000000000000000.0" but 1e16
# is "1e+16", 0.0001 stays fixed but 1e-05 goes scientific); scientific
# otherwise with a 2+-digit signed exponent. Leaf: uses div only, preserves
# rbx/r12-r15 (r12d is the sign input and is only read).
format_float:  # entry: M/e/sign/buf in rax/rdx/r12d/rsi
    mov r8, rsi  # r8 = buffer cursor (rsi stays the base for the length math)
    mov r9, rax  # r9 = M for digit extraction
    mov r10, rdx  # r10 = e for the decpt math
    sub rsp, 24  # digit temp: M has at most 17 digits, least-first below
    xor ecx, ecx  # ecx = digit count L
    mov rax, r9  # rax = M for the extraction loop
    mov rdi, 10  # divisor 10 (div preserves rdi)
.Lff_ext:  # extract digits least-significant-first
    xor edx, edx  # clear high half for the divide
    div rdi  # rax = quotient, rdx = digit value
    mov [rsp + rcx], dl  # store the digit byte (count < 17 < 24: always fits)
    inc ecx  # one more digit
    test rax, rax  # quotient done?
    jnz .Lff_ext  # no: extract the next digit
    mov r11d, ecx  # r11d = L (r11 survives div: only rax/rdx clobbered)
    mov rax, r10  # rax = e for the decpt math
    add rax, rcx  # rax = decpt = e + L (signed, in [-323, 325])
    mov r10, rax  # r10 = decpt
    test r12d, r12d  # negative?
    jz .Lff_nosign  # no: no sign byte
    mov byte ptr [r8], 45  # '-' sign
    inc r8  # advance past the sign
.Lff_nosign:  # cursor in r8: fixed when -4 < decpt <= 16, like CPython
    cmp r10, 16  # decpt > 16?
    jg .Lff_sci  # yes: scientific (1e16 is "1e+16")
    cmp r10, -4  # decpt <= -4?
    jle .Lff_sci  # yes: scientific (1e-05 is "1e-05", but 0.0001 is fixed)
    jmp .Lff_fixed  # otherwise fixed notation
.Lff_sci:  # scientific: d1[.d2...]e(+|-)XX with >= 2 exponent digits
    mov eax, r11d  # eax = L for the first-digit index
    dec eax  # index of the most significant digit
    mov al, [rsp + rax]  # al = first digit value
    add al, 48  # ASCII digit
    mov [r8], al  # first digit
    inc r8  # advance past it
    cmp r11d, 1  # single digit?
    je .Lff_sci_exp  # yes: no decimal point ("1e+16", like CPython)
    mov byte ptr [r8], 46  # '.' decimal point
    inc r8  # advance past it
    mov eax, r11d  # eax = L for the rest-digit index
    sub eax, 2  # index of the second digit
.Lff_sci_rest:  # emit digits L-2 down to 0
    mov dl, [rsp + rax]  # dl = digit value
    add dl, 48  # ASCII digit
    mov [r8], dl  # next digit
    inc r8  # advance past it
    dec eax  # next index down
    jns .Lff_sci_rest  # while index >= 0 (dec sets SF: jns means >= 0)
.Lff_sci_exp:  # cursor in r8: spell e(+|-)XX
    mov byte ptr [r8], 101  # 'e'
    inc r8  # advance past it
    mov rax, r10  # rax = decpt for E = decpt - 1
    dec rax  # rax = E (signed, in [-324, 324])
    test rax, rax  # negative?
    jns .Lff_exp_pos  # no: '+' sign
    neg rax  # rax = |E|
    mov byte ptr [r8], 45  # '-' sign
    jmp .Lff_exp_mag  # spell the magnitude below
.Lff_exp_pos:  # nonnegative exponent
    mov byte ptr [r8], 43  # '+' sign
.Lff_exp_mag:  # rax = |E|: at least two digits, like CPython ("e-05", "e+16")
    inc r8  # advance past the sign
    cmp rax, 100  # three digits?
    jae .Lff_exp3  # yes: hundreds/tens/ones
    cmp rax, 10  # two digits?
    jae .Lff_exp2  # yes: tens/ones
    mov byte ptr [r8], 48  # leading zero ("e-05", not "e-5")
    inc r8  # advance past it
    add al, 48  # ASCII ones digit
    mov [r8], al  # ones digit
    inc r8  # advance past it
    jmp .Lff_len  # exponent done
.Lff_exp2:  # two-digit exponent
    xor edx, edx  # clear high half for the divide
    mov rdi, 10  # divisor 10
    div rdi  # rax = tens, rdx = ones (|E| < 100: al/ah naming safe below)
    add al, 48  # ASCII tens digit
    mov [r8], al  # tens digit
    inc r8  # advance past it
    add dl, 48  # ASCII ones digit
    mov [r8], dl  # ones digit
    inc r8  # advance past it
    jmp .Lff_len  # exponent done
.Lff_exp3:  # three-digit exponent (|E| <= 324 here)
    xor edx, edx  # clear high half for the divide
    mov rdi, 100  # divisor 100
    div rdi  # rax = hundreds, rdx = tens*10+ones
    add al, 48  # ASCII hundreds digit
    mov [r8], al  # hundreds digit
    inc r8  # advance past it
    mov rax, rdx  # rax = tens*10+ones for the next divide
    xor edx, edx  # clear high half for the divide
    mov rdi, 10  # divisor 10
    div rdi  # rax = tens, rdx = ones
    add al, 48  # ASCII tens digit
    mov [r8], al  # tens digit
    inc r8  # advance past it
    add dl, 48  # ASCII ones digit
    mov [r8], dl  # ones digit
    inc r8  # advance past it
    jmp .Lff_len  # exponent done
.Lff_fixed:  # fixed notation: three shapes by decpt vs the digit count
    cmp r10, 0  # decpt <= 0?
    jg .Lff_fx_ge1  # no: decpt >= 1 below
    mov byte ptr [r8], 48  # '0' ones place
    mov byte ptr [r8 + 1], 46  # '.' decimal point
    add r8, 2  # advance past "0."
    mov rcx, r10  # rcx = decpt for the zero math
    neg rcx  # rcx = -decpt leading zeros ("0.0001" has three)
.Lff_fx_z1:  # emit the leading zeros
    test rcx, rcx  # any left?
    jz .Lff_fx_digits  # no: digits follow
    mov byte ptr [r8], 48  # '0'
    inc r8  # advance past it
    dec rcx  # one fewer left
    jmp .Lff_fx_z1  # emit the next zero
.Lff_fx_digits:  # emit all L digits most-significant-first
    mov eax, r11d  # eax = L for the start index
    dec eax  # index of the most significant digit
    mov ecx, r11d  # ecx = L digits to emit
.Lff_fx_dloop:  # emit one digit per trip
    test ecx, ecx  # any left?
    jz .Lff_len  # no: fixed spelling is complete
    mov dl, [rsp + rax]  # dl = digit value
    add dl, 48  # ASCII digit
    mov [r8], dl  # next digit
    inc r8  # advance past it
    dec eax  # next index down
    dec ecx  # one fewer left
    jmp .Lff_fx_dloop  # emit the next digit
.Lff_fx_ge1:  # decpt >= 1: compare against the digit count in r11d
    cmp r10, r11  # decpt >= L?
    jl .Lff_fx_mid  # no: decimal point lands inside the digits
    mov eax, r11d  # yes: emit all digits first
    dec eax  # index of the most significant digit
    mov ecx, r11d  # ecx = L digits to emit
.Lff_fx_all:  # emit every digit most-significant-first
    test ecx, ecx  # any left?
    jz .Lff_fx_trail  # no: trailing zeros follow
    mov dl, [rsp + rax]  # dl = digit value
    add dl, 48  # ASCII digit
    mov [r8], dl  # next digit
    inc r8  # advance past it
    dec eax  # next index down
    dec ecx  # one fewer left
    jmp .Lff_fx_all  # emit the next digit
.Lff_fx_trail:  # emit (decpt - L) zeros, then ".0" (CPython always shows it)
    mov rcx, r10  # rcx = decpt for the zero math
    sub rcx, r11  # rcx = decpt - L trailing zeros
.Lff_fx_z2:  # emit the trailing zeros
    test rcx, rcx  # any left?
    jz .Lff_fx_dot0  # no: ".0" follows
    mov byte ptr [r8], 48  # '0'
    inc r8  # advance past it
    dec rcx  # one fewer left
    jmp .Lff_fx_z2  # emit the next zero
.Lff_fx_dot0:  # integral fixed values spell ".0", like CPython ("100.0")
    mov byte ptr [r8], 46  # '.'
    mov byte ptr [r8 + 1], 48  # '0'
    add r8, 2  # advance past ".0"
    jmp .Lff_len  # fixed spelling is complete
.Lff_fx_mid:  # 1 <= decpt < L: point lands inside the digit run
    mov eax, r11d  # eax = L for the start index
    dec eax  # index of the most significant digit
    mov ecx, r10d  # ecx = decpt digits before the point (fits 32 bits here)
.Lff_fx_m1:  # emit the pre-point digits
    test ecx, ecx  # any left?
    jz .Lff_fx_dot  # no: decimal point follows
    mov dl, [rsp + rax]  # dl = digit value
    add dl, 48  # ASCII digit
    mov [r8], dl  # next digit
    inc r8  # advance past it
    dec eax  # next index down
    dec ecx  # one fewer left
    jmp .Lff_fx_m1  # emit the next digit
.Lff_fx_dot:  # decimal point inside the run
    mov byte ptr [r8], 46  # '.'
    inc r8  # advance past it
    mov ecx, r11d  # ecx = L for the post-point math
    sub ecx, r10d  # ecx = L - decpt digits after the point (both small here)
.Lff_fx_m2:  # emit the post-point digits
    test ecx, ecx  # any left?
    jz .Lff_len  # no: fixed spelling is complete
    mov dl, [rsp + rax]  # dl = digit value
    add dl, 48  # ASCII digit
    mov [r8], dl  # next digit
    inc r8  # advance past it
    dec eax  # next index down
    dec ecx  # one fewer left
    jmp .Lff_fx_m2  # emit the next digit
.Lff_len:  # cursor in r8, base in rsi: length is the difference
    mov rax, r8  # rax = end for the length math
    sub rax, rsi  # rax = byte length
    add rsp, 24  # drop the digit temp
    ret  # return length in rax

.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety

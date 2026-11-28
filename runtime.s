# runtime.s — aython straight-line MVP runtime (x86-64 Linux, no libc).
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
# Syscalls used (rax = number, rdi/rsi/rdx = args):
#   write = 1  (rdi fd, rsi buf, rdx len)
#   mmap  = 9  (rdi addr, rsi len, rdx prot, r10 flags, r8 fd, r9 off)
#   exit  = 60 (rdi status)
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
arena_base:  # start address of memory arena
    .skip 8  # reserve 8 bytes for arena base
arena_ptr:  # current bump pointer of arena
    .skip 8  # reserve 8 bytes for arena cursor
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
print_depth:  # nesting depth guard for printing
    .skip 8  # reserve 8 bytes for print depth
exc_depth:  # active try-handler count (0 means uncaught aborts exit)
    .skip 8  # reserve 8 bytes for handler depth
exc_kind:  # kind id of the in-flight exception (1..10, see below)
    .skip 8  # reserve 8 bytes for the propagated kind
exc_stack_rbp:  # saved frame bases, one per active try (max 64)
    .skip 512  # reserve 64 qwords for saved rbp values
exc_stack_rsp:  # saved stack pointers, one per active try (max 64)
    .skip 512  # reserve 64 qwords for saved rsp values
exc_stack_rip:  # handler addresses, one per active try (max 64)
    .skip 512  # reserve 64 qwords for handler rips
saved_argc:  # process argc, stashed by _start before aligning rsp
    .skip 8  # reserve 8 bytes for the saved argument count
saved_argv:  # address of argv[0] on the kernel stack, stashed by _start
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
ch_squote:  # single quote for repr() of strings
    .ascii "'"  # exact byte wrapping a repr string
ch_obrace:  # single open brace char
    .ascii "{"  # dict opening brace
ch_cbrace:  # single close brace char
    .ascii "}"  # dict closing brace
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
abort_msg:  # shared abort entry point
    mov rdx, rsi  # rdx gets message length from rsi
    mov rsi, rdi  # rsi gets message pointer from rdi
    mov rdi, 2  # rdi gets stderr fd 2
    mov rax, 1  # rax gets write syscall number 1
    syscall  # write message to stderr
    mov rdi, 1  # rdi gets exit status 1
    mov rax, 60  # rax gets exit syscall number 60
    syscall  # exit process with status 1
    ud2  # trap in case exit ever returns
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

# ---- try/except machinery: handler stack plus kind-tagged unwind ----------------
# Exception kinds are small integers so generated dispatch is a compare:
# 1 TypeError, 2 IndexError, 3 KeyError, 4 ValueError, 5 RuntimeError,
# 6 ZeroDivisionError, 7 OverflowError, 8 MemoryError, 9 RecursionError,
# 10 FileNotFoundError.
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
exc_raise:  # rdi = kind id 1..10: explicit raise from generated code
    mov rax, rdi  # rax = kind for the shared check below
    jmp exc_check  # same unwind-or-exit as the abort_* entries
exc_check:  # rax = kind id: unwind to a handler, or exit when none
    cmp qword ptr [rip + exc_depth], 0  # any active handler?
    je exc_abort_uncaught  # none: exit with the kind's message
    mov [rip + exc_kind], rax  # remember the kind for handler dispatch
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
    mov rbx, rdi  # rbx keeps fd across syscalls
    mov r12, rsi  # r12 keeps current buffer position
    mov r13, rdx  # r13 keeps bytes still to write
write_all_loop:  # top of write retry loop
    test r13, r13  # check if bytes remain
    jz write_all_done  # exit loop when count is zero
    mov rdi, rbx  # rdi gets fd for syscall
    mov rsi, r12  # rsi gets current buffer address
    mov rdx, r13  # rdx gets remaining length
    mov rax, 1  # rax gets write syscall number 1
    syscall  # write bytes to file
    cmp rax, 0  # check written count in rax
    jle write_all_done  # stop on error or zero return
    add r12, rax  # advance buffer by bytes written
    sub r13, rax  # shrink remaining count
    jmp write_all_loop  # retry with leftover bytes
write_all_done:  # loop exit, all or failed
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
    lea rcx, [rip + type_range]  # rcx gets address of range tag
    cmp rax, rcx  # compare object type with range
    je decref_free_range  # go free range if it matches
    jmp decref_unwind  # unknown type, just unwind
decref_free_int:  # int free path starts here
    mov rax, [rip + free_int_head]  # rax gets int free list head
    mov [rbx + 16], rax  # store old head in value slot
    mov [rip + free_int_head], rbx  # push freed block onto int list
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
.Ladd_seq:  # at least one side is not int-like: concat or TypeError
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
.Lmul_seq:  # at least one side is not int-like: repeat or TypeError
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

# ---- str helpers: new, concat, repeat, substr, index ---------------------------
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
# Input rdi = object. Output al = truth value. Clobbers rcx/rdx.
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
    lea rdx, [rip + type_range]  # rdx points at range type marker
    cmp rcx, rdx  # check whether object is a range
    je truth_list  # ranges test their length too (len lives at +16)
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
.Llt_seqtag:  # at least one side is not int-like: sequence or TypeError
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
.Lle_seqtag:  # at least one side is not int-like: sequence or TypeError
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
.Lgt_seqtag:  # at least one side is not int-like: sequence or TypeError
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
.Lge_seqtag:  # at least one side is not int-like: sequence or TypeError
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
    jne abort_type  # anything else is unorderable against an int, like CPython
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
    jne abort_type  # anything else is unorderable against an int, like CPython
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
    jne abort_type  # anything else is unorderable against an int, like CPython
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
    jne abort_type  # anything else is unorderable against an int, like CPython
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
# (rbx, r12-r15), which recursive calls preserve by contract.
.p2align 4  # align code to 16 bytes for fast fetch
.globl obj_eq  # export equality helper
.type obj_eq, @function  # mark symbol as a function
obj_eq:  # entry: rdi/rsi hold borrowed left/right, returns owned bool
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
    je eq_true  # identical pointers are always equal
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
eq_try_dict:  # left is no list, tuple, or str: maybe a dict or range
    mov rax, [rbx + 8]  # rax reloads left type pointer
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
eq_try_numeric:  # left is no sequence, try int/bool by value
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
eq_true:  # operands are equal
    lea rdi, [rip + aython_true]  # rdi points at immortal True singleton
    call aython_incref  # take new owned ref to True
    jmp eq_ret  # join common return path
eq_false:  # operands are unequal
    lea rdi, [rip + aython_false]  # rdi points at immortal False singleton
    call aython_incref  # take new owned ref to False
eq_ret:  # rax holds owned immortal bool result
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
contains_range:  # range path: arithmetic, no allocation
    mov rax, [rbx + 8]  # rax = needle tag at offset 8
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare needle tag against int
    je contains_range_have  # plain int needle, read its value
    lea rcx, [rip + type_bool]  # True/False count as 1/0
    cmp rax, rcx  # compare needle tag against bool
    jne contains_false  # non-int needles are absent, like CPython
contains_range_have:  # needle is int-like
    cmp qword ptr [r12 + 16], 0  # empty range?
    je contains_false  # nothing is in an empty range
    mov r13, [rbx + 16]  # r13 = needle value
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
    jmp abort_type  # lists and dicts are unhashable, like CPython
obj_hash_int:  # int payload is already a good hash
    mov rax, [rdi + 16]  # rax = boxed value at offset 16
    ret  # return hash in rax
obj_hash_bool:  # bool payload is 0/1, matching CPython hash(True) == 1
    mov rax, [rdi + 16]  # rax = boxed value at offset 16
    ret  # return hash in rax
obj_hash_none:  # None needs a hash that is not a small-int collision magnet
    movabs rax, 0x9e3779b97f4a7a55  # fixed 64-bit constant for None
    ret  # return hash in rax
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
    sub rsp, 8  # scratch: [rsp] = running hash (keeps 16-byte alignment)
    mov rbx, rdi  # rbx keeps borrowed tuple (survives the recursion below)
    mov r12, [rbx + 16]  # r12 keeps element count
    mov r13, [rbx + 32]  # r13 keeps item buffer base
    xor r14d, r14d  # r14d zeroes element index i
    movabs rax, 0xcbf29ce484222325  # FNV offset basis, like strings
    xor rax, r12  # fold the element count in first (empty tuples differ)
    mov rcx, 0x100000001b3  # FNV prime for 64-bit (wraps mod 2^64, by design)
    imul rax, rcx  # multiply by the prime
    mov [rsp], rax  # running hash starts from basis ^ count
    jmp obj_hash_tuple_test  # enter the element loop
obj_hash_tuple_loop:  # one FNV combine per element hash
    mov rdi, [r13 + r14*8]  # rdi = borrowed element i
    call obj_hash  # rax = element hash (aborts TypeError when unhashable)
    mov rcx, [rsp]  # rcx = running hash
    xor rcx, rax  # fold the element hash into the low bits
    mov rax, 0x100000001b3  # FNV prime for 64-bit (wraps mod 2^64, by design)
    imul rcx, rax  # multiply by the prime
    mov [rsp], rcx  # running hash updated
    inc r14  # advance to the next element
obj_hash_tuple_test:  # loop while i < count
    cmp r14, r12  # compare index against count
    jl obj_hash_tuple_loop  # hash the next element
    mov rax, [rsp]  # rax = combined hash
    add rsp, 8  # drop the scratch slot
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
# order) instead of looking the index up as a key. Unpacking ``a, b = d``
# binds dict keys in CPython too (iteration yields keys), so both the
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
    mov rdi, rbx  # arg1 = container (helper borrows it)
    mov rsi, r12  # arg2 = index (helper borrows it)
    call obj_getitem  # rax = owned element (lists/tuples/strs/ranges)
    jmp unpack_getitem_ret  # element owned, join the exit
unpack_getitem_dict:  # dict path: positional key access
    mov rdi, rbx  # arg1 = dict (helper borrows it)
    mov rsi, r12  # arg2 = index (helper borrows it)
    call dict_key_at  # rax = owned key at position i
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
po_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- print_repr: CPython repr() spelling, used inside containers --------
# Same values as print_obj, except strings print single-quoted with
# backslash escapes (like CPython repr). Containers nest in repr mode.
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

# ---- print_quoted: one str in '...' with backslash escapes ----------------
# CPython repr rules for ASCII: backslash and quote double up with a
# backslash, \n \r \t use letter escapes, other bytes below 32 or at/over
# 127 use \xNN, everything else prints bare. Single quotes always wrap.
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
    xor r14d, r14d  # r14d zeroes byte index i
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_squote]  # point at opening quote
    mov rdx, 1  # one byte
    call write_all  # write '
print_quoted_loop:  # one output chunk per input byte
    cmp r14, r13  # check byte index against length
    jae print_quoted_end  # done when all bytes spelled
    mov al, [r12 + r14]  # al loads source byte i
    cmp al, 92  # backslash?
    je print_quoted_bs  # double it
    cmp al, 39  # single quote?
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
print_quoted_sq:  # quote gains a backslash: \'
    mov word ptr [rsp], 0x275c  # scratch = "\'" (little-endian pair)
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
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_squote]  # point at closing quote
    mov rdx, 1  # one byte
    call write_all  # write '
    add rsp, 16  # drop the scratch buffer
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- Slice 3: methods pack 1 ------------------------------------------------
# str: split/join/find/replace/strip. list: extend/pop/remove.
# dict: get/pop/keys/values/items/update/setdefault. Plus obj_delitem
# for `del a[i]` / `del d[k]`. Ownership follows the house rule: every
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
# (tab..carriage-return 9-13, or space 32). Leaf: no calls, no stack.
is_ws:  # entry: al holds the byte to test (dead after the call)
    cmp al, 32  # space is the common case
    je is_ws_yes  # ZF set means whitespace
    sub al, 9  # tab..carriage-return folds to 0..4 (wraps below 9, fine)
    cmp al, 4  # inside the folded range?
    jbe is_ws_yes  # ZF set means whitespace
    ret  # fallthrough means above: ZF clear means not whitespace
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

# ---- list_extend ---------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed iterable (list, str,
# dict, or range, like the `for` statement). Appends every element in
# order (dicts contribute keys, strs one-char strings). Returns
# nothing; the generated code boxes the None.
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
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # str iterable?
    je list_extend_str  # one-char strings via str_index
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict iterable?
    je list_extend_dict  # keys via dict_key_at
    lea rcx, [rip + type_range]  # range tag
    cmp rax, rcx  # range iterable?
    je list_extend_range  # computed ints via range_at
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
list_extend_boxed:  # shared loop for str/dict/range via a per-kind getter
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
list_extend_get:  # box index in r14, kind in the iterable tag: fetch element
    mov rax, [r12 + 8]  # rax = iterable tag at offset 8
    lea rcx, [rip + type_str]  # str tag
    cmp rax, rcx  # str iterable?
    je list_extend_get_str  # one-char slice via str_index
    lea rcx, [rip + type_dict]  # dict tag
    cmp rax, rcx  # dict iterable?
    je list_extend_get_dict  # key via dict_key_at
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
    jne abort_type  # popping a non-list is a TypeError, like CPython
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
    jne abort_type  # removing from a non-list is a TypeError, like CPython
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
    add rsp, 16  # drop the scratch slot
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller (void)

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
    mov byte ptr [r15 + rax], 0  # NUL-terminate for the open syscall
    mov rdi, r15  # arg1 holds NUL-terminated path
    xor esi, esi  # O_RDONLY is 0: open read-only
    xor edx, edx  # mode unused without O_CREAT
    mov eax, 2  # syscall 2 is open
    syscall  # rax holds fd, or -errno on failure
    cmp rax, -4095  # kernel errors live in -4095..-1, like the mmap check
    jae abort_file  # every open failure folds to FileNotFoundError
    mov rbx, rax  # rbx keeps the fd (syscalls clobber only rcx/r11)
    mov rdi, 8192  # arg holds initial 8 KiB capacity
    call alloc_raw  # rax holds fresh data buffer (or aborts MemoryError)
    mov r12, rax  # r12 keeps the data buffer
    xor r13d, r13d  # r13 zeroes the byte count
    mov r14, 8192  # r14 holds the buffer capacity
file_read_loop:  # read one chunk, append it, repeat to EOF
    mov rdi, rbx  # fd to read from
    lea rsi, [rip + file_chunk]  # destination scratch in .bss
    mov edx, 8192  # read up to one chunk per pass
    xor eax, eax  # syscall 0 is read
    syscall  # rax holds byte count, 0 means EOF, -errno on failure
    cmp rax, -4095  # kernel error?
    jae abort_runtime  # a read failure is a RuntimeError (no OSError kind)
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
    mov eax, 3  # syscall 3 is close
    syscall  # errors ignored: the bytes already landed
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
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned str in rax

# ---- argv_list -------------------------------------------------------------
# Output: rax = new owned list of strs, one per process argument, argv[0]
# first (the program name, like CPython's sys.argv). _start stashes the
# kernel's argc/argv into saved_argc/saved_argv before aligning the stack,
# because the call frame below would otherwise lose them. Non-ASCII bytes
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
    mov r12, [rip + saved_argc]  # r12 holds argc stashed by _start
    mov r13, [rip + saved_argv]  # r13 holds argv base stashed by _start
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
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # trap if exit ever returns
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
int_abs:  # rdi = borrowed int-like -> new owned int abs, or TypeError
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
    lea rcx, [rip + type_int]  # int tag?
    cmp rax, rcx  # compare tag against int
    jne abort_type  # non-ints abort TypeError, like CPython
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

# ---- _start -------------------------------------------------------------------------------
# Kernel entry: mmap the 64 MiB arena, stash the kernel's argc/argv for
# argv_list, call the generated main_main, then exit(0). main_main takes no
# arguments and returns nothing; generated code reads argv through the
# stashed globals instead of an argument.
.p2align 4  # align entry code
.globl _start  # kernel starts here, export it
.type _start, @function  # mark entry as a function
_start:  # kernel entry point, no args and no return
    mov rbp, 0  # clear frame terminator for backtrace end
    mov rax, [rsp]  # rax holds argc (kernel layout: argc, then argv pointers)
    mov [rip + saved_argc], rax  # stash argc before the stack moves
    lea rax, [rsp + 8]  # rax holds address of argv[0]
    mov [rip + saved_argv], rax  # stash argv base before the stack moves
    and rsp, -16  # align stack to 16 bytes for calls
    xor edi, edi  # mmap hint address 0 lets kernel choose
    mov rsi, 67108864  # ask for 64 MiB arena
    mov edx, 3  # prot read plus write
    mov r10d, 0x22  # private anonymous memory, no file behind it
    mov r8, -1  # no file descriptor for anonymous mmap
    xor r9d, r9d  # offset 0
    mov eax, 9  # syscall 9 is mmap
    syscall  # trap to kernel to reserve arena
    cmp rax, -4095  # check for error return near minus 1
    jae abort_memory  # abort if mmap failed
    mov [rip + arena_base], rax  # remember arena start
    mov [rip + arena_ptr], rax  # bump pointer starts empty at base
    add rax, 67108864  # compute arena end as base plus size
    mov [rip + arena_end], rax  # remember arena limit
    call main_main  # run generated straight-line program body
    mov rdi, 0  # exit status 0 success
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned

.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety

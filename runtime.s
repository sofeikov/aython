# runtime.s — aython straight-line MVP runtime (x86-64 Linux, no libc).
#
# What this file is: the kitchen the generated code cooks in. The host
# frontend (src/aython/) emits a single `main_main` function that only
# knows how to call the helpers here. Everything the program touches —
# object memory, reference counts, arithmetic, lists, printing, dying
# with a clean message — lives in this file.
#
# Object model (draw this on paper):
#   int  (24 bytes): +0 refcnt:i64 | +8 type:ptr | +16 value:i64
#   list (40 bytes): +0 refcnt:i64 | +8 type:ptr | +16 len:i64
#                    +24 cap:i64  | +32 items:ptr (cap * 8 bytes elsewhere)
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
free_list_head:  # head of free 40-byte list headers
    .skip 8  # reserve 8 bytes for list free list
print_depth:  # nesting depth guard for printing
    .skip 8  # reserve 8 bytes for print depth

# --------------------------------------------------------------- rodata
.section .rodata  # read-only bytes for messages
msg_type:  # start of TypeError message
    .ascii "aython: TypeError\n"  # exact stderr line for bad operand types
msg_type_end:  # marker for end of TypeError text
msg_index:  # start of IndexError message
    .ascii "aython: IndexError\n"  # exact stderr line for bad list index
msg_index_end:  # marker for end of IndexError text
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
word_none:  # start of word None for printing
    .ascii "None"  # spelling printed for the None singleton
word_true:  # start of word True for printing
    .ascii "True"  # spelling printed for True, never "1"
word_false:  # start of word False for printing
    .ascii "False"  # spelling printed for False, never "0"
ch_obrack:  # single open bracket char
    .ascii "["  # list opening bracket
ch_cbrack:  # single close bracket char
    .ascii "]"  # list closing bracket
ch_comma:  # comma plus space separator
    .ascii ", "  # separator between list elements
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
.globl abort_zero
.type abort_zero, @function
.globl abort_overflow
.type abort_overflow, @function
.globl abort_memory
.type abort_memory, @function
.globl abort_recursion
.type abort_recursion, @function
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
    lea rdi, [rip + msg_type]  # rdi points to TypeError message
    mov rsi, msg_type_end - msg_type  # rsi gets TypeError message length
    jmp abort_msg  # jump to shared write plus exit
abort_index:  # entry for IndexError abort
    lea rdi, [rip + msg_index]  # rdi points to IndexError message
    mov rsi, msg_index_end - msg_index  # rsi gets IndexError message length
    jmp abort_msg  # jump to shared write plus exit
abort_zero:  # entry for ZeroDivisionError abort
    lea rdi, [rip + msg_zero]  # rdi points to ZeroDivision message
    mov rsi, msg_zero_end - msg_zero  # rsi gets ZeroDivision message length
    jmp abort_msg  # jump to shared write plus exit
abort_overflow:  # entry for OverflowError abort
    lea rdi, [rip + msg_overflow]  # rdi points to Overflow message
    mov rsi, msg_overflow_end - msg_overflow  # rsi gets Overflow message length
    jmp abort_msg  # jump to shared write plus exit
abort_memory:  # entry for MemoryError abort
    lea rdi, [rip + msg_memory]  # rdi points to MemoryError message
    mov rsi, msg_memory_end - msg_memory  # rsi gets Memory message length
    jmp abort_msg  # jump to shared write plus exit
abort_recursion:  # entry for RecursionError abort
    lea rdi, [rip + msg_recursion]  # rdi points to Recursion message
    mov rsi, msg_recursion_end - msg_recursion  # rsi gets Recursion message length
    jmp abort_msg  # jump to shared write plus exit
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
# free list; lists first release every element, then the 40-byte header
# joins its free list. Item buffers leak by MVP design (documented):
# freeing them would need size classes we do not have yet.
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
    push r12  # save r12, holds list length
    push r13  # save r13, holds items pointer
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
    jmp decref_unwind  # unknown type, just unwind
decref_free_int:  # int free path starts here
    mov rax, [rip + free_int_head]  # rax gets int free list head
    mov [rbx + 16], rax  # store old head in value slot
    mov [rip + free_int_head], rbx  # push freed block onto int list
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
    push rbp  # save rbp for frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds value
    push r12  # save r12, scratch saved
    push r13  # save r13, scratch saved
    push r14  # save r14, scratch saved
    push r15  # save r15, keeps stack aligned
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
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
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
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx
    je .Ladd_concat  # [x] + [y] concatenates, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx
    je abort_type  # int + list is a TypeError in CPython too
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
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
    mov rax, [rbx + 8]  # rax = left tag at offset 8
    lea rcx, [rip + type_list]  # list tag?
    cmp rax, rcx
    je .Lmul_repeat_ab  # [x] * n repeats, like CPython
    mov rax, [r12 + 8]  # rax = right tag at offset 8
    cmp rax, rcx
    je .Lmul_repeat_ba  # n * [x] repeats too
    call check_intlike_rbx_r12  # both operands must be int-like; bools count as 1/0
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

# ---- truthiness (shared): al = 0/1 --------------------------------------
# Input rdi = object. Output al = truth value. Clobbers rcx/rdx.
# None, False, 0 and empty lists are false; everything else is true.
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
    jmp abort_type  # other types cannot be tested, abort TypeError
truth_int:  # rdi points at an int box
    cmp qword ptr [rdi + 16], 0  # compare int value at offset 16 to zero
    je truth_false  # zero int is false
    jmp truth_true  # nonzero int is true
truth_list:  # rdi points at a list box
    cmp qword ptr [rdi + 16], 0  # compare list length at offset 16 to zero
    je truth_false  # empty list is false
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
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jl cmp_return_true  # jump if left is less than right
    jmp cmp_return_false  # otherwise result is False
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
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jle cmp_return_true  # jump if left is less than or equal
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
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jg cmp_return_true  # jump if left is greater than right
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
    mov rdi, rbx  # rdi passes left operand to numeric_value
    call numeric_value  # rax holds left i64 value
    mov r13, rax  # r13 saves left value across second call
    mov rdi, r12  # rdi passes right operand to numeric_value
    call numeric_value  # rax holds right i64 value
    cmp r13, rax  # compare left value against right value
    jge cmp_return_true  # jump if left is greater than or equal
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

# ---- obj_eq / obj_ne (lenient: never abort on mixed types) ------------------
# None == None by identity. int/bool compare by value (True == 1).
# Lists compare elementwise via recursion (length first, then pairs).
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
    jne eq_try_numeric  # non-list left takes numeric path
    mov rax, [r12 + 8]  # rax loads right type pointer at offset 8
    cmp rax, rcx  # check whether right is also a list
    jne eq_false  # list versus non-list is unequal, lenient no abort
    mov rax, [rbx + 16]  # rax loads left list length at offset 16
    cmp rax, [r12 + 16]  # compare against right list length
    jne eq_false  # different lengths means unequal
    mov r13, [rbx + 32]  # r13 holds left item buffer pointer at offset 32
    mov r14, [r12 + 32]  # r14 holds right item buffer pointer at offset 32
    mov r12, [rbx + 16]  # r12 reuses register for loop bound length
    xor r15d, r15d  # r15d zeroes loop index i
eq_list_loop:  # loop over element pairs at index r15
    cmp r15, r12  # compare index against list length
    jae eq_true  # all pairs equal means lists are equal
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
    jmp eq_list_loop  # continue loop
eq_elem_false:  # one element pair was unequal
    call aython_decref  # release owned False from unequal pair
    jmp eq_false  # whole list comparison returns False
eq_try_numeric:  # left is not a list, try int/bool by value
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
# ---- obj_len ---------------------------------------------------------------
# Input: rdi = borrowed list. Output: rax = new owned int length.
.p2align 4  # align code to 16 bytes for speed
.globl obj_len  # export obj_len so user programs can call it
.type obj_len, @function  # mark obj_len as a function symbol
obj_len:  # entry: len of borrowed list, returns new owned int
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, we use it for the list
    push r12  # save r12, callee-saved register
    push r13  # save r13, callee-saved register
    push r14  # save r14, callee-saved register
    push r15  # save r15, callee-saved register
    mov rbx, rdi  # rbx holds borrowed list from first arg
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    mov rax, [rbx + 8]  # rax holds type pointer at offset 8
    cmp rax, rcx  # compare object type against list type
    jne abort_type  # abort TypeError if not a list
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

# ---- list_load -------------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed int index.
# Output: rax = new owned reference to the element. Negative or
# past-the-end aborts IndexError; wrong types abort TypeError.
.p2align 4  # align code to 16 bytes for speed
.globl list_load  # export list_load so user programs can call it
.type list_load, @function  # mark list_load as a function symbol
list_load:  # entry: rdi holds borrowed list, rsi holds borrowed int index
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the list
    push r12  # save r12, will hold the index object
    push r13  # save r13, will hold items buffer
    push r14  # save r14, callee-saved register
    push r15  # save r15, callee-saved register
    mov rbx, rdi  # rbx holds borrowed list
    mov r12, rsi  # r12 holds borrowed int index object
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    mov rax, [rbx + 8]  # rax holds type pointer of first arg
    cmp rax, rcx  # compare object type against list type
    jne abort_type  # abort TypeError if not a list
    lea rcx, [rip + type_int]  # rcx holds address of int type marker
    mov rax, [r12 + 8]  # rax holds type pointer of index object
    cmp rax, rcx  # compare index type against int type
    jne abort_type  # abort TypeError if index is not an int
    mov rax, [r12 + 16]  # rax holds raw index value from int payload
    test rax, rax  # check sign of index
    js abort_index  # abort IndexError if index is negative
    cmp rax, [rbx + 16]  # compare index against len
    jae abort_index  # abort IndexError if index is past the end
    mov r13, [rbx + 32]  # r13 holds items buffer pointer
    mov rdi, [r13 + rax*8]  # rdi holds borrowed element at items[index]
    call aython_incref  # incref element, owned copy returns in rax
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return with new owned element in rax

# ---- list_store --------------------------------------------------------------------
# Inputs: rdi = list, rsi = int index, rdx = value (all borrowed).
# items[i] becomes the value: the new value is increfed, the overwritten
# element decrefed. Same bounds/type checks as list_load.
.p2align 4  # align code to 16 bytes for speed
.globl list_store  # export list_store so user programs can call it
.type list_store, @function  # mark list_store as a function symbol
list_store:  # entry: rdi list, rsi index int, rdx borrowed new value
    push rbp  # save caller frame pointer
    mov rbp, rsp  # set up our stack frame
    push rbx  # save rbx, will hold the list
    push r12  # save r12, will hold the index object
    push r13  # save r13, will hold the new value
    push r14  # save r14, will hold items buffer
    push r15  # save r15, will hold old element
    mov rbx, rdi  # rbx holds borrowed list
    mov r12, rsi  # r12 holds borrowed int index object
    mov r13, rdx  # r13 holds borrowed new value, list will own it
    lea rcx, [rip + type_list]  # rcx holds address of list type marker
    mov rax, [rbx + 8]  # rax holds type pointer of first arg
    cmp rax, rcx  # compare object type against list type
    jne abort_type  # abort TypeError if not a list
    lea rcx, [rip + type_int]  # rcx holds address of int type marker
    mov rax, [r12 + 8]  # rax holds type pointer of index object
    cmp rax, rcx  # compare index type against int type
    jne abort_type  # abort TypeError if index is not an int
    mov rax, [r12 + 16]  # rax holds raw index value from int payload
    test rax, rax  # check sign of index
    js abort_index  # abort IndexError if index is negative
    cmp rax, [rbx + 16]  # compare index against len
    jae abort_index  # abort IndexError if index is past the end
    mov r14, [rbx + 32]  # r14 holds items buffer pointer
    mov r15, [r14 + rax*8]  # r15 holds old element being replaced
    mov [r14 + rax*8], r13  # items[index] holds new value pointer first
    mov rdi, r13  # rdi holds new value for ownership
    call aython_incref  # incref new value first, keeps self-assign safe
    mov rdi, r15  # rdi holds old element to release
    call aython_decref  # decref old element, frees it if last owner
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return, slot now owns the new value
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
# Lists recurse with ", " separators; depth over 100 aborts instead of
# overflowing the native stack on a self-referential list.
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
po_list:  # list bracketing path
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
po_no_comma:  # print one element
    mov rdi, [r13 + r14*8]  # load element pointer items[i]
    call aython_print_obj  # recurse to print element
    inc r14  # advance to next index
    jmp po_loop  # check next element
po_end:  # list tail
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_cbrack]  # point at close bracket
    mov rdx, 1  # one byte
    call write_all  # write closing bracket
    dec qword ptr [rip + print_depth]  # count leaving one level
po_ret:  # common exit
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore caller frame pointer
    ret  # return to caller

# ---- _start -------------------------------------------------------------------------------
# Kernel entry: mmap the 64 MiB arena, call the generated main_main,
# then exit(0). main_main takes no arguments and returns nothing.
.p2align 4  # align entry code
.globl _start  # kernel starts here, export it
.type _start, @function  # mark entry as a function
_start:  # kernel entry point, no args and no return
    mov rbp, 0  # clear frame terminator for backtrace end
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

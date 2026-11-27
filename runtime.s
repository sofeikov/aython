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
.intel_syntax noprefix

# ---------------------------------------------------------------- data
.section .data
.p2align 3
.globl type_none
type_none:
    .quad 0x6e6f6e65
.globl type_bool
type_bool:
    .quad 0x626f6f6c
.globl type_int
type_int:
    .quad 0x00696e74
.globl type_list
type_list:
    .quad 0x6c697374

# Immortal singletons. refcnt = 2^62: real counts never get near it, so
# incref/decref test `refcnt >= SENTINEL` to detect immortals.
.equ SENTINEL, 0x4000000000000000

.p2align 3
.globl aython_none
aython_none:
    .quad SENTINEL
    .quad type_none
    .quad 0
.globl aython_true
aython_true:
    .quad SENTINEL
    .quad type_bool
    .quad 1
.globl aython_false
aython_false:
    .quad SENTINEL
    .quad type_bool
    .quad 0

# ------------------------------------------------------------------ bss
.section .bss
.p2align 3
arena_base:
    .skip 8
arena_ptr:
    .skip 8
arena_end:
    .skip 8
free_int_head:
    .skip 8
free_list_head:
    .skip 8
print_depth:
    .skip 8

# --------------------------------------------------------------- rodata
.section .rodata
msg_type:
    .ascii "aython: TypeError\n"
msg_type_end:
msg_index:
    .ascii "aython: IndexError\n"
msg_index_end:
msg_zero:
    .ascii "aython: ZeroDivisionError\n"
msg_zero_end:
msg_overflow:
    .ascii "aython: OverflowError\n"
msg_overflow_end:
msg_memory:
    .ascii "aython: MemoryError\n"
msg_memory_end:
msg_recursion:
    .ascii "aython: RecursionError\n"
msg_recursion_end:
word_none:
    .ascii "None"
word_true:
    .ascii "True"
word_false:
    .ascii "False"
ch_obrack:
    .ascii "["
ch_cbrack:
    .ascii "]"
ch_comma:
    .ascii ", "
ch_space:
    .ascii " "
ch_nl:
    .ascii "\n"
str_int64min:
    .ascii "-9223372036854775808"

# ----------------------------------------------------------------- text
.section .text

# ---- abort helpers: one shared stub per error kind --------------------
# Each loads its message and falls into abort_msg (write + exit, never
# returns). All runtime helpers jump here; sharing one copy keeps the
# spelling of every message in exactly one place.
abort_msg:
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, 2
    mov rax, 1
    syscall
    mov rdi, 1
    mov rax, 60
    syscall
    ud2
abort_type:
    lea rdi, [rip + msg_type]
    mov rsi, msg_type_end - msg_type
    jmp abort_msg
abort_index:
    lea rdi, [rip + msg_index]
    mov rsi, msg_index_end - msg_index
    jmp abort_msg
abort_zero:
    lea rdi, [rip + msg_zero]
    mov rsi, msg_zero_end - msg_zero
    jmp abort_msg
abort_overflow:
    lea rdi, [rip + msg_overflow]
    mov rsi, msg_overflow_end - msg_overflow
    jmp abort_msg
abort_memory:
    lea rdi, [rip + msg_memory]
    mov rsi, msg_memory_end - msg_memory
    jmp abort_msg
abort_recursion:
    lea rdi, [rip + msg_recursion]
    mov rsi, msg_recursion_end - msg_recursion
    jmp abort_msg

# ---- internal: alloc_raw --------------------------------------------
# Input: rdi = byte size (multiple of 8). Output: rax = fresh address.
# Bump-allocates inside the arena. Aborts MemoryError when exhausted.
alloc_raw:
    mov rax, [rip + arena_ptr]
    mov rcx, rax
    add rcx, rdi
    jc abort_memory
    cmp rcx, [rip + arena_end]
    ja abort_memory
    mov [rip + arena_ptr], rcx
    ret

# ---- internal: write_all --------------------------------------------
# Input: rdi = fd, rsi = buf, rdx = len. Loops until all bytes written.
write_all:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
write_all_loop:
    test r13, r13
    jz write_all_done
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rax, 1
    syscall
    cmp rax, 0
    jle write_all_done
    add r12, rax
    sub r13, rax
    jmp write_all_loop
write_all_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- aython_incref ----------------------------------------------------
# Input: rdi = object. Output: rax = same object, owned once more.
# No-op on singletons (refcnt sentinel). Never fails.
.p2align 4
.globl aython_incref
.type aython_incref, @function
aython_incref:
    mov rax, [rdi]
    movabs rcx, SENTINEL
    cmp rax, rcx
    jae incref_single
    inc qword ptr [rdi]
incref_single:
    mov rax, rdi
    ret

# ---- aython_decref ----------------------------------------------------
# Input: rdi = object being released. At zero, ints go to the 24-byte
# free list; lists first release every element, then the 40-byte header
# joins its free list. Item buffers leak by MVP design (documented):
# freeing them would need size classes we do not have yet.
.p2align 4
.globl aython_decref
.type aython_decref, @function
aython_decref:
    mov rax, [rdi]
    movabs rcx, SENTINEL
    cmp rax, rcx
    jae decref_ret
    dec qword ptr [rdi]
    jnz decref_ret
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rax, [rbx + 8]
    lea rcx, [rip + type_int]
    cmp rax, rcx
    je decref_free_int
    lea rcx, [rip + type_list]
    cmp rax, rcx
    je decref_free_list
    jmp decref_unwind
decref_free_int:
    mov rax, [rip + free_int_head]
    mov [rbx + 16], rax
    mov [rip + free_int_head], rbx
    jmp decref_unwind
decref_free_list:
    mov r12, [rbx + 16]
    mov r13, [rbx + 32]
    xor r14d, r14d
decref_elem_loop:
    cmp r14, r12
    jae decref_elem_done
    mov rdi, [r13 + r14*8]
    call aython_decref
    inc r14
    jmp decref_elem_loop
decref_elem_done:
    mov rax, [rip + free_list_head]
    mov [rbx + 16], rax
    mov [rip + free_list_head], rbx
decref_unwind:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
decref_ret:
    ret

# ---- int_new ----------------------------------------------------------
# Input: rdi = i64 value. Output: rax = new owned int.
.p2align 4
.globl int_new
.type int_new, @function
int_new:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rax, [rip + free_int_head]
    test rax, rax
    jz intnew_bump
    mov rcx, [rax + 16]
    mov [rip + free_int_head], rcx
    jmp intnew_fill
intnew_bump:
    mov rdi, 24
    call alloc_raw
intnew_fill:
    mov qword ptr [rax], 1
    lea rcx, [rip + type_int]
    mov [rax + 8], rcx
    mov [rax + 16], rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- int_add / int_sub / int_mul --------------------------------------
.p2align 4
.globl int_add
.type int_add, @function
int_add:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [rbx + 16]
    add rax, [r12 + 16]
    jo abort_overflow
    mov rdi, rax
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.p2align 4
.globl int_sub
.type int_sub, @function
int_sub:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [rbx + 16]
    sub rax, [r12 + 16]
    jo abort_overflow
    mov rdi, rax
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.p2align 4
.globl int_mul
.type int_mul, @function
int_mul:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [rbx + 16]
    imul rax, [r12 + 16]
    jo abort_overflow
    mov rdi, rax
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- int_floordiv / int_mod (Python floor semantics) -------------------
# -7 // 2 is -4 in Python but -3 in C. After truncated idiv, when the
# remainder is nonzero and remainder/divisor disagree in sign, the
# truncated quotient is one too big: decrement it (floordiv), and the
# modulo follows as a - floor_div*b (takes the divisor's sign).
# Zero divisor aborts before touching idiv (which would trap as #DE).
# INT64_MIN // -1 would overflow: abort OverflowError.
.p2align 4
.globl int_floordiv
.type int_floordiv, @function
int_floordiv:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [rbx + 16]
    mov rcx, [r12 + 16]
    test rcx, rcx
    jz abort_zero
    movabs rdx, 0x8000000000000000
    cmp rax, rdx
    jne floordiv_ok
    cmp rcx, -1
    je abort_overflow
floordiv_ok:
    mov rax, [rbx + 16]
    mov rcx, [r12 + 16]
    cqo
    idiv rcx
    test rdx, rdx
    jz floordiv_done
    mov r8, rdx
    xor r8, rcx
    jns floordiv_done
    dec rax
floordiv_done:
    mov rdi, rax
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.p2align 4
.globl int_mod
.type int_mod, @function
int_mod:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rcx, [r12 + 16]
    test rcx, rcx
    jz abort_zero
    mov rax, [rbx + 16]
    cqo
    idiv rcx
    test rdx, rdx
    jz mod_done_zero
    mov r8, rdx
    xor r8, rcx
    jns mod_have
    add rdx, rcx
    jo abort_overflow
mod_have:
    mov rdi, rdx
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
mod_done_zero:
    xor edi, edi
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- int_neg ------------------------------------------------------------
# Input: rdi = borrowed int. Output: rax = new owned negated int.
# -INT64_MIN does not fit: abort OverflowError.
.p2align 4
.globl int_neg
.type int_neg, @function
int_neg:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    lea rcx, [rip + type_int]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [rbx + 16]
    movabs rcx, 0x8000000000000000
    cmp rax, rcx
    je abort_overflow
    neg rax
    mov rdi, rax
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- truthiness (shared): al = 0/1 --------------------------------------
# Input rdi = object. Output al = truth value. Clobbers rcx/rdx.
# None, False, 0 and empty lists are false; everything else is true.
truthiness:
    lea rcx, [rip + aython_none]
    cmp rdi, rcx
    je truth_false
    lea rcx, [rip + aython_false]
    cmp rdi, rcx
    je truth_false
    lea rcx, [rip + aython_true]
    cmp rdi, rcx
    je truth_true
    mov rcx, [rdi + 8]
    lea rdx, [rip + type_int]
    cmp rcx, rdx
    je truth_int
    lea rdx, [rip + type_list]
    cmp rcx, rdx
    je truth_list
    jmp abort_type
truth_int:
    cmp qword ptr [rdi + 16], 0
    je truth_false
    jmp truth_true
truth_list:
    cmp qword ptr [rdi + 16], 0
    je truth_false
truth_true:
    mov al, 1
    ret
truth_false:
    xor al, al
    ret

# ---- aython_not -----------------------------------------------------------
# Input: rdi = borrowed object. Output: rax = new owned immortal bool.
.p2align 4
.globl aython_not
.type aython_not, @function
aython_not:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    call truthiness
    test al, al
    jnz not_is_false
    lea rdi, [rip + aython_true]
    call aython_incref
    jmp not_done
not_is_false:
    lea rdi, [rip + aython_false]
    call aython_incref
not_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- numeric value (shared): rax = i64 -------------------------------------
# Accepts int boxes and the True/False singletons (True == 1). Anything
# else aborts TypeError. Used by ordering comparisons only.
numeric_value:
    lea rcx, [rip + aython_true]
    cmp rdi, rcx
    je numeric_one
    lea rcx, [rip + aython_false]
    cmp rdi, rcx
    je numeric_zero
    mov rcx, [rdi + 8]
    lea rdx, [rip + type_int]
    cmp rcx, rdx
    jne abort_type
    mov rax, [rdi + 16]
    ret
numeric_one:
    mov rax, 1
    ret
numeric_zero:
    xor eax, eax
    ret

# ---- ordering comparisons: obj_lt/le/gt/ge ---------------------------------
# Borrow both, return new owned immortal bool. Ints and bools compare by
# value; anything else aborts TypeError.
.p2align 4
.globl obj_lt
.type obj_lt, @function
obj_lt:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call numeric_value
    mov r13, rax
    mov rdi, r12
    call numeric_value
    cmp r13, rax
    jl cmp_return_true
    jmp cmp_return_false
.p2align 4
.globl obj_le
.type obj_le, @function
obj_le:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call numeric_value
    mov r13, rax
    mov rdi, r12
    call numeric_value
    cmp r13, rax
    jle cmp_return_true
    jmp cmp_return_false
.p2align 4
.globl obj_gt
.type obj_gt, @function
obj_gt:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call numeric_value
    mov r13, rax
    mov rdi, r12
    call numeric_value
    cmp r13, rax
    jg cmp_return_true
    jmp cmp_return_false
.p2align 4
.globl obj_ge
.type obj_ge, @function
obj_ge:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    call numeric_value
    mov r13, rax
    mov rdi, r12
    call numeric_value
    cmp r13, rax
    jge cmp_return_true
    jmp cmp_return_false
cmp_return_true:
    lea rdi, [rip + aython_true]
    call aython_incref
    jmp cmp_ret_common
cmp_return_false:
    lea rdi, [rip + aython_false]
    call aython_incref
cmp_ret_common:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- obj_eq / obj_ne (lenient: never abort on mixed types) ------------------
# None == None by identity. int/bool compare by value (True == 1).
# Lists compare elementwise via recursion (length first, then pairs).
# Anything else is unequal. Each recursive call returns an owned bool
# released immediately. All loop state lives in callee-saved registers
# (rbx, r12-r15), which recursive calls preserve by contract.
.p2align 4
.globl obj_eq
.type obj_eq, @function
obj_eq:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    cmp rbx, r12
    je eq_true
    lea rcx, [rip + aython_none]
    cmp rbx, rcx
    je eq_false
    cmp r12, rcx
    je eq_false
    mov rax, [rbx + 8]
    lea rcx, [rip + type_list]
    cmp rax, rcx
    jne eq_try_numeric
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne eq_false
    mov rax, [rbx + 16]
    cmp rax, [r12 + 16]
    jne eq_false
    mov r13, [rbx + 32]
    mov r14, [r12 + 32]
    mov r12, [rbx + 16]
    xor r15d, r15d
eq_list_loop:
    cmp r15, r12
    jae eq_true
    mov rdi, [r13 + r15*8]
    mov rsi, [r14 + r15*8]
    call obj_eq
    mov rcx, rax
    lea rdx, [rip + aython_true]
    cmp rcx, rdx
    mov rdi, rcx
    jne eq_elem_false
    call aython_decref
    inc r15
    jmp eq_list_loop
eq_elem_false:
    call aython_decref
    jmp eq_false
eq_try_numeric:
    lea rcx, [rip + aython_true]
    cmp rbx, rcx
    je eq_num_right
    lea rcx, [rip + aython_false]
    cmp rbx, rcx
    je eq_num_right
    mov rax, [rbx + 8]
    lea rcx, [rip + type_int]
    cmp rax, rcx
    jne eq_false
eq_num_right:
    lea rcx, [rip + aython_true]
    cmp r12, rcx
    je eq_num_cmp
    lea rcx, [rip + aython_false]
    cmp r12, rcx
    je eq_num_cmp
    mov rax, [r12 + 8]
    lea rcx, [rip + type_int]
    cmp rax, rcx
    jne eq_false
eq_num_cmp:
    mov rdi, rbx
    call numeric_value
    mov r13, rax
    mov rdi, r12
    call numeric_value
    cmp r13, rax
    je eq_true
    jmp eq_false
eq_true:
    lea rdi, [rip + aython_true]
    call aython_incref
    jmp eq_ret
eq_false:
    lea rdi, [rip + aython_false]
    call aython_incref
eq_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.p2align 4
.globl obj_ne
.type obj_ne, @function
obj_ne:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    call obj_eq
    mov rbx, rax
    lea rcx, [rip + aython_true]
    cmp rbx, rcx
    je ne_is_false
    lea rdi, [rip + aython_true]
    call aython_incref
    mov r12, rax
    mov rdi, rbx
    call aython_decref
    mov rax, r12
    jmp ne_ret
ne_is_false:
    lea rdi, [rip + aython_false]
    call aython_incref
    mov r12, rax
    mov rdi, rbx
    call aython_decref
    mov rax, r12
ne_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- obj_len ---------------------------------------------------------------
# Input: rdi = borrowed list. Output: rax = new owned int length.
.p2align 4
.globl obj_len
.type obj_len, @function
obj_len:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    lea rcx, [rip + type_list]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov rdi, [rbx + 16]
    call int_new
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- list_new ----------------------------------------------------------------
# Output: rax = new owned empty list (capacity 8).
.p2align 4
.globl list_new
.type list_new, @function
list_new:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rax, [rip + free_list_head]
    test rax, rax
    jz listnew_bump
    mov rcx, [rax + 16]
    mov [rip + free_list_head], rcx
    mov rbx, rax
    jmp listnew_buf
listnew_bump:
    mov rdi, 40
    call alloc_raw
    mov rbx, rax
listnew_buf:
    mov rdi, 64
    call alloc_raw
    mov r12, rax
    mov qword ptr [rbx], 1
    lea rcx, [rip + type_list]
    mov [rbx + 8], rcx
    mov qword ptr [rbx + 16], 0
    mov qword ptr [rbx + 24], 8
    mov [rbx + 32], r12
    mov rax, rbx
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- list_append ---------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed item. The list keeps its own
# reference (increfs the item). Grows by doubling; old buffers leak by
# MVP design. Aborts TypeError on non-list first argument.
.p2align 4
.globl list_append
.type list_append, @function
list_append:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_list]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    mov r13, [rbx + 16]
    mov r14, [rbx + 24]
    cmp r13, r14
    jl append_store
    cld
    mov r15, r14
    shl r15, 1
    mov [rbx + 24], r15
    mov rdi, r15
    shl rdi, 3
    call alloc_raw
    mov r10, rax
    mov r11, [rbx + 32]
    mov rsi, r11
    mov rdi, r10
    mov rcx, r13
    rep movsq
    mov [rbx + 32], r10
append_store:
    mov rax, [rbx + 32]
    mov [rax + r13*8], r12
    mov rdi, r12
    call aython_incref
    inc qword ptr [rbx + 16]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- list_load -------------------------------------------------------------------
# Inputs: rdi = borrowed list, rsi = borrowed int index.
# Output: rax = new owned reference to the element. Negative or
# past-the-end aborts IndexError; wrong types abort TypeError.
.p2align 4
.globl list_load
.type list_load, @function
list_load:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    lea rcx, [rip + type_list]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    lea rcx, [rip + type_int]
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 16]
    test rax, rax
    js abort_index
    cmp rax, [rbx + 16]
    jae abort_index
    mov r13, [rbx + 32]
    mov rdi, [r13 + rax*8]
    call aython_incref
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- list_store --------------------------------------------------------------------
# Inputs: rdi = list, rsi = int index, rdx = value (all borrowed).
# items[i] becomes the value: the new value is increfed, the overwritten
# element decrefed. Same bounds/type checks as list_load.
.p2align 4
.globl list_store
.type list_store, @function
list_store:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rcx, [rip + type_list]
    mov rax, [rbx + 8]
    cmp rax, rcx
    jne abort_type
    lea rcx, [rip + type_int]
    mov rax, [r12 + 8]
    cmp rax, rcx
    jne abort_type
    mov rax, [r12 + 16]
    test rax, rax
    js abort_index
    cmp rax, [rbx + 16]
    jae abort_index
    mov r14, [rbx + 32]
    mov r15, [r14 + rax*8]
    mov [r14 + rax*8], r13
    mov rdi, r13
    call aython_incref
    mov rdi, r15
    call aython_decref
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- fixed-word prints ---------------------------------------------------------------
.p2align 4
.globl aython_print_space
.type aython_print_space, @function
aython_print_space:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rdi, 1
    lea rsi, [rip + ch_space]
    mov rdx, 1
    call write_all
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

.p2align 4
.globl aython_print_newline
.type aython_print_newline, @function
aython_print_newline:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rdi, 1
    lea rsi, [rip + ch_nl]
    mov rdx, 1
    call write_all
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- print_int_value (shared): rdi = i64 ----------------------------------------------
# Spells the number in decimal. INT64_MIN cannot be negated, so it is
# written from a fixed string. Other negatives print '-' then digits.
print_int_value:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    movabs rcx, 0x8000000000000000
    cmp rbx, rcx
    jne piv_normal
    mov rdi, 1
    lea rsi, [rip + str_int64min]
    mov rdx, 20
    call write_all
    jmp piv_ret
piv_normal:
    test rbx, rbx
    jnz piv_nonzero
    sub rsp, 16
    mov byte ptr [rsp], 48
    mov rdi, 1
    mov rsi, rsp
    mov rdx, 1
    call write_all
    add rsp, 16
    jmp piv_ret
piv_nonzero:
    test rbx, rbx
    jns piv_digits
    sub rsp, 16
    mov byte ptr [rsp], 45
    mov rdi, 1
    mov rsi, rsp
    mov rdx, 1
    call write_all
    add rsp, 16
    neg rbx
piv_digits:
    sub rsp, 32
    lea r12, [rsp + 32]
    mov rax, rbx
piv_dloop:
    xor edx, edx
    mov ecx, 10
    div rcx
    add dl, 48
    dec r12
    mov [r12], dl
    test rax, rax
    jnz piv_dloop
    lea rdx, [rsp + 32]
    sub rdx, r12
    mov rdi, 1
    mov rsi, r12
    call write_all
    add rsp, 32
piv_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- aython_print_obj --------------------------------------------------------------------
# Input: rdi = borrowed object. Writes it with no trailing newline.
# Lists recurse with ", " separators; depth over 100 aborts instead of
# overflowing the native stack on a self-referential list.
.p2align 4
.globl aython_print_obj
.type aython_print_obj, @function
aython_print_obj:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    lea rcx, [rip + aython_none]
    cmp rbx, rcx
    je po_none
    lea rcx, [rip + aython_true]
    cmp rbx, rcx
    je po_true
    lea rcx, [rip + aython_false]
    cmp rbx, rcx
    je po_false
    mov rax, [rbx + 8]
    lea rcx, [rip + type_int]
    cmp rax, rcx
    je po_int
    lea rcx, [rip + type_list]
    cmp rax, rcx
    je po_list
    jmp abort_type
po_none:
    mov rdi, 1
    lea rsi, [rip + word_none]
    mov rdx, 4
    call write_all
    jmp po_ret
po_true:
    mov rdi, 1
    lea rsi, [rip + word_true]
    mov rdx, 4
    call write_all
    jmp po_ret
po_false:
    mov rdi, 1
    lea rsi, [rip + word_false]
    mov rdx, 5
    call write_all
    jmp po_ret
po_int:
    mov rdi, [rbx + 16]
    call print_int_value
    jmp po_ret
po_list:
    mov rax, [rip + print_depth]
    cmp rax, 100
    jae abort_recursion
    inc qword ptr [rip + print_depth]
    mov r12, [rbx + 16]
    mov r13, [rbx + 32]
    xor r14d, r14d
    mov rdi, 1
    lea rsi, [rip + ch_obrack]
    mov rdx, 1
    call write_all
po_loop:
    cmp r14, r12
    jae po_end
    test r14, r14
    jz po_no_comma
    mov rdi, 1
    lea rsi, [rip + ch_comma]
    mov rdx, 2
    call write_all
po_no_comma:
    mov rdi, [r13 + r14*8]
    call aython_print_obj
    inc r14
    jmp po_loop
po_end:
    mov rdi, 1
    lea rsi, [rip + ch_cbrack]
    mov rdx, 1
    call write_all
    dec qword ptr [rip + print_depth]
po_ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

# ---- _start -------------------------------------------------------------------------------
# Kernel entry: mmap the 64 MiB arena, call the generated main_main,
# then exit(0). main_main takes no arguments and returns nothing.
.p2align 4
.globl _start
.type _start, @function
_start:
    mov rbp, 0
    and rsp, -16
    xor edi, edi
    mov rsi, 67108864
    mov edx, 3
    mov r10d, 0x22
    mov r8, -1
    xor r9d, r9d
    mov eax, 9
    syscall
    cmp rax, -4095
    jae abort_memory
    mov [rip + arena_base], rax
    mov [rip + arena_ptr], rax
    add rax, 67108864
    mov [rip + arena_end], rax
    call main_main
    mov rdi, 0
    mov eax, 60
    syscall
    ud2

.section .note.GNU-stack,"",@progbits

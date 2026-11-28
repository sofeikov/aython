.intel_syntax noprefix  # numbers/names need no % or $ below
.text  # slice 5 of the self-hosted track: sexp in, assembly out
.globl main  # crt calls here with argc/argv, export it (libc-linked)
.type main, @function  # marks it as code (not data) for the linker
.p2align 4  # align the entry to 16 bytes for efficient fetching
main:  # entry: rdi = argc, rsi = argv; returns the status to crt
    push rbp  # save crt's frame base
    mov rbp, rsp  # frame base for the scan below
    push rbx  # save rbx: holds the fd across libc calls
    push r12  # save r12: image end, fixed for the scan
    push r13  # save r13: scan cursor across libc calls
    push r14  # save r14: line number across libc calls
    push r15  # save r15: in-string flag for the var scan
    sub rsp, 8  # align for the calls below (6 pushes leave rsp % 16 == 8)
    cmp rdi, 2  # at least one file argument?
    jl .Lusage  # no file given: spell usage, exit 1
    mov rdi, [rsi + 8]  # rdi = argv[1] pointer
    xor esi, esi  # O_RDONLY = 0: open read-only
    xor edx, edx  # mode unused without O_CREAT
    call open  # rax = fd, or -1 on failure (libc sets errno)
    cmp rax, -1  # libc errors return exactly -1, unlike raw -errno
    je .Lopen_fail  # open failed: spell it, exit 1
    mov rbx, rax  # rbx keeps the fd (callee-saved, survives libc calls)
    xor edi, edi  # mmap hint address 0 lets libc choose
    mov rsi, 67108864  # ask for a 64 MiB arena, same size as the runtime
    mov edx, 3  # prot read plus write
    mov ecx, 0x22  # private anonymous memory, no file behind it (4th libc arg)
    mov r8, -1  # no file descriptor for anonymous mmap
    xor r9d, r9d  # offset 0
    call mmap  # trap to libc to reserve the arena; -1 (MAP_FAILED) on error
    cmp rax, -1  # libc signals failure with exactly -1
    je .Lno_memory  # mmap failed: spell it, exit 1
    mov [rip + arena_base], rax  # remember the arena start
    mov [rip + arena_ptr], rax  # bump pointer starts empty at base
    mov [rip + pool_ptr], rax  # decoded string bytes grow from the base too
    add rax, 67108864  # compute the arena end as base plus size
    mov [rip + arena_end], rax  # remember the arena limit
.Lread_loop:  # read the file straight into the free arena tail
    mov rax, [rip + arena_ptr]  # rax = bump cursor, also the read target
    mov rsi, rax  # rsi = destination for this chunk
    mov rcx, [rip + arena_end]  # rcx = arena limit
    sub rcx, rax  # rcx = arena bytes still free
    jz .Lno_memory  # full arena: the file does not fit, exit 1
    cmp rcx, 8192  # one chunk at a time, like dump.s
    jbe .Lhave_len  # tail smaller than a chunk: take the tail
    mov rcx, 8192  # else take a full chunk
.Lhave_len:  # rcx = bytes to ask for this pass
    mov rdx, rcx  # rdx = read length
    mov rdi, rbx  # rdi = fd to read from
    call read  # rax = byte count, 0 means EOF, -1 on failure (libc errno)
    cmp rax, -1  # libc error?
    je .Lread_fail  # read failed: spell it, exit 1
    test rax, rax  # EOF?
    jz .Lread_done  # zero bytes: image complete, scan it
    add [rip + arena_ptr], rax  # image grows by what landed
    jmp .Lread_loop  # keep draining the file
.Lread_done:  # whole file sits in [arena_base, arena_ptr)
    mov rdi, rbx  # fd to close (exit would close it, but be tidy)
    call close  # errors ignored: the bytes already landed
    mov rax, [rip + arena_ptr]  # rax = end of the file image
    mov [rip + file_end], rax  # remember where the bytes stop
    add rax, 7  # align the pool start up to 8
    and rax, -8  # clear the low bits: multiples of 8 stay put
    mov [rip + pool_ptr], rax  # decoded bytes grow above the image
    mov [rip + arena_ptr], rax  # bump past the file image
    mov r12, rax  # r12 = pool floor (kept: pass 1 needs the base below)
    mov rax, [rip + arena_base]  # rax = image start
    mov r13, rax  # r13 = pass-1 scan cursor
    mov rax, [rip + file_end]  # rax = image end
    mov r14, rax  # r14 = image end (callee-saved across the scan calls)
    xor r15d, r15d  # r15b = in-string flag for the var scan (starts clear)
.Lpass1:  # collect variable names: every (name X) outside strings and callees
    mov rax, r13  # rax = scan cursor
    sub rax, r14  # minus the image end (negative while bytes remain)
    add rax, 6  # plus the 6-byte "(name " marker size
    jg .Lpass1_done  # fewer than 6 bytes left: no more markers
    cmp r15b, 0  # inside a quoted string?
    jne .Lpass1_str  # yes: quotes and escapes only, no markers
    mov eax, [r13]  # first four bytes at the cursor
    cmp eax, 0x6d616e28  # "(nam" little-endian?
    jne .Lpass1_ch  # no marker here: check the quote byte
    cmp word ptr [r13 + 4], 0x2065  # "e " completing "(name "?
    jne .Lpass1_ch  # no: ordinary bytes
    mov rax, r13  # rax = marker position
    sub rax, [rip + arena_base]  # rax = offset from the image start
    cmp rax, 6  # room for a "(call " prefix before it?
    jb .Lpass1_var  # file starts here: cannot be a callee
    mov eax, [r13 - 6]  # four bytes before the marker
    cmp eax, 0x6c616328  # "(cal" little-endian?
    jne .Lpass1_var  # not a call: a real variable use
    cmp word ptr [r13 - 2], 0x206c  # "l " completing "(call "?
    je .Lpass1_next  # callee name (print/len): never a variable
.Lpass1_var:  # marker at r13 names a variable: intern the identifier
    lea rax, [r13 + 6]  # rax = first identifier byte
    mov rdi, rax  # rdi hunts the identifier end
.Lpass1_id:  # extend over letters, digits, underscores
    cmp rdi, r14  # past the image?
    jae .Lpass1_have  # whole tail is the name
    mov cl, [rdi]  # cl = candidate byte
    cmp cl, 0x5f  # underscore continues?
    je .Lpass1_idn  # yes: keep it
    cmp cl, 0x41  # below uppercase A?
    jb .Lpass1_idd  # maybe a digit
    cmp cl, 0x5a  # at or below uppercase Z?
    jbe .Lpass1_idn  # yes: keep it
    cmp cl, 0x61  # below lowercase a?
    jb .Lpass1_have  # ends the name
    cmp cl, 0x7a  # at or below lowercase z?
    jbe .Lpass1_idn  # yes: keep it
    jmp .Lpass1_have  # anything else ends the name
.Lpass1_idd:  # maybe a digit
    cmp cl, 0x30  # below 0?
    jb .Lpass1_have  # ends the name
    cmp cl, 0x39  # at or below 9?
    ja .Lpass1_have  # ends the name
.Lpass1_idn:  # one more name byte
    inc rdi  # past it
    jmp .Lpass1_id  # check the next byte
.Lpass1_have:  # identifier is [r13+6, rdi)
    lea rsi, [r13 + 6]  # rsi = identifier start
    mov rdx, rdi  # rdx = identifier end
    sub rdx, rsi  # rdx = identifier length
    test rdx, rdx  # empty (malformed line)?
    jz .Lpass1_next  # pass 2 refuses it: just step over the marker
    mov rax, rsi  # rax = identifier start for intern_ident
    push rdi  # save the identifier end (intern_ident clobbers rdi)
    call intern_ident  # intern (clobbers rax/rcx/rsi/rdi, keeps r12-r15)
    pop rdi  # restore the identifier end
    mov r13, rdi  # resume the scan past the identifier
    jmp .Lpass1  # check the next position
.Lpass1_next:  # callee marker or empty: step over "(name " itself
    add r13, 6  # past the marker
    jmp .Lpass1  # check the next position
.Lpass1_ch:  # no marker: handle one byte (quotes toggle the string flag)
    mov al, [r13]  # al = current byte
    cmp al, 0x22  # double quote?
    jne .Lpass1_adv  # no: plain byte
    xor r15b, 1  # toggle the in-string flag
.Lpass1_adv:  # past one byte
    inc r13  # next position
    jmp .Lpass1  # check it
.Lpass1_str:  # inside a quoted string: quotes and escapes only
    mov al, [r13]  # al = current byte
    cmp al, 0x5c  # backslash escape?
    jne .Lpass1_sq  # no: maybe the closing quote
    add r13, 2  # past both escaped bytes (bound checked at the top)
    jmp .Lpass1  # check the next position
.Lpass1_sq:  # maybe the closing quote
    cmp al, 0x22  # double quote?
    jne .Lpass1_adv  # no: ordinary string byte
    xor r15b, 1  # closing quote: back to code
    jmp .Lpass1_adv  # past it
.Lpass1_done:  # every variable interned: emit the header and prologue
    call emit_header  # header plus frame setup plus None inits
    mov rax, [rip + arena_base]  # rax = image start
    mov [rip + cur], rax  # pass 2 reads statements from here
    mov qword ptr [rip + stmt_line], 1  # first physical line is 1
.Lpass2:  # one statement per line: parse it, emit its code
    mov rax, [rip + cur]  # rax = read cursor
    cmp rax, [rip + file_end]  # cursor past the image?
    jae .Lemit_tail  # yes: statements done, write the tail
    mov r13, rax  # r13 hunts the newline ending this line
.Lfind_eol:  # scan for 0x0a or the image end
    cmp r13, [rip + file_end]  # image end first?
    jae .Lhave_eol  # unterminated last line ends at the image
    cmp byte ptr [r13], 0x0a  # newline byte?
    je .Lhave_eol  # line content stops here (exclusive)
    inc r13  # keep hunting
    jmp .Lfind_eol  # check the next byte
.Lhave_eol:  # line is [cur, r13)
    mov [rip + line_end], r13  # remember the exclusive end
    mov rax, [rip + cur]  # rax = line start
    cmp rax, r13  # empty line?
    je .Lnext_line  # trailing newline: no statement here
    push r13  # save eol (parse clobbers r13? no: keep the habit)
    call parse_stmt  # parse and emit it (stmt_line names refusals)
    pop r13  # restore eol
.Lnext_line:  # consume the newline and move on
    lea rax, [r13 + 1]  # rax = past eol
    mov [rip + cur], rax  # next line starts there
    cmp r13, [rip + file_end]  # was eol the image end (no newline)?
    jae .Lemit_tail  # yes: the cursor runs out, done
    inc qword ptr [rip + stmt_line]  # one more physical line consumed
    jmp .Lpass2  # parse the next line
.Lemit_tail:  # every statement emitted: epilogue, literals, footer
    call emit_tail  # locals released, rodata flushed, stack note
    xor eax, eax  # return status 0: success
    jmp .Lmain_ret  # restore and return to crt
.Lusage:  # no file argument: spell usage on stderr, exit 1
    lea rsi, [rip + msg_usage]  # pointer to usage bytes
    mov rdx, msg_usage_end - msg_usage  # usage byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lopen_fail:  # open returned -1: spell it, exit 1
    lea rsi, [rip + msg_open]  # pointer to open-failure bytes
    mov rdx, msg_open_end - msg_open  # byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lread_fail:  # read returned -1: spell it, exit 1
    lea rsi, [rip + msg_read]  # pointer to read-failure bytes
    mov rdx, msg_read_end - msg_read  # byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lwrite_fail:  # a stdout write fell short: spell it, exit 1
    lea rsi, [rip + msg_write]  # pointer to write-failure bytes
    mov rdx, msg_write_end - msg_write  # byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lno_memory:  # mmap failed, the file overran the arena, or pools filled
    lea rsi, [rip + msg_oom]  # pointer to out-of-memory bytes
    mov rdx, msg_oom_end - msg_oom  # byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Ldie_one:  # shared failure exit (reached via jmp from any depth: noreturn)
    mov edi, 1  # exit status 1: failure
    call _exit  # leave via libc, never returns (no flush needed: stdio unused)
    ud2  # crash if _exit ever returned
.Lmain_ret:  # success return: restores the callee-saved regs for crt
    add rsp, 8  # drop the alignment pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore crt's frame base
    ret  # back to crt with the status in eax, which exits the process
# ---- refusal: one "parser: unsupported (line N)" stderr line, exit 1 ----
# Every shape outside the straight-line subset lands here. rdx is
# clobbered, so the line number is reloaded from stmt_line.
die_unsupported:  # noreturn: spell the refusal, exit 1
    lea rsi, [rip + pre_unsup]  # "parser: unsupported (line " bytes
    mov edx, pre_unsup_end - pre_unsup  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, [rip + stmt_line]  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    mov edi, 1  # exit status 1: failure
    call _exit  # leave via libc, never returns
    ud2  # crash if _exit ever returned
# ---- stdout writers: looped write, cstring write, decimal write ----
write_all:  # looped write: rdi fd, rsi buf, rdx len; rax 0 = full
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # save rbx, holds the fd
    push r12  # save r12, holds the buffer cursor
    push r13  # save r13, holds the remaining count
    push r14  # save r14, keeps the caller's line number intact
    push r15  # save r15, keeps the caller's bracket depth intact
    sub rsp, 8  # align for the libc call below (6 pushes leave rsp % 16 == 8)
    mov rbx, rdi  # rbx keeps the fd across the libc call (callee-saved)
    mov r12, rsi  # r12 keeps the current buffer position
    mov r13, rdx  # r13 keeps the bytes still to write
.Lw_loop:  # top of the write retry loop
    test r13, r13  # any bytes left?
    jz .Lw_full  # none: the write is complete
    mov rdi, rbx  # rdi gets the fd for the write call
    mov rsi, r12  # rsi gets the current buffer address
    mov rdx, r13  # rdx gets the remaining length
    call write  # rax = bytes written, or -1 on failure (libc errno)
    cmp rax, 0  # error or zero progress?
    jle .Lw_short  # yes: report the shortfall to the caller
    add r12, rax  # advance the buffer past what landed
    sub r13, rax  # shrink the remaining count
    jmp .Lw_loop  # retry with the leftover bytes
.Lw_full:  # every byte landed
    xor eax, eax  # rax = 0 means complete
    jmp .Lw_out  # restore and return
.Lw_short:  # error or stall: the caller spells cannot-write
    mov rax, r13  # rax = nonzero remainder means short
.Lw_out:  # restore path for both outcomes
    add rsp, 8  # drop the alignment pad before restoring
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the writer (rax = 0 full, else short)
w_bytes:  # write (rsi, rdx) to stdout: falls to cannot-write on shortfall
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align for write_all (6 pushes leave rsp % 16 == 8)
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 full, else short
    test rax, rax  # full?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the emitter
w_cstr:  # write the NUL-terminated string at rsi to stdout
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov rbx, rsi  # rbx = string start (callee-saved across the call)
.Lwc_len:  # measure one byte per pass
    cmp byte ptr [rsi], 0  # terminator?
    je .Lwc_go  # yes: the length is known
    inc rsi  # next byte
    jmp .Lwc_len  # measure it
.Lwc_go:  # length is rsi - rbx: write it
    mov rdx, rsi  # rdx = terminator position
    sub rdx, rbx  # rdx = byte count
    mov rsi, rbx  # rsi = string start again
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 full, else short
    test rax, rax  # full?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the emitter
write_stderr:  # one-shot write: rsi buf, rdx len; errors ignored
    sub rsp, 8  # align for the libc call (entry rsp % 16 == 8)
    mov rdi, 2  # rdi gets the stderr fd
    call write  # ignored: errors already exit, nothing left to say
    add rsp, 8  # drop the alignment pad
    ret  # back to the error stub
write_u64:  # decimal of rax to stderr (one libc call: aligned inside)
    sub rsp, 8  # align for the write call below (entry rsp % 16 == 8)
    lea rsi, [rip + numbuf + 32]  # rsi = scratch end, digits grow down
    mov rcx, 10  # rcx = decimal divisor
    test rax, rax  # value zero?
    jnz .Lu_loop  # no: divide out the digits
    dec rsi  # yes: the single digit 0
    mov byte ptr [rsi], 0x30  # spell zero
    jmp .Lu_done  # write the one byte
.Lu_loop:  # peel one decimal digit per pass
    xor edx, edx  # clear the high half for div
    div rcx  # rax = quotient, rdx = digit
    add dl, 0x30  # digit to ASCII
    dec rsi  # grow down one byte
    mov [rsi], dl  # store the digit
    test rax, rax  # quotient exhausted?
    jnz .Lu_loop  # no: peel the next digit
.Lu_done:  # rsi points at the first digit
    lea rdx, [rip + numbuf + 32]  # rdx = scratch end
    sub rdx, rsi  # rdx = digit count
    mov rdi, 2  # rdi gets the stderr fd
    call write  # ignored: errors already exit, nothing left to say
    add rsp, 8  # drop the alignment pad
    ret  # back to the error stub
w_u64:  # decimal of rax to stdout (buffered: one write_all call)
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    lea rsi, [rip + numbuf + 32]  # rsi = scratch end, digits grow down
    mov rcx, 10  # rcx = decimal divisor
    test rax, rax  # value zero?
    jnz .Lwu_loop  # no: divide out the digits
    dec rsi  # yes: the single digit 0
    mov byte ptr [rsi], 0x30  # spell zero
    jmp .Lwu_done  # write the one byte
.Lwu_loop:  # peel one decimal digit per pass
    xor edx, edx  # clear the high half for div
    div rcx  # rax = quotient, rdx = digit
    add dl, 0x30  # digit to ASCII
    dec rsi  # grow down one byte
    mov [rsi], dl  # store the digit
    test rax, rax  # quotient exhausted?
    jnz .Lwu_loop  # no: peel the next digit
.Lwu_done:  # rsi points at the first digit
    lea rdx, [rip + numbuf + 32]  # rdx = scratch end
    sub rdx, rsi  # rdx = digit count
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 full, else short
    test rax, rax  # full?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the emitter
w_slot:  # write "[rbp-<off>]" for variable slot rax (0-based)
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    inc rax  # slots are 1-based in bytes (slot 0 lives at -8)
    shl rax, 3  # rax = byte offset below rbp
    mov rbx, rax  # rbx keeps the offset (callee-saved across calls)
    lea rsi, [rip + c_slot_open]  # "[rbp-"
    call w_cstr  # spell the opener (preserves rbx/r12-r15)
    mov rax, rbx  # rax = offset again
    call w_u64  # spell the decimal offset
    lea rsi, [rip + c_brack]  # "]"
    call w_cstr  # spell the closer
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the emitter
w_temp:  # write "[rbp-<off>]" for temp slot rax (0-based, above nvars)
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    add rax, [rip + nvars]  # temps live above the variable slots
    inc rax  # 1-based in slots (slot 0 lives at -8)
    shl rax, 3  # rax = byte offset below rbp
    mov rbx, rax  # rbx keeps the offset (callee-saved across calls)
    lea rsi, [rip + c_slot_open]  # "[rbp-"
    call w_cstr  # spell the opener (preserves rbx/r12-r15)
    mov rax, rbx  # rax = offset again
    call w_u64  # spell the decimal offset
    lea rsi, [rip + c_brack]  # "]"
    call w_cstr  # spell the closer
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the emitter
# ---- variable table: pass 1 interns, pass 2 looks up ----
intern_ident:  # intern (rax ptr, rdx len): returns the 0-based index in rax
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov rbx, rax  # rbx = candidate pointer (callee-saved)
    mov r12, rdx  # r12 = candidate length
    xor r13d, r13d  # r13 = table index
    mov r14, [rip + nvars]  # r14 = live entries
.Lii_cmp:  # compare against entry r13
    cmp r13, r14  # index past the table?
    jae .Lii_new  # yes: not interned yet
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov rax, [r10 + r13*8]  # rax = entry length
    cmp rax, r12  # same length?
    jne .Lii_next  # no: next entry
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r13*8]  # rsi = entry pointer
    mov rdi, rbx  # rdi = candidate pointer
    mov rcx, r12  # rcx = byte count
    test rcx, rcx  # empty?
    jz .Lii_found  # both empty: match (cannot happen: idents nonempty)
.Lii_bcmp:  # compare one byte per pass
    mov al, [rsi]  # entry byte
    cmp al, [rdi]  # candidate byte?
    jne .Lii_next  # no: next entry
    inc rsi  # next entry byte
    inc rdi  # next candidate byte
    dec rcx  # one fewer to check
    jnz .Lii_bcmp  # more bytes: keep comparing
.Lii_found:  # entry r13 matches
    mov rax, r13  # rax = index
    jmp .Lii_out  # restore and return
.Lii_next:  # try the next entry
    inc r13  # next index
    jmp .Lii_cmp  # compare it
.Lii_new:  # append the candidate
    cmp r14, 512  # room for one more name?
    jae .Lii_full  # table full: refuse (corpus never presses this)
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov [r10 + r14*8], rbx  # remember the pointer (into the image)
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov [r10 + r14*8], r12  # remember the length
    inc qword ptr [rip + nvars]  # one more live variable
    mov rax, r14  # rax = the new index
    jmp .Lii_out  # restore and return
.Lii_full:  # too many distinct names for the fixed table
    add rsp, 8  # drop the pad before dying (noreturn: no restores)
    pop r15  # (unreached: die_unsupported never returns)
    pop r14  # kept symmetric for readers
    pop r13  # kept symmetric for readers
    pop r12  # kept symmetric for readers
    pop rbx  # kept symmetric for readers
    pop rbp  # kept symmetric for readers
    jmp die_unsupported  # refuse with the statement line
.Lii_out:  # restore path
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back with the index in rax
lookup_ident:  # find (rax ptr, rdx len): index in rax, or -1 when absent
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    mov rbx, rax  # rbx = candidate pointer
    mov r12, rdx  # r12 = candidate length
    xor r13d, r13d  # r13 = table index
    mov r14, [rip + nvars]  # r14 = live entries
.Lli_cmp:  # compare against entry r13
    cmp r13, r14  # index past the table?
    jae .Lli_miss  # yes: absent
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov rax, [r10 + r13*8]  # rax = entry length
    cmp rax, r12  # same length?
    jne .Lli_next  # no: next entry
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r13*8]  # rsi = entry pointer
    mov rdi, rbx  # rdi = candidate pointer
    mov rcx, r12  # rcx = byte count
.Lli_bcmp:  # compare one byte per pass
    test rcx, rcx  # any bytes left?
    jz .Lli_hit  # none: every byte matched
    mov al, [rsi]  # entry byte
    cmp al, [rdi]  # candidate byte?
    jne .Lli_next  # no: next entry
    inc rsi  # next entry byte
    inc rdi  # next candidate byte
    dec rcx  # one fewer to check
    jmp .Lli_bcmp  # check the next byte
.Lli_hit:  # entry r13 matches
    mov rax, r13  # rax = index
    jmp .Lli_out  # restore and return
.Lli_next:  # try the next entry
    inc r13  # next index
    jmp .Lli_cmp  # compare it
.Lli_miss:  # absent from the table
    mov rax, -1  # rax = -1 means missing
.Lli_out:  # restore path
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    ret  # back with the index (or -1) in rax
# ---- header, prologue, tail (epilogue, literals, footer) ----
emit_header:  # file header plus frame setup plus None inits
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    lea rsi, [rip + c_hdr1]  # ".intel_syntax noprefix ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_hdr2]  # ".text ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_hdr3]  # ".globl main_main ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_hdr4]  # ".type main_main, ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_hdr5]  # ".p2align 4 ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_hdr6]  # "main_main: ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_pro1]  # prologue comment
    call w_cstr  # spell it
    lea rsi, [rip + c_pro2]  # "push rbp ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_pro3]  # "mov rbp, rsp ..."
    call w_cstr  # spell it
    mov rax, [rip + nvars]  # rax = variable slots
    add rax, 1024  # plus fixed temp slots (straight-line depth never presses this)
    shl rax, 3  # times 8 bytes per slot
    add rax, 15  # round the frame up ...
    and rax, -16  # ... to a multiple of 16
    mov rbx, rax  # rbx keeps the frame bytes (callee-saved across calls)
    lea rsi, [rip + c_pro4a]  # "sub rsp, "
    call w_cstr  # spell it (preserves rbx)
    mov rax, rbx  # rax = frame bytes again
    call w_u64  # spell the decimal count
    lea rsi, [rip + c_pro4b]  # "  # carve ..."
    call w_cstr  # spell it
    cmp qword ptr [rip + nvars], 0  # any variables?
    je .Leh_out  # none: no inits to spell
    lea rsi, [rip + c_pro5]  # "lea rax, aython_none ..."
    call w_cstr  # spell it once (shared by every init)
    xor r12d, r12d  # r12 = variable index
.Leh_init:  # init slot r12 to borrowed None
    cmp r12, [rip + nvars]  # index past the table?
    jae .Leh_out  # no: every slot initialized
    lea rsi, [rip + c_init_a]  # "mov "
    call w_cstr  # spell it
    mov rax, r12  # rax = slot index
    call w_slot  # spell "[rbp-<off>]" (preserves r12-r15)
    lea rsi, [rip + c_init_b]  # ", rax  # init "
    call w_cstr  # spell it
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r12*8]  # rsi = name pointer
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov rdx, [r10 + r12*8]  # rdx = name length
    call w_bytes  # spell the variable name
    lea rsi, [rip + c_init_c]  # " = None ..."
    call w_cstr  # spell it
    inc r12  # next variable
    jmp .Leh_init  # init it
.Leh_out:  # restore path
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to main
emit_tail:  # epilogue plus pooled literals plus the stack note
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    lea rsi, [rip + c_epi0]  # epilogue comment
    call w_cstr  # spell it
    xor r12d, r12d  # r12 = variable index
.Let_rel:  # release slot r12
    cmp r12, [rip + nvars]  # index past the table?
    jae .Let_ro  # no: every slot released
    lea rsi, [rip + c_rel_a]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r12  # rax = slot index
    call w_slot  # spell "[rbp-<off>]" (preserves r12-r15)
    lea rsi, [rip + c_rel_b]  # "  # rdi = "
    call w_cstr  # spell it
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r12*8]  # rsi = name pointer
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov rdx, [r10 + r12*8]  # rdx = name length
    call w_bytes  # spell the variable name
    lea rsi, [rip + c_rel_c]  # "'s final object ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_rel_d]  # "call aython_decref ..."
    call w_cstr  # spell it (name-free second line)
    lea r10, [rip + var_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r12*8]  # rsi = name pointer again
    lea r10, [rip + var_len]  # table base (rip+index*scale is not encodable)
    mov rdx, [r10 + r12*8]  # rdx = name length again
    call w_bytes  # spell the variable name
    lea rsi, [rip + c_rel_e]  # "\n"
    call w_cstr  # end the comment line
    inc r12  # next variable
    jmp .Let_rel  # release it
.Let_ro:  # epilogue frame teardown
    lea rsi, [rip + c_epi_end]  # "mov rsp, rbp ..."
    call w_cstr  # spell it
    lea rsi, [rip + c_ro_sec]  # ".section .rodata ..."
    call w_cstr  # spell it
    xor r12d, r12d  # r12 = literal index (0-based)
    mov r13, [rip + str_seq]  # r13 = literals pooled
.Let_lit:  # flush literal r12 (label .Lstr_{r12+1})
    cmp r12, r13  # index past the pool?
    jae .Let_note  # no: every literal flushed
    lea rsi, [rip + c_lstr]  # ".Lstr_"
    call w_cstr  # spell it
    mov rax, r12  # rax = 0-based index
    inc rax  # labels are 1-based
    call w_u64  # spell the decimal label number
    lea rsi, [rip + c_lit_a]  # ":  # "
    call w_cstr  # spell it
    lea r10, [rip + str_len]  # table base (rip+index*scale is not encodable)
    mov rax, [r10 + r12*8]  # rax = byte length
    call w_u64  # spell it
    lea rsi, [rip + c_lit_b]  # "-byte literal\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ascii]  # "    .ascii "
    call w_cstr  # spell it
    lea r10, [rip + str_ptr]  # table base (rip+index*scale is not encodable)
    mov rsi, [r10 + r12*8]  # rsi = decoded bytes
    lea r10, [rip + str_len]  # table base (rip+index*scale is not encodable)
    mov rdx, [r10 + r12*8]  # rdx = byte count
    call w_ascii_chunks  # spell the quoted chunks (preserves r12/r13)
    lea rsi, [rip + c_lit_c]  # "  # exact bytes, no terminator\n"
    call w_cstr  # spell it
    inc r12  # next literal
    jmp .Let_lit  # flush it
.Let_note:  # stack note closes the file
    lea rsi, [rip + c_note]  # '.section .note.GNU-stack ...'
    call w_cstr  # spell it
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to main
w_ascii_chunks:  # spell (rsi, rdx) as GAS ".ascii" quoted chunks to stdout
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov rbx, rsi  # rbx = byte cursor (callee-saved across calls)
    mov r12, rdx  # r12 = bytes left
    xor r14d, r14d  # r14 = chunk-separator flag (0 until the first chunk)
    test r12, r12  # empty literal?
    jz .Lwac_empty  # yes: one empty chunk
.Lwac_loop:  # emit one chunk per pass
    test r12, r12  # any bytes left?
    jz .Lwac_out  # none: every chunk spelled
    mov al, [rbx]  # al = current byte
    cmp al, 0x20  # below printable?
    jb .Lwac_hex  # yes: hex chunk
    cmp al, 0x7e  # above printable?
    ja .Lwac_hex  # yes: hex chunk
    cmp al, 0x22  # double quote?
    je .Lwac_hex  # yes: hex chunk (avoids terminator confusion)
    cmp al, 0x5c  # backslash?
    je .Lwac_hex  # yes: hex chunk
    xor r13d, r13d  # r13 = printable run length
.Lwac_count:  # extend the run while bytes stay printable
    cmp r13, r12  # run reached the tail?
    jae .Lwac_run  # yes: spell it
    mov al, [rbx + r13]  # al = candidate byte
    cmp al, 0x20  # below printable?
    jb .Lwac_run  # yes: the run ends here
    cmp al, 0x7e  # above printable?
    ja .Lwac_run  # yes: the run ends here
    cmp al, 0x22  # double quote?
    je .Lwac_run  # yes: the run ends here
    cmp al, 0x5c  # backslash?
    je .Lwac_run  # yes: the run ends here
    inc r13  # one more printable byte
    jmp .Lwac_count  # check the next byte
.Lwac_run:  # spell the printable run [rbx, rbx+r13)
    cmp r14, 0  # first chunk?
    je .Lwac_rq  # yes: no separator yet
    lea rsi, [rip + c_space]  # " "
    call w_cstr  # separate from the previous chunk (preserves rbx/r12-r14)
.Lwac_rq:  # opening quote
    lea rsi, [rip + c_quote]  # '"'
    call w_cstr  # spell it
    mov rsi, rbx  # rsi = run start
    mov rdx, r13  # rdx = run length
    call w_bytes  # spell the raw bytes
    lea rsi, [rip + c_quote]  # '"'
    call w_cstr  # closing quote
    add rbx, r13  # past the run
    sub r12, r13  # shrink the remainder
    mov r14d, 1  # later chunks need separators
    jmp .Lwac_loop  # next chunk
.Lwac_hex:  # spell [rbx] as one "\xNN" chunk
    cmp r14, 0  # first chunk?
    je .Lwac_hb  # yes: no separator yet
    lea rsi, [rip + c_space]  # " "
    call w_cstr  # separate from the previous chunk
.Lwac_hb:  # build the six bytes in hexbuf
    movzx eax, byte ptr [rbx]  # eax = byte value
    mov ecx, eax  # ecx = same
    shr ecx, 4  # ecx = high nibble
    and eax, 15  # eax = low nibble
    lea rdx, [rip + hexdigits]  # digit table
    mov cl, [rdx + rcx]  # cl = high hex char
    mov al, [rdx + rax]  # al = low hex char
    mov byte ptr [rip + hexbuf], 0x22  # opening quote
    mov byte ptr [rip + hexbuf + 1], 0x5c  # backslash
    mov byte ptr [rip + hexbuf + 2], 0x78  # x
    mov [rip + hexbuf + 3], cl  # high nibble
    mov [rip + hexbuf + 4], al  # low nibble
    mov byte ptr [rip + hexbuf + 5], 0x22  # closing quote
    lea rsi, [rip + hexbuf]  # the six bytes
    mov edx, 6  # six bytes
    call w_bytes  # spell them
    inc rbx  # past the byte
    dec r12  # one fewer left
    mov r14d, 1  # later chunks need separators
    jmp .Lwac_loop  # next chunk
.Lwac_empty:  # empty literal: one empty chunk
    lea rsi, [rip + c_empty]  # '""'
    call w_cstr  # spell it
.Lwac_out:  # restore path
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the tail emitter
# ---- small parse helpers: cursor lives in cur, line ends at line_end ----
# All helpers refuse with die_unsupported (noreturn), so they never return
# an error code. Leaf helpers (no calls) use no frame and touch only
# caller-saved regs. The rest use the standard 6-push frame and keep
# their locals in rbx/r12-r15, which every emitter preserves.
skip_ws:  # advance cur past spaces and tabs (leaf: clobbers rax/rcx only)
    mov rax, [rip + cur]  # rax = cursor
.Lsw:  # check one byte
    cmp rax, [rip + line_end]  # past the line?
    jae .Lsw_out  # yes: nothing to skip
    mov cl, [rax]  # cl = current byte
    cmp cl, 0x20  # space?
    je .Lsw_next  # skip it
    cmp cl, 0x09  # tab?
    jne .Lsw_out  # no: a real byte
.Lsw_next:  # past one blank
    inc rax  # next byte
    jmp .Lsw  # check it
.Lsw_out:  # cursor stops at the first real byte
    mov [rip + cur], rax  # remember it
    ret  # back (no calls made, no frame needed)
expect_open:  # consume '(': refuse when anything else follows
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae .Ldie_u  # yes: the paren is missing
    cmp byte ptr [rax], 0x28  # '('?
    jne .Ldie_u  # no: refuse
    inc rax  # past it
    mov [rip + cur], rax  # remember
    ret  # back (no frame: only a leaf call plus a noreturn jump)
.Ldie_u:  # tail shared by the expect helpers
    jmp die_unsupported  # noreturn
expect_close:  # consume ')': refuse when anything else follows
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae .Ldie_u2  # yes: the paren is missing
    cmp byte ptr [rax], 0x29  # ')'?
    jne .Ldie_u2  # no: refuse
    inc rax  # past it
    mov [rip + cur], rax  # remember
    ret  # back (no frame: only a leaf call plus a noreturn jump)
.Ldie_u2:  # second tail (one jmp target per helper keeps fallthrough clear)
    jmp die_unsupported  # noreturn
read_head:  # word until space/tab/')': rax ptr, rdx len (empty = refuse)
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = word start
    mov rsi, rax  # rsi = word-end hunter
.Lrh:  # extend over non-delimiter bytes
    cmp rsi, [rip + line_end]  # past the line?
    jae .Lrh_end  # yes: the word is the tail
    mov cl, [rsi]  # cl = candidate byte
    cmp cl, 0x20  # space?
    je .Lrh_end  # ends the word
    cmp cl, 0x09  # tab?
    je .Lrh_end  # ends the word
    cmp cl, 0x29  # close paren?
    je .Lrh_end  # ends the word
    inc rsi  # one more word byte
    jmp .Lrh  # check the next byte
.Lrh_end:  # word is [rax, rsi)
    mov rdx, rsi  # rdx = word end
    sub rdx, rax  # rdx = word length
    test rdx, rdx  # empty?
    jz .Ldie_u  # refuse (a delimiter where a word belongs)
    mov [rip + cur], rsi  # remember the end
    ret  # back with ptr in rax, length in rdx
parse_ident:  # identifier: rax ptr, rdx len (else refuse)
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = identifier start
    cmp rax, [rip + line_end]  # past the line?
    jae .Ldie_u  # yes: the name is missing
    mov cl, [rax]  # cl = first byte
    cmp cl, 0x5f  # underscore starts a name?
    je .Lpi_body  # yes: hunt the end
    cmp cl, 0x41  # below uppercase A?
    jb .Ldie_u  # not a letter: refuse
    cmp cl, 0x5a  # at or below uppercase Z?
    jbe .Lpi_body  # yes: hunt the end
    cmp cl, 0x61  # below lowercase a?
    jb .Ldie_u  # not a letter: refuse
    cmp cl, 0x7a  # at or below lowercase z?
    ja .Ldie_u  # not a letter: refuse
.Lpi_body:  # first byte classified: hunt the end
    mov rsi, rax  # rsi = end hunter
    inc rsi  # first byte already classified
.Lpi_loop:  # extend over letters, digits, underscores
    cmp rsi, [rip + line_end]  # past the line?
    jae .Lpi_end  # whole tail is the name
    mov cl, [rsi]  # cl = candidate byte
    cmp cl, 0x5f  # underscore continues?
    je .Lpi_next  # yes: keep it
    cmp cl, 0x41  # below uppercase A?
    jb .Lpi_digit  # maybe a digit
    cmp cl, 0x5a  # at or below uppercase Z?
    jbe .Lpi_next  # yes: keep it
    cmp cl, 0x61  # below lowercase a?
    jb .Lpi_end  # ends the name
    cmp cl, 0x7a  # at or below lowercase z?
    jbe .Lpi_next  # yes: keep it
    jmp .Lpi_end  # anything else ends the name
.Lpi_digit:  # not a letter: digits continue too
    cmp cl, 0x30  # below 0?
    jb .Lpi_end  # ends the name
    cmp cl, 0x39  # at or below 9?
    ja .Lpi_end  # ends the name
.Lpi_next:  # one more name byte
    inc rsi  # past it
    jmp .Lpi_loop  # check the next byte
.Lpi_end:  # name is [rax, rsi)
    mov rdx, rsi  # rdx = name end
    sub rdx, rax  # rdx = name length
    mov [rip + cur], rsi  # remember the end
    ret  # back with ptr in rax, length in rdx
parse_number:  # optional '-' plus digits: rax ptr, rdx len (else refuse)
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = number start
    mov rsi, rax  # rsi = end hunter
    cmp rsi, [rip + line_end]  # past the line?
    jae .Ldie_u  # yes: the digits are missing
    cmp byte ptr [rsi], 0x2d  # leading minus?
    jne .Lpn_digit  # no: expect a digit right away
    inc rsi  # past the minus
.Lpn_digit:  # at least one digit is required
    cmp rsi, [rip + line_end]  # past the line?
    jae .Ldie_u  # yes: no digits
    mov cl, [rsi]  # cl = candidate byte
    cmp cl, 0x30  # below 0?
    jb .Ldie_u  # not a digit: refuse
    cmp cl, 0x39  # at or below 9?
    ja .Ldie_u  # not a digit: refuse
    inc rsi  # past the first digit
.Lpn_loop:  # extend over the remaining digits
    cmp rsi, [rip + line_end]  # past the line?
    jae .Lpn_end  # whole tail is digits
    mov cl, [rsi]  # cl = candidate byte
    cmp cl, 0x30  # below 0?
    jb .Lpn_end  # ends the number
    cmp cl, 0x39  # at or below 9?
    ja .Lpn_end  # ends the number
    inc rsi  # past the digit
    jmp .Lpn_loop  # check the next byte
.Lpn_end:  # number is [rax, rsi)
    mov rdx, rsi  # rdx = number end
    sub rdx, rax  # rdx = number length
    mov [rip + cur], rsi  # remember the end
    ret  # back with ptr in rax, length in rdx
streq:  # rsi img ptr, rdx img len, rdi cstr: rax 1 equal else 0
    xor ecx, ecx  # rcx = cstring length
.Lsq_len:  # measure one byte per pass
    cmp byte ptr [rdi + rcx], 0  # terminator?
    je .Lsq_have  # yes: the length is known
    inc rcx  # next byte
    jmp .Lsq_len  # measure it
.Lsq_have:  # cstring length is rcx
    cmp rcx, rdx  # same length as the image word?
    jne .Lsq_no  # no: unequal (leaf: rdx untouched, as callers need it)
    test rcx, rcx  # empty?
    jz .Lsq_yes  # both empty: equal
    repe cmpsb  # compare rcx bytes at rsi/rdi (clobbers rax/rcx/rsi/rdi)
    jne .Lsq_no  # a byte differed: unequal
.Lsq_yes:  # every byte matched
    mov eax, 1  # rax = 1 means equal
    ret  # back (leaf: no frame needed)
.Lsq_no:  # lengths or bytes differed
    xor eax, eax  # rax = 0 means unequal
    ret  # back (leaf: no frame needed)
decode_string:  # decode "..." into the pool: rax label#, rdx byte length
    call skip_ws  # past blanks (leaf: preserves everything but rax/rcx)
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae .Ldie_u  # yes: the quote is missing
    cmp byte ptr [rax], 0x22  # opening quote?
    jne .Ldie_u  # no: refuse
    inc rax  # past it
    mov [rip + cur], rax  # content starts here
    mov rax, [rip + pool_ptr]  # rax = pool cursor (decoded bytes land here)
    mov rsi, rax  # rsi = literal start (for the length below)
.Lds:  # decode one content byte per pass
    mov rdx, [rip + cur]  # rdx = read cursor
    cmp rdx, [rip + line_end]  # past the line?
    jae .Ldie_u  # unterminated: refuse
    mov cl, [rdx]  # cl = content byte
    cmp cl, 0x22  # closing quote?
    je .Lds_done  # yes: the literal ends here
    cmp cl, 0x5c  # backslash escape?
    je .Lds_esc  # decode the pair
    mov [rax], cl  # ordinary byte: store it verbatim
    inc rax  # past the stored byte
    inc rdx  # past the content byte
    mov [rip + cur], rdx  # remember the read cursor
    mov [rip + pool_ptr], rax  # remember the pool cursor
    cmp rax, [rip + arena_end]  # pool past the arena?
    jae .Lds_oom  # refuse with out-of-memory
    jmp .Lds  # decode the next byte
.Lds_esc:  # backslash: the next byte decides the value
    inc rdx  # past the backslash
    cmp rdx, [rip + line_end]  # past the line?
    jae .Ldie_u  # dangling escape: refuse
    mov cl, [rdx]  # cl = escaped byte
    inc rdx  # past it
    mov [rip + cur], rdx  # remember the read cursor
    cmp cl, 0x6e  # 'n'?
    je .Lds_nl  # newline byte
    cmp cl, 0x74  # 't'?
    je .Lds_tab  # tab byte
    cmp cl, 0x72  # 'r'?
    je .Lds_cr  # carriage-return byte
    cmp cl, 0x5c  # backslash?
    je .Lds_bs  # literal backslash
    cmp cl, 0x22  # double quote?
    je .Lds_bs  # literal quote (same store path)
    cmp cl, 0x78  # 'x'?
    je .Lds_hex  # two hex digits
    jmp die_unsupported  # any other escape: refuse
.Lds_nl:  # newline escape
    mov byte ptr [rax], 0x0a  # store LF
    jmp .Lds_stored  # bump the cursors
.Lds_tab:  # tab escape
    mov byte ptr [rax], 0x09  # store TAB
    jmp .Lds_stored  # bump the cursors
.Lds_cr:  # carriage-return escape
    mov byte ptr [rax], 0x0d  # store CR
    jmp .Lds_stored  # bump the cursors
.Lds_bs:  # backslash or quote: the escaped byte is literal
    mov [rax], cl  # store it
    jmp .Lds_stored  # bump the cursors
.Lds_hex:  # \xNN: two hex digits spell one byte
    mov rdx, [rip + cur]  # rdx = read cursor (past the 'x')
    add rdx, 2  # two digit bytes
    cmp rdx, [rip + line_end]  # past the line?
    ja .Ldie_u  # truncated escape: refuse
    mov rdx, [rip + cur]  # rdx = first digit position again
    mov cl, [rdx]  # cl = high digit
    call hex_val  # al = high value (refuses on nondigits)
    shl al, 4  # high nibble in place
    mov r8b, al  # r8b keeps it (caller-saved: no calls below)
    mov cl, [rdx + 1]  # cl = low digit
    call hex_val  # al = low value (refuses on nondigits)
    or al, r8b  # both nibbles
    mov [rax], al  # store the byte
    add qword ptr [rip + cur], 2  # past both digits
.Lds_stored:  # one decoded byte landed in [rax]
    inc rax  # past the stored byte
    mov [rip + pool_ptr], rax  # remember the pool cursor
    cmp rax, [rip + arena_end]  # pool past the arena?
    jae .Lds_oom  # refuse with out-of-memory
    jmp .Lds  # decode the next byte
.Lds_done:  # closing quote at [rdx]: the literal is [rsi, rax)
    inc rdx  # past the closing quote
    mov [rip + cur], rdx  # remember
    mov rdx, rax  # rdx = pool cursor (literal end)
    sub rdx, rsi  # rdx = decoded byte length
    mov [rip + pool_ptr], rax  # remember the pool cursor
    mov rcx, [rip + str_seq]  # rcx = literals pooled so far
    cmp rcx, 1024  # room for one more entry?
    jae .Lds_oom  # pool table full: refuse with out-of-memory
    lea r10, [rip + str_ptr]  # table base (rip+index*scale is not encodable)
    mov [r10 + rcx*8], rsi  # remember the bytes
    lea r10, [rip + str_len]  # table base (rip+index*scale is not encodable)
    mov [r10 + rcx*8], rdx  # remember the length
    inc qword ptr [rip + str_seq]  # one more literal pooled
    lea rax, [rcx + 1]  # rax = 1-based label number
    ret  # back with the label in rax, the length in rdx
.Lds_oom:  # pool exhaustion: same message as mmap failure
    jmp .Lno_memory  # noreturn (shares main's exit path)
hex_val:  # cl hex digit: al value (refuses on nondigits)
    cmp cl, 0x30  # below 0?
    jb .Ldie_u  # not a digit: refuse
    cmp cl, 0x39  # at or below 9?
    jbe .Lhv_digit  # decimal digit
    cmp cl, 0x41  # below A?
    jb .Ldie_u  # not hex: refuse
    cmp cl, 0x46  # at or below F?
    jbe .Lhv_upper  # uppercase hex
    cmp cl, 0x61  # below a?
    jb .Ldie_u  # not hex: refuse
    cmp cl, 0x66  # at or below f?
    ja .Ldie_u  # not hex: refuse
    mov al, cl  # al = digit byte
    sub al, 0x57  # 'a' means 10
    ret  # back with the value in al
.Lhv_digit:  # decimal digit
    mov al, cl  # al = digit byte
    sub al, 0x30  # '0' means 0
    ret  # back with the value in al
.Lhv_upper:  # uppercase hex
    mov al, cl  # al = digit byte
    sub al, 0x37  # 'A' means 10
    ret  # back with the value in al
# ---- statement emitters: one sexp line becomes straight-line assembly ----
parse_stmt:  # parse [cur, line_end) as one statement, emitting its code
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov qword ptr [rip + edepth], 0  # every statement starts at temp depth 0
    call skip_ws  # past blanks
    mov rax, [rip + cur]  # rax = first real byte
    cmp rax, [rip + line_end]  # blank line?
    jae .Lps_out  # nothing to parse here
    call expect_open  # consume '('
    call read_head  # rax ptr, rdx len of the head word
    mov rbx, rax  # rbx keeps the head pointer (streq clobbers rsi, not rbx)
    mov rsi, rax  # rsi = head pointer for streq
    lea rdi, [rip + h_assign]  # "assign"
    call streq  # rax = 1 when equal (preserves rbx/rdx/r12-r15)
    test eax, eax  # an assignment?
    jnz .Lps_assign  # yes: parse it
    mov rsi, rbx  # rsi = head pointer again
    lea rdi, [rip + h_expr]  # "expr"
    call streq  # rax = 1 when equal
    test eax, eax  # a bare call?
    jnz .Lps_expr  # yes: parse it
    mov rsi, rbx  # rsi = head pointer again
    lea rdi, [rip + h_doc]  # "doc"
    call streq  # rax = 1 when equal (preserves rbx/rdx/r12-r15)
    test eax, eax  # a docstring?
    jnz .Lps_doc  # yes: skip it, emitting nothing
    jmp die_unsupported  # any other head: refuse
.Lps_assign:  # (assign ...) shape
    call parse_assign  # parse the target plus value, emit the store
    jmp .Lps_tail  # then check the line end
.Lps_expr:  # (expr ...) shape
    call parse_expr_stmt  # parse the call, emit it
    jmp .Lps_tail  # then check the line end
.Lps_doc:  # (doc ...) shape
    call parse_doc  # skip the string, emit nothing
    jmp .Lps_tail  # then check the line end
.Lps_tail:  # the closing paren must end the line
    call skip_ws  # past blanks
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # exactly at the end?
    jne die_unsupported  # trailing junk: refuse
.Lps_out:  # restore path (blank lines land here too)
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the pass-2 loop
parse_assign:  # cursor after "assign": (name X) EXPR ')'
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # rbx = slot index (local)
    push r12  # r12 = name pointer (local, for comments)
    push r13  # r13 = name length (local, for comments)
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    call expect_open  # consume '(' before the target
    call read_head  # rax ptr, rdx len of the target head
    mov rsi, rax  # rsi = head pointer for streq
    lea rdi, [rip + h_name]  # "name"
    call streq  # rax = 1 when equal
    test eax, eax  # a plain name target?
    jz die_unsupported  # (index ...)/(tuple ...) targets: refuse
    call parse_ident  # rax ptr, rdx len of the name
    mov r12, rax  # r12 keeps the name pointer (lookup preserves r12)
    mov r13, rdx  # r13 keeps the name length (lookup preserves r13)
    call lookup_ident  # rax = slot index, or -1 when absent
    cmp rax, -1  # known from pass 1?
    je die_unsupported  # no: refuse (pass 1 sees every (name ...))
    mov rbx, rax  # rbx = slot index
    call expect_close  # consume ')' after the target
    lea rsi, [rip + c_pa_a]  # "# line "
    call w_cstr  # spell it
    mov rax, [rip + stmt_line]  # rax = statement line
    call w_u64  # spell it
    lea rsi, [rip + c_pa_b]  # ": "
    call w_cstr  # spell it
    mov rsi, r12  # rsi = name pointer
    mov rdx, r13  # rdx = name length
    call w_bytes  # spell the target name
    lea rsi, [rip + c_pa_c]  # " = <expr> (release old, compute new, store)\n"
    call w_cstr  # spell it
    mov qword ptr [rip + edepth], 1  # value lives at depth 1 (temp 0 is the spill)
    call parse_expr  # emit the value (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    xor eax, eax  # temp 0
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pa_spill]  # ", rax  # park the new owned value where calls cannot clobber it\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, rbx  # rax = slot index
    call w_slot  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pa_old]  # "  # rdi = old "
    call w_cstr  # spell it
    mov rsi, r12  # rsi = name pointer
    mov rdx, r13  # rdx = name length
    call w_bytes  # spell the target name
    lea rsi, [rip + c_pa_borr]  # " (borrowed for the call)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_pa_rel]  # "call aython_decref  # release old "
    call w_cstr  # spell it
    mov rsi, r12  # rsi = name pointer
    mov rdx, r13  # rdx = name length
    call w_bytes  # spell the target name
    lea rsi, [rip + c_pa_free]  # "; may free it right here\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    xor eax, eax  # temp 0
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pa_again]  # "  # rax = new value again (survived the call in memory)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, rbx  # rax = slot index
    call w_slot  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pa_store]  # ", rax  # "
    call w_cstr  # spell it
    mov rsi, r12  # rsi = name pointer
    mov rdx, r13  # rdx = name length
    call w_bytes  # spell the target name
    lea rsi, [rip + c_pa_owns]  # " now owns the new value\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' closing the assign
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to parse_stmt
parse_expr_stmt:  # cursor after "expr": CALL ')'
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov qword ptr [rip + call_stmt], 1  # this call runs in statement position
    call expect_open  # consume '(' before the call
    call read_head  # rax ptr, rdx len of the head word
    mov rsi, rax  # rsi = head pointer for streq
    lea rdi, [rip + h_call]  # "call"
    call streq  # rax = 1 when equal
    test eax, eax  # a call?
    jz die_unsupported  # (expr (name x)) and friends: refuse
    call parse_call  # parse the callee plus args, emit the call
    mov qword ptr [rip + call_stmt], 0  # nested calls already saw 0; reset anyway
    call expect_close  # consume ')' closing the expr
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to parse_stmt
parse_doc:  # cursor after "doc": "..." ')' (emits no code)
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # keep the caller's rbx
    push r12  # keep the caller's r12
    push r13  # keep the caller's r13
    push r14  # keep the caller's r14
    push r15  # keep the caller's r15
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov r14, [rip + pool_ptr]  # pool cursor before the literal
    mov r15, [rip + str_seq]  # literal count before (decode_string preserves r14/r15)
    call decode_string  # validate the quoted literal, skip past it
    mov [rip + pool_ptr], r14  # forget the decoded bytes: docs emit no rodata
    mov [rip + str_seq], r15  # forget the table entry too
    call expect_close  # consume ')' closing the doc
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to parse_stmt
parse_call:  # cursor after "call": CALLEE ARGS... (emits code per call_stmt)
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # rbx = is_print flag (local)
    push r12  # r12 = temp base (local)
    push r13  # r13 = argument index (local)
    push r14  # r14 = saved call_stmt (local)
    push r15  # r15 = scratch (local)
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    call expect_open  # consume '(' before the callee
    call read_head  # rax ptr, rdx len of the callee head
    mov rsi, rax  # rsi = head pointer for streq
    lea rdi, [rip + h_name]  # "name"
    call streq  # rax = 1 when equal
    test eax, eax  # a plain name callee?
    jz die_unsupported  # (attr ...) callees are methods: refuse
    call parse_ident  # rax ptr, rdx len of the callee name
    mov rbx, rax  # rbx keeps the name pointer (streq clobbers rsi, not rbx)
    mov rsi, rax  # rsi = name pointer for streq
    lea rdi, [rip + h_print]  # "print"
    call streq  # rax = 1 when equal (preserves rbx/rdx/r12-r15)
    test eax, eax  # print?
    jnz .Lpc_isprint  # yes
    mov rsi, rbx  # rsi = name pointer again
    lea rdi, [rip + h_len]  # "len"
    call streq  # rax = 1 when equal
    test eax, eax  # len?
    jz die_unsupported  # anything else: refuse
    mov ebx, 0  # is_print = 0 means len
    jmp .Lpc_have  # callee classified
.Lpc_isprint:  # print callee
    mov ebx, 1  # is_print = 1 means print
.Lpc_have:  # callee in ebx
    call expect_close  # consume ')' after the callee
    mov r14, [rip + call_stmt]  # r14 = saved statement flag
    mov qword ptr [rip + call_stmt], 0  # nested calls run in value position
    mov r12, [rip + edepth]  # r12 = temp base for this call
    test ebx, ebx  # print?
    jnz .Lpc_print  # yes: the print path
    jmp .Lpc_len  # no: the len path (ebx is 0)
.Lpc_print:  # print AP...: one write per value, spaces between, newline after
    cmp r14, 0  # statement position?
    je .Lpc_pargs  # no: no header comment
    lea rsi, [rip + c_pr_a]  # "# line "
    call w_cstr  # spell it
    mov rax, [rip + stmt_line]  # rax = statement line
    call w_u64  # spell it
    lea rsi, [rip + c_pr_b]  # ": print(...) (one write per value, spaces between, newline after)\n"
    call w_cstr  # spell it
.Lpc_pargs:  # parse and print one argument per pass
    mov rax, r12  # rax = temp base
    inc rax  # args live one above the spill
    mov [rip + edepth], rax  # nested exprs emit at base + 1
    xor r13d, r13d  # r13 = argument index
.Lpc_ploop:  # check for ')' or the next argument
    call skip_ws  # past blanks
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae die_unsupported  # the closing paren is missing: refuse
    cmp byte ptr [rax], 0x29  # ')'?
    je .Lpc_pdone  # yes: every argument printed
    cmp r13, 0  # first argument?
    je .Lpc_pnoarg  # yes: no separator yet
    lea rsi, [rip + c_pr_sp]  # "call aython_print_space  # separator between values (no args, no result)\n"
    call w_cstr  # spell it
.Lpc_pnoarg:  # emit the argument value
    call parse_expr  # emit it (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pr_park]  # ", rax  # park the owned argument across the print call\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pr_arg]  # "  # arg = value to spell out (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_pr_obj]  # "call aython_print_obj  # write the repr bytes to stdout\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_pr_rel]  # "  # arg = same value, now to release\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_pr_dec]  # "call aython_decref  # argument was single-use; usually freed here\n"
    call w_cstr  # spell it
    inc r13  # next argument index
    jmp .Lpc_ploop  # check for more arguments
.Lpc_pdone:  # ')' at [rax]: consume it, end the line
    inc rax  # past the paren
    mov [rip + cur], rax  # remember
    cmp r14, 0  # statement position?
    je .Lpc_pval  # no: box None like the host value path
    lea rsi, [rip + c_pr_nl]  # "call aython_print_newline  # end the line (no args, no result)\n"
    call w_cstr  # spell it
    jmp .Lpc_out  # restore
.Lpc_pval:  # nested print: newline plus an owned None for the caller
    lea rsi, [rip + c_pr_nl]  # "call aython_print_newline  # end the line (no args, no result)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_none3]  # "lea rax, aython_none[rip] ..." (three lines)
    call w_cstr  # spell them
.Lpc_out:  # restore path (both callees land here)
    mov [rip + edepth], r12  # nested depth ends at the base
    mov [rip + call_stmt], r14  # restore the flag for our caller
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the expression or statement
.Lpc_len:  # len ARG: exactly one argument
    cmp r14, 0  # statement position?
    je .Lpc_larg  # no: no header comment
    lea rsi, [rip + c_ln_a]  # "# line "
    call w_cstr  # spell it
    mov rax, [rip + stmt_line]  # rax = statement line
    call w_u64  # spell it
    lea rsi, [rip + c_ln_b]  # ": len(...) (statement drops the length)\n"
    call w_cstr  # spell it
.Lpc_larg:  # the single argument is required
    call skip_ws  # past blanks
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae die_unsupported  # missing argument: refuse
    cmp byte ptr [rax], 0x29  # ')'?
    je die_unsupported  # zero arguments: refuse
    mov rax, r12  # rax = temp base
    add rax, 2  # the argument lives two above (operand plus result below)
    mov [rip + edepth], rax  # nested exprs emit there
    call parse_expr  # emit the container (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ln_park]  # ", rax  # park the owned container\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ln_arg]  # "  # arg = container (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ln_call]  # "call obj_len  # rax = new owned int length (or aborts TypeError)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base
    inc rax  # the result spill sits one above the operand
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ln_res]  # ", rax  # park the length across the cleanup call\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ln_rel]  # "  # release the container\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ln_dec]  # "call aython_decref  # (single-use; usually freed here)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, r12  # rax = temp base
    inc rax  # the result spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ln_rax]  # "  # rax = owned length for our caller\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' (extra args land on '(' here: refuse)
    cmp r14, 0  # statement position?
    je .Lpc_out  # no: the length is the value
    lea rsi, [rip + c_ln_drop]  # "mov rdi, rax  # rdi = the discarded length\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ln_dd]  # "call aython_decref  # statement position keeps no value\n"
    call w_cstr  # spell it
    jmp .Lpc_out  # restore
parse_expr:  # one expression at base [edepth]; emits code leaving rax owned
    push rbp  # frame chain
    mov rbp, rsp  # mark this frame
    push rbx  # rbx = head pointer (local)
    push r12  # r12 = head length (local)
    push r13  # r13 = temp base (local)
    push r14  # r14 = scratch (local)
    push r15  # r15 = scratch (local)
    sub rsp, 8  # align (6 pushes leave rsp % 16 == 8)
    mov r13, [rip + edepth]  # r13 = temp base for this level
    call expect_open  # consume '('
    call read_head  # rax ptr, rdx len of the head word
    mov rbx, rax  # rbx keeps the head pointer (streq clobbers rsi, not rbx)
    mov r12, rdx  # r12 keeps the head length (streq preserves rdx)
    mov rsi, rax  # rsi = head pointer for streq
    lea rdi, [rip + h_num]  # "num"
    call streq  # rax = 1 when equal
    test eax, eax  # an integer?
    jnz .Lpe_num  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again (streq preserves it, reloaded anyway)
    lea rdi, [rip + h_str]  # "str"
    call streq  # rax = 1 when equal
    test eax, eax  # a string?
    jnz .Lpe_str  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_name]  # "name"
    call streq  # rax = 1 when equal
    test eax, eax  # a variable?
    jnz .Lpe_name  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_bool]  # "bool"
    call streq  # rax = 1 when equal
    test eax, eax  # a boolean?
    jnz .Lpe_bool  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_none]  # "none"
    call streq  # rax = 1 when equal
    test eax, eax  # None?
    jnz .Lpe_none  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_binop]  # "binop"
    call streq  # rax = 1 when equal
    test eax, eax  # a binary operation?
    jnz .Lpe_binop  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_unary]  # "unary"
    call streq  # rax = 1 when equal
    test eax, eax  # a negation?
    jnz .Lpe_unary  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_list]  # "list"
    call streq  # rax = 1 when equal
    test eax, eax  # a list display?
    jnz .Lpe_list  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_index]  # "index"
    call streq  # rax = 1 when equal
    test eax, eax  # a subscript load?
    jnz .Lpe_index  # yes
    mov rsi, rbx  # rsi = head pointer again
    mov rdx, r12  # rdx = head length again
    lea rdi, [rip + h_call]  # "call"
    call streq  # rax = 1 when equal
    test eax, eax  # a nested call?
    jnz .Lpe_call  # yes
    jmp die_unsupported  # anything else: refuse
.Lpe_num:  # (num N): box the literal
    call parse_number  # rax ptr, rdx len of the digits
    mov r14, rax  # r14 keeps the digits (w_cstr clobbers rax)
    mov r15, rdx  # r15 keeps the length (w_cstr clobbers rdx)
    lea rsi, [rip + c_num_a]  # "# int literal: box it ...\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movabs]  # "movabs rdi, "
    call w_cstr  # spell it
    mov rsi, r14  # rsi = digits pointer
    mov rdx, r15  # rdx = digit count
    call w_bytes  # spell the raw value
    lea rsi, [rip + c_num_b]  # "  # arg = raw integer value (not a pointer yet)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_intnew]  # "call int_new ...\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' closing the num
    jmp .Lpe_out  # restore
.Lpe_str:  # (str "..."): decode the escapes, box a fresh copy
    call decode_string  # rax label#, rdx byte length
    mov r14, rax  # r14 keeps the label number (w_* preserve r14)
    mov r15, rdx  # r15 keeps the length (w_* preserve r15)
    lea rsi, [rip + c_str_a]  # "# str literal: copy pooled bytes into a fresh box\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_str_lea]  # "lea rdi, "
    call w_cstr  # spell it
    lea rsi, [rip + c_lstr]  # ".Lstr_"
    call w_cstr  # spell it
    mov rax, r14  # rax = label number
    call w_u64  # spell it
    lea rsi, [rip + c_str_rip]  # "[rip]  # arg1 = pooled literal bytes\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_str_mov]  # "mov rsi, "
    call w_cstr  # spell it
    mov rax, r15  # rax = byte length
    call w_u64  # spell it
    lea rsi, [rip + c_str_len]  # "  # arg2 = byte length (chars == bytes: ASCII only)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_str_new]  # "call str_new  # rax = new owned str (own buffer copy)\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' closing the str
    jmp .Lpe_out  # restore
.Lpe_name:  # (name X): borrow the slot, take shared ownership
    call parse_ident  # rax ptr, rdx len of the name
    mov r14, rax  # r14 keeps the pointer (lookup preserves r14)
    mov r15, rdx  # r15 keeps the length (lookup preserves r15)
    call lookup_ident  # rax = slot index, or -1 when absent
    cmp rax, -1  # known from pass 1?
    je die_unsupported  # no: refuse
    mov rbx, rax  # rbx = slot index (head pointer no longer needed)
    lea rsi, [rip + c_movrax2]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, rbx  # rax = slot index
    call w_slot  # spell "[rbp-<off>]"
    lea rsi, [rip + c_nm_a]  # "  # rax = "
    call w_cstr  # spell it
    mov rsi, r14  # rsi = name pointer
    mov rdx, r15  # rdx = name length
    call w_bytes  # spell the name
    lea rsi, [rip + c_nm_b]  # "'s object (still owned by the slot)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_nm_c]  # "mov rdi, rax  # arg = same pointer (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_nm_d]  # "call aython_incref  # take our own shared ownership; rax = same pointer\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' closing the name
    jmp .Lpe_out  # restore
.Lpe_bool:  # (bool True|False): the immortal singleton, shared
    call parse_ident  # rax ptr, rdx len of the spelling
    mov r14, rax  # r14 keeps the pointer (streq preserves r14)
    mov r15, rdx  # r15 keeps the length (streq preserves r15)
    mov rsi, rax  # rsi = spelling pointer for streq
    lea rdi, [rip + h_True]  # "True"
    call streq  # rax = 1 when equal
    test eax, eax  # True?
    jnz .Lpe_btrue  # yes: spell aython_true
    mov rsi, r14  # rsi = spelling pointer again
    mov rdx, r15  # rdx = spelling length again
    lea rdi, [rip + h_False]  # "False"
    call streq  # rax = 1 when equal
    test eax, eax  # False?
    jz die_unsupported  # neither: refuse
    lea rbx, [rip + c_ay_false]  # singleton spelling for the emitter
    jmp .Lpe_bemit  # share the three lines
.Lpe_btrue:  # True spelling
    lea rbx, [rip + c_ay_true]  # singleton spelling for the emitter
.Lpe_bemit:  # rbx = singleton name: spell the shared-ownership trio
    lea rsi, [rip + c_lea]  # "lea rax, "
    call w_cstr  # spell it
    mov rsi, rbx  # rsi = singleton name
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_a]  # "[rip]  # rax = immortal singleton address\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_b]  # "mov rdi, rax  # arg = same singleton (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_c]  # "call aython_incref  # own a shared ref; no-op inside, kept for uniformity\n"
    call w_cstr  # spell it
    call expect_close  # consume ')' closing the bool
    jmp .Lpe_out  # restore
.Lpe_none:  # (none): the immortal None singleton, shared
    call expect_close  # consume ')' (no payload to read)
    lea rsi, [rip + c_lea]  # "lea rax, "
    call w_cstr  # spell it
    lea rsi, [rip + c_ay_none]  # "aython_none"
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_a]  # "[rip]  # rax = immortal singleton address\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_b]  # "mov rdi, rax  # arg = same singleton (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_sing_c]  # "call aython_incref  # own a shared ref; no-op inside, kept for uniformity\n"
    call w_cstr  # spell it
    jmp .Lpe_out  # restore
.Lpe_binop:  # (binop OP L R): borrow both operands, keep the helper result
    call read_head  # rax ptr, rdx len of the operator
    mov r14, rax  # r14 keeps the operator pointer (streq preserves r14)
    mov r15, rdx  # r15 keeps the operator length (streq preserves r15)
    mov rsi, rax  # rsi = operator pointer for streq
    lea rdi, [rip + o_plus]  # "+"
    call streq  # rax = 1 when equal
    test eax, eax  # plus?
    jz .Lpe_bsub  # no: try minus
    lea rbx, [rip + c_h_add]  # helper for +
    jmp .Lpe_bhave  # operands next
.Lpe_bsub:  # minus?
    mov rsi, r14  # rsi = operator pointer again
    mov rdx, r15  # rdx = operator length again
    lea rdi, [rip + o_minus]  # "-"
    call streq  # rax = 1 when equal
    test eax, eax  # minus?
    jz .Lpe_bmul  # no: try star
    lea rbx, [rip + c_h_sub]  # helper for -
    jmp .Lpe_bhave  # operands next
.Lpe_bmul:  # star?
    mov rsi, r14  # rsi = operator pointer again
    mov rdx, r15  # rdx = operator length again
    lea rdi, [rip + o_star]  # "*"
    call streq  # rax = 1 when equal
    test eax, eax  # star?
    jz .Lpe_bdiv  # no: try slash
    lea rbx, [rip + c_h_mul]  # helper for *
    jmp .Lpe_bhave  # operands next
.Lpe_bdiv:  # slash?
    mov rsi, r14  # rsi = operator pointer again
    mov rdx, r15  # rdx = operator length again
    lea rdi, [rip + o_slash]  # "/"
    call streq  # rax = 1 when equal
    test eax, eax  # slash?
    jz .Lpe_bfloordiv  # no: try floor-divide
    lea rbx, [rip + c_h_div]  # helper for /
    jmp .Lpe_bhave  # operands next
.Lpe_bfloordiv:  # floor-divide?
    mov rsi, r14  # rsi = operator pointer again
    mov rdx, r15  # rdx = operator length again
    lea rdi, [rip + o_dslash]  # "//"
    call streq  # rax = 1 when equal
    test eax, eax  # floor-divide?
    jz .Lpe_bmod  # no: try percent
    lea rbx, [rip + c_h_floordiv]  # helper for //
    jmp .Lpe_bhave  # operands next
.Lpe_bmod:  # percent?
    mov rsi, r14  # rsi = operator pointer again
    mov rdx, r15  # rdx = operator length again
    lea rdi, [rip + o_pct]  # "%"
    call streq  # rax = 1 when equal
    test eax, eax  # percent?
    jz die_unsupported  # anything else: refuse
    lea rbx, [rip + c_h_mod]  # helper for %
.Lpe_bhave:  # rbx = helper name, r13 = base: emit both operands
    mov rax, r13  # rax = base
    add rax, 3  # operands live three above (left, right, result below)
    mov [rip + edepth], rax  # nested exprs emit there
    call parse_expr  # emit the left operand (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the left spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_lp]  # ", rax  # park owned left operand (calls below would clobber rax)\n"
    call w_cstr  # spell it
    call parse_expr  # emit the right operand (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the right spill sits one above the left
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_rp]  # ", rax  # park owned right operand\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the left spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_a1]  # "  # arg1 = left (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrsi]  # "mov rsi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the right spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_a2]  # "  # arg2 = right (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_call]  # "call "
    call w_cstr  # spell it
    mov rsi, rbx  # rsi = helper name
    call w_cstr  # spell it
    lea rsi, [rip + c_bi_call]  # "  # rax = new owned result (or aborts TypeError/OverflowError/...)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    add rax, 2  # the result spill sits two above the left
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_res]  # ", rax  # park the result across the cleanup calls\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the left spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_rl]  # "  # release left operand\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_dec1]  # "call aython_decref  # (single-use temporaries usually freed here)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the right spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_rr]  # "  # release right operand\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_dec2]  # "call aython_decref  # (same)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    add rax, 2  # the result spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_bi_rax]  # "  # rax = owned result for our caller\n"
    call w_cstr  # spell it
    mov [rip + edepth], r13  # nested depth ends at the base
    call expect_close  # consume ')' closing the binop
    jmp .Lpe_out  # restore
.Lpe_unary:  # (unary - X): negate through int_neg
    call read_head  # rax ptr, rdx len of the operator
    mov rsi, rax  # rsi = operator pointer for streq
    lea rdi, [rip + o_minus]  # "-"
    call streq  # rax = 1 when equal
    test eax, eax  # minus?
    jz die_unsupported  # `not` and friends: refuse
    mov rax, r13  # rax = base
    add rax, 2  # the operand lives two above (operand plus result below)
    mov [rip + edepth], rax  # nested exprs emit there
    call parse_expr  # emit the operand (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_un_park]  # ", rax  # park the owned operand\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_un_arg]  # "  # arg = operand (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_un_call]  # "call int_neg  # rax = new owned negated int\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the result spill sits one above the operand
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_un_res]  # ", rax  # park the result across the cleanup call\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the operand spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_un_rel]  # "  # release the operand\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_dec1]  # "call aython_decref  # (single-use; usually freed here)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the result spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_un_rax]  # "  # rax = owned result for our caller\n"
    call w_cstr  # spell it
    mov [rip + edepth], r13  # nested depth ends at the base
    call expect_close  # consume ')' closing the unary
    jmp .Lpe_out  # restore
.Lpe_list:  # (list ...): fresh list, one append per element
    mov rax, r13  # rax = base
    add rax, 2  # elements live two above (list plus element below)
    mov [rip + edepth], rax  # nested exprs emit there
    lea rsi, [rip + c_li_new]  # "call list_new  # rax = new owned empty list (len 0)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the list spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_park]  # ", rax  # the growing list lives here for the whole display\n"
    call w_cstr  # spell it
.Lpe_lloop:  # one element per pass until ')'
    call skip_ws  # past blanks
    mov rax, [rip + cur]  # rax = cursor
    cmp rax, [rip + line_end]  # past the line?
    jae die_unsupported  # the closing paren is missing: refuse
    cmp byte ptr [rax], 0x29  # ')'?
    je .Lpe_ldone  # yes: the display is complete
    call parse_expr  # emit the element (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the element spill sits one above the list
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_el]  # ", rax  # park the owned new element\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the list spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_a1]  # "  # arg1 = list (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrsi]  # "mov rsi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the element spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_a2]  # "  # arg2 = element (helper takes its own incref)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_li_call]  # "call list_append  # items[len] = element; len += 1 (returns None)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the element spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_rel]  # "  # release our reference to the element\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_li_dec]  # "call aython_decref  # (the list keeps its own incref from the append)\n"
    call w_cstr  # spell it
    jmp .Lpe_lloop  # check for more elements
.Lpe_ldone:  # ')' at [rax]: consume it, finish the display
    inc rax  # past the paren
    mov [rip + cur], rax  # remember
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the list spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_li_rax]  # "  # rax = the finished owned list\n"
    call w_cstr  # spell it
    mov [rip + edepth], r13  # nested depth ends at the base
    jmp .Lpe_out  # restore
.Lpe_index:  # (index BASE IDX): bounds-checked load through obj_getitem
    mov rax, r13  # rax = base
    add rax, 3  # subexprs live three above (base, index, result below)
    mov [rip + edepth], rax  # nested exprs emit there
    call parse_expr  # emit the container (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the container spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_park]  # ", rax  # park the owned container\n"
    call w_cstr  # spell it
    call parse_expr  # emit the index (leaves rax owned)
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the index spill sits one above the container
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_idx]  # ", rax  # park the owned index/key object\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the container spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_a1]  # "  # arg1 = container (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrsi]  # "mov rsi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the index spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_a2]  # "  # arg2 = index/key (helper borrows it)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ix_call]  # "call obj_getitem  # lists index, dicts look up, strs slice one char\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_mov]  # "mov "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    add rax, 2  # the result spill sits two above the container
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_res]  # ", rax  # park the owned element across the cleanup calls\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base (the container spill)
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_rel]  # "  # release the container\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_ix_dec]  # "call aython_decref  # (container temps die; the list itself lives in its slot)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrdi]  # "mov rdi, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    inc rax  # the index spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_ir]  # "  # release the index object\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_dec1]  # "call aython_decref  # (single-use; usually freed here)\n"
    call w_cstr  # spell it
    lea rsi, [rip + c_movrax]  # "mov rax, "
    call w_cstr  # spell it
    mov rax, r13  # rax = base
    add rax, 2  # the result spill
    call w_temp  # spell "[rbp-<off>]"
    lea rsi, [rip + c_ix_rax]  # "  # rax = owned element for our caller\n"
    call w_cstr  # spell it
    mov [rip + edepth], r13  # nested depth ends at the base
    call expect_close  # consume ')' closing the index
    jmp .Lpe_out  # restore
.Lpe_call:  # (call ...): a nested print/len in value position
    call parse_call  # parse it, emit it (restores the depth itself)
    jmp .Lpe_out  # restore
.Lpe_out:  # restore path
    add rsp, 8  # drop the pad
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop r12  # restore r12
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the statement or enclosing expression
.section .rodata  # read-only message and marker bytes
msg_usage:  # printed when argv has no file
    .ascii "usage: emit.elf <sexp-file>\n"  # exact stderr bytes
msg_usage_end:  # marker for end of usage bytes
msg_open:  # printed when open fails
    .ascii "parser: cannot open\n"  # exact stderr bytes
msg_open_end:  # marker for end of open-failure bytes
msg_read:  # printed when read fails
    .ascii "parser: cannot read\n"  # exact stderr bytes
msg_read_end:  # marker for end of read-failure bytes
msg_write:  # printed when a stdout write falls short
    .ascii "parser: cannot write\n"  # exact stderr bytes
msg_write_end:  # marker for end of write-failure bytes
msg_oom:  # printed when mmap fails or the arena fills
    .ascii "parser: out of memory\n"  # exact stderr bytes
msg_oom_end:  # marker for end of out-of-memory bytes
pre_unsup:  # prefix for a straight-line refusal
    .ascii "parser: unsupported (line "  # exact prefix before the number
pre_unsup_end:  # marker for end of unsupported prefix
suf_line:  # suffix closing every line-numbered error
    .ascii ")\n"  # exact suffix after the number
suf_line_end:  # marker for end of line suffix
hexdigits:  # table for the .ascii hex chunks
    .ascii "0123456789abcdef"  # sixteen digit bytes, no terminator
c_slot_open:  # slot opener spelled by w_slot/w_temp
    .asciz "[rbp-"  # bracket, register, minus
c_brack:  # slot closer spelled by w_slot/w_temp
    .asciz "]"  # closing bracket
c_space:  # chunk separator inside .ascii lines
    .asciz " "  # one space
c_quote:  # chunk quote for .ascii lines
    .asciz "\""  # one double quote
c_empty:  # the empty .ascii chunk
    .asciz "\"\""  # two double quotes
c_call:  # call mnemonic prefix
    .asciz "call "  # with the trailing space
c_mov:  # mov mnemonic prefix
    .asciz "mov "  # with the trailing space
c_movrdi:  # mov into rdi prefix
    .asciz "mov rdi, "  # with the trailing space
c_movrsi:  # mov into rsi prefix
    .asciz "mov rsi, "  # with the trailing space
c_movrax:  # mov into rax prefix
    .asciz "mov rax, "  # with the trailing space
c_movrax2:  # mov into rax prefix (name leaves reuse it)
    .asciz "mov rax, "  # with the trailing space
c_movabs:  # int literal box prefix
    .asciz "movabs rdi, "  # with the trailing space
c_lea:  # singleton address prefix
    .asciz "lea rax, "  # with the trailing space
c_hdr1:  # assembler header lines
    .asciz ".intel_syntax noprefix  # numbers/names need no % or $ prefixes below\n"
c_hdr2:  # code section line
    .asciz ".text  # following symbols live in the executable code section\n"
c_hdr3:  # entry export line
    .asciz ".globl main_main  # the runtime's main link against this symbol\n"
c_hdr4:  # entry type line
    .asciz ".type main_main, @function  # marks it as code (not data) for the linker\n"
c_hdr5:  # entry alignment line
    .asciz ".p2align 4  # align the entry to 16 bytes for efficient fetching\n"
c_hdr6:  # entry label line
    .asciz "main_main:  # entry; user args (if any) arrive in the arg registers or on the stack\n"
c_pro1:  # prologue comment
    .asciz "# prologue: single flat frame, rsp stays fixed below\n"
c_pro2:  # save line
    .asciz "push rbp  # save the caller's frame base on the stack\n"
c_pro3:  # frame line
    .asciz "mov rbp, rsp  # our frame base = current stack top\n"
c_pro4a:  # frame-size prefix
    .asciz "sub rsp, "  # with the trailing space
c_pro4b:  # frame-size comment
    .asciz "  # carve all variable + temp slots at once (fixed size)\n"
c_pro5:  # slot init address line
    .asciz "lea rax, aython_none[rip]  # rax = immortal None (borrowed, never freed)\n"
c_init_a:  # init store prefix
    .asciz "mov "  # with the trailing space
c_init_b:  # init store middle
    .asciz ", rax  # init "  # with surrounding spaces
c_init_c:  # init store comment
    .asciz " = None (borrowed ref, no incref needed)\n"  # with the leading space
c_epi0:  # epilogue comment
    .asciz "# epilogue: release every local (no-op on singletons)\n"
c_rel_a:  # release load prefix
    .asciz "mov rdi, "  # with the trailing space
c_rel_b:  # release comment middle
    .asciz "  # rdi = "  # with surrounding spaces
c_rel_c:  # release comment name suffix
    .asciz "'s final object (borrowed for the call)\n"  # with the leading quote
c_rel_d:  # release call prefix
    .asciz "call aython_decref  # release our ownership of "  # with the trailing space
c_rel_e:  # release call suffix
    .asciz "\n"  # end the comment line
c_epi_end:  # frame teardown lines
    .asciz "mov rsp, rbp  # drop the whole frame in one step (temps die with it)\npop rbp  # restore the caller's frame base\nret  # back to main, which returns 0 to libc\n"
c_ro_sec:  # rodata section line
    .asciz ".section .rodata  # pooled string literal bytes\n"
c_lstr:  # literal label prefix
    .asciz ".Lstr_"  # with the trailing underscore
c_lit_a:  # label comment middle
    .asciz ":  # "  # with surrounding spaces
c_lit_b:  # length comment suffix
    .asciz "-byte literal\n"  # with the leading dash
c_ascii:  # ascii directive prefix
    .asciz "    .ascii "  # with leading and trailing spaces
c_lit_c:  # literal comment suffix
    .asciz "  # exact bytes, no terminator\n"  # with leading spaces
c_note:  # stack note closing the file
    .asciz ".section .note.GNU-stack,\"\",@progbits  # tell ld this code needs no executable stack\n"
c_pa_a:  # assign header prefix
    .asciz "# line "  # with the trailing space
c_pa_b:  # assign header middle
    .asciz ": "  # with the trailing space
c_pa_c:  # assign header comment
    .asciz " = <expr> (release old, compute new, store)\n"  # with the leading space
c_pa_spill:  # assign spill comment
    .asciz ", rax  # park the new owned value where calls cannot clobber it\n"  # with the leading comma
c_pa_old:  # assign release comment
    .asciz "  # rdi = old "  # with surrounding spaces
c_pa_borr:  # assign release comment suffix
    .asciz " (borrowed for the call)\n"  # with the leading space
c_pa_rel:  # assign decref prefix
    .asciz "call aython_decref  # release old "  # with the trailing space
c_pa_free:  # assign decref suffix
    .asciz "; may free it right here\n"  # with the leading semicolon
c_pa_again:  # assign reload comment
    .asciz "  # rax = new value again (survived the call in memory)\n"  # with leading spaces
c_pa_store:  # assign store middle
    .asciz ", rax  # "  # with surrounding spaces
c_pa_owns:  # assign store comment
    .asciz " now owns the new value\n"  # with the leading space
c_pr_a:  # print header prefix
    .asciz "# line "  # with the trailing space
c_pr_b:  # print header comment
    .asciz ": print(...) (one write per value, spaces between, newline after)\n"  # with the leading colon
c_pr_sp:  # print separator call
    .asciz "call aython_print_space  # separator between values (no args, no result)\n"  # whole line
c_pr_park:  # print spill comment
    .asciz ", rax  # park the owned argument across the print call\n"  # with the leading comma
c_pr_arg:  # print helper comment
    .asciz "  # arg = value to spell out (helper borrows it)\n"  # with leading spaces
c_pr_obj:  # print helper call
    .asciz "call aython_print_obj  # write the repr bytes to stdout\n"  # whole line
c_pr_rel:  # print release comment
    .asciz "  # arg = same value, now to release\n"  # with leading spaces
c_pr_dec:  # print release call
    .asciz "call aython_decref  # argument was single-use; usually freed here\n"  # whole line
c_pr_nl:  # print newline call
    .asciz "call aython_print_newline  # end the line (no args, no result)\n"  # whole line
c_none3:  # owned-None trio for value-position print
    .asciz "lea rax, aython_none[rip]  # print returns None in CPython too\nmov rdi, rax  # arg = None singleton (helper borrows it)\ncall aython_incref  # own the returned None; rax = None for our caller\n"
c_ln_a:  # len header prefix
    .asciz "# line "  # with the trailing space
c_ln_b:  # len header comment
    .asciz ": len(...) (statement drops the length)\n"  # with the leading colon
c_ln_park:  # len spill comment
    .asciz ", rax  # park the owned container\n"  # with the leading comma
c_ln_arg:  # len helper comment
    .asciz "  # arg = container (helper borrows it)\n"  # with leading spaces
c_ln_call:  # len helper call
    .asciz "call obj_len  # rax = new owned int length (or aborts TypeError)\n"  # whole line
c_ln_res:  # len result comment
    .asciz ", rax  # park the length across the cleanup call\n"  # with the leading comma
c_ln_rel:  # len release comment
    .asciz "  # release the container\n"  # with leading spaces
c_ln_dec:  # len release call
    .asciz "call aython_decref  # (single-use; usually freed here)\n"  # whole line
c_ln_rax:  # len result reload comment
    .asciz "  # rax = owned length for our caller\n"  # with leading spaces
c_ln_drop:  # len statement discard line
    .asciz "mov rdi, rax  # rdi = the discarded length\n"  # whole line
c_ln_dd:  # len statement release line
    .asciz "call aython_decref  # statement position keeps no value\n"  # whole line
c_num_a:  # int literal comment
    .asciz "# int literal: box it (movabs covers the full i64 range; small values hit the cache)\n"  # whole line
c_num_b:  # int literal argument comment
    .asciz "  # arg = raw integer value (not a pointer yet)\n"  # with leading spaces
c_intnew:  # int box call
    .asciz "call int_new  # rax = new owned int box (refcnt 1)\n"  # whole line
c_str_a:  # str literal comment
    .asciz "# str literal: copy pooled bytes into a fresh box\n"  # whole line
c_str_lea:  # str bytes prefix
    .asciz "lea rdi, "  # with the trailing space
c_str_rip:  # str bytes comment
    .asciz "[rip]  # arg1 = pooled literal bytes\n"  # with the leading bracket
c_str_mov:  # str length prefix
    .asciz "mov rsi, "  # with the trailing space
c_str_len:  # str length comment
    .asciz "  # arg2 = byte length (chars == bytes: ASCII only)\n"  # with leading spaces
c_str_new:  # str box call
    .asciz "call str_new  # rax = new owned str (own buffer copy)\n"  # whole line
c_nm_a:  # name load comment middle
    .asciz "  # rax = "  # with surrounding spaces
c_nm_b:  # name load comment suffix
    .asciz "'s object (still owned by the slot)\n"  # with the leading quote
c_nm_c:  # name incref argument line
    .asciz "mov rdi, rax  # arg = same pointer (helper borrows it)\n"  # whole line
c_nm_d:  # name incref call
    .asciz "call aython_incref  # take our own shared ownership; rax = same pointer\n"  # whole line
c_sing_a:  # singleton address comment
    .asciz "[rip]  # rax = immortal singleton address\n"  # with the leading bracket
c_sing_b:  # singleton argument line
    .asciz "mov rdi, rax  # arg = same singleton (helper borrows it)\n"  # whole line
c_sing_c:  # singleton incref call
    .asciz "call aython_incref  # own a shared ref; no-op inside, kept for uniformity\n"  # whole line
c_ay_true:  # True singleton name
    .asciz "aython_true"  # no decoration
c_ay_false:  # False singleton name
    .asciz "aython_false"  # no decoration
c_ay_none:  # None singleton name
    .asciz "aython_none"  # no decoration
c_bi_lp:  # binop left spill comment
    .asciz ", rax  # park owned left operand (calls below would clobber rax)\n"  # with the leading comma
c_bi_rp:  # binop right spill comment
    .asciz ", rax  # park owned right operand\n"  # with the leading comma
c_bi_a1:  # binop left argument comment
    .asciz "  # arg1 = left (helper borrows it)\n"  # with leading spaces
c_bi_a2:  # binop right argument comment
    .asciz "  # arg2 = right (helper borrows it)\n"  # with leading spaces
c_bi_call:  # binop helper comment
    .asciz "  # rax = new owned result (or aborts TypeError/OverflowError/...)\n"  # with leading spaces
c_bi_res:  # binop result spill comment
    .asciz ", rax  # park the result across the cleanup calls\n"  # with the leading comma
c_bi_rl:  # binop left release comment
    .asciz "  # release left operand\n"  # with leading spaces
c_bi_rr:  # binop right release comment
    .asciz "  # release right operand\n"  # with leading spaces
c_dec1:  # single-use release call
    .asciz "call aython_decref  # (single-use temporaries usually freed here)\n"  # whole line
c_dec2:  # second release call
    .asciz "call aython_decref  # (same)\n"  # whole line
c_bi_rax:  # binop result reload comment
    .asciz "  # rax = owned result for our caller\n"  # with leading spaces
c_un_park:  # unary spill comment
    .asciz ", rax  # park the owned operand\n"  # with the leading comma
c_un_arg:  # unary argument comment
    .asciz "  # arg = operand (helper borrows it)\n"  # with leading spaces
c_un_call:  # unary helper call
    .asciz "call int_neg  # rax = new owned negated int\n"  # whole line
c_un_res:  # unary result comment
    .asciz ", rax  # park the result across the cleanup call\n"  # with the leading comma
c_un_rel:  # unary release comment
    .asciz "  # release the operand\n"  # with leading spaces
c_un_rax:  # unary result reload comment
    .asciz "  # rax = owned result for our caller\n"  # with leading spaces
c_li_new:  # list helper call
    .asciz "call list_new  # rax = new owned empty list (len 0)\n"  # whole line
c_li_park:  # list spill comment
    .asciz ", rax  # the growing list lives here for the whole display\n"  # with the leading comma
c_li_el:  # list element spill comment
    .asciz ", rax  # park the owned new element\n"  # with the leading comma
c_li_a1:  # list helper first comment
    .asciz "  # arg1 = list (helper borrows it)\n"  # with leading spaces
c_li_a2:  # list helper second comment
    .asciz "  # arg2 = element (helper takes its own incref)\n"  # with leading spaces
c_li_call:  # list helper call
    .asciz "call list_append  # items[len] = element; len += 1 (returns None)\n"  # whole line
c_li_rel:  # list element release comment
    .asciz "  # release our reference to the element\n"  # with leading spaces
c_li_dec:  # list element release call
    .asciz "call aython_decref  # (the list keeps its own incref from the append)\n"  # whole line
c_li_rax:  # list result reload comment
    .asciz "  # rax = the finished owned list\n"  # with leading spaces
c_ix_park:  # index container spill comment
    .asciz ", rax  # park the owned container\n"  # with the leading comma
c_ix_idx:  # index spill comment
    .asciz ", rax  # park the owned index/key object\n"  # with the leading comma
c_ix_a1:  # index first argument comment
    .asciz "  # arg1 = container (helper borrows it)\n"  # with leading spaces
c_ix_a2:  # index second argument comment
    .asciz "  # arg2 = index/key (helper borrows it)\n"  # with leading spaces
c_ix_call:  # index helper call
    .asciz "call obj_getitem  # lists index, dicts look up, strs slice one char\n"  # whole line
c_ix_res:  # index result spill comment
    .asciz ", rax  # park the owned element across the cleanup calls\n"  # with the leading comma
c_ix_rel:  # index container release comment
    .asciz "  # release the container\n"  # with leading spaces
c_ix_dec:  # index container release call
    .asciz "call aython_decref  # (container temps die; the list itself lives in its slot)\n"  # whole line
c_ix_ir:  # index release comment
    .asciz "  # release the index object\n"  # with leading spaces
c_ix_rax:  # index result reload comment
    .asciz "  # rax = owned element for our caller\n"  # with leading spaces
c_h_add:  # helper for +
    .asciz "int_add"  # runtime symbol, no decoration
c_h_sub:  # helper for -
    .asciz "int_sub"  # runtime symbol, no decoration
c_h_mul:  # helper for *
    .asciz "int_mul"  # runtime symbol, no decoration
c_h_div:  # helper for /
    .asciz "float_div"  # runtime symbol, no decoration
c_h_floordiv:  # helper for //
    .asciz "int_floordiv"  # runtime symbol, no decoration
c_h_mod:  # helper for %
    .asciz "int_mod"  # runtime symbol, no decoration
h_assign:  # statement head for assignment
    .asciz "assign"  # no decoration
h_expr:  # statement head for a bare call
    .asciz "expr"  # no decoration
h_doc:  # statement head for a docstring (skipped, no code)
    .asciz "doc"  # no decoration
h_num:  # expression head for an integer
    .asciz "num"  # no decoration
h_str:  # expression head for a string
    .asciz "str"  # no decoration
h_name:  # expression head for a variable
    .asciz "name"  # no decoration
h_bool:  # expression head for a boolean
    .asciz "bool"  # no decoration
h_none:  # expression head for None
    .asciz "none"  # no decoration
h_binop:  # expression head for a binary operation
    .asciz "binop"  # no decoration
h_unary:  # expression head for a negation
    .asciz "unary"  # no decoration
h_list:  # expression head for a list display
    .asciz "list"  # no decoration
h_index:  # expression head for a subscript load
    .asciz "index"  # no decoration
h_call:  # expression head for a call
    .asciz "call"  # no decoration
h_print:  # callee name for printing
    .asciz "print"  # no decoration
h_len:  # callee name for length
    .asciz "len"  # no decoration
h_True:  # True spelling inside (bool ...)
    .asciz "True"  # no decoration
h_False:  # False spelling inside (bool ...)
    .asciz "False"  # no decoration
o_plus:  # operator spelling for addition
    .asciz "+"  # no decoration
o_minus:  # operator spelling for subtraction and negation
    .asciz "-"  # no decoration
o_star:  # operator spelling for multiplication
    .asciz "*"  # no decoration
o_slash:  # operator spelling for true division
    .asciz "/"  # no decoration
o_dslash:  # operator spelling for floor division
    .asciz "//"  # no decoration
o_pct:  # operator spelling for modulo
    .asciz "%"  # no decoration
.section .bss  # zeroed writable section for arena and emitter state
.p2align 3  # align every following qword
arena_base:  # start address of the 64 MiB arena
    .skip 8  # reserve 8 bytes for the arena base
arena_ptr:  # current bump pointer of the arena
    .skip 8  # reserve 8 bytes for the arena cursor
arena_end:  # end limit of the arena
    .skip 8  # reserve 8 bytes for the arena end
pool_ptr:  # bump pointer for decoded string bytes (above the file image)
    .skip 8  # reserve 8 bytes for the pool cursor
file_end:  # exclusive end of the file image inside the arena
    .skip 8  # reserve 8 bytes for the image end
cur:  # pass-2 read cursor into the file image
    .skip 8  # reserve 8 bytes for the cursor
line_end:  # exclusive end of the statement line under parse
    .skip 8  # reserve 8 bytes for the line end
stmt_line:  # 1-based physical line number of the statement under parse
    .skip 8  # reserve 8 bytes for the line number
edepth:  # current expression temp depth (base for the level under emit)
    .skip 8  # reserve 8 bytes for the depth
nvars:  # variable slots interned by pass 1
    .skip 8  # reserve 8 bytes for the count
var_ptr:  # variable name pointers into the file image (512 entries max)
    .skip 4096  # reserve 512 qwords for the pointers
var_len:  # variable name lengths parallel to var_ptr
    .skip 4096  # reserve 512 qwords for the lengths
str_seq:  # string literals pooled so far (1-based labels)
    .skip 8  # reserve 8 bytes for the count
str_ptr:  # decoded literal bytes, one entry per literal (1024 max)
    .skip 8192  # reserve 1024 qwords for the pointers
str_len:  # decoded literal lengths parallel to str_ptr
    .skip 8192  # reserve 1024 qwords for the lengths
call_stmt:  # nonzero while the call under emit runs in statement position
    .skip 8  # reserve 8 bytes for the flag
hexbuf:  # six-byte scratch spelling one "\xNN" chunk
    .skip 8  # reserve 8 bytes for the chunk
numbuf:  # decimal scratch for line numbers, offsets, and label numbers
    .skip 32  # reserve 32 bytes: 20 digits max for a u64
.section .note.GNU-stack,"",@progbits  # tell ld this code needs no executable stack


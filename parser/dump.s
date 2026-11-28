.intel_syntax noprefix  # numbers/names need no % or $ below
.text  # slice 1 of the self-hosted parser: copy argv[1] to stdout
.globl main  # crt calls here, export it (libc-linked, like the runtime)
.type main, @function  # marks it as code (not data) for the linker
.p2align 4  # align the entry to 16 bytes for efficient fetching
main:  # entry: rdi = argc, rsi = argv; returns the exit status to crt
    push rbp  # save crt's frame base
    mov rbp, rsp  # frame base for the copy loop
    push rbx  # save rbx: holds the fd across libc calls
    push r13  # save r13: holds the write cursor across libc calls
    push r14  # save r14: holds the remaining count across libc calls
    sub rsp, 8  # align for the calls below (4 pushes leave rsp % 16 == 8)
    cmp rdi, 2  # at least one file argument?
    jl usage  # no file given: spell usage, exit 1
    mov rdi, [rsi + 8]  # rdi = argv[1] pointer
    xor esi, esi  # O_RDONLY = 0: open read-only
    xor edx, edx  # mode unused without O_CREAT
    call open  # rax = fd, or -1 on failure (libc sets errno)
    cmp rax, -1  # libc errors return exactly -1, unlike raw -errno
    je open_fail  # open failed: spell it, exit 1
    mov rbx, rax  # rbx keeps the fd (callee-saved, survives libc calls)
dump_loop:  # read one chunk, write it whole, repeat to EOF
    mov rdi, rbx  # fd to read from
    lea rsi, [rip + chunk]  # destination buffer in .bss
    mov edx, 8192  # read up to one chunk (keeps the stack untouched)
    call read  # rax = byte count, 0 means EOF, -1 on failure
    cmp rax, -1  # libc error?
    je read_fail  # read failed: spell it, exit 1
    test rax, rax  # EOF?
    jz dump_done  # zero bytes: close and return 0
    mov r14, rax  # r14 = bytes still to write from this chunk
    lea r13, [rip + chunk]  # r13 = cursor into the chunk
write_loop:  # short writes happen (pipes, signals): loop until drained
    mov edi, 1  # stdout fd
    mov rsi, r13  # current cursor
    mov rdx, r14  # remaining bytes
    call write  # rax = bytes written, or -1 on failure
    cmp rax, -1  # libc error?
    je write_fail  # write failed: spell it, exit 1
    add r13, rax  # advance the cursor past what landed
    sub r14, rax  # fewer bytes remain
    jnz write_loop  # partial write: keep draining
    jmp dump_loop  # chunk drained: read the next one
dump_done:  # EOF reached with no errors
    mov rdi, rbx  # fd to close (exit would close it, but be tidy)
    call close  # errors ignored: the bytes already landed
    xor eax, eax  # return status 0: success
    jmp main_ret  # restore and return to crt
usage:  # no file argument: spell usage on stderr, exit 1
    lea rsi, [rip + msg_usage]  # pointer to usage bytes
    mov rdx, msg_usage_end - msg_usage  # usage byte count
    call write_stderr  # tell the user, ignore errors here
    mov eax, 1  # return status 1: failure
    jmp main_ret  # restore and return to crt
open_fail:  # open(2) returned -1: spell it, exit 1
    lea rsi, [rip + msg_open]  # pointer to open-failure bytes
    mov rdx, msg_open_end - msg_open  # byte count
    call write_stderr  # tell the user, ignore errors here
    mov eax, 1  # return status 1: failure
    jmp main_ret  # restore and return to crt
read_fail:  # read(2) returned -1: spell it, exit 1
    lea rsi, [rip + msg_read]  # pointer to read-failure bytes
    mov rdx, msg_read_end - msg_read  # byte count
    call write_stderr  # tell the user, ignore errors here
    mov eax, 1  # return status 1: failure
    jmp main_ret  # restore and return to crt
write_fail:  # write(2) returned -1 (e.g. closed pipe): spell it, exit 1
    lea rsi, [rip + msg_write]  # pointer to write-failure bytes
    mov rdx, msg_write_end - msg_write  # byte count
    call write_stderr  # tell the user, ignore errors here
    mov eax, 1  # return status 1: failure
    jmp main_ret  # restore and return to crt
main_ret:  # shared return: eax holds the status for crt
    add rsp, 8  # drop the alignment pad
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore crt's frame base
    ret  # back to crt, which exits the process
write_stderr:  # one-shot write: rsi buf, rdx len; errors ignored
    sub rsp, 8  # align for the libc call (entry rsp % 16 == 8)
    mov rdi, 2  # stderr fd
    call write  # tell the user, ignore errors here
    add rsp, 8  # drop the alignment pad
    ret  # back to the error stub
.section .rodata  # read-only message bytes
msg_usage:  # printed when argv has no file
    .ascii "usage: dump.elf <file>\n"  # exact stderr bytes
msg_usage_end:  # marker for end of usage bytes
msg_open:  # printed when open fails
    .ascii "parser: cannot open\n"  # exact stderr bytes
msg_open_end:  # marker for end of open-failure bytes
msg_read:  # printed when read fails
    .ascii "parser: cannot read\n"  # exact stderr bytes
msg_read_end:  # marker for end of read-failure bytes
msg_write:  # printed when write fails
    .ascii "parser: cannot write\n"  # exact stderr bytes
msg_write_end:  # marker for end of write-failure bytes
.section .bss  # one chunk buffer, reused every pass
.p2align 3  # align the buffer to 8 bytes
chunk:  # 8 KiB scratch: bigger than any line, smaller than care
    .skip 8192  # reserve 8192 bytes for the read/write chunk
.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety

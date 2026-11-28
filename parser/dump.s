.intel_syntax noprefix  # numbers/names need no % or $ below
.text  # slice 1 of the self-hosted parser: copy argv[1] to stdout
.globl _start  # the kernel jumps here, no libc involved
.type _start, @function  # marks it as code (not data) for the linker
.p2align 4  # align the entry to 16 bytes for efficient fetching
_start:  # entry; stack holds argc, argv[0], argv[1], ... (see below)
    mov rax, [rsp]  # rax = argc (count includes the program name)
    cmp rax, 2  # at least one file argument?
    jl usage  # no file given: spell usage, exit 1
    mov rdi, [rsp + 16]  # rdi = argv[1] pointer (8 for argc + 8 for argv[0])
    xor esi, esi  # O_RDONLY = 0: open read-only
    xor edx, edx  # mode unused without O_CREAT
    mov eax, 2  # syscall 2 is open
    syscall  # rax = fd, or -errno on failure
    cmp rax, -4095  # kernel errors live in -4095..-1, like the mmap check
    jae open_fail  # open failed: spell it, exit 1
    mov rbx, rax  # rbx keeps the fd (syscalls clobber only rcx/r11)
dump_loop:  # read one chunk, write it whole, repeat to EOF
    mov rdi, rbx  # fd to read from
    lea rsi, [rip + chunk]  # destination buffer in .bss
    mov edx, 8192  # read up to one chunk (keeps the stack untouched)
    xor eax, eax  # syscall 0 is read
    syscall  # rax = byte count, 0 means EOF, -errno on failure
    cmp rax, -4095  # kernel error?
    jae read_fail  # read failed: spell it, exit 1
    test rax, rax  # EOF?
    jz dump_done  # zero bytes: close and exit 0
    mov r14, rax  # r14 = bytes still to write from this chunk
    lea r13, [rip + chunk]  # r13 = cursor into the chunk
write_loop:  # short writes happen (pipes, signals): loop until drained
    mov edi, 1  # stdout fd
    mov rsi, r13  # current cursor
    mov rdx, r14  # remaining bytes
    mov eax, 1  # syscall 1 is write
    syscall  # rax = bytes written, or -errno
    cmp rax, -4095  # kernel error?
    jae write_fail  # write failed: spell it, exit 1
    add r13, rax  # advance the cursor past what landed
    sub r14, rax  # fewer bytes remain
    jnz write_loop  # partial write: keep draining
    jmp dump_loop  # chunk drained: read the next one
dump_done:  # EOF reached with no errors
    mov rdi, rbx  # fd to close (exit would close it, but be tidy)
    mov eax, 3  # syscall 3 is close
    syscall  # errors ignored: the bytes already landed
    xor edi, edi  # exit status 0: success
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned
usage:  # no file argument: spell usage on stderr, exit 1
    mov rdi, 2  # stderr fd
    lea rsi, [rip + msg_usage]  # pointer to usage bytes
    mov rdx, msg_usage_end - msg_usage  # usage byte count
    mov eax, 1  # syscall 1 is write
    syscall  # tell the user, ignore errors here
    mov edi, 1  # exit status 1: failure
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned
open_fail:  # open(2) returned -errno: spell it, exit 1
    mov rdi, 2  # stderr fd
    lea rsi, [rip + msg_open]  # pointer to open-failure bytes
    mov rdx, msg_open_end - msg_open  # byte count
    mov eax, 1  # syscall 1 is write
    syscall  # tell the user, ignore errors here
    mov edi, 1  # exit status 1: failure
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned
read_fail:  # read(2) returned -errno: spell it, exit 1
    mov rdi, 2  # stderr fd
    lea rsi, [rip + msg_read]  # pointer to read-failure bytes
    mov rdx, msg_read_end - msg_read  # byte count
    mov eax, 1  # syscall 1 is write
    syscall  # tell the user, ignore errors here
    mov edi, 1  # exit status 1: failure
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned
write_fail:  # write(2) returned -errno (e.g. closed pipe): spell it, exit 1
    mov rdi, 2  # stderr fd
    lea rsi, [rip + msg_write]  # pointer to write-failure bytes
    mov rdx, msg_write_end - msg_write  # byte count
    mov eax, 1  # syscall 1 is write
    syscall  # tell the user, ignore errors here
    mov edi, 1  # exit status 1: failure
    mov eax, 60  # syscall 60 is exit
    syscall  # leave, kernel never returns
    ud2  # crash if exit ever returned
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

.intel_syntax noprefix  # numbers/names need no % or $ below
.text  # slice 2 of the self-hosted parser: file bytes to token lines
.globl main  # crt calls here with argc/argv, export it (libc-linked)
.type main, @function  # marks it as code (not data) for the linker
.p2align 4  # align the entry to 16 bytes for efficient fetching
main:  # entry: rdi = argc, rsi = argv; returns the exit status to crt
    push rbp  # save crt's frame base
    mov rbp, rsp  # frame base for the scan below
    push rbx  # save rbx: holds the fd across libc calls
    push r12  # save r12: image end, fixed for the scan
    push r13  # save r13: scan cursor across libc calls
    push r14  # save r14: line number across libc calls
    push r15  # save r15: bracket depth across libc calls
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
    add rax, 67108864  # compute the arena end as base plus size
    mov [rip + arena_end], rax  # remember the arena limit
.Lread_loop:  # read the file straight into the free arena tail
    mov rax, [rip + arena_ptr]  # rax = bump cursor, also the read target
    mov rsi, rax  # rsi = destination for this chunk
    mov rcx, [rip + arena_end]  # rcx = arena limit
    sub rcx, rax  # rcx = arena bytes still free
    jz .Lno_memory  # full arena: the file does not fit, exit 1
    cmp rcx, 8192  # one chunk at most, like dump.s
    jbe .Lhave_len  # tail smaller than a chunk: take the tail
    mov rcx, 8192  # else take a full chunk
.Lhave_len:  # rcx = bytes to ask for this pass
    mov rdx, rcx  # rdx = read length
    mov rdi, rbx  # rdi = fd to read from
    call read  # rax = byte count, 0 means EOF, -1 on failure (libc errno)
    cmp rax, -1  # libc error?
    je .Lread_fail  # read failed: spell it, exit 1
    test rax, rax  # EOF?
    jz .Lread_done  # zero bytes: image complete, tokenize it
    add [rip + arena_ptr], rax  # image grows by what landed
    jmp .Lread_loop  # keep draining the file
.Lread_done:  # whole file sits in [arena_base, arena_ptr)
    mov rdi, rbx  # fd to close (exit would close it, but be tidy)
    call close  # errors ignored: the bytes already landed
    mov rax, [rip + arena_ptr]  # rax = end of the file image
    mov [rip + file_end], rax  # remember where the bytes stop
    add rax, 7  # align the token array start up to 8
    and rax, -8  # clear the low bits: multiples of 8 stay put
    mov [rip + arena_ptr], rax  # bump past the file image
    mov [rip + tok_base], rax  # tokens grow from here
    mov qword ptr [rip + tok_count], 0  # no tokens emitted yet
    mov qword ptr [rip + indent_stack], 0  # base indent level is 0
    mov qword ptr [rip + idepth], 1  # one entry (the base) is live
    mov r12, [rip + file_end]  # r12 = image end, fixed for the scan
    mov r13, [rip + arena_base]  # r13 = scan cursor, starts at the image
    mov r14d, 1  # r14 = 1-based physical line number
    xor r15d, r15d  # r15 = bracket depth ([{ opens minus )] closes)
.Lnext_line:  # top of the per-line loop
    cmp r13, r12  # cursor past the image?
    jae .Leof  # yes: flush dedents, emit EOF, dump the array
    mov rdi, r13  # rdi hunts the newline ending this line
.Lfind_eol:  # scan for 0x0a or the image end
    cmp rdi, r12  # image end first?
    jae .Leol  # unterminated last line ends at the image
    cmp byte ptr [rdi], 0x0a  # newline byte?
    je .Leol  # line content stops here (exclusive)
    inc rdi  # keep hunting
    jmp .Lfind_eol  # check the next byte
.Leol:  # rdi = exclusive end of the line content
    mov rbp, rdi  # rbp = eol, kept across emit calls (callee-saved)
    mov rsi, r13  # rsi skips the leading spaces
.Lcount_sp:  # measure the indentation width
    cmp rsi, rbp  # spaces only so far?
    jae .Lblank  # ran into eol: blank line, no tokens
    cmp byte ptr [rsi], 0x20  # space byte?
    jne .Lsp_done  # first non-space: indentation ends here
    inc rsi  # one more space column
    jmp .Lcount_sp  # check the next byte
.Lsp_done:  # rsi = first non-space byte of the line
    cmp byte ptr [rsi], 0x09  # tab inside the indent?
    je .Ltab_err  # tabs indent by no fixed width: refuse with the line
    cmp byte ptr [rsi], 0x23  # hash starts a comment?
    je .Lblank  # comment-only line: no tokens, no indent effect
    test r15, r15  # inside brackets?
    jnz .Lscan  # indentation is ignored until the brackets close
    mov rax, rsi  # rax = first code byte
    sub rax, r13  # rax = indent width in spaces
    mov rcx, [rip + idepth]  # rcx = live indent entries
    lea rdx, [rip + indent_stack]  # rdx = stack base (rip+index is illegal)
    mov rdx, [rdx + rcx*8 - 8]  # rdx = current top width
    cmp rax, rdx  # deeper, same, or shallower?
    jg .Lpush  # deeper: push the new level, emit INDENT
    je .Lscan  # same: no marker, straight to the tokens
.Lpop:  # shallower: pop until the width matches, one DEDENT each
    push rax  # save the width (emit_token clobbers rax)
    push rsi  # save the first code byte (the marker emit zeroes rsi)
    mov edi, 7  # DEDENT kind id
    xor esi, esi  # no text pointer
    xor edx, edx  # no text length
    call emit_token  # append the marker to the array
    pop rsi  # restore the first code byte
    pop rax  # restore the width
    dec qword ptr [rip + idepth]  # forget the popped level
    mov rcx, [rip + idepth]  # rcx = entries left
    cmp rcx, 1  # popped past the base?
    jb .Lbad_dedent  # base is 0: nothing below matches, refuse
    lea rdx, [rip + indent_stack]  # rdx = stack base again
    mov rdx, [rdx + rcx*8 - 8]  # rdx = new top width
    cmp rax, rdx  # still deeper than the line?
    jl .Lpop  # yes: keep popping
    jg .Lbad_dedent  # landed between levels: refuse with the line
    jmp .Lscan  # equal: the line belongs here, tokenize it
.Lpush:  # indent deeper than the top: one INDENT marker
    mov rcx, [rip + idepth]  # rcx = live entries
    cmp rcx, 65  # room for one more level? (base + 64)
    jae .Ldeep_err  # deeper than the stack: refuse with the line
    lea rdx, [rip + indent_stack]  # rdx = stack base (rip+index is illegal)
    mov [rdx + rcx*8], rax  # stack[depth] = new width
    inc qword ptr [rip + idepth]  # one more live entry
    push rsi  # save the first code byte (the marker emit zeroes rsi)
    mov edi, 6  # INDENT kind id
    xor esi, esi  # no text pointer
    xor edx, edx  # no text length
    call emit_token  # append the marker (args survive, still zero here)
    pop rsi  # restore the first code byte
    jmp .Lscan  # tokenize the line body
.Lscan:  # rsi = first code byte: scan tokens to eol or comment
    mov rbx, rsi  # rbx = scan cursor q (callee-saved across emits)
.Ltok:  # top of the per-token loop
    cmp rbx, rbp  # cursor past the line?
    jae .Llinedone  # yes: maybe NEWLINE, then the next line
    mov al, [rbx]  # al = current byte
    cmp al, 0x20  # space?
    je .Lskipq  # whitespace between tokens
    cmp al, 0x09  # tab between tokens (never in the indent)?
    je .Lskipq  # allowed mid-line, like CPython
    cmp al, 0x23  # hash?
    je .Llinedone  # comment: the rest of the line is not code
    cmp al, 0x0d  # carriage return?
    je .Lbyte_err  # files are LF-only: refuse with the line
    cmp al, 0x80  # high byte (unsigned compare)?
    jae .Lascii_err  # non-ASCII anywhere: refuse with the line
    cmp al, 0x5f  # underscore starts a name?
    je .Lname  # NAME token
    cmp al, 0x41  # below uppercase A?
    jb .Lnotupper  # not a letter: try digits below
    cmp al, 0x5a  # at or below uppercase Z?
    jbe .Lname  # NAME token
.Lnotupper:  # not uppercase: try lowercase
    cmp al, 0x61  # below lowercase a?
    jb .Lnotname  # not a letter at all: try digits
    cmp al, 0x7a  # at or below lowercase z?
    jbe .Lname  # NAME token
.Lnotname:  # not a letter: try digits
    cmp al, 0x30  # below 0?
    jb .Lnotint  # not a digit: try quotes below
    cmp al, 0x39  # at or below 9?
    jbe .Lint  # INT token
.Lnotint:  # not a digit: try quotes
    cmp al, 0x27  # single quote?
    je .Lstr  # STR token
    cmp al, 0x22  # double quote?
    je .Lstr  # STR token (both styles spell the same kind)
    lea rcx, [rbx + 1]  # rcx = second byte position (rax keeps the byte)
    cmp rcx, rbp  # room for a two-byte operator?
    jae .Lsingle  # last byte of the line: single only
    mov ax, [rbx]  # ax = two bytes, al first (little-endian)
    cmp ax, 0x2f2f  # // floor-divide?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d3d  # == equal?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d21  # != not-equal (bytes 0x21 0x3d)?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d3c  # <= less-or-equal (bytes 0x3c 0x3d)?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d3e  # >= greater-or-equal (bytes 0x3e 0x3d)?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d2b  # += plus-assign (bytes 0x2b 0x3d)?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d2d  # -= minus-assign (bytes 0x2d 0x3d)?
    je .Lop2  # two-byte OP
    cmp ax, 0x3d2a  # *= times-assign (bytes 0x2a 0x3d)?
    je .Lop2  # two-byte OP
    jmp .Lsingle  # no pair matched: try one byte
.Lop2:  # two-byte operator at rbx
    mov edi, 4  # OP kind id
    mov rsi, rbx  # text starts here
    mov edx, 2  # two bytes long
    call emit_token  # append (clobbers rax/rcx/rsi/rdx/rdi, rbx survives)
    add rbx, 2  # past both bytes
    jmp .Ltok  # next token
.Lsingle:  # one-byte operator (al still holds [rbx])
    cmp al, 0x2b  # + ?
    je .Lop1  # single OP below
    cmp al, 0x2d  # - ?
    je .Lop1  # single OP below
    cmp al, 0x2a  # * ?
    je .Lop1  # single OP below
    cmp al, 0x2f  # / ?
    je .Lop1  # single OP below
    cmp al, 0x25  # % ?
    je .Lop1  # single OP below
    cmp al, 0x3c  # < ?
    je .Lop1  # single OP below
    cmp al, 0x3e  # > ?
    je .Lop1  # single OP below
    cmp al, 0x3d  # = ?
    je .Lop1  # single OP below
    cmp al, 0x21  # ! (only valid inside !=, lone is refused later)?
    je .Lop1  # keep it lenient: one OP byte, the parser refuses
    cmp al, 0x2c  # comma ?
    je .Lop1  # single OP below
    cmp al, 0x3a  # colon ?
    je .Lop1  # single OP below
    cmp al, 0x2e  # dot ?
    je .Lop1  # single OP below
    cmp al, 0x3b  # semicolon ?
    je .Lop1  # single OP below
    cmp al, 0x28  # open paren ?
    je .Lopen  # bracket that raises the depth
    cmp al, 0x29  # close paren ?
    je .Lclose  # bracket that lowers the depth
    cmp al, 0x5b  # open bracket ?
    je .Lopen  # bracket that raises the depth
    cmp al, 0x5d  # close bracket ?
    je .Lclose  # bracket that lowers the depth
    cmp al, 0x7b  # open brace ?
    je .Lopen  # bracket that raises the depth
    cmp al, 0x7d  # close brace ?
    je .Lclose  # bracket that lowers the depth
    cmp al, 0x40  # @ ?
    je .Lop1  # single OP below
    cmp al, 0x26  # & ?
    je .Lop1  # single OP below
    cmp al, 0x7c  # | ?
    je .Lop1  # single OP below
    cmp al, 0x5e  # ^ ?
    je .Lop1  # single OP below
    cmp al, 0x7e  # ~ ?
    je .Lop1  # single OP below
    jmp .Lbyte_err  # anything else (backslash, $, ?, backtick): refuse
.Lopen:  # opening bracket: newlines pause until it closes
    inc r15  # one level deeper (no overflow: input-bounded)
    jmp .Lop1  # emit the byte itself
.Lclose:  # closing bracket: newlines resume when balanced
    test r15, r15  # anything open?
    jz .Lop1  # stray closer: still one OP byte, the parser refuses
    dec r15  # back toward zero
.Lop1:  # single-byte operator at rbx (al holds the byte)
    mov edi, 4  # OP kind id
    mov rsi, rbx  # text is this one byte
    mov edx, 1  # one byte long
    call emit_token  # append (clobbers rax/rcx/rsi/rdx/rdi, rbx survives)
    inc rbx  # past the byte
    jmp .Ltok  # next token
.Lskipq:  # whitespace between tokens
    inc rbx  # past the space or tab
    jmp .Ltok  # next token
.Lname:  # NAME token starts at rbx
    mov r8, rbx  # r8 = end hunter m (survives emit_token)
    inc r8  # first byte already classified
.Lname_loop:  # extend over letters, digits, underscores
    cmp r8, rbp  # past the line?
    jae .Lname_emit  # whole tail is the name
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x5f  # underscore continues?
    je .Lname_next  # yes: keep it
    cmp cl, 0x41  # below uppercase A?
    jb .Lname_cklo  # maybe lowercase or a digit
    cmp cl, 0x5a  # at or below uppercase Z?
    jbe .Lname_next  # yes: keep it
.Lname_cklo:  # not uppercase: try lowercase, then digits
    cmp cl, 0x61  # below lowercase a?
    jb .Lname_ckdg  # maybe a digit
    cmp cl, 0x7a  # at or below lowercase z?
    jbe .Lname_next  # yes: keep it
    jmp .Lname_emit  # anything else ends the name
.Lname_ckdg:  # not a letter: digits continue too
    cmp cl, 0x30  # below 0?
    jb .Lname_emit  # ends the name
    cmp cl, 0x39  # at or below 9?
    jbe .Lname_next  # yes: keep it
    jmp .Lname_emit  # anything else ends the name
.Lname_next:  # one more name byte
    inc r8  # past it
    jmp .Lname_loop  # check the next byte
.Lname_emit:  # name is [rbx, r8)
    mov edi, 1  # NAME kind id
    mov rsi, rbx  # text starts here
    mov rdx, r8  # rdx = end hunter
    sub rdx, rbx  # rdx = byte length
    call emit_token  # append (r8 survives: only rax/rcx die)
    mov rbx, r8  # past the name
    jmp .Ltok  # next token
.Lint:  # INT token starts at rbx
    mov r8, rbx  # r8 = end hunter m (survives emit_token)
    inc r8  # first digit already classified
.Lint_loop:  # extend over digits only (dots split, like 3 . 14)
    cmp r8, rbp  # past the line?
    jae .Lint_emit  # whole tail is digits
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x30  # below 0?
    jb .Lint_emit  # ends the number
    cmp cl, 0x39  # at or below 9?
    ja .Lint_emit  # ends the number
    inc r8  # one more digit
    jmp .Lint_loop  # check the next byte
.Lint_emit:  # digits are [rbx, r8)
    mov edi, 2  # INT kind id
    mov rsi, rbx  # text starts here
    mov rdx, r8  # rdx = end hunter
    sub rdx, rbx  # rdx = byte length
    call emit_token  # append (r8 survives: only rax/rcx die)
    mov rbx, r8  # past the digits
    jmp .Ltok  # next token
.Lstr:  # STR token: al holds the opening quote
    mov r9b, al  # r9b = quote byte (survives: no calls in the scan)
    lea r8, [rbx + 1]  # r8 = content hunter m
.Lstr_loop:  # hunt the closing quote on this same line
    cmp r8, rbp  # past the line?
    jae .Lstr_err  # never closed: refuse with the line
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x80  # high byte (unsigned compare)?
    jae .Lascii_err  # non-ASCII inside strings too: refuse
    cmp cl, 0x0d  # carriage return?
    je .Lbyte_err  # files are LF-only: refuse with the line
    cmp cl, 0x5c  # backslash escape?
    je .Lstr_esc  # skip both bytes unread
    cmp cl, r9b  # the closing quote?
    je .Lstr_found  # emit the contents
    inc r8  # ordinary content byte
    jmp .Lstr_loop  # check the next byte
.Lstr_esc:  # backslash: the next byte is literal, whatever it is
    add r8, 2  # past both bytes (loop top re-checks the bound)
    jmp .Lstr_loop  # check what follows
.Lstr_found:  # string is (rbx, r8), quotes excluded
    mov edi, 3  # STR kind id
    lea rsi, [rbx + 1]  # text starts past the open quote
    mov rdx, r8  # rdx = closing quote position
    sub rdx, rbx  # rdx = span including the open quote
    dec rdx  # rdx = content length (quotes excluded)
    call emit_token  # append (r8 survives: only rax/rcx die)
    lea rbx, [r8 + 1]  # past the closing quote
    jmp .Ltok  # next token
.Llinedone:  # line scanned: NEWLINE unless brackets are open
    test r15, r15  # bracket depth nonzero?
    jnz .Ladv  # inside brackets: the newline is not a token
    mov edi, 5  # NEWLINE kind id
    xor esi, esi  # no text pointer
    xor edx, edx  # no text length
    call emit_token  # append the marker
.Ladv:  # consume the newline and move to the next line
    lea r13, [rbp + 1]  # cursor = past eol
    cmp rbp, r12  # was eol the image end (no newline)?
    je .Lnext_line  # yes: cursor runs out, the top check exits
    inc r14  # one more physical line consumed
    jmp .Lnext_line  # scan the next line
.Lblank:  # blank or comment-only line: same advance, no tokens
    jmp .Ladv  # eol is already in rbp, depth untouched
.Leof:  # image exhausted: brackets must be balanced
    test r15, r15  # any bracket left open?
    jnz .Lunclosed_err  # refuse with the current line
    mov rax, [rip + idepth]  # rax = live indent entries
.Lded_loop:  # one DEDENT per level above the base
    cmp rax, 1  # base only?
    jbe .Leof_tok  # yes: array is complete
    push rax  # save the counter (emit_token clobbers rax)
    mov edi, 7  # DEDENT kind id
    xor esi, esi  # no text pointer
    xor edx, edx  # no text length
    call emit_token  # append the marker
    pop rax  # restore the counter
    dec rax  # one level flushed
    jmp .Lded_loop  # check the next level
.Leof_tok:  # the array always ends with EOF
    mov edi, 8  # EOF kind id
    xor esi, esi  # no text pointer
    xor edx, edx  # no text length
    call emit_token  # append the terminator
    jmp .Pparse  # tokens complete: parse the array, print the sexp
.Ldone:  # every token printed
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
.Lno_memory:  # mmap failed, the file overran the arena, or tokens did
    lea rsi, [rip + msg_oom]  # pointer to out-of-memory bytes
    mov rdx, msg_oom_end - msg_oom  # byte count
    call write_stderr  # tell the user, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lbyte_err:  # bad byte at rbx on line r14
    lea rsi, [rip + pre_bad_byte]  # "parser: bad byte (line "
    mov edx, pre_bad_byte_end - pre_bad_byte  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lstr_err:  # unterminated string on line r14
    lea rsi, [rip + pre_bad_string]  # "parser: bad string (line "
    mov edx, pre_bad_string_end - pre_bad_string  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lbad_dedent:  # dedent lands between levels on line r14
    lea rsi, [rip + pre_bad_dedent]  # "parser: bad dedent (line "
    mov edx, pre_bad_dedent_end - pre_bad_dedent  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Ltab_err:  # tab inside the indent on line r14
    lea rsi, [rip + pre_tab]  # "parser: tab indent (line "
    mov edx, pre_tab_end - pre_tab  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lunclosed_err:  # brackets still open at EOF (line r14)
    lea rsi, [rip + pre_unclosed]  # "parser: unclosed bracket (line "
    mov edx, pre_unclosed_end - pre_unclosed  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = line where the file ran out
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Lascii_err:  # non-ASCII byte on line r14
    lea rsi, [rip + pre_nonascii]  # "parser: non-ascii byte (line "
    mov edx, pre_nonascii_end - pre_nonascii  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Ldeep_err:  # indent nesting past 64 levels on line r14
    lea rsi, [rip + pre_deep]  # "parser: bad indent (line "
    mov edx, pre_deep_end - pre_deep  # prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    mov rax, r14  # rax = offending line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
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
emit_token:  # append one 32-byte token: rdi kind, rsi ptr, rdx len
    mov rax, [rip + arena_ptr]  # rax = free slot for the token
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lem_oom  # yes: out of memory, exit 1
    push rdi  # save the kind (restored below: args survive the call)
    push rsi  # save the text pointer (callers keep scanning with it)
    push rdx  # save the text length (restored below)
    mov [rax], rdi  # +0 kind id
    mov [rax + 8], r14  # +8 source line (caller keeps it in r14)
    mov [rax + 16], rdx  # +16 text length
    mov [rax + 24], rsi  # +24 text pointer (into the file image)
    mov [rip + arena_ptr], rcx  # bump past the new token
    inc qword ptr [rip + tok_count]  # one more token to replay
    pop rdx  # restore the text length
    pop rsi  # restore the text pointer
    pop rdi  # restore the kind id
    ret  # back to the scan (rax/rcx clobbered only)
.Lem_oom:  # token array overran the arena
    jmp .Lno_memory  # same message and exit as mmap failure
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
    ret  # back to the dumper (rax = 0 full, else short)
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
.section .rodata  # read-only message and marker bytes
msg_usage:  # printed when argv has no file
    .ascii "usage: parse.elf <file>\n"  # exact stderr bytes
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
pre_bad_byte:  # prefix for an illegal byte
    .ascii "parser: bad byte (line "  # exact prefix before the number
pre_bad_byte_end:  # marker for end of bad-byte prefix
pre_bad_string:  # prefix for an unterminated string
    .ascii "parser: bad string (line "  # exact prefix before the number
pre_bad_string_end:  # marker for end of bad-string prefix
pre_bad_dedent:  # prefix for a dedent between levels
    .ascii "parser: bad dedent (line "  # exact prefix before the number
pre_bad_dedent_end:  # marker for end of bad-dedent prefix
pre_tab:  # prefix for a tab inside the indent
    .ascii "parser: tab indent (line "  # exact prefix before the number
pre_tab_end:  # marker for end of tab-indent prefix
pre_unclosed:  # prefix for brackets open at EOF
    .ascii "parser: unclosed bracket (line "  # exact prefix before the number
pre_unclosed_end:  # marker for end of unclosed-bracket prefix
pre_nonascii:  # prefix for a byte at or above 0x80
    .ascii "parser: non-ascii byte (line "  # exact prefix before the number
pre_nonascii_end:  # marker for end of non-ascii prefix
pre_deep:  # prefix for indent nesting past 64 levels
    .ascii "parser: bad indent (line "  # exact prefix before the number
pre_deep_end:  # marker for end of bad-indent prefix
suf_line:  # suffix closing every line-numbered error
    .ascii ")\n"  # exact suffix after the number
suf_line_end:  # marker for end of line suffix
w_name:  # kind word for NAME tokens
    .ascii "NAME "  # trailing space separates the text
w_int:  # kind word for INT tokens
    .ascii "INT "  # trailing space separates the digits
w_str:  # kind word for STR tokens
    .ascii "STR "  # trailing space separates the content
w_op:  # kind word for OP tokens
    .ascii "OP "  # trailing space separates the punctuation
w_newline:  # whole line for NEWLINE tokens
    .ascii "NEWLINE\n"  # bare marker with its newline
w_indent:  # whole line for INDENT tokens
    .ascii "INDENT\n"  # bare marker with its newline
w_dedent:  # whole line for DEDENT tokens
    .ascii "DEDENT\n"  # bare marker with its newline
w_eof:  # whole line for the EOF terminator
    .ascii "EOF\n"  # bare marker with its newline
ch_nl:  # single newline byte ending WORD text lines
    .ascii "\n"  # one byte
.section .rodata.parser  # slice-3 keywords, spellings, and messages
msg_bad_token:  # prefix for a grammar mismatch
    .ascii "parser: bad token (line "  # exact prefix before the number
msg_bad_token_end:  # marker for end of bad-token prefix
msg_unsup:  # prefix for a recognized-but-refused shape
    .ascii "parser: unsupported (line "  # exact prefix before the number
msg_unsup_end:  # marker for end of unsupported prefix
lit_i64min:  # magnitude of INT64_MIN spelled whole under unary minus
    .ascii "9223372036854775808"  # nineteen digits, no terminator
lit_i64max:  # largest boxed integer, compared digit by digit
    .ascii "9223372036854775807"  # nineteen digits, no terminator
k_if:  # keyword spellings for the statement and atom dispatch
    .ascii "if"  # two bytes, no terminator
k_while:  # keyword spellings for the statement and atom dispatch
    .ascii "while"  # five bytes, no terminator
k_for:  # keyword spellings for the statement and atom dispatch
    .ascii "for"  # three bytes, no terminator
k_def:  # keyword spellings for the statement and atom dispatch
    .ascii "def"  # three bytes, no terminator
k_return:  # keyword spellings for the statement and atom dispatch
    .ascii "return"  # six bytes, no terminator
k_del:  # keyword spellings for the statement and atom dispatch
    .ascii "del"  # three bytes, no terminator
k_try:  # keyword spellings for the statement and atom dispatch
    .ascii "try"  # three bytes, no terminator
k_raise:  # keyword spellings for the statement and atom dispatch
    .ascii "raise"  # five bytes, no terminator
k_import:  # keyword spellings for the statement and atom dispatch
    .ascii "import"  # six bytes, no terminator
k_from:  # keyword spellings for the statement and atom dispatch
    .ascii "from"  # four bytes, no terminator
k_assert:  # keyword spellings for the statement and atom dispatch
    .ascii "assert"  # six bytes, no terminator
k_class:  # keyword spellings for the statement and atom dispatch
    .ascii "class"  # five bytes, no terminator
k_global:  # keyword spellings for the statement and atom dispatch
    .ascii "global"  # six bytes, no terminator
k_nonlocal:  # keyword spellings for the statement and atom dispatch
    .ascii "nonlocal"  # eight bytes, no terminator
k_pass:  # keyword spellings for the statement and atom dispatch
    .ascii "pass"  # four bytes, no terminator
k_with:  # keyword spellings for the statement and atom dispatch
    .ascii "with"  # four bytes, no terminator
k_lambda:  # keyword spellings for the statement and atom dispatch
    .ascii "lambda"  # six bytes, no terminator
k_or:  # keyword spellings for the statement and atom dispatch
    .ascii "or"  # two bytes, no terminator
k_and:  # keyword spellings for the statement and atom dispatch
    .ascii "and"  # three bytes, no terminator
k_not:  # keyword spellings for the statement and atom dispatch
    .ascii "not"  # three bytes, no terminator
k_is:  # keyword spellings for the statement and atom dispatch
    .ascii "is"  # two bytes, no terminator
k_in:  # keyword spellings for the statement and atom dispatch
    .ascii "in"  # two bytes, no terminator
k_else:  # keyword spellings for the statement and atom dispatch
    .ascii "else"  # four bytes, no terminator
k_elif:  # keyword spellings for the statement and atom dispatch
    .ascii "elif"  # four bytes, no terminator
k_except:  # keyword spellings for the statement and atom dispatch
    .ascii "except"  # six bytes, no terminator
k_True:  # keyword spellings for the statement and atom dispatch
    .ascii "True"  # four bytes, no terminator
k_False:  # keyword spellings for the statement and atom dispatch
    .ascii "False"  # five bytes, no terminator
k_None:  # keyword spellings for the statement and atom dispatch
    .ascii "None"  # four bytes, no terminator
k_async:  # keyword spellings for the statement and atom dispatch
    .ascii "async"  # five bytes, no terminator
k_await:  # keyword spellings for the statement and atom dispatch
    .ascii "await"  # five bytes, no terminator
k_yield:  # keyword spellings for the statement and atom dispatch
    .ascii "yield"  # five bytes, no terminator
k_finally:  # keyword spellings for the statement and atom dispatch
    .ascii "finally"  # seven bytes, no terminator
k_as:  # keyword spellings for the statement and atom dispatch
    .ascii "as"  # two bytes, no terminator
k_Exception:  # handler kinds the unwinder accepts
    .ascii "Exception"  # nine bytes, no terminator
k_TypeError:  # handler kinds the unwinder accepts
    .ascii "TypeError"  # nine bytes, no terminator
k_IndexError:  # handler kinds the unwinder accepts
    .ascii "IndexError"  # ten bytes, no terminator
k_KeyError:  # handler kinds the unwinder accepts
    .ascii "KeyError"  # eight bytes, no terminator
k_ValueError:  # handler kinds the unwinder accepts
    .ascii "ValueError"  # ten bytes, no terminator
k_RuntimeError:  # handler kinds the unwinder accepts
    .ascii "RuntimeError"  # twelve bytes, no terminator
k_ZeroDivisionError:  # handler kinds the unwinder accepts
    .ascii "ZeroDivisionError"  # seventeen bytes, no terminator
k_OverflowError:  # handler kinds the unwinder accepts
    .ascii "OverflowError"  # thirteen bytes, no terminator
k_MemoryError:  # handler kinds the unwinder accepts
    .ascii "MemoryError"  # eleven bytes, no terminator
k_RecursionError:  # handler kinds the unwinder accepts
    .ascii "RecursionError"  # fourteen bytes, no terminator
k_FileNotFoundError:  # handler kinds the unwinder accepts
    .ascii "FileNotFoundError"  # seventeen bytes, no terminator
k_NotImplementedError:  # handler kinds the unwinder accepts
    .ascii "NotImplementedError"  # nineteen bytes, no terminator
s_name:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(name "  # name head with the trailing space
s_num:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(num "  # num head with the trailing space
s_float:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(float "  # float head with the trailing space
s_str:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(str \""  # str head with the trailing quote
s_str_end:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "\")"  # quote plus closer
s_lit:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(lit \""  # lit head with the trailing quote
s_true:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(bool True)"  # whole True spelling
s_false:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(bool False)"  # whole False spelling
s_none:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(none)"  # whole None spelling
s_assign:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(assign"  # assign head
s_augassign:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(augassign"  # augassign head
s_expr:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(expr"  # expr head
s_doc:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(doc \""  # doc head with the trailing quote
s_if:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(if"  # if head
s_while:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(while"  # while head
s_for:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(for"  # for head
s_def:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(def "  # def head with the trailing space
s_class:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(class "  # class head with the trailing space
s_base:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(base"  # base head
s_bases:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(bases"  # multi-base head (two or more bases)
s_block:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(block"  # block head
s_return:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(return"  # return head
s_del:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(del"  # del head
s_try:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(try"  # try head
s_handler:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(handler"  # handler head
s_else:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(else"  # else head (the clean-path arm of a try)
s_pass:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(pass)"  # whole pass spelling (a bare pass statement, class bodies only)
s_raise:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(raise"  # raise head
s_import:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(import"  # import head
s_from:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(from"  # from-import head
s_as:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(as"  # alias head
s_binop:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(binop"  # binop head
s_unary:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(unary"  # unary head
s_boolop:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(boolop"  # boolop head
s_cmp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(cmp"  # cmp head
s_cmpchain:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(cmp-chain"  # chained-comparison head
s_call:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(call"  # call head
s_attr:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(attr"  # attr head
s_kw:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(kw"  # kw head
s_starxp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(star"  # star-arg head (bare "(star)" has no children)
s_dstar:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(dstar"  # double-star head
s_default:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(default"  # default-param head
s_vararg:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(vararg"  # vararg-param head
s_kwonly:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(kwonly"  # keyword-only head
s_kwdefault:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(kwdefault"  # defaulted keyword-only head
s_kwarg:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(kwarg"  # kwarg-param head
s_list:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(list"  # list head
s_tuple:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(tuple"  # tuple head
s_dict:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(dict"  # dict head
s_pair:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(pair"  # pair head
s_index:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(index"  # index head
s_slice:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(slice"  # slice head
s_listcomp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(listcomp"  # listcomp head
s_dictcomp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(dictcomp"  # dictcomp head
s_comp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(comp"  # comp head
s_fstr:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(fstr"  # fstr head
s_field:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "(field"  # field head
s_space:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz " "  # single separating space
s_close:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz ")"  # sexp closer
s_open:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "("  # params opener
s_plus:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "+"  # plus spelling
s_minus:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "-"  # minus spelling
s_star:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "*"  # star spelling
s_pow:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "**"  # power spelling
s_slash:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "/"  # slash spelling
s_floordiv:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "//"  # floor-divide spelling
s_pct:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "%"  # percent spelling
s_pipe:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "|"  # pipe spelling
s_caret:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "^"  # caret spelling
s_amp:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "&"  # ampersand spelling
s_shl:  # slice-shifts spelling for the << operator
    .asciz "<<"  # shift-left spelling
s_shr:  # slice-shifts spelling for the >> operator
    .asciz ">>"  # shift-right spelling
s_tilde:  # slice-shifts spelling for the ~ operator
    .asciz "~"  # invert spelling
s_not:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "not"  # not spelling
s_and:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "and"  # and spelling
s_or:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "or"  # or spelling
s_eq:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "=="  # equal spelling
s_ne:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "!="  # not-equal spelling
s_lt:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "<"  # less spelling
s_le:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "<="  # less-or-equal spelling
s_gt:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz ">"  # greater spelling
s_ge:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz ">="  # greater-or-equal spelling
s_is:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "is"  # is spelling
s_isnot:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "is-not"  # is-not spelling
s_in:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "in"  # in spelling
s_notin:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "not-in"  # not-in spelling
s_under:  # sexp heads and spellings, NUL-terminated for .Pemit_c
    .asciz "_"  # absent slice bound
.section .bss  # zeroed writable section for arena and scan state
.p2align 3  # align every following qword
esc_cell:  # two-byte scratch for escaped string bytes (writable: the
    .skip 2  # escape path stores backslash + byte here every time
esc_hex:  # four-byte scratch for \xNN escapes (same writable section)
    .skip 4  # hex path stores backslash, x, hi, lo here every time
arena_base:  # start address of the 64 MiB arena
    .skip 8  # reserve 8 bytes for the arena base
arena_ptr:  # current bump pointer of the arena
    .skip 8  # reserve 8 bytes for the arena cursor
arena_end:  # end limit of the arena
    .skip 8  # reserve 8 bytes for the arena end
file_end:  # exclusive end of the file image inside the arena
    .skip 8  # reserve 8 bytes for the image end
tok_base:  # start of the bump-allocated token array (32 bytes each)
    .skip 8  # reserve 8 bytes for the array start
tok_count:  # tokens emitted so far
    .skip 8  # reserve 8 bytes for the token count
idepth:  # live indent-stack entries (base 0 counts)
    .skip 8  # reserve 8 bytes for the indent depth
indent_stack:  # indent widths in spaces, base first (65 entries max)
    .skip 528  # reserve 66 qwords: base + 64 levels plus slack
numbuf:  # decimal scratch for line numbers in errors
    .skip 32  # reserve 32 bytes: 20 digits max for a u64
tok_end:  # exclusive end of the token array for error clamping
    .skip 8  # reserve 8 bytes for the array end
mini_base:  # start of the current f-string's mini-token array (32 bytes each)
    .skip 8  # reset by every .Pmini_tok run; the error path accepts it
mini_end:  # exclusive end of that mini-token array
    .skip 8  # reset by every .Pmini_tok run; stale after the scan moves on
err_ptr:  # refusal message prefix ("parser: <what> (line ")
    .skip 8  # reserve 8 bytes for the prefix pointer
err_len:  # byte count of the refusal prefix
    .skip 8  # reserve 8 bytes for the prefix length
func_depth:  # function-nesting depth (defs only at zero)
    .skip 8  # reserve 8 bytes for the depth
class_depth:  # class-nesting depth (classes only at zero)
    .skip 8  # reserve 8 bytes for the depth
comp_depth:  # comprehension-nesting depth (never above one)
    .skip 8  # reserve 8 bytes for the depth
comp_serial:  # comprehension builds so far (nested-in-element check)
    .skip 8  # reserve 8 bytes for the build counter
simple_only:  # nonzero while parsing a same-line simple statement
    .skip 8  # reserve 8 bytes for the flag
tmp_off:  # live entries on the temp pointer stack
    .skip 8  # reserve 8 bytes for the depth
tmp_stack:  # scratch node pointers, LIFO with marks
    .skip 8192  # reserve 1024 qwords for in-progress children
# ===== slice 3: recursive-descent parser plus canonical sexp printer =====
.text  # back to executable code (the .bss block above is data)
# Node layout (bump-allocated in the arena, 8-byte aligned):
# +0  tag  : u64 node kind (1 BLOCK .. 53 CMPCHAIN, see .Pprint dispatch)
# +8  info : u64 high 32 = aux (op id, or text length for leaves),
#            low 32 = source line of the leading token
# +16 nch  : u64 child count
# +24 ch[] : u64 child pointers (nch entries); leaves carry text
#            pointer/length as ch[0]/ch[1] instead. A zero child marks
#            an absent part (slice `_`, bare-except `*`). CLASS carries
#            two children (name, body), three with one base (name,
#            base, body), or four-plus with N bases (name, base...,
#            body: each base a NAME leaf or a nested ATTR). CMPCHAIN
#            carries nch operands as children plus its nch-1 op ids as
#            raw qwords right after the children (reserved by asking
#            .Palloc for 2*nch-1 slots, then narrowing nch back).
# Parser functions take the token cursor in rdi and the array end in
# r12 (threaded through every call, never reloaded), return the node
# in rax (0 = refused, rdx = offending token) and the new cursor in
# rdx. Refusals set err_ptr/err_len, then return 0 up the chain.
# Aux op ids: binop 1+ 2- 3* 4/ 5// 6% 7| 8^ 9& 10** 11<< 12>>;
# unary 1- 2not 3~; boolop 1and
# 2or; cmp 1< 2<= 3== 4!= 5> 6>= 7is 8is-not 9in 10not-in; cmpchain aux is
# the op count (children are the operands, op ids trail them); aug 1+= 2-= 3*= 4**= 5/= 6//= 7%= 8|= 9^= 10&= 11<<= 12>>=.
# from: aux is the leading-dot count (0 for absolute imports, 1 for
# "from .", 2 for "from .."); a missing module ("from . import m")
# spells an empty NAME leaf, so the module slot stays in place.
.Pparse:  # tokens complete: parse the array, print the sexp, exit
    mov rax, [rip + tok_base]  # rax = first token
    mov rdi, rax  # rdi = parse cursor starts at the array
    mov rax, [rip + tok_count]  # rax = token count
    imul rax, rax, 32  # rax = array byte size (32 bytes each)
    add rax, [rip + tok_base]  # rax = exclusive array end
    mov [rip + tok_end], rax  # remember the end for clamping errors
    mov r12, rax  # r12 threads the end through every parse call
    call .Pprogram  # rax = BLOCK node (0 = refused), rdx = cursor
    test rax, rax  # parse failed?
    jz .Pparse_err  # yes: spell err_ptr plus the line, exit 1
    mov rbx, rax  # rbx keeps the BLOCK node across print calls
    mov r13, [rbx + 16]  # r13 = statement count
    xor r14d, r14d  # r14 = statement index
.Pparse_loop:  # print one sexp line per top-level statement
    cmp r14, r13  # index past the block?
    jae .Ldone  # yes: exit 0 through the shared success path
    mov rax, [rbx + 24 + r14*8]  # rax = child statement node
    mov rdi, rax  # rdi = node to print
    call .Pprint  # print the inline sexp (preserves rbx/r12-r15)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_nl]  # one newline byte
    mov edx, 1  # one byte
    call write_all  # end the sexp line
    test eax, eax  # full line landed?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    inc r14  # next statement
    jmp .Pparse_loop  # print it
.Pparse_err:  # rax = 0, rdx = offending token: spell it, exit 1
    mov rax, [rip + tok_end]  # rax = exclusive array end
    cmp rdx, rax  # cursor past the array (EOF overrun)?
    jae .Pparse_mini  # maybe: check the mini-token range before blaming EOF
    jmp .Perr_have  # inside the main array: the token holds the line
.Pparse_mini:  # past the main array: maybe inside the current f-string scan
    mov rax, [rip + mini_base]  # rax = mini array start (0 if none yet)
    test rax, rax  # any f-string scanned?
    jz .Pparse_eof  # no: genuine overrun, blame the EOF token
    cmp rdx, rax  # cursor before the mini array?
    jb .Pparse_eof  # yes: not a mini token, blame EOF
    mov rax, [rip + mini_end]  # rax = exclusive mini end
    cmp rdx, rax  # cursor past the mini array?
    jae .Pparse_eof  # yes: not a mini token, blame EOF
    jmp .Perr_have  # inside the mini array: the token holds the line
.Pparse_eof:  # genuine overrun: blame the EOF token
    mov rax, [rip + tok_end]  # rax = exclusive array end
    lea rdx, [rax - 32]  # rdx = EOF token instead
    jmp .Perr_have  # spell it, exit 1
.Perr_have:  # rdx = token carrying the line number
    push rdx  # save the token (write_u64 clobbers rdx)
    mov rsi, [rip + err_ptr]  # rsi = "parser: <what> (line " bytes
    mov rdx, [rip + err_len]  # rdx = prefix byte count
    call write_stderr  # spell the prefix, errors ignored here
    pop rax  # rax = token again
    mov eax, [rax + 8]  # eax = low 32: the source line number
    call write_u64  # spell the decimal line number
    lea rsi, [rip + suf_line]  # ")": plus newline
    mov edx, suf_line_end - suf_line  # suffix byte count
    call write_stderr  # spell the suffix, errors ignored here
    jmp .Ldie_one  # exit 1 below
.Pfail_bad:  # refuse with "bad token": rdx = offending token
    lea rax, [rip + msg_bad_token]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_bad_token_end - msg_bad_token  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    xor eax, eax  # rax = 0 means refused
    ret  # back to the caller chain (rdx untouched)
.Pfail_unsup:  # refuse with "unsupported": rdx = offending token
    lea rax, [rip + msg_unsup]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_unsup_end - msg_unsup  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    xor eax, eax  # rax = 0 means refused
    ret  # back to the caller chain (rdx untouched)
.Ptok_is:  # rax = 1 when token text equals (rsi, rdx): leaf, no calls
    cmp rdx, [rdi + 16]  # length matches?
    jne .Pti_no  # no: different text
    mov r8, [rdi + 24]  # r8 = text pointer
    test rdx, rdx  # empty text?
    jz .Pti_yes  # equal by length alone
.Pti_loop:  # compare one byte per pass
    mov al, [r8]  # al = token byte
    cmp al, [rsi]  # same as the reference byte?
    jne .Pti_no  # no: different text
    inc r8  # past the token byte
    inc rsi  # past the reference byte
    dec rdx  # one fewer to check
    jnz .Pti_loop  # check the next byte
.Pti_yes:  # every byte matched
    mov eax, 1  # rax = 1 means equal
    ret  # back to the comparer
.Pti_no:  # length or byte mismatch
    xor eax, eax  # rax = 0 means different
    ret  # back to the comparer
.Palloc:  # bump-allocate one node: rdi tag, rsi line, rdx aux, rcx n
    lea rax, [rcx*8 + 24]  # rax = header plus children
    mov r8, [rip + arena_ptr]  # r8 = free node address
    lea r9, [r8 + rax]  # r9 = cursor past the node
    cmp r9, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], r9  # bump past the new node
    mov [r8], rdi  # +0 tag id
    shl rdx, 32  # aux moves to the high half
    or rdx, rsi  # low half keeps the source line
    mov [r8 + 8], rdx  # +8 info word
    mov [r8 + 16], rcx  # +16 child count
    mov rax, r8  # rax = the node
    ret  # back to the builder (r8/r9 clobbered only)
.Ptmp_mark:  # rax = current temp-stack depth: leaf, no calls
    mov rax, [rip + tmp_off]  # rax = entries pushed so far
    ret  # back to the collector
.Ptmp_push:  # push rdi on the temp stack: leaf, no calls
    mov rax, [rip + tmp_off]  # rax = free slot index
    cmp rax, 1024  # room for one more pointer?
    jae .Lno_memory  # no: spell out-of-memory, exit 1
    lea rcx, [rip + tmp_stack]  # rcx = stack base
    mov [rcx + rax*8], rdi  # stack[off] = node
    inc rax  # one more live entry
    mov [rip + tmp_off], rax  # remember the depth
    ret  # back to the collector
.Ptmp_reset:  # drop the temp stack back to rdi: leaf, no calls
    mov [rip + tmp_off], rdi  # forget everything above the mark
    ret  # back to the collector
.Ptmp_get:  # rax = entry (mark rdi + index rsi): leaf, no calls
    add rsi, rdi  # rsi = absolute entry index
    lea rax, [rip + tmp_stack]  # rax = stack base
    mov rax, [rax + rsi*8]  # rax = the stored node
    ret  # back to the collector
.Pprogram:  # parse stmts to EOF, return the BLOCK node
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the token cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the statement count
    push r15  # r15 keeps the BLOCK node
    mov rbx, rdi  # rbx = cursor starts at the first token
    call .Ptmp_mark  # rax = temp depth (empty here, but be tidy)
    mov r13, rax  # r13 = mark for the statement pointers
.Pprog_loop:  # top of the statement loop
    cmp qword ptr [rbx], 8  # EOF kind?
    je .Pprog_done  # yes: build the BLOCK node
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Pprog_stmt  # no: parse a statement
    add rbx, 32  # yes: skip the defensive newline
    jmp .Pprog_loop  # check the next token
.Pprog_stmt:  # one statement at rbx
    mov rdi, rbx  # rdi = cursor for the statement
    call .Pstmt  # rax = node (0 = refused), rdx = new cursor
    test rax, rax  # refused?
    jz .Pprog_fail  # yes: unwind with 0
    cmp rax, -1  # bare annotation (no sexp node)?
    je .Pprog_skip  # yes: advance the cursor, push nothing
    mov rbx, rdx  # rbx = cursor past the statement
    mov rdi, rax  # rdi = node to collect
    call .Ptmp_push  # stash it above the mark
    jmp .Pprog_loop  # parse the next statement
.Pprog_skip:  # a bare `x: T`: the cursor already advanced past NEWLINE
    mov rbx, rdx  # rbx = cursor past the statement
    jmp .Pprog_loop  # parse the next statement (push nothing)
.Pprog_done:  # every statement collected: wrap them in BLOCK
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = statement count
    mov r14, rax  # r14 = count for the fill loop
    mov rdi, 1  # tag BLOCK
    mov rsi, 1  # line 1 for the empty-file block
    xor edx, edx  # aux 0: no op, no text
    mov rcx, rax  # rcx = child count
    call .Palloc  # rax = BLOCK node
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (low half only: count is small)
.Pprog_fill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pprog_out  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = statement node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = node
    inc r14  # next slot
    jmp .Pprog_fill  # fill it
.Pprog_out:  # block complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = BLOCK node
    mov rdx, rbx  # rdx = cursor (sits on EOF)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to .Pparse with the program
.Pprog_fail:  # a statement refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to .Pparse with 0 (rdx untouched)
.Pstmt:  # parse one statement at rdi: no frame, tail-calls below
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pstmt_notname  # no: punctuation or literal start
    lea rsi, [rip + k_if]  # compare against "if"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 when the statement opens an if
    test eax, eax  # "if"?
    jnz .Pif  # yes: parse the branch
    lea rsi, [rip + k_while]  # compare against "while"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for a loop
    test eax, eax  # "while"?
    jnz .Pwhile  # yes: parse the loop
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for an iteration
    test eax, eax  # "for"?
    jnz .Pfor  # yes: parse the loop
    lea rsi, [rip + k_def]  # compare against "def"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for a definition
    test eax, eax  # "def"?
    jnz .Pdef  # yes: parse the definition
    lea rsi, [rip + k_return]  # compare against "return"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for a return
    test eax, eax  # "return"?
    jnz .Preturn  # yes: parse it (depth-checked inside)
    lea rsi, [rip + k_del]  # compare against "del"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for a deletion
    test eax, eax  # "del"?
    jnz .Pdel  # yes: parse the subscript deletion
    lea rsi, [rip + k_try]  # compare against "try"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for a guarded block
    test eax, eax  # "try"?
    jnz .Ptry  # yes: parse the handlers
    lea rsi, [rip + k_raise]  # compare against "raise"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for an explicit raise
    test eax, eax  # "raise"?
    jnz .Praise  # yes: parse the kind
    lea rsi, [rip + k_import]  # compare against "import"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for an import
    test eax, eax  # "import"?
    jnz .Pimport  # yes: parse the module list
    lea rsi, [rip + k_from]  # compare against "from"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for a from-import
    test eax, eax  # "from"?
    jnz .Pfrom  # yes: parse the from-import
    lea rsi, [rip + k_assert]  # compare against "assert"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for an assertion
    test eax, eax  # "assert"?
    jnz .Pstmt_unsup  # yes: recognized but refused
    lea rsi, [rip + k_class]  # compare against "class"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for a class
    test eax, eax  # "class"?
    jnz .Pclass  # yes: parse the class definition
    lea rsi, [rip + k_global]  # compare against "global"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for a global
    test eax, eax  # "global"?
    jnz .Pstmt_unsup  # yes: recognized but refused
    lea rsi, [rip + k_nonlocal]  # compare against "nonlocal"
    mov edx, 8  # eight bytes
    call .Ptok_is  # rax = 1 for a nonlocal
    test eax, eax  # "nonlocal"?
    jnz .Pstmt_unsup  # yes: recognized but refused
    lea rsi, [rip + k_pass]  # compare against "pass"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for a pass
    test eax, eax  # "pass"?
    jnz .Ppass  # yes: parse the pass statement
    lea rsi, [rip + k_with]  # compare against "with"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for a with
    test eax, eax  # "with"?
    jnz .Pstmt_unsup  # yes: recognized but refused
    lea rsi, [rip + k_lambda]  # compare against "lambda"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for a lambda
    test eax, eax  # "lambda"?
    jnz .Pstmt_unsup  # yes: recognized but refused
    jmp .Passign_expr  # anything else: assign, augassign, or call
.Pstmt_notname:  # first token is not a NAME: check markers, then expr
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Passign_expr  # no: a literal or bracket opens an expression
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Passign_expr  # no: a two-byte op starts an expression attempt
    mov rax, [rdi + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x40  # "@" decorator marker?
    je .Pstmt_unsup  # yes: recognized but refused
    jmp .Passign_expr  # the rest falls into expression parsing
.Pstmt_unsup:  # a refused keyword opens the statement: rdi = token
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_unsup  # refuse with "unsupported"
.Passign_expr:  # assign, augassign, a bare call, or a docstring at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the left-hand node
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the cursor
    push r15  # r15 keeps the value node
    call .Pexpr_tuple  # rax = target or call, rdx = cursor past it
    test rax, rax  # expression refused?
    jz .Pae_fail  # yes: unwind with 0
    mov rbx, rax  # rbx = left-hand node
    mov r14, rdx  # r14 = cursor after the left side
    cmp qword ptr [r14], 4  # OP kind next?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pae_augmaybe  # no: maybe an augassign pair
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" assign?
    je .Pae_assign  # yes: validate the target, parse the value
    cmp byte ptr [rax], 0x3a  # ":" annotation?
    je .Pae_annot  # yes: AnnAssign (or a bare no-op)
    cmp byte ptr [rax], 0x2a  # "*" star (maybe "**=" power-assign)?
    je .Pae_starpow  # yes: check the "**=" adjacency below
    cmp byte ptr [rax], 0x2f  # "/" slash (maybe "/=" divide-assign)?
    je .Pae_augdiv  # yes: check for an adjacent "="
    cmp byte ptr [rax], 0x25  # "%" percent (maybe "%=" modulo-assign)?
    je .Pae_augmod  # yes: check for an adjacent "="
    cmp byte ptr [rax], 0x26  # "&" ampersand (maybe "&=" and-assign)?
    je .Pae_augand  # yes: check for an adjacent "="
    cmp byte ptr [rax], 0x7c  # "|" pipe (maybe "|=" or-assign)?
    je .Pae_augor  # yes: check for an adjacent "="
    cmp byte ptr [rax], 0x5e  # "^" caret (maybe "^=" xor-assign)?
    je .Pae_augxor  # yes: check for an adjacent "="
    cmp byte ptr [rax], 0x3c  # "<" less (maybe "<<=" shift-assign)?
    je .Pae_augshl1  # yes: check for an adjacent "<="
    cmp byte ptr [rax], 0x3e  # ">" greater (maybe ">>=" shift-assign)?
    je .Pae_augshr1  # yes: check for an adjacent ">="
    jmp .Pae_exprstmt  # no: only a bare call or string can follow
.Pae_starpow:  # "*" at r14: the power-assign check
    cmp qword ptr [r14 + 32], 4  # next token an OP too?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    cmp qword ptr [r14 + 32 + 16], 2  # next a two-byte operator ("*=")?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 32 + 24]  # rax = next operator text pointer
    cmp word ptr [rax], 0x3d2a  # "*=" times-assign (bytes 0x2a 0x3d)?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 24]  # rax = star text pointer
    inc rax  # rax = where "*=" must start (adjacency: "x * *= 2" is not "**=")
    cmp qword ptr [r14 + 32 + 24], rax  # adjacent?
    je .Pae_augpow  # yes: power-assign
    jmp .Pae_exprstmt  # no: only a bare call or string can follow
.Pae_augmaybe:  # two-byte operator after the left side: augassign?
    cmp qword ptr [r14 + 16], 2  # two bytes?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov ax, [rax]  # ax = both bytes, first byte low
    cmp ax, 0x3d2b  # "+=" plus-assign?
    je .Pae_augplus  # yes: augmented add
    cmp ax, 0x3d2d  # "-=" minus-assign?
    je .Pae_augminus  # yes: augmented subtract
    cmp ax, 0x3d2a  # "*=" times-assign?
    je .Pae_augtimes  # yes: augmented multiply
    cmp ax, 0x2f2f  # "//" floor-divide (maybe "//=" floor-assign)?
    je .Pae_augfloordiv  # yes: check for an adjacent "="
    jmp .Pae_exprstmt  # anything else: only a bare call or string can follow
.Pae_assign:  # plain "=" at r14: rbx must be a valid target
    cmp qword ptr [rbx], 14  # NAME tag?
    je .Pae_chain  # yes: a plain name target (chain or single)
    cmp qword ptr [rbx], 31  # INDEX tag?
    je .Pae_chain  # yes: a subscript target (single only: links refuse it)
    cmp qword ptr [rbx], 32  # SLICE tag?
    je .Pae_chain  # yes: a slice-store target (single only, like subscript)
    cmp qword ptr [rbx], 25  # ATTR tag?
    je .Pae_chain  # yes: an instance-attribute target (single only)
    cmp qword ptr [rbx], 28  # TUPLE tag?
    jne .Pae_unsup  # no: calls, literals cannot be assigned
    cmp qword ptr [rbx + 16], 0  # empty tuple target?
    je .Pae_bad  # yes: () cannot be assigned, like CPython
    xor r15d, r15d  # r15d = element index for the name check
.Pae_tupcheck:  # every tuple element must be a NAME leaf
    cmp r15, [rbx + 16]  # index past the elements?
    jae .Pae_chain  # no: every element is a name
    mov rax, [rbx + 24 + r15*8]  # rax = element node
    cmp qword ptr [rax], 14  # NAME tag?
    jne .Pae_unsup  # no: only flat names unpack
    inc r15  # next element
    jmp .Pae_tupcheck  # check it
.Pae_chain:  # rbx = first target, r14 at "=": one value or an "=" chain
    call .Ptmp_mark  # rax = temp depth for the parked targets
    mov r13, rax  # r13 = mark (r13 is free in this function)
    mov rdi, rbx  # rdi = first target
    call .Ptmp_push  # stash it (leaf: the rdx cursor survives)
    lea rdi, [r14 + 32]  # rdi = cursor past "="
.Pae_chain_value:  # rdi = cursor for the next value
    call .Pexpr_tuple  # rax = value (tuples allowed), rdx = cursor
    test rax, rax  # value refused?
    jz .Pae_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 keeps the value node
    mov r14, rdx  # r14 = cursor after the value
    cmp qword ptr [r14], 5  # NEWLINE kind?
    je .Pae_chain_build  # yes: every target parked, build the node
    cmp qword ptr [r14], 4  # OP kind?
    jne .Pae_bad  # no: trailing junk after the statement
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pae_bad  # no: trailing junk after the statement
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" assign?
    jne .Pae_bad  # no: trailing junk after the statement
    cmp qword ptr [rbx], 14  # first target a plain name?
    jne .Pae_unsup  # no: only names chain (subscript/attr/tuple stay single)
    cmp qword ptr [r15], 14  # latest value a plain name (the next target)?
    jne .Pae_unsup  # no: only names chain
    mov r10, [r15 + 24]  # r10 = new target text pointer
    mov r11, [r15 + 32]  # r11 = new target text length
    xor r8d, r8d  # r8 = parked index for the repeat scan
.Pae_chain_cmp:  # one parked target per pass
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = parked count
    cmp r8, rax  # index past the parked targets?
    jae .Pae_chain_push  # no: the text is fresh, park it
    mov rdi, r13  # rdi = mark
    mov rsi, r8  # rsi = index
    call .Ptmp_get  # rax = parked target (leaf: regs survive)
    cmp r11, [rax + 32]  # lengths match?
    jne .Pae_chain_next  # no: a different name
    mov rsi, [rax + 24]  # rsi = parked text pointer
    mov rdx, r10  # rdx = new target text pointer
    mov rcx, r11  # rcx = byte count
.Pae_chain_bytes:  # one byte per pass
    test rcx, rcx  # bytes left?
    jz .Pae_unsup  # no: every byte matched, a repeated target
    mov al, [rsi]  # al = parked byte
    cmp al, [rdx]  # same as the new byte?
    jne .Pae_chain_next  # no: a different name
    inc rsi  # past the parked byte
    inc rdx  # past the new byte
    dec rcx  # one fewer to check
    jmp .Pae_chain_bytes  # check the next byte
.Pae_chain_next:  # a different name: keep scanning
    inc r8  # next parked target
    jmp .Pae_chain_cmp  # check it
.Pae_chain_push:  # the text is fresh: park the new target, parse on
    mov rdi, r15  # rdi = new target
    call .Ptmp_push  # stash it above the mark
    lea rdi, [r14 + 32]  # rdi = cursor past "="
    jmp .Pae_chain_value  # parse the next value
.Pae_chain_build:  # r15 = shared value, r14 at NEWLINE, targets above r13
    push r14  # save the NEWLINE cursor (r14 becomes the fill index)
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first target (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-target line (low half of info)
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = target count
    mov rcx, rax  # rcx = target count
    inc rcx  # rcx = targets plus the shared value
    mov rdi, 2  # rdi = tag ASSIGN
    xor edx, edx  # rdx = aux 0
    call .Palloc  # rax = ASSIGN node (clobbers rdi/rsi/rdx/rcx only)
    mov rbx, rax  # rbx = node (the first target lives on in the temp stack)
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = target count again
    mov [rbx + 24 + rax*8], r15  # child[k] = the shared value
    xor r14d, r14d  # r14 = fill index
.Pae_chain_fill:  # copy one target per pass
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = target count (still parked)
    cmp r14, rax  # index past the targets?
    jae .Pae_chain_done  # no: every target stored
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = target node (leaf: regs survive)
    mov [rbx + 24 + r14*8], rax  # child[index] = target
    inc r14  # next slot
    jmp .Pae_chain_fill  # fill it
.Pae_chain_done:  # every child stored
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, rbx  # rax = ASSIGN node
    pop r14  # r14 = NEWLINE cursor (drop the index)
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the program loop with the ASSIGN node
.Pae_target_ok:  # rbx is a valid target: parse the value
    lea rdi, [r14 + 32]  # rdi = cursor past "="
    call .Pexpr_tuple  # rax = value (tuples allowed), rdx = cursor
    test rax, rax  # value refused?
    jz .Pae_fail  # yes: unwind with 0
    mov r15, rax  # r15 keeps the value node
    mov r14, rdx  # r14 = cursor after the value
    cmp qword ptr [r14], 5  # NEWLINE kind?
    jne .Pae_bad  # no: trailing junk after the statement
    mov eax, [rbx + 8]  # eax = target line (low half of info)
    mov rsi, rax  # rsi = line for the ASSIGN node
    mov rdi, 2  # rdi = tag ASSIGN
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = ASSIGN node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], rbx  # child 0 = target
    mov [rax + 32], r15  # child 1 = value
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the program loop with the ASSIGN node
.Pae_annot:  # ":" at r14: rbx must be a plain NAME, then a type, then "=" or NEWLINE
    cmp qword ptr [rbx], 14  # NAME tag?
    jne .Pae_unsup  # no: annotated tuple/subscript targets stay refused
    lea rdi, [r14 + 32]  # rdi = cursor past ":"
    call .Pexpr  # rax = type node (discarded), rdx = cursor past it
    test rax, rax  # type refused?
    jz .Pae_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rdx  # r14 = cursor after the type
    cmp qword ptr [r14], 5  # NEWLINE kind?
    je .Pae_annot_bare  # yes: bare `x: T`, a no-op with no sexp node
    cmp qword ptr [r14], 4  # OP kind?
    jne .Pae_bad  # no: junk after the annotation
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pae_bad  # no: junk after the annotation
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" assign?
    jne .Pae_bad  # no: junk after the annotation (augmented forms refused)
    jmp .Pae_target_ok  # valued `x: T = v`: same as plain assignment
.Pae_annot_bare:  # bare `x: T` at r14 (NEWLINE): binds nothing, spells no line
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    mov rax, -1  # skip sentinel: collectors advance without pushing
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back with the sentinel (rdx = cursor past NEWLINE)
.Pae_augplus:  # "+=" at r14
    mov r15d, 1  # r15d = aux id for +=
    jmp .Pae_aug  # share the augassign path
.Pae_augminus:  # "-=" at r14
    mov r15d, 2  # r15d = aux id for -=
    jmp .Pae_aug  # share the augassign path
.Pae_augtimes:  # "*=" at r14
    mov r15d, 3  # r15d = aux id for *=
    jmp .Pae_aug  # share the augassign path
.Pae_augpow:  # "**=" at r14: the operator spans two tokens ("*" then "*=")
    mov r15d, 4  # r15d = aux id for **=
    lea r14, [r14 + 32]  # step past the first star (.Pae_aug skips one more)
    jmp .Pae_aug  # share the augassign path
.Pae_augdiv:  # "/" at r14: maybe "/="
    mov r15d, 5  # r15d = aux id for /=
    jmp .Pae_augeq  # check for an adjacent "="
.Pae_augmod:  # "%" at r14: maybe "%="
    mov r15d, 7  # r15d = aux id for %=
    jmp .Pae_augeq  # check for an adjacent "="
.Pae_augand:  # "&" at r14: maybe "&="
    mov r15d, 10  # r15d = aux id for &=
    jmp .Pae_augeq  # check for an adjacent "="
.Pae_augor:  # "|" at r14: maybe "|="
    mov r15d, 8  # r15d = aux id for |=
    jmp .Pae_augeq  # check for an adjacent "="
.Pae_augxor:  # "^" at r14: maybe "^="
    mov r15d, 9  # r15d = aux id for ^=
    jmp .Pae_augeq  # check for an adjacent "="
.Pae_augeq:  # r15d holds the aux id: the next token must be an adjacent "="
    cmp qword ptr [r14 + 32], 4  # next token an OP too?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    cmp qword ptr [r14 + 32 + 16], 1  # next single-byte ("=")?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 24]  # rax = first operator text pointer
    inc rax  # rax = where "=" must start (adjacency: "x / = 2" is not "/=")
    cmp qword ptr [r14 + 32 + 24], rax  # adjacent?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    lea r14, [r14 + 32]  # step past the first op (.Pae_aug skips one more)
    jmp .Pae_aug  # share the augassign path
.Pae_augfloordiv:  # "//" at r14: maybe "//="
    mov r15d, 6  # r15d = aux id for //=
    cmp qword ptr [r14 + 32], 4  # next token an OP too?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    cmp qword ptr [r14 + 32 + 16], 1  # next single-byte ("=")?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rax, [r14 + 24]  # rax = floor-divide text pointer
    add rax, 2  # rax = where "=" must start (adjacency: "x // = 2" is not "//=")
    cmp qword ptr [r14 + 32 + 24], rax  # adjacent?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    lea r14, [r14 + 32]  # step past "//" (.Pae_aug skips the "=")
    jmp .Pae_aug  # r14 now at "="; share the augassign path
.Pae_augshl1:  # "<" at r14: maybe "<<="
    mov r15d, 11  # r15d = aux id for <<=
    mov eax, 0x3d3c  # eax = "<=" tail bytes (the tokenizer fuses "<" + "=")
    jmp .Pae_augshift  # check for the adjacent tail
.Pae_augshr1:  # ">" at r14: maybe ">>="
    mov r15d, 12  # r15d = aux id for >>=
    mov eax, 0x3d3e  # eax = ">=" tail bytes (the tokenizer fuses ">" + "=")
    jmp .Pae_augshift  # check for the adjacent tail
.Pae_augshift:  # r15d holds the aux id, eax the fused tail bytes
    cmp qword ptr [r14 + 32], 4  # next token an OP too?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    cmp qword ptr [r14 + 32 + 16], 2  # next the two-byte tail ("<=" / ">=")?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rcx, [r14 + 32 + 24]  # rcx = tail text pointer
    cmp word ptr [rcx], ax  # tail spells "<=" / ">=" (first byte low)?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    mov rdx, [r14 + 24]  # rdx = first operator text pointer
    inc rdx  # rdx = where the tail must start (adjacency: "x < <= 2" is not "<<=")
    cmp rcx, rdx  # adjacent?
    jne .Pae_exprstmt  # no: only a bare call or string can follow
    lea r14, [r14 + 32]  # step past "<" / ">" (.Pae_aug skips the tail)
    jmp .Pae_aug  # share the augassign path
.Pae_aug:  # r15d holds the aux id, r14 the operator, rbx the target
    cmp qword ptr [rbx], 14  # NAME tag?
    jne .Pae_unsup  # no: only names augment
    mov r13d, r15d  # r13d = aux id (r13 is free in this function)
    lea rdi, [r14 + 32]  # rdi = cursor past the operator
    call .Pexpr_tuple  # rax = value, rdx = cursor
    test rax, rax  # value refused?
    jz .Pae_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 keeps the value node
    mov r14, rdx  # r14 = cursor after the value
    cmp qword ptr [r14], 5  # NEWLINE kind?
    jne .Pae_bad  # no: trailing junk after the statement
    mov eax, [rbx + 8]  # eax = target line (low half of info)
    mov rsi, rax  # rsi = line for the AUG node
    mov rdi, 3  # rdi = tag AUG
    mov edx, r13d  # rdx = aux id for the twelve aug ops
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = AUG node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], rbx  # child 0 = target name
    mov [rax + 32], r15  # child 1 = value
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the program loop with the AUG node
.Pae_exprstmt:  # no "=": rbx must be a bare call or a bare string
    cmp qword ptr [rbx], 24  # CALL tag?
    je .Pae_callstmt  # yes: a bare call statement
    cmp qword ptr [rbx], 17  # STR tag?
    jne .Pae_unsup  # no: other bare values are not statements
    cmp qword ptr [r14], 5  # NEWLINE kind?
    jne .Pae_bad  # no: trailing junk after the statement
    mov eax, [rbx + 8]  # eax = string line (low half of info)
    mov rsi, rax  # rsi = line for the DOC node
    mov rdi, 39  # rdi = tag DOC
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = DOC node (clobbers rdi/rsi/rdx/rcx only)
    mov rcx, [rbx + 24]  # rcx = content pointer
    mov [rax + 24], rcx  # child 0 = content pointer
    mov rcx, [rbx + 32]  # rcx = content length
    mov [rax + 32], rcx  # child 1 = content length
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the program loop with the DOC node
.Pae_callstmt:  # rbx is a bare CALL node, r14 the cursor after it
    cmp qword ptr [r14], 5  # NEWLINE kind?
    jne .Pae_bad  # no: trailing junk after the statement
    mov eax, [rbx + 8]  # eax = call line (low half of info)
    mov rsi, rax  # rsi = line for the EXPRST node
    mov rdi, 4  # rdi = tag EXPRST
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = EXPRST node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], rbx  # child 0 = the call
    lea rdx, [r14 + 32]  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the program loop with the EXPRST node
.Pae_bad:  # grammar mismatch at r14
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pae_unsup:  # recognized-but-refused shape at r14
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pae_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pexpr_tuple:  # parse an expression, folding trailing commas to TUPLE
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the first element node
    push r15  # r15 keeps the TUPLE node
    call .Pexpr  # rax = first expression, rdx = cursor past it
    test rax, rax  # expression refused?
    jz .Pet_fail  # yes: unwind with 0
    mov r14, rax  # r14 = first element node
    mov rbx, rdx  # rbx = cursor after the first expression
    cmp qword ptr [rbx], 4  # OP kind next?
    jne .Pet_single  # no: a lone expression, no tuple
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pet_single  # no: a lone expression, no tuple
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pet_single  # no: a lone expression, no tuple
    call .Ptmp_mark  # rax = temp depth for the elements
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = first element
    call .Ptmp_push  # stash it above the mark
    add rbx, 32  # rbx = cursor past the comma
.Pet_loop:  # one more tuple element at rbx
    mov rdi, rbx  # rdi = cursor for the element
    call .Pexpr  # rax = element, rdx = cursor past it
    test rax, rax  # element refused?
    jz .Pet_fail  # yes: unwind with 0
    mov rdi, rax  # rdi = element node
    call .Ptmp_push  # stash it above the mark
    mov rbx, rdx  # rbx = cursor after the element
    cmp qword ptr [rbx], 4  # OP kind next?
    jne .Pet_build  # no: the tuple ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pet_build  # no: the tuple ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pet_build  # no: the tuple ends here
    add rbx, 32  # rbx = cursor past the comma
    jmp .Pet_loop  # parse the next element
.Pet_build:  # elements collected: wrap them in TUPLE
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = element count
    mov r14, rax  # r14 = count for the fill loop
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first element node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-element line (low half of info)
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = element count
    call .Palloc  # rax = TUPLE node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pet_fill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pet_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = element node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = element
    inc r14  # next slot
    jmp .Pet_fill  # fill it
.Pet_filled:  # tuple complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = TUPLE node
    mov rdx, rbx  # rdx = cursor after the last element
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the tuple
.Pet_single:  # a lone expression: r14 holds it, rbx the cursor
    mov rax, r14  # rax = the expression node
    mov rdx, rbx  # rdx = cursor (unchanged by the comma check)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the expression
.Pet_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Por:  # parse `and`-operands joined by "or" at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the fill index
    push r15  # r15 keeps the BOOLOP node
    mov rbx, rdi  # rbx = cursor starts at the first operand
    call .Ptmp_mark  # rax = temp depth for the operands
    mov r13, rax  # r13 = mark
.Por_loop:  # one more operand at rbx
    mov rdi, rbx  # rdi = cursor for the operand
    call .Pand  # rax = operand, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Por_fail  # yes: unwind with 0
    mov rdi, rax  # rdi = operand node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the operand
    cmp qword ptr [rbx], 1  # NAME kind next?
    jne .Por_build  # no: the chain ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_or]  # compare against "or"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for an "or" separator
    test eax, eax  # "or"?
    jz .Por_build  # no: the chain ends here
    add rbx, 32  # rbx = cursor past "or"
    jmp .Por_loop  # parse the next operand
.Por_build:  # operands collected: one returns as-is, more wrap in BOOLOP
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = operand count
    cmp rax, 1  # a single operand?
    je .Por_single  # yes: no BOOLOP node needed
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first operand node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-operand line (low half of info)
    mov rdi, 22  # rdi = tag BOOLOP
    mov edx, 2  # rdx = aux 2 for "or"
    mov rcx, r14  # rcx = operand count
    call .Palloc  # rax = BOOLOP node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Por_fill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Por_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = operand node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = operand
    inc r14  # next slot
    jmp .Por_fill  # fill it
.Por_filled:  # chain complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = BOOLOP node
    mov rdx, rbx  # rdx = cursor after the last operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the chain
.Por_single:  # a lone operand: return it without a BOOLOP wrapper
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = the operand (leaf: rbx/r13 survive)
    mov r14, rax  # r14 = the operand (r14 is free on this path)
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointer
    mov rax, r14  # rax = the operand again
    mov rdx, rbx  # rdx = cursor after the operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the operand
.Por_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pand:  # parse `not`-operands joined by "and" at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the fill index
    push r15  # r15 keeps the BOOLOP node
    mov rbx, rdi  # rbx = cursor starts at the first operand
    call .Ptmp_mark  # rax = temp depth for the operands
    mov r13, rax  # r13 = mark
.Pand_loop:  # one more operand at rbx
    mov rdi, rbx  # rdi = cursor for the operand
    call .Pnot  # rax = operand, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Pand_fail  # yes: unwind with 0
    mov rdi, rax  # rdi = operand node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the operand
    cmp qword ptr [rbx], 1  # NAME kind next?
    jne .Pand_build  # no: the chain ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_and]  # compare against "and"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for an "and" separator
    test eax, eax  # "and"?
    jz .Pand_build  # no: the chain ends here
    add rbx, 32  # rbx = cursor past "and"
    jmp .Pand_loop  # parse the next operand
.Pand_build:  # operands collected: one returns as-is, more wrap in BOOLOP
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = operand count
    cmp rax, 1  # a single operand?
    je .Pand_single  # yes: no BOOLOP node needed
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first operand node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-operand line (low half of info)
    mov rdi, 22  # rdi = tag BOOLOP
    mov edx, 1  # rdx = aux 1 for "and"
    mov rcx, r14  # rcx = operand count
    call .Palloc  # rax = BOOLOP node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pand_fill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pand_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = operand node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = operand
    inc r14  # next slot
    jmp .Pand_fill  # fill it
.Pand_filled:  # chain complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = BOOLOP node
    mov rdx, rbx  # rdx = cursor after the last operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the chain
.Pand_single:  # a lone operand: return it without a BOOLOP wrapper
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = the operand (leaf: rbx/r13 survive)
    mov r14, rax  # r14 = the operand (r14 is free on this path)
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointer
    mov rax, r14  # rax = the operand again
    mov rdx, rbx  # rdx = cursor after the operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the operand
.Pand_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pnot:  # parse an optional "not" at rdi: no frame, tail-calls below
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pcmp  # no: not a "not", parse a comparison
    lea rsi, [rip + k_not]  # compare against "not"
    mov edx, 3  # three bytes (rdx is scratch on entry)
    call .Ptok_is  # rdi still the token, rax = 1 for "not"
    test eax, eax  # "not"?
    jz .Pcmp  # no: parse a comparison
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the "not" token
    push r13  # placeholder callee-saved
    push r14  # placeholder callee-saved
    push r15  # placeholder callee-saved
    mov rbx, rdi  # rbx = "not" token for the line number
    lea rdi, [rbx + 32]  # rdi = cursor past "not"
    call .Pnot  # rax = operand, rdx = cursor past it (recursion)
    test rax, rax  # operand refused?
    jz .Pnot_fail  # yes: unwind with 0
    mov r15, rax  # r15 keeps the operand node
    mov r14, rdx  # r14 keeps the cursor (.Palloc clobbers rdx)
    mov eax, [rbx + 8]  # eax = "not" line (low half of info)
    mov rsi, rax  # rsi = line for the UNARY node
    mov rdi, 21  # rdi = tag UNARY
    mov edx, 2  # rdx = aux 2 for "not"
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = UNARY node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r15  # child 0 = operand
    mov rdx, r14  # rdx = cursor past the operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the UNARY node (rdx = cursor)
.Pnot_fail:  # the operand refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pcmp_op:  # classify the comparison operator at rdi: rax id, rdx advance
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Pco_name  # no: maybe a NAME operator
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    je .Pco_len1  # yes: < > = !
    cmp qword ptr [rdi + 16], 2  # two-byte operator?
    jne .Pco_none  # no: not a comparison operator
    mov rax, [rdi + 24]  # rax = operator text pointer
    mov ax, [rax]  # ax = both bytes, first byte low
    cmp ax, 0x3d3c  # "<=" less-or-equal?
    jne .Pco_t1  # no: try the next pair
    mov eax, 2  # rax = aux id 2 for <=
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_t1:  # check "=="
    cmp ax, 0x3d3d  # "==" equal?
    jne .Pco_t2  # no: try the next pair
    mov eax, 3  # rax = aux id 3 for ==
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_t2:  # check "!="
    cmp ax, 0x3d21  # "!=" not-equal?
    jne .Pco_t3  # no: try the next pair
    mov eax, 4  # rax = aux id 4 for !=
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_t3:  # check ">="
    cmp ax, 0x3d3e  # ">=" greater-or-equal?
    jne .Pco_none  # no: not a comparison operator
    mov eax, 6  # rax = aux id 6 for >=
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_len1:  # single-byte operator: < > are ids, = is none, ! is bad
    mov rax, [rdi + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3c  # "<"?
    jne .Pco_l1  # no: try ">"
    mov eax, 1  # rax = aux id 1 for <
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_l1:  # check ">"
    cmp al, 0x3e  # ">"?
    jne .Pco_l2  # no: try "="
    mov eax, 5  # rax = aux id 5 for >
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_l2:  # check "=" (means no comparison here) and "!" (means bad)
    cmp al, 0x3d  # "="?
    je .Pco_none  # yes: assignment or keyword, not a comparison
    cmp al, 0x21  # "!"?
    je .Pco_bad  # yes: a lone "!" is never valid here
    jmp .Pco_none  # anything else: not a comparison operator
.Pco_name:  # NAME operators: is [not], not in, in
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pco_none  # no: not a comparison operator
    lea rsi, [rip + k_is]  # compare against "is"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "is" (rdi survives)
    test eax, eax  # "is"?
    jz .Pco_not  # no: try "not"
    lea rdi, [rdi + 32]  # rdi = token after "is"
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pco_is  # no: plain "is"
    lea rsi, [rip + k_not]  # compare against "not"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "not" (rdi survives)
    test eax, eax  # "not"?
    jz .Pco_is  # no: plain "is"
    mov eax, 8  # rax = aux id 8 for is-not
    mov edx, 64  # rdx = two-token advance
    ret  # back to the classifier user
.Pco_is:  # plain "is": one-token advance
    mov eax, 7  # rax = aux id 7 for is
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_not:  # not "is": try "not" (must precede "in") and "in"
    lea rsi, [rip + k_not]  # compare against "not"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "not" (rdi survives)
    test eax, eax  # "not"?
    jz .Pco_in  # no: try "in"
    lea rdi, [rdi + 32]  # rdi = token after "not"
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pco_bad  # no: "not" without "in" is invalid here
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jz .Pco_bad  # no: "not" without "in" is invalid here
    mov eax, 10  # rax = aux id 10 for not-in
    mov edx, 64  # rdx = two-token advance
    ret  # back to the classifier user
.Pco_in:  # not "is" or "not": try "in"
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jz .Pco_none  # no: not a comparison operator
    mov eax, 9  # rax = aux id 9 for in
    mov edx, 32  # rdx = one token advance
    ret  # back to the classifier user
.Pco_bad:  # a "!" or "not" that starts no valid comparison
    mov eax, -1  # rax = -1 means bad token
    xor edx, edx  # rdx = no advance
    ret  # back to the classifier user
.Pco_none:  # not a comparison operator: rax = 0, rdx = 0
    xor eax, eax  # rax = 0 means none
    xor edx, edx  # rdx = 0 advance
    ret  # back to the classifier user
.Pcmp:  # parse a comparison (single or chained) at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id (single) or the op count (chain)
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Pbor  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pcmp_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
    mov rdi, rbx  # rdi = candidate operator
    call .Pcmp_op  # rax = op id (0 none, -1 bad), rdx = advance
    cmp rax, 0  # no comparison?
    je .Pcmp_single  # yes: return the left side as-is
    cmp rax, -1  # bad token?
    je .Pcmp_bad  # yes: refuse with "bad token"
    mov r13d, eax  # r13d = operator id
    cmp r13d, 1  # "<" (maybe the head of "<<=")?
    je .Pcmp_ckshl  # yes: rule out the fused shift-assign tail
    cmp r13d, 5  # ">" (maybe the head of ">>=")?
    je .Pcmp_ckshr  # yes: rule out the fused shift-assign tail
.Pcmp_conop:  # a genuine comparison operator: consume it
    add rbx, rdx  # rbx = cursor past the operator
    mov rdi, rbx  # rdi = cursor for the right side
    call .Pbor  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pcmp_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov rdi, rbx  # rdi = candidate second operator
    call .Pcmp_op  # rax = id of the candidate second operator
    cmp rax, 0  # another comparison?
    je .Pcmp_build  # no: the single comparison below
    cmp rax, -1  # bad token where an operator belongs?
    je .Pcmp_unsup  # yes: refuse like before (CPython rejects it too)
    jmp .Pcmp_chain  # otherwise: a genuine second operator, chain mode
.Pcmp_build:  # one operator: the CMP node, unchanged from before
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 23  # rdi = tag CMP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = CMP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov rdx, rbx  # rdx = cursor after the right side
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the CMP node
.Pcmp_ckshl:  # "<" at rbx: decline when an adjacent "<=" tail means "<<="
    mov eax, 0x3d3c  # eax = "<=" tail bytes (the tokenizer fuses "<" + "=")
    jmp .Pcmp_ckshift  # check the tail
.Pcmp_ckshr:  # ">" at rbx: decline when an adjacent ">=" tail means ">>="
    mov eax, 0x3d3e  # eax = ">=" tail bytes (the tokenizer fuses ">" + "=")
    jmp .Pcmp_ckshift  # check the tail
.Pcmp_ckshift:  # eax holds the fused tail bytes (rdx still the op advance)
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pcmp_conop  # no: a genuine comparison
    cmp qword ptr [rbx + 32 + 16], 2  # next the two-byte tail ("<=" / ">=")?
    jne .Pcmp_conop  # no: a genuine comparison
    mov rcx, [rbx + 32 + 24]  # rcx = tail text pointer
    cmp word ptr [rcx], ax  # tail spells "<=" / ">=" (first byte low)?
    jne .Pcmp_conop  # no: a genuine comparison
    mov rax, [rbx + 24]  # rax = head text pointer
    inc rax  # rax = where the tail must start
    cmp rcx, rax  # adjacent (the source fused them)?
    jne .Pcmp_conop  # no: a genuine comparison, spaced apart
    jmp .Pcmp_single  # yes: "<<=" / ">>=" — no comparison here
.Pcmp_single:  # no comparison: r14 holds the side, rbx the cursor
    mov rax, r14  # rax = the left side
    mov rdx, rbx  # rdx = cursor (unchanged)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the side
.Pcmp_bad:  # a "!" or "not" starting no valid comparison at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pcmp_chain:  # rax = second op id, rdx = its advance: a genuine chain
    add rbx, rdx  # consume the second operator (advance still in rdx)
    push r13  # stash the first op id (below the second)
    push rax  # stash the second op id on top
    call .Ptmp_mark  # rax = temp-stack mark (leaf: regs survive)
    mov rdx, rax  # rdx = mark (the op advance is consumed already)
    mov rdi, r14  # rdi = left operand
    call .Ptmp_push  # park it (leaf: regs survive)
    mov rdi, r15  # rdi = right operand (still the node: r15 is dead after)
    call .Ptmp_push  # park it
    mov r15, rdx  # r15 = mark from here on
    mov r13d, 2  # r13d = op count so far
    mov rdi, rbx  # rdi = cursor for the third operand
    call .Pbor  # rax = node, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Pcmp_chain_fail  # yes: unwind with 0
    mov rdi, rax  # rdi = new operand
    call .Ptmp_push  # park it
    mov rbx, rdx  # rbx = cursor after the operand
    jmp .Pcmp_chain_loop  # look for a third operator
.Pcmp_chain_loop:  # one more leg at rbx
    mov rdi, rbx  # rdi = candidate operator
    call .Pcmp_op  # rax = op id (0 none, -1 bad), rdx = advance
    cmp rax, 0  # another comparison?
    je .Pcmp_chain_build  # no: every leg parsed, build the node
    cmp rax, -1  # bad token where an operator belongs?
    je .Pcmp_chain_unsup  # yes: refuse (CPython rejects it too)
    push rax  # stash the op id (top of the op stack)
    inc r13d  # one more leg
    add rbx, rdx  # consume the operator
    mov rdi, rbx  # rdi = cursor for the next operand
    call .Pbor  # rax = node, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Pcmp_chain_fail  # yes: unwind with 0
    mov rdi, rax  # rdi = new operand
    call .Ptmp_push  # park it
    mov rbx, rdx  # rbx = cursor after the operand
    jmp .Pcmp_chain_loop  # look for the next operator
.Pcmp_chain_build:  # every leg parsed: r13d = op count, rbx = end cursor
    push rbx  # stash the return cursor (fill reads ops below it)
    mov esi, [r14 + 8]  # esi = left line for the node info
    mov rdi, 53  # rdi = tag CMPCHAIN
    mov edx, r13d  # rdx = aux op count
    lea rcx, [r13*2 + 1]  # rcx = (k+1) operands + k op-id slots
    call .Palloc  # rax = node (spares rbx/r12-r15, like every call site)
    mov rbx, rax  # rbx = node
    lea rax, [r13 + 1]  # rax = operand count
    mov [rbx + 16], rax  # narrow the child count to the operands
    xor r14d, r14d  # r14 = operand fill index (left line consumed)
.Pcmp_chain_fill:  # copy one operand per pass
    cmp r14, [rbx + 16]  # index past the operands?
    jae .Pcmp_chain_ops  # no: every operand stored
    mov rdi, r15  # rdi = temp-stack mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = operand (leaf: regs survive)
    mov [rbx + 24 + r14*8], rax  # child[index] = operand
    inc r14  # next slot
    jmp .Pcmp_chain_fill  # fill it
.Pcmp_chain_ops:  # copy the k op ids after the children
    mov r14d, 1  # r14 = 1-based op number (op j sits at [rsp+8+8*(k-j)])
.Pcmp_chain_opcopy:  # copy one op id per pass
    cmp r14, r13  # number past the op count?
    ja .Pcmp_chain_done  # no: every op id stored
    mov rax, r13  # rax = op count
    sub rax, r14  # rax = k-j
    mov rax, [rsp + rax*8 + 8]  # rax = op id (past the stashed cursor)
    lea rcx, [r13 + r14]  # rcx = (k+1) + (j-1): the slot past the children
    mov [rbx + rcx*8 + 24], rax  # stash the raw op id
    inc r14  # next op
    jmp .Pcmp_chain_opcopy  # copy it
.Pcmp_chain_done:  # every child and op id stored
    mov rdi, r15  # rdi = temp-stack mark
    call .Ptmp_reset  # forget the parked operands
    mov rdx, [rsp]  # rdx = return cursor
    lea rsp, [rsp + r13*8 + 8]  # drop the cursor and the k op ids
    mov rax, rbx  # rax = CMPCHAIN node
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the chain node
.Pcmp_chain_fail:  # an operand refused: rax = 0, rdx = offending token
    mov rdi, r15  # rdi = temp-stack mark
    call .Ptmp_reset  # forget the parked operands
    lea rsp, [rsp + r13*8]  # drop the op ids
    jmp .Pcmp_fail  # unwind with 0 (rdx untouched)
.Pcmp_chain_unsup:  # a bad operator past the second: refuse unsupported
    mov rdi, r15  # rdi = temp-stack mark
    call .Ptmp_reset  # forget the parked operands
    lea rsp, [rsp + r13*8]  # drop the op ids
    jmp .Pcmp_unsup  # refuse with "unsupported" (rbx still the token)
.Pcmp_unsup:  # a bad second operator at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pcmp_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Padd:  # parse +/- chains at rdi (left-associative)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Pmul  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Padd_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Padd_loop:  # check for one more +/- term at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Padd_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Padd_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2b  # "+"?
    je .Padd_plus  # yes: augmented side below
    cmp al, 0x2d  # "-"?
    jne .Padd_done  # no: the chain ends here
    mov r13d, 2  # r13d = aux id 2 for -
    jmp .Padd_term  # share the term path
.Padd_plus:  # "+" at rbx
    mov r13d, 1  # r13d = aux id 1 for +
.Padd_term:  # r13d holds the aux id: parse the next term
    lea rdi, [rbx + 32]  # rdi = cursor past the operator
    call .Pmul  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Padd_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Padd_loop  # check for one more term
.Padd_done:  # chain complete: r14 holds the sum, rbx the cursor
    mov rax, r14  # rax = the sum node
    mov rdx, rbx  # rdx = cursor after the last term
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the sum
.Padd_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pbor:  # parse | chains at rdi (left-associative, looser than ^)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Pbxor  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pbor_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Pbor_loop:  # check for one more |-term at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pbor_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pbor_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x7c  # "|" ?
    jne .Pbor_done  # no: the chain ends here
    mov r13d, 7  # r13d = aux id 7 for |
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pbor_term  # no: a genuine or
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte ("=")?
    jne .Pbor_term  # no: a genuine or
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pbor_term  # no: a genuine or
    mov rax, [rbx + 24]  # rax = operator text pointer
    inc rax  # rax = where "=" must start (adjacency: "x | = 2" is not "|=")
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pbor_term  # no: spaced — genuine or, fails below like CPython
    jmp .Pbor_done  # yes: stop the chain, the statement folds "|="
.Pbor_term:  # r13d holds the aux id: parse the next term
    lea rdi, [rbx + 32]  # rdi = cursor past the operator
    call .Pbxor  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pbor_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Pbor_loop  # check for one more term
.Pbor_done:  # chain complete: r14 holds the union, rbx the cursor
    mov rax, r14  # rax = the union node
    mov rdx, rbx  # rdx = cursor after the last term
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the union
.Pbor_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pbxor:  # parse ^ chains at rdi (left-associative, tighter than |)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Pband  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pbxor_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Pbxor_loop:  # check for one more ^-term at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pbxor_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pbxor_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x5e  # "^"?
    jne .Pbxor_done  # no: the chain ends here
    mov r13d, 8  # r13d = aux id 8 for ^
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pbxor_term  # no: a genuine xor
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte ("=")?
    jne .Pbxor_term  # no: a genuine xor
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pbxor_term  # no: a genuine xor
    mov rax, [rbx + 24]  # rax = operator text pointer
    inc rax  # rax = where "=" must start (adjacency: "x ^ = 2" is not "^=")
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pbxor_term  # no: spaced — genuine xor, fails below like CPython
    jmp .Pbxor_done  # yes: stop the chain, the statement folds "^="
.Pbxor_term:  # r13d holds the aux id: parse the next term
    lea rdi, [rbx + 32]  # rdi = cursor past the operator
    call .Pband  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pbxor_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Pbxor_loop  # check for one more term
.Pbxor_done:  # chain complete: r14 holds the node, rbx the cursor
    mov rax, r14  # rax = the combined node
    mov rdx, rbx  # rdx = cursor after the last term
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the node
.Pbxor_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pband:  # parse & chains at rdi (left-associative, tighter than ^)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Pshift  # slice-shifts: rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pband_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Pband_loop:  # check for one more &-term at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pband_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pband_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x26  # "&"?
    jne .Pband_done  # no: the chain ends here
    mov r13d, 9  # r13d = aux id 9 for &
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pband_term  # no: a genuine and
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte ("=")?
    jne .Pband_term  # no: a genuine and
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pband_term  # no: a genuine and
    mov rax, [rbx + 24]  # rax = operator text pointer
    inc rax  # rax = where "=" must start (adjacency: "x & = 2" is not "&=")
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pband_term  # no: spaced — genuine and, fails below like CPython
    jmp .Pband_done  # yes: stop the chain, the statement folds "&="
.Pband_term:  # r13d holds the aux id: parse the next term
    lea rdi, [rbx + 32]  # rdi = cursor past the operator
    call .Pshift  # slice-shifts: rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pband_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Pband_loop  # check for one more term
.Pband_done:  # chain complete: r14 holds the node, rbx the cursor
    mov rax, r14  # rax = the combined node
    mov rdx, rbx  # rdx = cursor after the last term
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the node
.Pband_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pshift:  # parse << >> chains at rdi (left-associative, tighter than &)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Padd  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pshift_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Pshift_loop:  # check for one more <<- or >>-term at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pshift_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pshift_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3c  # "<"?
    je .Pshift_lt  # yes: maybe "<<"
    cmp al, 0x3e  # ">"?
    jne .Pshift_done  # no: the chain ends here
    mov r13d, 12  # r13d = aux id 12 for >>
    jmp .Pshift_pair  # share the adjacency check
.Pshift_lt:  # "<" at rbx: maybe "<<"
    mov r13d, 11  # r13d = aux id 11 for <<
.Pshift_pair:  # r13d holds the aux id: the mate must touch this byte
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pshift_done  # no: a lone < or >, not a shift
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte?
    jne .Pshift_done  # no: `<=`/`>=` end the chain here
    mov rax, [rbx + 24]  # rax = first operator text pointer
    mov rcx, [rbx + 32 + 24]  # rcx = second operator text pointer
    lea rdx, [rax + 1]  # rdx = where the mate must start to be one token
    cmp rcx, rdx  # mate adjacent (no space between the bytes)?
    jne .Pshift_done  # no: spaced `< <` stays a comparison
    mov dl, [rax]  # dl = first operator byte again (rax was reloaded)
    cmp byte ptr [rcx], dl  # mate the same byte (`<` vs `>`)?
    jne .Pshift_done  # no: `< >` ends the chain here
.Pshift_term:  # r13d holds the aux id: parse the next term
    lea rdi, [rbx + 64]  # rdi = cursor past both operator bytes
    call .Padd  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pshift_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Pshift_loop  # check for one more term
.Pshift_done:  # chain complete: r14 holds the node, rbx the cursor
    mov rax, r14  # rax = the combined node
    mov rdx, rbx  # rdx = cursor after the last term
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the node
.Pshift_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Ppower:  # parse a**b at rdi (right-associative, tighter than unary)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # placeholder callee-saved
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Patom  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Ppower_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppower_done  # no: a lone atom, no power
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppower_done  # no: a lone atom, no power
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2a  # "*" star?
    jne .Ppower_done  # no: a lone atom, no power
    mov rax, [rbx + 24]  # rax = star text pointer
    inc rax  # rax = where the second star must start (adjacency: "x * * y" is not power)
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Ppower_done  # no: a lone atom (the lonely star dies in .Pmul callers)
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte?
    jne .Ppower_done  # no: a lone atom
    cmp qword ptr [rbx + 32 + 24], rax  # next text starts right after this star?
    jne .Ppower_done  # no: spaced stars are not power
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x2a  # next a star too ("**" power)?
    jne .Ppower_done  # no: a lone atom
    lea rdi, [rbx + 64]  # rdi = cursor past both stars
    call .Punary  # rax = right operand, a factor (so "2**-2" works; a
                  # "not" operand parses here while CPython refuses it —
                  # the same leniency .Punary_rec already has for "-not x")
    test rax, rax  # right refused?
    jz .Ppower_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, 10  # rdx = aux id 10 for **
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined node (recursion already folded the tail right-associatively)
    mov rdx, rbx  # rdx = cursor after the power
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the power (right-assoc: "2**3**2" is 2**(3**2))
.Ppower_done:  # no power: r14 holds the atom, rbx the cursor
    mov rax, r14  # rax = the atom node
    mov rdx, rbx  # rdx = cursor (unchanged)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the atom
.Ppower_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pmul:  # parse *, /, //, % chains at rdi (left-associative)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13d keeps the operator id
    push r14  # r14 keeps the left node
    push r15  # r15 keeps the right node
    call .Punary  # rax = left, rdx = cursor past it
    test rax, rax  # left refused?
    jz .Pmul_fail  # yes: unwind with 0
    mov r14, rax  # r14 = left node
    mov rbx, rdx  # rbx = cursor after the left side
.Pmul_loop:  # check for one more * / // % factor at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pmul_done  # no: the chain ends here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    je .Pmul_len1  # yes: * / % (and the ** check)
    cmp qword ptr [rbx + 16], 2  # two-byte operator?
    jne .Pmul_done  # no: the chain ends here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp word ptr [rax], 0x2f2f  # "//" floor-divide?
    jne .Pmul_done  # no: the chain ends here
    mov r13d, 5  # r13d = aux id 5 for //
    jmp .Pmul_ckdiv  # rule out a fused "//=" before consuming
.Pmul_len1:  # single-byte operator at rbx
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2a  # "*" star?
    jne .Pmul_div  # no: try "/" and "%"
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pmul_star  # no: a plain star, safe to continue
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte?
    jne .Pmul_ckwide  # no: maybe "**=" power-assign below
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x2a  # next a star too ("**" power)?
    je .Pmul_unsup  # yes: power is refused
.Pmul_star:  # "*" at rbx
    mov r13d, 3  # r13d = aux id 3 for *
    jmp .Pmul_factor  # share the factor path
.Pmul_div:  # check "/" and "%"
    cmp al, 0x2f  # "/"?
    je .Pmul_slash  # yes: true divide (rules out "/=" first)
    cmp al, 0x25  # "%"?
    jne .Pmul_done  # no: the chain ends here
    mov r13d, 6  # r13d = aux id 6 for %
    jmp .Pmul_ckeq  # rule out "%=" before consuming
.Pmul_slash:  # "/" at rbx: rule out "/=" before consuming
    mov r13d, 4  # r13d = aux id 4 for /
.Pmul_ckeq:  # r13d holds the aux id: stop the chain for an adjacent "="
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pmul_factor  # no: a genuine "/" or "%"
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte ("=")?
    jne .Pmul_factor  # no: a genuine "/" or "%"
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pmul_factor  # no: a genuine "/" or "%"
    mov rax, [rbx + 24]  # rax = operator text pointer
    inc rax  # rax = where "=" must start (adjacency: "x / = 2" is not "/=")
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pmul_factor  # no: spaced — genuine op, fails below like CPython
    jmp .Pmul_done  # yes: stop the chain, the statement folds "/=" / "%="
.Pmul_ckdiv:  # "//" at rbx: stop the chain for an adjacent "//="
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pmul_factor  # no: a genuine floor-divide
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte ("=")?
    jne .Pmul_factor  # no: a genuine floor-divide
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" equals?
    jne .Pmul_factor  # no: a genuine floor-divide
    mov rax, [rbx + 24]  # rax = floor-divide text pointer
    add rax, 2  # rax = where "=" must start (adjacency: "x // = 2" is not "//=")
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pmul_factor  # no: spaced — genuine op, fails below like CPython
    jmp .Pmul_done  # yes: stop the chain, the statement folds "//="
.Pmul_factor:  # r13d holds the aux id: parse the next factor
    lea rdi, [rbx + 32]  # rdi = cursor past the operator
    call .Punary  # rax = right, rdx = cursor past it
    test rax, rax  # right refused?
    jz .Pmul_fail  # yes: unwind with 0
    mov r15, rax  # r15 = right node
    mov rbx, rdx  # rbx = cursor after the right side
    mov esi, [r14 + 8]  # esi = left line (low half of info)
    mov rdi, 20  # rdi = tag BINOP
    mov edx, r13d  # rdx = aux operator id
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = BINOP node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r14  # child 0 = left
    mov [rax + 32], r15  # child 1 = right
    mov r14, rax  # r14 = combined left side
    jmp .Pmul_loop  # check for one more factor
.Pmul_done:  # chain complete: r14 holds the product, rbx the cursor
    mov rax, r14  # rax = the product node
    mov rdx, rbx  # rdx = cursor after the last factor
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the product
.Pmul_unsup:  # a "**" power at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pmul_ckwide:  # next is a longer OP: "**=" power-assign spans "*" then "*="
    cmp qword ptr [rbx + 32 + 16], 2  # next two-byte?
    jne .Pmul_star  # no: a plain star, safe to continue
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp word ptr [rax], 0x3d2a  # "*=" times-assign (bytes 0x2a 0x3d)?
    jne .Pmul_star  # no: a plain star, safe to continue
    mov rax, [rbx + 24]  # rax = star text pointer
    inc rax  # rax = where "*=" must start (adjacency)
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent "**="?
    jne .Pmul_star  # no: spaced stars — multiply, then fail below like CPython
    jmp .Pmul_done  # yes: stop the chain, the statement folds "**="
.Pmul_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Patom:  # parse a primary at rdi, then run the postfix loop
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the primary node
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the cursor
    push r15  # r15 keeps a working node
    cmp qword ptr [rdi], 1  # NAME kind?
    je .Pat_name  # yes: keyword/constant/name/fstring dispatch
    cmp qword ptr [rdi], 2  # INT kind?
    je .Pat_number  # yes: integer or float literal
    cmp qword ptr [rdi], 3  # STR kind?
    je .Pat_str  # yes: string literal
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Pat_bad  # no: NEWLINE/INDENT/DEDENT/EOF cannot start an atom
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Pat_bad  # no: a two-byte op cannot start an atom
    mov rax, [rdi + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x28  # "(" open paren?
    je .Pat_paren  # yes: grouped, tuple, or generator (refused)
    cmp al, 0x5b  # "[" open bracket?
    je .Pat_list  # yes: list display or comprehension
    cmp al, 0x7b  # "{" open brace?
    je .Pat_dict  # yes: dict display or comprehension (set refused)
    cmp al, 0x2e  # "." dot?
    je .Pat_dotfloat  # yes: maybe a ".5" float
    jmp .Pat_bad  # anything else: no atom starts here
.Pat_name:  # a NAME opens the atom: constants, keywords, or a plain name
    mov r14, rdi  # r14 = token (r14 survives the tok_is calls below)
    lea rsi, [rip + k_True]  # compare against "True"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "True" (rdi survives: read-only)
    test eax, eax  # "True"?
    jz .Pat_false  # no: try "False"
    mov r13d, 1  # r13d = aux 1 for True
    jmp .Pat_bool  # share the boolean leaf path
.Pat_false:  # check "False"
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_False]  # compare against "False"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "False"
    test eax, eax  # "False"?
    jz .Pat_none  # no: try "None"
    mov r13d, 0  # r13d = aux 0 for False
    jmp .Pat_bool  # share the boolean leaf path
.Pat_none:  # check "None"
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_None]  # compare against "None"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "None"
    test eax, eax  # "None"?
    jz .Pat_fstr  # no: maybe an f-string, keyword, or name
    mov eax, [r14 + 8]  # eax = token line (low half of info)
    mov rsi, rax  # rsi = line for the NONE node
    mov rdi, 19  # rdi = tag NONE
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = NONE node (r14 token survives: callee-saved)
    mov rbx, rax  # rbx = primary node
    lea r14, [r14 + 32]  # r14 = cursor past "None"
    jmp .Ppost_loop  # run the postfix loop
.Pat_bool:  # a boolean literal: r13d holds the aux, r14 the token
    mov eax, [r14 + 8]  # eax = token line (low half of info)
    mov rsi, rax  # rsi = line for the BOOL node
    mov rdi, 18  # rdi = tag BOOL
    mov edx, r13d  # rdx = aux 0/1 for False/True
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = BOOL node (r14 token survives: callee-saved)
    mov rbx, rax  # rbx = primary node
    lea r14, [r14 + 32]  # r14 = cursor past the literal
    jmp .Ppost_loop  # run the postfix loop
.Pat_fstr:  # check f-string: NAME "f" plus an adjacent STR
    cmp qword ptr [r14 + 16], 1  # single-byte name?
    jne .Pat_keyword  # no: a longer name, check keywords
    mov rax, [r14 + 24]  # rax = name text pointer
    cmp byte ptr [rax], 0x66  # "f"?
    jne .Pat_keyword  # no: check keywords
    cmp qword ptr [r14 + 32], 3  # next token a STR?
    jne .Pat_name_leaf  # no: a plain "f" name
    mov rax, [r14 + 24]  # rax = "f" text pointer
    mov rcx, [r14 + 32 + 24]  # rcx = STR content pointer
    lea rax, [rax + 1]  # rax = end of "f"
    dec rcx  # rcx = opening quote position
    cmp rax, rcx  # adjacent (no space between f and the quote)?
    jne .Pat_name_leaf  # no: a plain "f" name
    mov rdi, r14  # rdi = "f" token for the f-string parser
    call .Pfstring  # rax = FSTR node, rdx = cursor past the STR
    test rax, rax  # f-string refused?
    jz .Pat_fail_dx  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past the STR
    jmp .Ppost_loop  # run the postfix loop
.Pat_keyword:  # refuse every reserved word in atom position
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_or]  # compare against "or"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "or"
    test eax, eax  # "or"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_and]  # compare against "and"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "and"
    test eax, eax  # "and"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_not]  # compare against "not"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "not"
    test eax, eax  # "not"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_is]  # compare against "is"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "is"
    test eax, eax  # "is"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in"
    test eax, eax  # "in"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_if]  # compare against "if"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "if"
    test eax, eax  # "if"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_else]  # compare against "else"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "else"
    test eax, eax  # "else"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_elif]  # compare against "elif"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "elif"
    test eax, eax  # "elif"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_while]  # compare against "while"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "while"
    test eax, eax  # "while"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for"
    test eax, eax  # "for"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_def]  # compare against "def"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "def"
    test eax, eax  # "def"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_return]  # compare against "return"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "return"
    test eax, eax  # "return"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_del]  # compare against "del"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "del"
    test eax, eax  # "del"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_try]  # compare against "try"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "try"
    test eax, eax  # "try"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_except]  # compare against "except"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "except"
    test eax, eax  # "except"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_raise]  # compare against "raise"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "raise"
    test eax, eax  # "raise"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_from]  # compare against "from"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "from"
    test eax, eax  # "from"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_as]  # compare against "as"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "as"
    test eax, eax  # "as"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_import]  # compare against "import"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "import"
    test eax, eax  # "import"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_assert]  # compare against "assert"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "assert"
    test eax, eax  # "assert"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_class]  # compare against "class"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "class"
    test eax, eax  # "class"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_global]  # compare against "global"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "global"
    test eax, eax  # "global"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_nonlocal]  # compare against "nonlocal"
    mov edx, 8  # eight bytes
    call .Ptok_is  # rax = 1 for "nonlocal"
    test eax, eax  # "nonlocal"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_pass]  # compare against "pass"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "pass"
    test eax, eax  # "pass"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_lambda]  # compare against "lambda"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "lambda"
    test eax, eax  # "lambda"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_with]  # compare against "with"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "with"
    test eax, eax  # "with"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_async]  # compare against "async"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "async"
    test eax, eax  # "async"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_await]  # compare against "await"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "await"
    test eax, eax  # "await"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    mov rdi, r14  # rdi = token again
    lea rsi, [rip + k_yield]  # compare against "yield"
    mov edx, 5  # five bytes
    call .Ptok_is  # rax = 1 for "yield"
    test eax, eax  # "yield"?
    jnz .Pat_bad_tok  # yes: keywords never start an atom
    jmp .Pat_name_leaf  # no keyword matched: a plain name
.Pat_bad_tok:  # a reserved word in atom position: r14 = token
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pat_name_leaf:  # a plain name at r14: build the NAME leaf
    mov eax, [r14 + 8]  # eax = token line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (r14 token survives: callee-saved)
    mov rcx, [r14 + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [r14 + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov rbx, rax  # rbx = primary node
    lea r14, [r14 + 32]  # r14 = cursor past the name
    jmp .Ppost_loop  # run the postfix loop
.Pat_number:  # an INT opens a number at rdi
    call .Pnumber  # rax = NUM/FLOAT node, rdx = cursor past it
    test rax, rax  # number refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past the number
    jmp .Ppost_loop  # run the postfix loop
.Pat_str:  # a STR opens a string at rdi
    call .Pstr_leaf  # rax = STR node, rdx = cursor past it
    test rax, rax  # string refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past the string
    jmp .Ppost_loop  # run the postfix loop
.Pat_paren:  # "(" at rdi: grouped, tuple, or generator (refused)
    call .Pparen  # rax = node, rdx = cursor past ")"
    test rax, rax  # paren refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past ")"
    jmp .Ppost_loop  # run the postfix loop
.Pat_list:  # "[" at rdi: list display or comprehension
    call .Plist_disp  # rax = node, rdx = cursor past "]"
    test rax, rax  # list refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past "]"
    jmp .Ppost_loop  # run the postfix loop
.Pat_dict:  # "{" at rdi: dict display or comprehension (set refused)
    call .Pdict_disp  # rax = node, rdx = cursor past "}"
    test rax, rax  # dict refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past "}"
    jmp .Ppost_loop  # run the postfix loop
.Pat_dotfloat:  # a "." may open a ".5" float at rdi
    call .Pnumber  # rax = FLOAT node, rdx = cursor past it
    test rax, rax  # number refused?
    jz .Pat_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = primary node
    mov r14, rdx  # r14 = cursor past the number
    jmp .Ppost_loop  # run the postfix loop
.Pat_fail:  # a primary refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pat_fail_dx:  # an f-string refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Ppost_loop:  # postfix calls, subscripts, methods: rbx node, r14 cursor
    cmp qword ptr [r14], 4  # OP kind?
    jne .Ppost_done  # no: the postfix chain ends here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Ppost_done  # no: the postfix chain ends here
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x28  # "(" open paren?
    je .Ppost_call  # yes: a call tail
    cmp al, 0x5b  # "[" open bracket?
    je .Ppost_sub  # yes: a subscript tail
    cmp al, 0x2e  # "." dot?
    je .Ppost_attr  # yes: an attribute tail (calls chain, bare reads chain too)
    jmp .Ppost_done  # anything else: the postfix chain ends here
.Ppost_done:  # chain complete: rbx holds the node, r14 the cursor
    mov rax, rbx  # rax = the node
    mov rdx, r14  # rdx = cursor after the chain
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the precedence level with the node
.Ppost_call:  # "(" at r14: rbx must be a NAME or ATTR callee
    cmp qword ptr [rbx], 14  # NAME tag?
    je .Pdo_callargs  # yes: parse the argument list
    cmp qword ptr [rbx], 25  # ATTR tag?
    je .Pdo_callargs  # yes: parse the argument list
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdo_callargs:  # rbx = callee, r14 = cursor at "(": build the CALL node
    call .Ptmp_mark  # rax = temp depth for the arguments
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = cursor at "("
    mov r10d, 1  # r10d = keywords allowed in calls
    call .Pargs  # rax = -1 on failure (rdx = offender), else the mark
    cmp rax, -1  # arguments refused?
    je .Ppost_fail  # yes: unwind with 0 (rdx already the offender)
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = argument count
    mov r14, rax  # r14 = count for the node
    mov r15, rdx  # r15 = cursor past ")" (r15 is free here)
    mov eax, [rbx + 8]  # eax = callee line (low half of info)
    mov rsi, rax  # rsi = line for the CALL node
    mov rdi, 24  # rdi = tag CALL
    xor edx, edx  # rdx = aux 0
    lea rcx, [r14 + 1]  # rcx = callee plus arguments
    call .Palloc  # rax = CALL node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], rbx  # child 0 = callee
    mov rbx, rax  # rbx keeps the node (frees nobody: fill uses r13/r14)
    xor r14d, r14d  # r14 = argument index (the node itself holds the count)
.Pcall_fill:  # copy one argument per pass
    lea rcx, [r14 + 1]  # rcx = child index (past the callee)
    cmp rcx, [rbx + 16]  # index past the children?
    jae .Pcall_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = argument index
    call .Ptmp_get  # rax = argument node (leaf: regs survive)
    mov [rbx + 24 + rcx*8], rax  # child[index] = argument
    inc r14  # next argument
    jmp .Pcall_fill  # fill it
.Pcall_filled:  # call complete: reset the temp stack, loop postfix
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov r14, r15  # r14 = cursor past ")"
    jmp .Ppost_loop  # the callee may chain another tail
.Ppost_attr:  # "." at r14: rbx is the receiver, an attribute name must follow
    cmp qword ptr [r14 + 32], 1  # next token a NAME?
    jne .Ppost_bad  # no: lone dots and ".." are invalid here
    mov eax, [r14 + 32 + 8]  # eax = attribute-name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r14 survive: callee-saved)
    mov rcx, [r14 + 32 + 24]  # rcx = attribute-name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [r14 + 32 + 16]  # rcx = attribute-name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r15, rax  # r15 keeps the attribute-name leaf
    mov eax, [rbx + 8]  # eax = receiver line (low half of info)
    mov rsi, rax  # rsi = line for the ATTR node
    mov rdi, 25  # rdi = tag ATTR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = ATTR node (rbx/r14/r15 survive: callee-saved)
    mov [rax + 24], rbx  # child 0 = receiver
    mov [rax + 32], r15  # child 1 = attribute-name leaf
    mov rbx, rax  # rbx = attribute node (callee below, or chain link)
    lea r14, [r14 + 64]  # r14 = cursor past the attribute name
    cmp qword ptr [r14], 4  # OP kind next?
    jne .Ppost_loop  # no: a bare attribute read, keep chaining
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Ppost_loop  # no: a bare attribute read, keep chaining
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Ppost_loop  # no: a bare attribute read, keep chaining
    jmp .Pdo_callargs  # yes: parse the arguments, build the CALL
.Ppost_sub:  # "[" at r14: rbx is the base, parse a load subscript
    mov r15, rbx  # r15 = base node (r15 is free here)
    lea rdi, [r14 + 32]  # rdi = cursor past "["
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Psub_expr  # no: an index expression starts here
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Psub_expr  # no: an index expression starts here
    mov rax, [rdi + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    je .Ppost_bad  # yes: empty subscripts are invalid
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Psub_expr  # no: an index expression starts here
    xor r13d, r13d  # r13 = 0: no lower bound
    lea r14, [rdi + 32]  # r14 = cursor past ":"
    jmp .Psub_slice  # parse the upper bound and step
.Psub_expr:  # a plain first index at rdi: parse it
    call .Pexpr  # rax = index, rdx = cursor past it
    test rax, rax  # index refused?
    jz .Ppost_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 = first index node
    mov r14, rdx  # r14 = cursor after the index
    cmp qword ptr [r14], 4  # OP kind?
    jne .Ppost_bad  # no: junk inside brackets
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Ppost_bad  # no: junk inside brackets
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Psub_lo  # yes: a slice with a lower bound
    cmp al, 0x2c  # "," comma?
    je .Psub_tuple  # yes: a tuple index
    cmp al, 0x5d  # "]" close bracket?
    je .Psub_single  # yes: a single index
    jmp .Ppost_bad  # anything else: junk inside brackets
.Psub_single:  # a single index: build INDEX[base, index]
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the INDEX node
    mov rdi, 31  # rdi = tag INDEX
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = INDEX node (r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = index
    mov rbx, rax  # rbx = primary node
    add r14, 32  # r14 = cursor past "]"
    jmp .Ppost_loop  # the subscript may chain another tail
.Psub_lo:  # ":" at r14 with a lower bound in r13: parse the slice rest
    add r14, 32  # r14 = cursor past ":"
    jmp .Psub_slice  # r13 = lower bound, r14 = cursor
.Psub_slice:  # slice rest at r14: r13 = lower (0 absent), r15 = base
    cmp qword ptr [r14], 4  # OP kind?
    jne .Psub_hi  # no: an upper-bound expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Psub_hi  # no: an upper-bound expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Psub_step  # yes: no upper bound, parse the step
    cmp al, 0x5d  # "]" close bracket?
    je .Psub_nostep  # yes: no upper bound and no step
    jmp .Psub_hi  # anything else: an upper-bound expression starts here
.Psub_hi:  # an upper bound at r14: parse it
    mov rdi, r14  # rdi = cursor for the bound
    call .Pexpr  # rax = bound, rdx = cursor past it
    test rax, rax  # bound refused?
    jz .Ppost_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = upper-bound node (rbx is free: base is in r15)
    mov r14, rdx  # r14 = cursor after the bound
    cmp qword ptr [r14], 4  # OP kind?
    jne .Ppost_bad  # no: junk inside brackets
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Ppost_bad  # no: junk inside brackets
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Psub_step2  # yes: parse the step
    cmp al, 0x5d  # "]" close bracket?
    je .Psub_nostep2  # yes: no step
    cmp al, 0x2c  # "," comma?
    je .Ppost_unsup  # yes: slices never mix with tuple items
    jmp .Ppost_bad  # anything else: junk inside brackets
.Psub_step:  # ":" at r14, no upper bound: parse the step
    add r14, 32  # r14 = cursor past ":"
    xor ebx, ebx  # rbx = 0: no upper bound (rbx is free here)
    jmp .Psub_step_bound  # share the step-bound path
.Psub_step2:  # ":" at r14 with an upper bound in rbx: parse the step
    add r14, 32  # r14 = cursor past ":"
    jmp .Psub_step_bound  # share the step-bound path
.Psub_step_bound:  # step bound at r14: rbx = upper (0 absent)
    cmp qword ptr [r14], 4  # OP kind (maybe a missing step)?
    jne .Psub_step_expr  # no: a step expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Psub_step_expr  # no: a step expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    jne .Psub_step_expr  # no: a step expression starts here
    jmp .Psub_step_absent  # yes: no step bound
.Psub_step_expr:  # a step expression at r14: parse it
    mov rdi, r14  # rdi = cursor for the bound
    call .Pexpr  # rax = step, rdx = cursor past it
    test rax, rax  # step refused?
    jz .Ppost_fail  # yes: unwind with 0 (rdx already the offender)
    push rax  # spill the step (validated with rcx below, no call)
    mov r14, rdx  # r14 = cursor after the step
    cmp qword ptr [r14], 4  # OP kind?
    jne .Psub_pop1_bad  # no: junk inside brackets (one spill to drop)
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Psub_pop1_bad  # no: junk inside brackets
    mov rcx, [r14 + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x5d  # "]" close bracket?
    jne .Psub_pop1_bad  # no: junk inside brackets
    push r14  # spill the "]" cursor (seven pushes: still aligned)
    jmp .Psub_build  # share the slice build
.Psub_pop1_bad:  # one spill to drop before failing at r14
    add rsp, 8  # drop the step spill
    jmp .Ppost_bad  # refuse with "bad token"
.Psub_step_absent:  # "]" at r14: no step bound
    push 0  # spill step 0 (pairs with the cursor push below)
    push r14  # spill the "]" cursor (seven pushes: still aligned)
    jmp .Psub_build  # share the slice build
.Psub_build:  # stack holds [step, cursor]: r15 base, r13 lo, rbx hi
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (stack spills survive: untouched)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov [rax + 40], rbx  # child 2 = upper (0 when absent)
    pop r14  # r14 = "]" cursor
    add r14, 32  # r14 = cursor past "]"
    pop qword ptr [rax + 48]  # child 3 = step (0 when absent)
    mov rbx, rax  # rbx = primary node
    jmp .Ppost_loop  # the subscript may chain another tail
.Psub_nostep:  # "]" at r14: r13 = lower, r15 = base, no upper, no step
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov qword ptr [rax + 40], 0  # child 2 = no upper bound
    mov qword ptr [rax + 48], 0  # child 3 = no step
    mov rbx, rax  # rbx = primary node
    add r14, 32  # r14 = cursor past "]"
    jmp .Ppost_loop  # the subscript may chain another tail
.Psub_nostep2:  # "]" at r14: rbx = upper, r13 = lower, r15 = base
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov [rax + 40], rbx  # child 2 = upper
    mov qword ptr [rax + 48], 0  # child 3 = no step
    mov rbx, rax  # rbx = primary node
    add r14, 32  # r14 = cursor past "]"
    jmp .Ppost_loop  # the subscript may chain another tail
.Psub_tuple:  # "," at r14: r13 = first item, r15 = base, tuple index
    call .Ptmp_mark  # rax = temp depth for the items
    mov rbx, rax  # rbx = mark (rbx is free: base is in r15)
    mov rdi, r13  # rdi = first item node
    call .Ptmp_push  # stash it above the mark
    add r14, 32  # r14 = cursor past ","
    cmp qword ptr [r14], 4  # OP kind?
    jne .Psub_tup_expr  # no: an item expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Psub_tup_expr  # no: an item expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    je .Psub_tup_build  # yes: trailing comma, tuple ends here
    jmp .Psub_tup_expr  # anything else: an item starts here
.Psub_tup_expr:  # one more tuple item at r14
    mov rdi, r14  # rdi = cursor for the item
    call .Pexpr  # rax = item, rdx = cursor past it
    test rax, rax  # item refused?
    jz .Ppost_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rdx  # r14 = cursor after the item
    cmp qword ptr [r14], 4  # OP kind next?
    jne .Ppost_bad  # no: junk inside brackets (r14 is the offender)
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Ppost_bad  # no: junk inside brackets
    mov rcx, [r14 + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x3a  # ":" colon?
    je .Ppost_unsup  # yes: slices never mix with tuple items (r14 set)
    mov rdi, rax  # rdi = item node
    call .Ptmp_push  # stash it above the mark
    mov rcx, [r14 + 24]  # rcx = operator text pointer again (push clobbers rcx)
    cmp byte ptr [rcx], 0x2c  # "," comma?
    je .Psub_tup_comma  # yes: another item may follow
    cmp byte ptr [rcx], 0x5d  # "]" close bracket?
    je .Psub_tup_build  # yes: the tuple ends here
    jmp .Ppost_bad  # anything else: junk inside brackets
.Psub_tup_comma:  # "," at r14 (rcx points at its text): maybe trailing
    add r14, 32  # r14 = cursor past ","
    cmp qword ptr [r14], 4  # OP kind?
    jne .Psub_tup_expr  # no: an item expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Psub_tup_expr  # no: an item expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    je .Psub_tup_build  # yes: trailing comma, tuple ends here
    jmp .Psub_tup_expr  # anything else: an item starts here
.Psub_tup_build:  # items collected: rbx = mark, r14 at "]", r15 = base
    push r14  # spill the "]" cursor (pairs with the mark push below)
    push rbx  # spill the mark (seven pushes: calls stay aligned)
    mov rdi, [rsp]  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first item node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-item line (low half of info)
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, [rsp]  # rax = item count (mark is on the stack top)
    mov rcx, rax  # rcx = item count
    call .Palloc  # rax = TUPLE node (stack spills survive: untouched)
    mov rbx, rax  # rbx keeps the tuple (mark stays on the stack)
    mov r13, [rsp]  # r13 = mark for the fill loop
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Psub_tup_fill:  # copy one item per pass
    cmp r14, [rbx + 16]  # index past the children?
    jae .Psub_tup_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = item node (leaf: regs survive)
    mov [rbx + 24 + r14*8], rax  # child[index] = item
    inc r14  # next slot
    jmp .Psub_tup_fill  # fill it
.Psub_tup_filled:  # tuple complete: reset temps, wrap in INDEX
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov r13, rbx  # r13 keeps the tuple across the INDEX alloc
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the INDEX node
    mov rdi, 31  # rdi = tag INDEX
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = INDEX node (stack spills survive: untouched)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = tuple key
    mov rbx, rax  # rbx = primary node
    pop rcx  # drop the mark spill
    pop r14  # r14 = "]" cursor again
    add r14, 32  # r14 = cursor past "]"
    jmp .Ppost_loop  # the subscript may chain another tail
.Ppost_bad:  # a bad postfix shape at r14
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Ppost_unsup:  # a refused postfix shape at r14
    mov rdx, r14  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Ppost_fail:  # a sub-parse refused: rax = -1/0, rdx = offending token
    xor eax, eax  # normalize to 0
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pexpr:  # an expression is an "or" chain: tail-call into .Por
    jmp .Por  # same convention (rdi cursor, r12 end)
.Pargs:  # parse "(args)" at rdi: r10d allows keywords; rax mark (-1 fail)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14d keeps the allow-keywords flag
    push r15  # r15 keeps a working node
    mov rbx, rdi  # rbx = cursor at "("
    mov r14d, r10d  # r14d = allow-keywords flag (r10 dies at the first call)
    call .Ptmp_mark  # rax = temp depth for the arguments
    mov r13, rax  # r13 = mark
    add rbx, 32  # rbx = cursor past "("
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pargs_loop  # no: an argument starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pargs_loop  # no: an argument starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pargs_loop  # no: an argument starts here
    jmp .Pargs_done  # yes: no arguments, rbx sits on ")" (done advances)
.Pargs_loop:  # one more argument at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pargs_expr  # no: a plain or keyword argument starts here
    mov rax, [rbx + 24]  # rax = operator text pointer (any length)
    cmp byte ptr [rax], 0x2a  # "*" star?
    jne .Pargs_expr  # no: an expression starts here
    test r14d, r14d  # unpackings allowed here? (raise args refuse them)
    jz .Pargs_unsup  # no: starred arguments are refused
    mov rax, [rbx + 24]  # rax = star text pointer
    inc rax  # rax = where the second star must start (adjacency)
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pargs_star  # no: a single "*" unpacking
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte?
    jne .Pargs_star  # no: a single "*" unpacking
    cmp qword ptr [rbx + 32 + 24], rax  # next text starts right after this star?
    jne .Pargs_star  # no: spaced stars are one unpacking (the rest dies in Pexpr)
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x2a  # next a star too ("**" unpacking)?
    jne .Pargs_star  # no: a single "*" unpacking
    lea rdi, [rbx + 64]  # rdi = cursor past both stars
    call .Pexpr  # rax = value, rdx = cursor past it
    test rax, rax  # value refused?
    jz .Pargs_fail  # yes: unwind with -1 (rdx already the offender)
    mov r15, rax  # r15 = value node
    mov rbx, rdx  # rbx = cursor after the value
    push r15  # spill the value (pairs with the node spill below)
    mov esi, [r15 + 8]  # esi = value line (low half of info)
    mov rdi, 46  # rdi = tag DSTAR
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = DSTAR node (stack spills survive: untouched)
    pop r15  # r15 = value node again
    mov [rax + 24], r15  # child 0 = value
    mov rdi, rax  # rdi = DSTAR node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Pargs_sep  # check the separator after the argument
.Pargs_star:  # a single "*" unpacking at rbx
    lea rdi, [rbx + 32]  # rdi = cursor past the star
    call .Pexpr  # rax = value, rdx = cursor past it
    test rax, rax  # value refused?
    jz .Pargs_fail  # yes: unwind with -1 (rdx already the offender)
    mov r15, rax  # r15 = value node
    mov rbx, rdx  # rbx = cursor after the value
    push r15  # spill the value (pairs with the node spill below)
    mov esi, [r15 + 8]  # esi = value line (low half of info)
    mov rdi, 42  # rdi = tag STAR
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = STAR node (stack spills survive: untouched)
    pop r15  # r15 = value node again
    mov [rax + 24], r15  # child 0 = value
    mov rdi, rax  # rdi = STAR node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Pargs_sep  # check the separator after the argument
.Pargs_expr:  # check for NAME "=" (a keyword argument) at rbx
    test r14d, r14d  # keywords allowed here?
    jz .Pargs_pos  # no: every argument is positional
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pargs_pos  # no: a positional argument starts here
    cmp qword ptr [rbx + 32], 4  # next token an OP?
    jne .Pargs_pos  # no: a positional argument starts here
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte operator?
    jne .Pargs_pos  # no: a positional argument starts here
    mov rax, [rbx + 32 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3d  # "=" assign?
    jne .Pargs_pos  # no: a positional argument starts here
    mov eax, [rbx + 8]  # eax = keyword line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14 survive)
    mov rcx, [rbx + 24]  # rcx = keyword text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = keyword text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r15, rax  # r15 keeps the keyword-name leaf
    lea rdi, [rbx + 64]  # rdi = cursor past "="
    call .Pexpr  # rax = value (no tuple: positionals never follow), rdx = cursor
    test rax, rax  # value refused?
    jz .Pargs_fail  # yes: unwind with -1 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the value
    push rax  # spill the value (pairs with the name spill below)
    push r15  # spill the keyword name (seven pushes: calls stay aligned)
    mov rax, [rsp]  # rax = keyword-name leaf
    mov esi, [rax + 8]  # esi = keyword line (low half of info)
    mov rdi, 26  # rdi = tag KW
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = KW node (stack spills survive: untouched)
    pop r15  # r15 = keyword-name leaf again
    pop rcx  # rcx = value node again
    mov [rax + 24], r15  # child 0 = keyword name
    mov [rax + 32], rcx  # child 1 = value
    mov rdi, rax  # rdi = KW node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Pargs_sep  # check the separator after the argument
.Pargs_pos:  # a positional argument at rbx: parse one expression
    mov rdi, rbx  # rdi = cursor for the argument
    call .Pexpr  # rax = argument, rdx = cursor past it
    test rax, rax  # argument refused?
    jz .Pargs_fail  # yes: unwind with -1 (rdx already the offender)
    mov rdi, rax  # rdi = argument node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the argument
    jmp .Pargs_sep  # check the separator after the argument
.Pargs_sep:  # separator at rbx: "," continues, ")" ends, else junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pargs_bad  # no: junk after the argument
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pargs_bad  # no: junk after the argument
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Pargs_comma  # yes: another argument may follow
    cmp al, 0x29  # ")" close paren?
    je .Pargs_done  # yes: the list ends here
    jmp .Pargs_bad  # anything else: junk after the argument
.Pargs_comma:  # "," at rbx: trailing ")" ends, else another argument
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pargs_loop  # no: an argument starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pargs_loop  # no: an argument starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pargs_loop  # no: an argument starts here
    jmp .Pargs_done  # yes: trailing comma, the list ends here
.Pargs_done:  # list complete: rbx sits on ")", r13 is the mark
    add rbx, 32  # rbx = cursor past ")"
    mov rax, r13  # rax = mark of the first argument
    mov rdx, rbx  # rdx = cursor past ")"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the call builder with the mark
.Pargs_bad:  # junk at rbx: set "bad token", unwind with -1
    mov rdx, rbx  # rdx = offending token
    lea rax, [rip + msg_bad_token]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_bad_token_end - msg_bad_token  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    mov rax, -1  # rax = -1 means refused
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the call builder with -1 (rdx untouched)
.Pargs_unsup:  # a starred argument at rbx: set "unsupported", unwind -1
    mov rdx, rbx  # rdx = offending token
    lea rax, [rip + msg_unsup]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_unsup_end - msg_unsup  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    mov rax, -1  # rax = -1 means refused
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the call builder with -1 (rdx untouched)
.Pargs_fail:  # a sub-parse refused: rdx set by the callee, unwind with -1
    mov rax, -1  # rax = -1 means refused
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the call builder with -1 (rdx untouched)
.Pfor_target:  # parse a for/comprehension target at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the working node
    push r15  # r15 keeps the TUPLE node
    mov rbx, rdi  # rbx = cursor starts at the target
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pft_name  # no: a plain name (or tuple) starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_unsup  # no: only names unpack
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Pft_unsup  # no: only names unpack
    add rbx, 32  # rbx = cursor past "("
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pft_paren_name  # no: a name starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_paren_name  # no: a name starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pft_bad  # yes: empty targets are invalid
    jmp .Pft_paren_name  # anything else: a name starts here
.Pft_paren_name:  # parenthesized target: collect names to ")"
    call .Ptmp_mark  # rax = temp depth for the names
    mov r13, rax  # r13 = mark
.Pft_paren_loop:  # one more name at rbx
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pft_unsup  # no: only flat names unpack
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13 survive: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov rdi, rax  # rdi = NAME node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pft_bad  # no: junk inside the target
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_bad  # no: junk inside the target
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Pft_paren_comma  # yes: another name may follow
    cmp al, 0x29  # ")" close paren?
    jne .Pft_bad  # no: junk inside the target
    add rbx, 32  # yes: rbx = cursor past ")"
    jmp .Pft_tup_build  # the target ends here
.Pft_paren_comma:  # "," at rbx: trailing ")" ends, else another name
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pft_paren_loop  # no: a name starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_paren_loop  # no: a name starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pft_paren_loop  # no: a name starts here
    add rbx, 32  # yes: rbx = cursor past ")"
    jmp .Pft_tup_build  # trailing comma, the target ends here
.Pft_name:  # a plain name target at rbx
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pft_unsup  # no: only names unpack
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r14, rax  # r14 keeps the NAME node
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 4  # OP kind next?
    jne .Pft_single  # no: a single-name target
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_single  # no: a single-name target
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pft_single  # no: a single-name target
    call .Ptmp_mark  # rax = temp depth for the names
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = first NAME node
    call .Ptmp_push  # stash it above the mark
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 1  # NAME kind (or "in" for a trailing comma)?
    jne .Pft_flat_loop  # no: another target starts here... check below
    jmp .Pft_flat_loop  # share the flat-target loop
.Pft_flat_loop:  # more flat-target names at rbx (first already pushed)
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pft_bad  # no: only flat names unpack (checked for "in" below)
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    mov rdi, rbx  # rdi = candidate token
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jnz .Pft_tup_build  # yes: trailing comma, the target ends here
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13 survive: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov rdi, rax  # rdi = NAME node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 1  # NAME kind (the "in" ending the target)?
    jne .Pft_flat_sep  # no: a comma must continue the target
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jnz .Pft_tup_build  # yes: the target ends here
    jmp .Pft_bad  # no: junk after the target
.Pft_flat_sep:  # a comma continues the flat target at rbx
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pft_bad  # no: junk after the target
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pft_bad  # no: junk after the target
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pft_bad  # no: junk after the target
    add rbx, 32  # rbx = cursor past ","
    jmp .Pft_flat_loop  # parse the next name
.Pft_single:  # a single-name target: r14 holds it, rbx the cursor
    mov rax, r14  # rax = the NAME node
    mov rdx, rbx  # rdx = cursor after the name
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the target
.Pft_tup_build:  # names collected above r13: wrap in TUPLE
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = name count
    cmp rax, 0  # any names?
    je .Pft_bad  # no: empty targets are invalid
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first NAME node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-name line (low half of info)
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = name count
    call .Palloc  # rax = TUPLE node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pft_fill:  # copy one name per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pft_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = NAME node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = name
    inc r14  # next slot
    jmp .Pft_fill  # fill it
.Pft_filled:  # target complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = TUPLE node
    mov rdx, rbx  # rdx = cursor after the target
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the target
.Pft_bad:  # junk in the target at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pft_unsup:  # a non-name target at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pcomp_tail:  # parse "target in iter ifs" at rdi: r10d = pre-elt serial
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14d keeps the working serial
    push r15  # r15 keeps the COMP node
    mov rbx, rdi  # rbx = cursor starts at the target
    mov eax, [rip + comp_serial]  # eax = comprehension builds so far
    cmp eax, r10d  # nested comprehension inside the element?
    jne .Pcomp_nested  # yes: the element hid a builder, refuse
    cmp qword ptr [rip + comp_depth], 0  # already inside a comprehension?
    jne .Pcomp_nested  # yes: comprehensions never nest
    inc qword ptr [rip + comp_depth]  # one comprehension deeper
    call .Ptmp_mark  # rax = temp depth for the comp parts
    mov r13, rax  # r13 = mark
    mov rdi, rbx  # rdi = cursor for the target
    call .Pfor_target  # rax = target, rdx = cursor past it
    test rax, rax  # target refused?
    jz .Pcomp_fail  # yes: unwind with 0 (depth fixed there)
    mov rdi, rax  # rdi = target node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the target
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pcomp_bad  # no: "in" must follow the target
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jz .Pcomp_bad  # no: "in" must follow the target
    add rbx, 32  # rbx = cursor past "in"
    mov rdi, rbx  # rdi = cursor for the iterable
    call .Pexpr_tuple  # rax = iterable (tuples allowed), rdx = cursor
    test rax, rax  # iterable refused?
    jz .Pcomp_fail  # yes: unwind with 0 (depth fixed there)
    mov rdi, rax  # rdi = iterable node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the iterable
.Pcomp_ifs:  # optional "if" filters at rbx
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pcomp_build  # no: the generator ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_if]  # compare against "if"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "if" (rdi survives)
    test eax, eax  # "if"?
    jz .Pcomp_notif  # no: maybe a second generator, else the end
    add rbx, 32  # rbx = cursor past "if"
    mov rdi, rbx  # rdi = cursor for the condition
    call .Pexpr_tuple  # rax = condition, rdx = cursor past it
    test rax, rax  # condition refused?
    jz .Pcomp_fail  # yes: unwind with 0 (depth fixed there)
    mov rdi, rax  # rdi = condition node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the condition
    jmp .Pcomp_ifs  # check for another filter
.Pcomp_notif:  # NAME that is not "if": a second "for" or the end
    mov rdi, rbx  # rdi = candidate token (still the cursor)
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # a second generator?
    jz .Pcomp_build  # no: the generator ends here
    dec qword ptr [rip + comp_depth]  # back to the outer depth
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore caller frame
    jmp .Pfail_unsup  # multi-generator comprehensions are refused: unsupported
.Pcomp_build:  # parts collected: wrap in COMP
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = part count
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = target node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = target line (low half of info)
    mov rdi, 35  # rdi = tag COMP
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = part count
    call .Palloc  # rax = COMP node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pcomp_fill:  # copy one part per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pcomp_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = part node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = part
    inc r14  # next slot
    jmp .Pcomp_fill  # fill it
.Pcomp_filled:  # generator complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    dec qword ptr [rip + comp_depth]  # back to the outer depth
    mov rax, r15  # rax = COMP node
    mov rdx, rbx  # rdx = cursor after the generator
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the display with the generator
.Pcomp_bad:  # junk in the generator at rbx: depth--, refuse "bad token"
    dec qword ptr [rip + comp_depth]  # back to the outer depth
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pcomp_nested:  # a nested comprehension at rbx (depth untouched)
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pcomp_fail:  # a sub-parse refused: depth--, unwind with 0
    dec qword ptr [rip + comp_depth]  # back to the outer depth
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pnumber:  # parse an INT, float, or leading-dot float at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the work token
    push r13  # r13 keeps the literal start pointer
    push r14  # r14 keeps the literal end pointer
    push r15  # r15 keeps the first token
    mov r15, rdi  # r15 = first token (line source, adjacency base)
    cmp qword ptr [rdi], 2  # INT kind?
    je .Pn_int  # yes: integer or dotted/exponent float
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Pn_bad  # no: not a number at all
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Pn_bad  # no: not a number at all
    mov rax, [rdi + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    jne .Pn_bad  # no: not a number at all
    mov r13, rax  # r13 = literal start (the dot)
    lea rbx, [rdi + 32]  # rbx = candidate INT token
    cmp qword ptr [rbx], 2  # INT kind?
    jne .Pn_bad  # no: a lone dot is not a number
    mov rax, [rbx + 24]  # rax = digit text pointer
    mov rcx, [rdi + 24]  # rcx = dot text pointer
    cmp rax, rcx  # digits adjacent to the dot... need dot-end: recompute
    lea rcx, [rcx + 1]  # rcx = end of the dot
    cmp rax, rcx  # digits adjacent to the dot?
    jne .Pn_bad  # no: ". 5" is not a float
    add rax, [rbx + 16]  # rax = end of the digits
    mov r14, rax  # r14 = mantissa end
    lea rdi, [rbx + 32]  # rdi = token after the digits
    call .Pexp_after  # rax = end past an exponent, rdx = cursor
    test rax, rax  # exponent?
    jz .Pn_float_rdx  # no: the mantissa is the whole literal
    mov r14, rax  # yes: r14 = end past the exponent
.Pn_float_rdx:  # literal is [r13, r14): cursor already in rdx
    mov rbx, rdx  # rbx = cursor past the literal
    jmp .Pn_float_done  # build the FLOAT node
.Pn_int:  # an INT token at r15: digits, dots, and exponents
    mov rax, [r15 + 24]  # rax = digit text pointer
    mov r13, rax  # r13 = literal start
    cmp qword ptr [r15 + 16], 1  # more than one digit?
    jbe .Pn_nolead  # no: no leading zero possible
    cmp byte ptr [rax], 0x30  # "0" first digit?
    je .Pn_bad  # yes: leading zeros are refused, like CPython
.Pn_nolead:  # check for an adjacent dot at r15+32
    lea rbx, [r15 + 32]  # rbx = candidate dot token
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pn_exp_only  # no: maybe an exponent NAME, else an integer
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pn_exp_only  # no: maybe an exponent NAME, else an integer
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    jne .Pn_exp_only  # no: maybe an exponent NAME, else an integer
    mov rcx, [r15 + 24]  # rcx = digit text pointer
    add rcx, [r15 + 16]  # rcx = end of the digits
    cmp rax, rcx  # dot adjacent to the digits?
    jne .Pn_exp_only  # no: the dot belongs elsewhere
    lea rcx, [rax + 1]  # rcx = end of the dot
    lea rbx, [rbx + 32]  # rbx = token after the dot
    cmp qword ptr [rbx], 2  # INT kind?
    jne .Pn_dot_name  # no: maybe NAME-exp, "1.", or junk
    mov rax, [rbx + 24]  # rax = fraction text pointer
    cmp rax, rcx  # fraction adjacent to the dot?
    jne .Pn_float_dot  # no: "1." ends here, the INT starts fresh
    add rax, [rbx + 16]  # rax = end of the fraction
    mov r14, rax  # r14 = mantissa end
    lea rdi, [rbx + 32]  # rdi = token after the fraction
    call .Pexp_after  # rax = end past an exponent, rdx = cursor
    test rax, rax  # exponent?
    jz .Pn_float_rdx2  # no: the mantissa is the whole literal
    mov r14, rax  # yes: r14 = end past the exponent
.Pn_float_rdx2:  # literal is [r13, r14): cursor already in rdx
    mov rbx, rdx  # rbx = cursor past the literal
    jmp .Pn_float_done  # build the FLOAT node
.Pn_dot_name:  # a NAME right after the dot: NAME-exp, or junk
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pn_float_dot  # no: "1." ends here
    mov rax, [rbx + 24]  # rax = name text pointer
    cmp rax, rcx  # name adjacent to the dot?
    jne .Pn_float_dot  # no: "1." ends here
    mov rdi, rbx  # rdi = candidate exponent NAME
    call .Pexp_after  # rax = float end past the exponent (0 = none)
    test rax, rax  # exponent?
    jz .Pn_bad  # no: "1." plus a stray name is invalid
    mov r14, rax  # yes: r14 = end past the exponent
    mov rbx, rdx  # rbx = cursor past the exponent
    jmp .Pn_float_done  # build the FLOAT node
.Pn_float_dot:  # "1." ends at rcx: build FLOAT, leave the next token
    mov r14, rcx  # r14 = end of the dot
    jmp .Pn_float_done  # build the FLOAT node
.Pn_float_done:  # literal is [r13, r14): build the FLOAT node
    mov eax, [r15 + 8]  # eax = first-token line (low half of info)
    mov rsi, rax  # rsi = line for the FLOAT node
    mov rdi, 16  # rdi = tag FLOAT
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = FLOAT node (r13/r14/r15/rbx survive)
    mov [rax + 24], r13  # child 0 = literal start pointer
    mov rcx, r14  # rcx = literal end pointer
    sub rcx, r13  # rcx = literal byte length
    mov [rax + 32], rcx  # child 1 = literal byte length
    mov rdx, rbx  # rdx = cursor past the literal (rbx holds it here)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the FLOAT node
.Pn_exp_only:  # no adjacent dot: maybe an exponent NAME, else an integer
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pn_num  # no: a plain integer with a range check
    mov rax, [rbx + 24]  # rax = name text pointer
    mov rcx, [r15 + 24]  # rcx = digit text pointer
    add rcx, [r15 + 16]  # rcx = end of the digits
    cmp rax, rcx  # name adjacent to the digits?
    jne .Pn_num  # no: a plain integer with a range check
    mov rdi, rbx  # rdi = candidate exponent NAME
    call .Pexp_after  # rax = end past an exponent, rdx = cursor
    test rax, rax  # exponent?
    jz .Pn_num  # no: a plain integer with a range check
    mov r14, rax  # yes: r14 = end past the exponent
    mov rbx, rdx  # rbx = cursor past the exponent
    jmp .Pn_float_done  # build the FLOAT node
.Pn_num:  # a plain integer at r15: range-check, then build the NUM node
    mov rax, [r15 + 16]  # rax = digit length
    cmp rax, 19  # longer than INT64_MAX?
    ja .Pn_big  # yes: out of range, refuse
    jb .Pn_num_ok  # no: short literals always fit
    mov rdi, [r15 + 24]  # rdi = digit text pointer
    lea rsi, [rip + lit_i64max]  # compare against "9223372036854775807"
    mov ecx, 19  # nineteen bytes to match
.Pn_cmp19:  # compare one digit per pass (leaf loop, no calls inside)
    mov al, [rdi]  # al = file digit
    cmp al, [rsi]  # above or below the reference digit?
    ja .Pn_big  # above: out of range, refuse
    jb .Pn_num_ok  # below: fits, build the node
    inc rdi  # past the file digit
    inc rsi  # past the reference digit
    dec ecx  # one fewer to check
    jnz .Pn_cmp19  # check the next digit
    jmp .Pn_num_ok  # equal: exactly INT64_MAX, build the node
.Pn_num_ok:  # the digits fit: build the NUM node
    mov eax, [r15 + 8]  # eax = token line (low half of info)
    mov rsi, rax  # rsi = line for the NUM node
    mov rdi, 15  # rdi = tag NUM
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NUM node (r13/r14/r15/rbx survive)
    mov rcx, [r15 + 24]  # rcx = digit text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [r15 + 16]  # rcx = digit text length
    mov [rax + 32], rcx  # child 1 = text length
    lea rdx, [r15 + 32]  # rdx = cursor past the INT
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the NUM node
.Pn_big:  # more than INT64_MAX at r15
    mov rdx, r15  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pexp_after:  # exponent end after a mantissa: rdi = candidate NAME token
    mov rdx, rdi  # rdx = cursor unchanged (the failure value)
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Pxa_no  # no: no exponent here
    mov rcx, [rdi + 24]  # rcx = name text pointer
    mov r8, [rdi + 16]  # r8 = name text length
    test r8, r8  # empty?
    jz .Pxa_no  # yes: no exponent here
    mov al, [rcx]  # al = first name byte
    cmp al, 0x65  # "e"?
    je .Pxa_shape  # yes: check the exponent shape
    cmp al, 0x45  # "E"?
    jne .Pxa_no  # no: no exponent here
.Pxa_shape:  # an "e" or "E" opens the name: digits, or a sign plus digits
    cmp r8, 1  # bare "e"?
    je .Pxa_sign  # yes: needs a sign plus digits after it
    mov rax, rcx  # rax = digit hunter
    inc rax  # rax = second name byte
    mov r9, rcx  # r9 = name start
    add r9, r8  # r9 = name end
.Pxa_digits:  # every remaining byte must be a digit
    cmp rax, r9  # hunter past the name?
    jae .Pxa_end  # yes: the whole tail is digits
    mov r10b, [rax]  # r10b = candidate digit
    cmp r10b, 0x30  # below "0"?
    jb .Pxa_no  # yes: not an exponent
    cmp r10b, 0x39  # at or below "9"?
    ja .Pxa_no  # no: not an exponent
    inc rax  # past the digit
    jmp .Pxa_digits  # check the next byte
.Pxa_end:  # the tail is all digits: end = name end, cursor past the NAME
    mov rax, r9  # rax = end past the exponent
    lea rdx, [rdi + 32]  # rdx = cursor past the NAME token
    ret  # back to the number with the exponent end
.Pxa_sign:  # a bare "e": needs an adjacent sign plus an adjacent INT
    lea rax, [rdi + 32]  # rax = candidate sign token
    cmp qword ptr [rax], 4  # OP kind?
    jne .Pxa_no  # no: no exponent here
    cmp qword ptr [rax + 16], 1  # single-byte operator?
    jne .Pxa_no  # no: no exponent here
    mov r9, [rax + 24]  # r9 = sign text pointer
    mov r10b, [r9]  # r10b = the sign byte
    cmp r10b, 0x2b  # "+"?
    je .Pxa_adj  # yes: check adjacency
    cmp r10b, 0x2d  # "-"?
    jne .Pxa_no  # no: no exponent here
.Pxa_adj:  # a sign byte: it must touch the "e" on the left
    lea r10, [rcx + 1]  # r10 = end of the "e"
    cmp r9, r10  # sign adjacent?
    jne .Pxa_no  # no: no exponent here
    lea r10, [r9 + 1]  # r10 = end of the sign
    lea rax, [rax + 32]  # rax = candidate INT token
    cmp qword ptr [rax], 2  # INT kind?
    jne .Pxa_no  # no: no exponent here
    mov r9, [rax + 24]  # r9 = digit text pointer
    cmp r9, r10  # digits adjacent to the sign?
    jne .Pxa_no  # no: no exponent here
    lea rdx, [rax + 32]  # rdx = cursor past the INT token
    add r9, [rax + 16]  # r9 = end of the digits
    mov rax, r9  # rax = end past the exponent
    ret  # back to the number with the exponent end
.Pxa_no:  # no exponent: rax = 0, rdx = the unchanged candidate
    xor eax, eax  # rax = 0 means none
    ret  # back to the number (rdx already the candidate)
.Pstr_leaf:  # parse a STR literal at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the token
    push r13  # r13 keeps the scan cursor
    push r14  # r14 keeps the content end
    push r15  # placeholder callee-saved
    mov rbx, rdi  # rbx = STR token
    mov r13, [rdi + 24]  # r13 = content pointer
    mov r14, [rdi + 16]  # r14 = content length
    add r14, r13  # r14 = content end
.Pstr_scan:  # hunt risky escapes (backslash-u/U/x/N decodes past ASCII)
    cmp r13, r14  # cursor past the content?
    jae .Pstr_done  # yes: the literal is clean
    cmp byte ptr [r13], 0x5c  # backslash?
    jne .Pstr_next  # no: an ordinary content byte
    mov al, [r13 + 1]  # al = the escaped byte (exists: no trailing slash)
    cmp al, 0x75  # "u"?
    je .Pstr_unsup  # yes: possible non-ASCII decode, refuse
    cmp al, 0x55  # "U"?
    je .Pstr_unsup  # yes: possible non-ASCII decode, refuse
    cmp al, 0x78  # "x"?
    je .Pstr_unsup  # yes: possible non-ASCII decode, refuse
    cmp al, 0x4e  # "N"?
    je .Pstr_unsup  # yes: possible non-ASCII decode, refuse
    add r13, 2  # past both bytes
    jmp .Pstr_scan  # check the next byte
.Pstr_next:  # one ordinary content byte
    inc r13  # past it
    jmp .Pstr_scan  # check the next byte
.Pstr_done:  # the literal is clean: build the STR node
    mov eax, [rbx + 8]  # eax = token line (low half of info)
    mov rsi, rax  # rsi = line for the STR node
    mov rdi, 17  # rdi = tag STR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = STR node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = content pointer
    mov [rax + 24], rcx  # child 0 = content pointer
    mov rcx, [rbx + 16]  # rcx = content length
    mov [rax + 32], rcx  # child 1 = content length
    lea rdx, [rbx + 32]  # rdx = cursor past the STR
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the STR node
.Pstr_unsup:  # a risky escape at r13 in the token at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pparen:  # "(" at rdi: grouped, tuple, or generator (refused)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the element node
    push r15  # r15 keeps the TUPLE node
    lea rbx, [rdi + 32]  # rbx = cursor past "("
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppar_expr  # no: an expression starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppar_expr  # no: an expression starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Ppar_expr  # no: an expression starts here
    mov eax, [rdi + 8]  # eax = open-paren line (low half of info)
    mov rsi, rax  # rsi = line for the TUPLE node
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = empty TUPLE node (rbx survives)
    add rbx, 32  # rbx = cursor past ")"
    mov rdx, rbx  # rdx = cursor past ")"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the empty tuple
.Ppar_expr:  # one expression at rbx: grouped, tuple, or generator
    mov rdi, rbx  # rdi = cursor for the expression
    call .Pexpr  # rax = element, rdx = cursor past it
    test rax, rax  # expression refused?
    jz .Ppar_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = element node
    mov rbx, rdx  # rbx = cursor after the expression
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Ppar_after  # no: tuple, grouped, or junk
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jnz .Ppar_unsup  # yes: generator expressions are refused
    jmp .Ppar_after  # no: tuple, grouped, or junk
.Ppar_after:  # element done at rbx: check ",", ")", or junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppar_bad  # no: junk inside the parens
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppar_bad  # no: junk inside the parens
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Ppar_tuple  # yes: a tuple starts here
    cmp al, 0x29  # ")" close paren?
    je .Ppar_single  # yes: a grouped expression
    jmp .Ppar_bad  # anything else: junk inside the parens
.Ppar_single:  # a grouped expression: r14 holds it, rbx sits on ")"
    mov rax, r14  # rax = the expression
    add rbx, 32  # rbx = cursor past ")"
    mov rdx, rbx  # rdx = cursor past ")"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the expression
.Ppar_tuple:  # "," at rbx: r14 = first element, collect the rest
    call .Ptmp_mark  # rax = temp depth for the elements
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = first element
    call .Ptmp_push  # stash it above the mark
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppar_loop  # no: an element starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppar_loop  # no: an element starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Ppar_tup_build  # yes: trailing comma, tuple ends here
    jmp .Ppar_loop  # anything else: an element starts here
.Ppar_loop:  # one more element at rbx
    mov rdi, rbx  # rdi = cursor for the element
    call .Pexpr  # rax = element, rdx = cursor past it
    test rax, rax  # element refused?
    jz .Ppar_fail  # yes: unwind with 0 (rdx already the offender)
    mov rdi, rax  # rdi = element node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the element
    cmp qword ptr [rbx], 1  # NAME kind (a stray "for")?
    jne .Ppar_sep  # no: check the separator
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jnz .Ppar_unsup  # yes: generators are refused even after commas
    jmp .Ppar_sep  # no: check the separator
.Ppar_sep:  # separator at rbx: "," continues, ")" ends, else junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppar_bad  # no: junk inside the parens
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppar_bad  # no: junk inside the parens
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Ppar_comma  # yes: another element may follow
    cmp al, 0x29  # ")" close paren?
    je .Ppar_tup_build  # yes: the tuple ends here
    jmp .Ppar_bad  # anything else: junk inside the parens
.Ppar_comma:  # "," at rbx: trailing ")" ends, else another element
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ppar_loop  # no: an element starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ppar_loop  # no: an element starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Ppar_tup_build  # yes: trailing comma, tuple ends here
    jmp .Ppar_loop  # anything else: an element starts here
.Ppar_tup_build:  # elements collected above r13: wrap in TUPLE
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = element count
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first element node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-element line (low half of info)
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = element count
    call .Palloc  # rax = TUPLE node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Ppar_fill:  # copy one element per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Ppar_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = element node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = element
    inc r14  # next slot
    jmp .Ppar_fill  # fill it
.Ppar_filled:  # tuple complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = TUPLE node
    add rbx, 32  # rbx = cursor past ")"
    mov rdx, rbx  # rdx = cursor past ")"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the tuple
.Ppar_unsup:  # a generator "for" at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Ppar_bad:  # junk in the parens at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Ppar_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Plist_disp:  # "[" at rdi: list display or comprehension
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14d keeps the pre-element serial
    push r15  # r15 keeps the LIST node
    lea rbx, [rdi + 32]  # rbx = cursor past "["
    mov r14d, [rip + comp_serial]  # r14d = builds before the element
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_expr  # no: an element starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_expr  # no: an element starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    jne .Plist_expr  # no: an element starts here
    mov eax, [rdi + 8]  # eax = open-bracket line (low half of info)
    mov rsi, rax  # rsi = line for the LIST node
    mov rdi, 27  # rdi = tag LIST
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = empty LIST node (rbx survives)
    add rbx, 32  # rbx = cursor past "]"
    mov rdx, rbx  # rdx = cursor past "]"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the empty list
.Plist_expr:  # one element at rbx: display, comprehension, or junk
    mov rdi, rbx  # rdi = cursor for the element
    call .Pexpr  # rax = element, rdx = cursor past it
    test rax, rax  # element refused?
    jz .Plist_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = element node
    mov rbx, rdx  # rbx = cursor after the element
    cmp qword ptr [rbx], 1  # NAME kind (a "for")?
    jne .Plist_after  # no: display items or junk
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jz .Plist_after  # no: display items or junk
    mov r10d, r14d  # r10d = pre-element serial for the nesting check
    lea rdi, [rbx + 32]  # rdi = cursor past "for"
    call .Pcomp_tail  # rax = COMP node, rdx = cursor past the generator
    test rax, rax  # generator refused?
    jz .Plist_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 keeps the COMP node (rax dies at the checks below)
    mov rbx, rdx  # rbx = cursor after the generator
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_bad  # no: junk after the generator
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_bad  # no: junk after the generator
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    jne .Plist_bad  # no: junk after the generator
    add rbx, 32  # rbx = cursor past "]"
    mov eax, [r15 + 8]  # eax = element line (low half of info)
    mov rsi, rax  # rsi = line for the LISTCOMP node
    mov rdi, 33  # rdi = tag LISTCOMP
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = LISTCOMP node (rbx/r13/r15 survive)
    mov [rax + 24], r15  # child 0 = element
    mov [rax + 32], r13  # child 1 = generator
    inc qword ptr [rip + comp_serial]  # one more comprehension built
    mov rdx, rbx  # rdx = cursor past "]"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the comprehension
.Plist_after:  # element done at rbx: check ",", "]", or junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_bad  # no: junk inside the brackets
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_bad  # no: junk inside the brackets
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Plist_items  # yes: a display starts here
    cmp al, 0x5d  # "]" close bracket?
    je .Plist_single  # yes: a one-element display
    jmp .Plist_bad  # anything else: junk inside the brackets
.Plist_single:  # a one-element display: r15 holds it, rbx sits on "]"
    mov eax, [r15 + 8]  # eax = element line (low half of info)
    mov rsi, rax  # rsi = line for the LIST node
    mov rdi, 27  # rdi = tag LIST
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = LIST node (rbx/r15 survive)
    mov [rax + 24], r15  # child 0 = element
    add rbx, 32  # rbx = cursor past "]"
    mov rdx, rbx  # rdx = cursor past "]"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the display
.Plist_items:  # "," at rbx: r15 = first element, collect the rest
    call .Ptmp_mark  # rax = temp depth for the elements
    mov r13, rax  # r13 = mark
    mov rdi, r15  # rdi = first element
    call .Ptmp_push  # stash it above the mark
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_loop  # no: an element starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_loop  # no: an element starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    je .Plist_build  # yes: trailing comma, display ends here
    jmp .Plist_loop  # anything else: an element starts here
.Plist_loop:  # one more element at rbx
    cmp qword ptr [rbx], 1  # NAME kind (a stray "for")?
    jne .Plist_elem  # no: an element starts here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jnz .Plist_unsup  # yes: only one generator, up front
    jmp .Plist_elem  # no: an element starts here
.Plist_elem:  # a display element at rbx: parse and stash it
    mov rdi, rbx  # rdi = cursor for the element
    call .Pexpr  # rax = element, rdx = cursor past it
    test rax, rax  # element refused?
    jz .Plist_fail  # yes: unwind with 0 (rdx already the offender)
    mov rdi, rax  # rdi = element node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the element
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_bad  # no: junk inside the brackets
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_bad  # no: junk inside the brackets
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Plist_comma  # yes: another element may follow
    cmp al, 0x5d  # "]" close bracket?
    je .Plist_build  # yes: the display ends here
    jmp .Plist_bad  # anything else: junk inside the brackets
.Plist_comma:  # "," at rbx: trailing "]" ends, else another element
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Plist_loop  # no: an element starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Plist_loop  # no: an element starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    je .Plist_build  # yes: trailing comma, display ends here
    jmp .Plist_loop  # anything else: an element starts here
.Plist_build:  # elements collected above r13: wrap in LIST
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = element count
    mov r15, rax  # r15 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first element node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-element line (low half of info)
    mov rdi, 27  # rdi = tag LIST
    xor edx, edx  # rdx = aux 0
    mov rcx, r15  # rcx = element count
    call .Palloc  # rax = LIST node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Plist_fill:  # copy one element per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Plist_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = element node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = element
    inc r14  # next slot
    jmp .Plist_fill  # fill it
.Plist_filled:  # display complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = LIST node
    add rbx, 32  # rbx = cursor past "]"
    mov rdx, rbx  # rdx = cursor past "]"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the display
.Plist_unsup:  # a second "for" at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Plist_bad:  # junk at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Plist_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pdict_disp:  # "{" at rdi: dict display or comprehension (set refused)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14d keeps the pre-key serial
    push r15  # r15 keeps a working node
    lea rbx, [rdi + 32]  # rbx = cursor past "{"
    mov r14d, [rip + comp_serial]  # r14d = builds before the key
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_key  # no: a key starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_key  # no: a key starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x7d  # "}" close brace?
    jne .Pdict_key  # no: a key starts here
    mov eax, [rdi + 8]  # eax = open-brace line (low half of info)
    mov rsi, rax  # rsi = line for the DICT node
    mov rdi, 29  # rdi = tag DICT
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = empty DICT node (rbx survives)
    add rbx, 32  # rbx = cursor past "}"
    mov rdx, rbx  # rdx = cursor past "}"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the empty dict
.Pdict_key:  # one key at rbx: dict pair, comprehension, set, or junk
    mov rdi, rbx  # rdi = cursor for the key
    call .Pexpr  # rax = key, rdx = cursor past it
    test rax, rax  # key refused?
    jz .Pdict_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = key node
    mov rbx, rdx  # rbx = cursor after the key
    cmp qword ptr [rbx], 1  # NAME kind (a "for": set comprehension)?
    jne .Pdict_after  # no: pairs or junk
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jnz .Pdict_unsup  # yes: set comprehensions are refused
    jmp .Pdict_after  # no: pairs or junk
.Pdict_unsup:  # a set shape at rbx: sets are refused
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdict_after:  # key done at rbx: check ":", ",", "}", or junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_bad  # no: junk inside the braces
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_bad  # no: junk inside the braces
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Pdict_value  # yes: a pair starts here
    cmp al, 0x2c  # "," comma?
    je .Pdict_set  # yes: a set display, refused
    cmp al, 0x7d  # "}" close brace?
    je .Pdict_set  # yes: a one-element set, refused
    jmp .Pdict_bad  # anything else: junk inside the braces
.Pdict_set:  # a set display at rbx: sets are refused
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdict_value:  # ":" at rbx: r15 = key, parse the value
    add rbx, 32  # rbx = cursor past ":"
    mov rdi, rbx  # rdi = cursor for the value
    call .Pexpr  # rax = value, rdx = cursor past it
    test rax, rax  # value refused?
    jz .Pdict_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 = value node (r14d serial stays intact)
    mov rbx, rdx  # rbx = cursor after the value
    cmp qword ptr [rbx], 1  # NAME kind (a "for": dict comprehension)?
    jne .Pdict_vafter  # no: pairs or junk
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jz .Pdict_vafter  # no: pairs or junk
    mov eax, [rip + comp_serial]  # eax = builds so far
    cmp eax, r14d  # nested comprehension inside the key or value?
    jne .Pdict_nested  # yes: the parts hid a builder, refuse
    cmp qword ptr [rip + comp_depth], 0  # already inside a comprehension?
    jne .Pdict_nested  # yes: comprehensions never nest
    mov r10d, r14d  # r10d = pre-key serial for the nesting check
    lea rdi, [rbx + 32]  # rdi = cursor past "for"
    call .Pcomp_tail  # rax = COMP node, rdx = cursor past the generator
    test rax, rax  # generator refused?
    jz .Pdict_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 keeps the COMP node (serial no longer needed)
    mov rbx, rdx  # rbx = cursor after the generator
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_bad  # no: junk after the generator
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_bad  # no: junk after the generator
    mov rcx, [rbx + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x7d  # "}" close brace?
    jne .Pdict_bad  # no: junk after the generator
    add rbx, 32  # rbx = cursor past "}"
    mov eax, [r15 + 8]  # eax = key line (low half of info)
    mov rsi, rax  # rsi = line for the DICTCOMP node
    mov rdi, 34  # rdi = tag DICTCOMP
    xor edx, edx  # rdx = aux 0
    mov rcx, 3  # rcx = three children
    call .Palloc  # rax = DICTCOMP node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = key
    mov [rax + 32], r13  # child 1 = value
    mov [rax + 40], r14  # child 2 = generator
    inc qword ptr [rip + comp_serial]  # one more comprehension built
    mov rdx, rbx  # rdx = cursor past "}"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the comprehension
.Pdict_vafter:  # value done at rbx: check ",", "}", "for" (bad), or junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_bad  # no: junk inside the braces
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_bad  # no: junk inside the braces
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Pdict_pairs  # yes: more pairs start here
    cmp al, 0x7d  # "}" close brace?
    je .Pdict_single  # yes: a one-pair display
    jmp .Pdict_bad  # anything else: junk inside the braces
.Pdict_single:  # a one-pair display: key in r15, value in r13
    mov eax, [r15 + 8]  # eax = key line (low half of info)
    mov rsi, rax  # rsi = line for the PAIR node
    mov rdi, 30  # rdi = tag PAIR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = PAIR node (rbx/r13/r15 survive)
    mov [rax + 24], r15  # child 0 = key
    mov [rax + 32], r13  # child 1 = value
    mov r15, rax  # r15 keeps the PAIR node
    mov eax, [r15 + 8]  # eax = pair line (low half of info)
    mov rsi, rax  # rsi = line for the DICT node
    mov rdi, 29  # rdi = tag DICT
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = DICT node (rbx/r15 survive)
    mov [rax + 24], r15  # child 0 = pair
    add rbx, 32  # rbx = cursor past "}"
    mov rdx, rbx  # rdx = cursor past "}"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the display
.Pdict_pairs:  # "," at rbx: key in r15, value in r13, collect the rest
    call .Ptmp_mark  # rax = temp depth for the pairs
    mov r14, rax  # r14 = mark (serial no longer needed)
    mov eax, [r15 + 8]  # eax = key line (low half of info)
    mov rsi, rax  # rsi = line for the PAIR node
    mov rdi, 30  # rdi = tag PAIR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = PAIR node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = key
    mov [rax + 32], r13  # child 1 = value
    mov rdi, rax  # rdi = PAIR node
    call .Ptmp_push  # stash it above the mark
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_loop  # no: a key starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_loop  # no: a key starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x7d  # "}" close brace?
    je .Pdict_build  # yes: trailing comma, display ends here
    jmp .Pdict_loop  # anything else: a key starts here
.Pdict_loop:  # one more pair at rbx
    cmp qword ptr [rbx], 1  # NAME kind (a stray "for")?
    jne .Pdict_pkey  # no: a key starts here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_for]  # compare against "for"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "for" (rdi survives)
    test eax, eax  # "for"?
    jnz .Pdict_bad  # yes: only one generator, up front
    jmp .Pdict_pkey  # no: a key starts here
.Pdict_pkey:  # a pair key at rbx: parse it
    mov rdi, rbx  # rdi = cursor for the key
    call .Pexpr  # rax = key, rdx = cursor past it
    test rax, rax  # key refused?
    jz .Pdict_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = key node
    mov rbx, rdx  # rbx = cursor after the key
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_bad  # no: junk inside the braces
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_bad  # no: junk inside the braces
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Pdict_bad  # no: junk inside the braces
    add rbx, 32  # rbx = cursor past ":"
    mov rdi, rbx  # rdi = cursor for the value
    call .Pexpr  # rax = value, rdx = cursor past it
    test rax, rax  # value refused?
    jz .Pdict_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the value
    mov r13, rax  # r13 = value node (mark stays in r14)
    mov eax, [r15 + 8]  # eax = key line (low half of info)
    mov rsi, rax  # rsi = line for the PAIR node
    mov rdi, 30  # rdi = tag PAIR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = PAIR node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = key
    mov [rax + 32], r13  # child 1 = value
    mov rdi, rax  # rdi = PAIR node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_bad  # no: junk inside the braces
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_bad  # no: junk inside the braces
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Pdict_comma  # yes: another pair may follow
    cmp al, 0x7d  # "}" close brace?
    je .Pdict_build  # yes: the display ends here
    jmp .Pdict_bad  # anything else: junk inside the braces
.Pdict_comma:  # "," at rbx: trailing "}" ends, else another pair
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdict_loop  # no: a key starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdict_loop  # no: a key starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x7d  # "}" close brace?
    je .Pdict_build  # yes: trailing comma, display ends here
    jmp .Pdict_loop  # anything else: a key starts here
.Pdict_build:  # pairs collected above r14: wrap in DICT
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r14  # rax = pair count
    mov r15, rax  # r15 = count for the node
    mov r13, r14  # r13 = mark (r14 becomes the fill index)
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first pair node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-pair line (low half of info)
    mov rdi, 29  # rdi = tag DICT
    xor edx, edx  # rdx = aux 0
    mov rcx, r15  # rcx = pair count
    call .Palloc  # rax = DICT node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pdict_fill:  # copy one pair per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pdict_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = pair node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = pair
    inc r14  # next slot
    jmp .Pdict_fill  # fill it
.Pdict_filled:  # display complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = DICT node
    add rbx, 32  # rbx = cursor past "}"
    mov rdx, rbx  # rdx = cursor past "}"
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the display
.Pdict_bad:  # junk at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pdict_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pdict_nested:  # a comprehension nested inside the key or value
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Psuite_colon:  # parse ": suite" or ": simple-stmt" at rdi (rdi at ":")
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the statement node
    push r15  # r15 keeps the BLOCK node
    mov r15, rdi  # r15 = colon token (line source for empty blocks)
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Psc_bad  # no: a colon must open the suite
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Psc_bad  # no: a colon must open the suite
    mov rax, [rdi + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Psc_bad  # no: a colon must open the suite
    lea rbx, [rdi + 32]  # rbx = cursor past ":"
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Psc_simple  # no: a same-line simple statement follows
    cmp qword ptr [rbx + 32], 6  # INDENT kind after the newline?
    jne .Psc_bad  # no: an indented block must follow
    lea rbx, [rbx + 64]  # rbx = cursor past NEWLINE INDENT
    call .Ptmp_mark  # rax = temp depth for the statements
    mov r13, rax  # r13 = mark
.Psc_loop:  # one more suite statement at rbx
    cmp qword ptr [rbx], 7  # DEDENT kind?
    je .Psc_build  # yes: the block ends here
    mov rdi, rbx  # rdi = cursor for the statement
    call .Pstmt  # rax = statement, rdx = cursor past it
    test rax, rax  # statement refused?
    jz .Psc_fail  # yes: unwind with 0 (rdx already the offender)
    cmp rax, -1  # bare annotation (no sexp node)?
    je .Psc_next  # yes: advance the cursor, push nothing
    mov rdi, rax  # rdi = statement node
    call .Ptmp_push  # stash it above the mark (rdx cursor survives)
    mov rbx, rdx  # rbx = cursor after the statement
    jmp .Psc_loop  # parse the next statement
.Psc_next:  # a bare `x: T`: the cursor already advanced past NEWLINE
    mov rbx, rdx  # rbx = cursor after the statement
    jmp .Psc_loop  # parse the next statement (push nothing)
.Psc_build:  # statements collected above r13: wrap in BLOCK
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = statement count
    test rax, rax  # any statements?
    jz .Psc_empty  # no: an empty block (unreachable in practice)
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first statement node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-statement line (low half of info)
    jmp .Psc_alloc  # share the BLOCK allocation
.Psc_empty:  # an empty block, lined at the colon (unreachable in practice)
    mov esi, [r15 + 8]  # esi = colon line (low half of info)
    xor r14d, r14d  # r14 = zero children
    jmp .Psc_alloc  # share the BLOCK allocation
.Psc_alloc:  # rsi = line, r14 = count: allocate and fill the BLOCK node
    mov rdi, 1  # rdi = tag BLOCK
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = statement count
    call .Palloc  # rax = BLOCK node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Psc_fill:  # copy one statement per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Psc_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = statement node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = statement
    inc r14  # next slot
    jmp .Psc_fill  # fill it
.Psc_filled:  # block complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = BLOCK node
    add rbx, 32  # rbx = cursor past DEDENT
    mov rdx, rbx  # rdx = cursor past DEDENT
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the compound statement with the block
.Psc_simple:  # a same-line simple statement at rbx (NEWLINE already eaten)
    mov rdi, rbx  # rdi = cursor for the statement
    call .Psimple_stmt  # rax = statement, rdx = cursor past NEWLINE
    test rax, rax  # statement refused?
    jz .Psc_fail  # yes: unwind with 0 (rdx already the offender)
    cmp rax, -1  # bare annotation (no sexp node)?
    je .Psc_simple_empty  # yes: the suite holds only a no-op
    mov r14, rax  # r14 keeps the statement node
    mov rbx, rdx  # rbx = cursor after the statement (past NEWLINE)
    mov eax, [r14 + 8]  # eax = statement line (low half of info)
    mov rsi, rax  # rsi = line for the BLOCK node
    mov rdi, 1  # rdi = tag BLOCK
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = BLOCK node (rbx/r14 survive: callee-saved)
    mov [rax + 24], r14  # child 0 = statement
    mov rdx, rbx  # rdx = cursor (already past NEWLINE)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the compound statement with the block
.Psc_simple_empty:  # `if x: y: int`: the suite spells an empty block
    mov rbx, rdx  # rbx = cursor after the statement (past NEWLINE)
    mov esi, [r15 + 8]  # esi = colon line (low half of info)
    mov rdi, 1  # rdi = tag BLOCK
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = empty BLOCK node (rbx/r15 survive: callee-saved)
    mov rdx, rbx  # rdx = cursor (already past NEWLINE)
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the compound statement with the empty block
.Psc_bad:  # a non-colon at suite entry: r15 holds the colon... no, rdi
    mov rdx, r15  # rdx = the token that should have been a colon
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Psc_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Psimple_stmt:  # parse one simple (non-compound) statement at rdi
    mov rax, 1  # rax = simple-only mode
    mov [rip + simple_only], rax  # forbid compound keywords inside
    call .Pstmt  # rax = statement, rdx = cursor past it
    mov qword ptr [rip + simple_only], 0  # compound keywords allowed again
    ret  # back to the suite with the statement (registers intact)
.Pif:  # "if" at rdi: branch with elif/else
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Pif_simplebad  # yes: compounds never start a simple statement
    lea rdi, [rdi + 32]  # rdi = cursor past "if"
    jmp .Pif_at_test  # parse test/suite/else with a fresh frame
.Pif_simplebad:  # an "if" inside a simple statement at rdi
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pif_at_test:  # test at rdi: parse it, then the suite, then else/elif/empty
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the test node
    push r14  # r14 keeps the then-block
    push r15  # r15 keeps the else-block
    mov rbx, rdi  # rbx = cursor starts at the test
    call .Pexpr_tuple  # rax = test (tuples allowed), rdx = cursor
    test rax, rax  # test refused?
    jz .Pif_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 = test node
    mov rbx, rdx  # rbx = cursor after the test
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = then-block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Pif_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = then-block
    mov rbx, rdx  # rbx = cursor after the block
    cmp qword ptr [rbx], 1  # NAME kind (else or elif)?
    jne .Pif_empty  # no: no else branch
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_else]  # compare against "else"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "else" (rdi survives)
    test eax, eax  # "else"?
    jz .Pif_elif  # no: maybe "elif"
    lea rdi, [rbx + 32]  # rdi = cursor past "else"
    call .Psuite_colon  # rax = else-block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Pif_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = else-block
    mov rbx, rdx  # rbx = cursor after the block
    jmp .Pif_build  # build the IF node
.Pif_elif:  # maybe an "elif" at rbx: recurse for a nested if
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_elif]  # compare against "elif"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "elif" (rdi survives)
    test eax, eax  # "elif"?
    jz .Pif_empty  # no: no else branch
    lea rdi, [rbx + 32]  # rdi = cursor past "elif"
    call .Pif_at_test  # rax = nested IF, rdx = cursor (fresh frame)
    test rax, rax  # nested if refused?
    jz .Pif_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 keeps the nested IF (wrap it in a block next)
    mov rbx, rdx  # rbx = cursor after the nested if
    mov eax, [r15 + 8]  # eax = nested-if line (low half of info)
    mov rsi, rax  # rsi = line for the BLOCK node
    mov rdi, 1  # rdi = tag BLOCK
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = BLOCK node (rbx/r15 survive: callee-saved)
    mov [rax + 24], r15  # child 0 = nested if
    mov r15, rax  # r15 = else-block holding the nested if
    jmp .Pif_build  # build the outer IF node
.Pif_empty:  # no else branch: an empty block lined at the cursor
    mov eax, [rbx + 8]  # eax = cursor line (low half of info)
    mov rsi, rax  # rsi = line for the BLOCK node
    mov rdi, 1  # rdi = tag BLOCK
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = empty BLOCK node (rbx survives)
    mov r15, rax  # r15 = else-block
    jmp .Pif_build  # build the IF node
.Pif_build:  # test in r13, then in r14, else in r15: build the IF node
    mov eax, [r13 + 8]  # eax = test line (low half of info)
    mov rsi, rax  # rsi = line for the IF node
    mov rdi, 5  # rdi = tag IF
    xor edx, edx  # rdx = aux 0
    mov rcx, 3  # rcx = three children
    call .Palloc  # rax = IF node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r13  # child 0 = test
    mov [rax + 32], r14  # child 1 = then-block
    mov [rax + 40], r15  # child 2 = else-block
    mov rdx, rbx  # rdx = cursor after the branch
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the IF node
.Pif_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pwhile:  # "while" at rdi: loop without an else clause
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Pwhile_simplebad  # yes: compounds never start a simple statement
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the test node
    push r14  # r14 keeps the body block
    push r15  # r15 keeps the WHILE node
    lea rbx, [rdi + 32]  # rbx = cursor past "while"
    mov rdi, rbx  # rdi = cursor for the test
    call .Pexpr_tuple  # rax = test (tuples allowed), rdx = cursor
    test rax, rax  # test refused?
    jz .Pwhile_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 = test node
    mov rbx, rdx  # rbx = cursor after the test
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = body-block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Pwhile_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = body-block
    mov rbx, rdx  # rbx = cursor after the block
    cmp qword ptr [rbx], 1  # NAME kind (a stray "else")?
    jne .Pwhile_build  # no: the loop ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_else]  # compare against "else"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "else" (rdi survives)
    test eax, eax  # "else"?
    jz .Pwhile_build  # no: the loop ends here
    mov rdx, rbx  # yes: rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported" (while-else)
.Pwhile_build:  # test in r13, body in r14: build the WHILE node
    mov eax, [r13 + 8]  # eax = test line (low half of info)
    mov rsi, rax  # rsi = line for the WHILE node
    mov rdi, 6  # rdi = tag WHILE
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = WHILE node (rbx/r13/r14 survive)
    mov [rax + 24], r13  # child 0 = test
    mov [rax + 32], r14  # child 1 = body
    mov rdx, rbx  # rdx = cursor after the loop
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the WHILE node
.Pwhile_simplebad:  # a "while" inside a simple statement at rdi
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pwhile_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pfor:  # "for" at rdi: iteration without an else clause
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Pfor_simplebad  # yes: compounds never start a simple statement
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the target node
    push r14  # r14 keeps the iterable node
    push r15  # r15 keeps the FOR node
    lea rbx, [rdi + 32]  # rbx = cursor past "for"
    mov rdi, rbx  # rdi = cursor for the target
    call .Pfor_target  # rax = target, rdx = cursor past it
    test rax, rax  # target refused?
    jz .Pfor_fail  # yes: unwind with 0 (rdx already the offender)
    mov r13, rax  # r13 = target node
    mov rbx, rdx  # rbx = cursor after the target
    cmp qword ptr [rbx], 1  # NAME kind ("in")?
    jne .Pfor_bad  # no: "in" must follow the target
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_in]  # compare against "in"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "in" (rdi survives)
    test eax, eax  # "in"?
    jz .Pfor_bad  # no: "in" must follow the target
    add rbx, 32  # rbx = cursor past "in"
    mov rdi, rbx  # rdi = cursor for the iterable
    call .Pexpr_tuple  # rax = iterable (tuples allowed), rdx = cursor
    test rax, rax  # iterable refused?
    jz .Pfor_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = iterable node
    mov rbx, rdx  # rbx = cursor after the iterable
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = body-block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Pfor_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = body-block
    mov rbx, rdx  # rbx = cursor after the block
    cmp qword ptr [rbx], 1  # NAME kind (a stray "else")?
    jne .Pfor_build  # no: the loop ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_else]  # compare against "else"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "else" (rdi survives)
    test eax, eax  # "else"?
    jz .Pfor_build  # no: the loop ends here
    mov rdx, rbx  # yes: rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported" (for-else)
.Pfor_build:  # target in r13, iterable in r14, body in r15: build FOR
    mov eax, [r13 + 8]  # eax = target line (low half of info)
    mov rsi, rax  # rsi = line for the FOR node
    mov rdi, 7  # rdi = tag FOR
    xor edx, edx  # rdx = aux 0
    mov rcx, 3  # rcx = three children
    call .Palloc  # rax = FOR node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r13  # child 0 = target
    mov [rax + 32], r14  # child 1 = iterable
    mov [rax + 40], r15  # child 2 = body
    mov rdx, rbx  # rdx = cursor after the loop
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the FOR node
.Pfor_simplebad:  # a "for" inside a simple statement at rdi
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pfor_bad:  # junk after the for-target at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pfor_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pdef:  # "def" at rdi: a top-level function definition
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Pdef_simplebad  # yes: compounds never start a simple statement
    cmp qword ptr [rip + func_depth], 0  # already inside a function?
    jne .Pdef_nested  # yes: nested definitions are refused
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the name leaf
    push r15  # r15 keeps the body block
    lea rbx, [rdi + 32]  # rbx = cursor past "def"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pdef_unsup_rbx  # no: a function name must follow
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r14, rax  # r14 keeps the name leaf
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: a parameter list must follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: a parameter list must follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Pdef_bad  # no: a parameter list must follow
    add rbx, 32  # rbx = cursor past "("
    call .Ptmp_mark  # rax = temp depth for the parameters
    mov r13, rax  # r13 = mark
    xor r15d, r15d  # r15d = star-state: 0 positional, 1 keyword-only
    cmp qword ptr [rbx], 4  # OP kind (maybe ")")?
    jne .Pdef_param  # no: a parameter starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_param  # no: a parameter starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pdef_param  # no: a parameter starts here
    add rbx, 32  # yes: rbx = cursor past ")"
    jmp .Pdef_ret  # no parameters: still check for "->"
.Pdef_param:  # one more parameter at rbx (r15d = 0 positional, 1 kwonly)
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_name  # no: a named parameter starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk inside the parameter list
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2a  # "*" star?
    jne .Pdef_bad  # no: junk inside the parameter list
    mov rax, [rbx + 24]  # rax = star text pointer
    inc rax  # rax = where the second star must start (adjacency)
    cmp qword ptr [rbx + 32], 4  # next token an OP too?
    jne .Pdef_star1  # no: a single "*" section
    cmp qword ptr [rbx + 32 + 16], 1  # next single-byte?
    jne .Pdef_star1  # no: a single "*" section
    cmp qword ptr [rbx + 32 + 24], rax  # next text starts right after this star?
    jne .Pdef_star1  # no: spaced stars are one section (the rest dies below)
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x2a  # next a star too ("**" kwargs)?
    jne .Pdef_star1  # no: a single "*" section
    cmp qword ptr [rbx + 64], 1  # token past "**" a NAME?
    jne .Pdef_unsup_rbx  # no: "**" needs a name
    mov eax, [rbx + 64 + 8]  # eax = kwarg-name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14/r15 survive)
    mov rcx, [rbx + 64 + 24]  # rcx = kwarg-name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 64 + 16]  # rcx = kwarg-name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r10, rax  # r10 = NAME node (survives the KWARG alloc below)
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 45  # rdi = tag KWARG
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = KWARG node (r10/rbx survive: only rdi/rsi/rdx/rcx/r8/r9 die)
    mov [rax + 24], r10  # child 0 = name
    mov rdi, rax  # rdi = KWARG node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 96  # rbx = cursor past "**" and the name
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: junk after "**kw"
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk after "**kw"
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pdef_close  # yes: the list ends here
    cmp byte ptr [rax], 0x3a  # ":" annotation?
    je .Pdef_kwarg_annot  # yes: parse and discard the type
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pdef_bad  # no: "**kw" must be last (trailing comma alone may follow)
    cmp qword ptr [rbx + 32], 4  # token past "," an OP?
    jne .Pdef_bad  # no: "**kw" must be last
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte?
    jne .Pdef_bad  # no: "**kw" must be last
    mov rax, [rbx + 32 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pdef_bad  # no: "**kw" must be last
    add rbx, 64  # rbx = cursor past "," and ")"
    jmp .Pdef_ret  # trailing comma: still check for "->"
.Pdef_kwarg_annot:  # ":" after **kw: parse and discard the type
    lea rdi, [rbx + 32]  # rdi = cursor past ":"
    call .Pexpr  # rax = type node (discarded), rdx = cursor past it
    test rax, rax  # type refused?
    jz .Pdef_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the type
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: junk after the annotation
    cmp qword ptr [rbx + 16], 1  # single-byte?
    jne .Pdef_bad  # no: junk after the annotation
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pdef_close  # yes: the list ends here
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pdef_bad  # kwargs stay last: only ")" or a trailing comma may follow
    cmp qword ptr [rbx + 32], 4  # token past "," an OP?
    jne .Pdef_bad  # no: "**kw" must be last
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte?
    jne .Pdef_bad  # no: "**kw" must be last
    mov rax, [rbx + 32 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pdef_bad  # no: "**kw" must be last
    add rbx, 64  # rbx = cursor past "," and ")"
    jmp .Pdef_ret  # the list ends here: still check for "->"
.Pdef_star1:  # a single "*" section at rbx (r15d still 0: no star seen yet)
    cmp r15d, 1  # already past a star?
    je .Pdef_bad  # yes: two star sections is junk
    cmp qword ptr [rbx + 32], 1  # token past "*" a NAME?
    jne .Pdef_starbare  # no: maybe a bare "*" before ","
    mov eax, [rbx + 32 + 8]  # eax = vararg-name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14/r15 survive)
    mov rcx, [rbx + 32 + 24]  # rcx = vararg-name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 32 + 16]  # rcx = vararg-name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r10, rax  # r10 = NAME node (survives the VARARG alloc below)
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 41  # rdi = tag VARARG
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = VARARG node (r10/rbx survive)
    mov [rax + 24], r10  # child 0 = name
    mov rdi, rax  # rdi = VARARG node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 64  # rbx = cursor past "*" and the name
    mov r15d, 1  # star seen: the rest are keyword-only
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: junk after "*args"
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk after "*args"
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    je .Pdef_comma  # yes: more parameters may follow
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pdef_close  # yes: the list ends here
    cmp byte ptr [rax], 0x3a  # ":" annotation?
    je .Pdef_star_annot  # yes: parse and discard the type
    jmp .Pdef_bad  # anything else: junk after "*args"
.Pdef_star_annot:  # ":" after *args: parse and discard the type
    lea rdi, [rbx + 32]  # rdi = cursor past ":"
    call .Pexpr  # rax = type node (discarded), rdx = cursor past it
    test rax, rax  # type refused?
    jz .Pdef_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the type
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: junk after the annotation
    cmp qword ptr [rbx + 16], 1  # single-byte?
    jne .Pdef_bad  # no: junk after the annotation
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    je .Pdef_comma  # yes: more parameters may follow
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pdef_close  # yes: the list ends here
    jmp .Pdef_bad  # anything else: junk after the annotation
.Pdef_starbare:  # a bare "*" at rbx: the next token decides
    cmp qword ptr [rbx + 32], 4  # token past "*" an OP?
    jne .Pdef_bad  # no: a bare "*" needs a "," (a name took the VARARG path)
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte?
    jne .Pdef_bad  # no: a bare "*" needs a ","
    mov rax, [rbx + 32 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    je .Pdef_starbare_plain  # yes: build the STAR node below
    jmp .Pdef_bad  # no: a bare "*" needs a "," (CPython also rejects "*:")
.Pdef_starbare_plain:  # "," follows the star: line comes from the "*" token
    mov eax, [rbx + 8]  # eax = star line (low half of info)
    mov rsi, rax  # rsi = line for the STAR node
    add rbx, 64  # rbx = cursor past "*" and ","
    jmp .Pdef_star_build  # share the STAR node build below
.Pdef_star_build:  # rsi = star line: build the STAR node
    mov rdi, 42  # rdi = tag STAR
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = STAR node (rbx/r13/r14/r15 survive)
    mov rdi, rax  # rdi = STAR node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    mov r15d, 1  # star seen: the rest are keyword-only
    jmp .Pdef_param  # another parameter starts here
.Pdef_name:  # a named parameter at rbx (NAME kind)
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14/r15 survive)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    cmp qword ptr [rbx + 32], 4  # token past the name an OP?
    jne .Pdef_bad  # no: junk inside the parameter list
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk inside the parameter list
    mov rcx, [rbx + 32 + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x3d  # "=" default?
    je .Pdef_default  # yes: parse the default value
    cmp byte ptr [rcx], 0x2f  # "/" positional-only?
    je .Pdef_unsup_rbx  # yes: positional-only params are refused
    cmp byte ptr [rcx], 0x2a  # "*" star?
    je .Pdef_unsup_rbx  # yes: starred parameters need a "," first
    cmp byte ptr [rcx], 0x2c  # "," comma?
    je .Pdef_name_comma  # yes: a plain parameter
    cmp byte ptr [rcx], 0x29  # ")" close paren?
    je .Pdef_name_close  # yes: the list ends here
    cmp byte ptr [rcx], 0x3a  # ":" annotation?
    je .Pdef_name_annot  # yes: parse and discard the type
    jmp .Pdef_bad  # anything else: junk inside the parameter list
.Pdef_name_comma:  # a plain named parameter, "," follows at rbx+32
    cmp r15d, 1  # past the star?
    je .Pdef_kwonly_push  # yes: wrap the NAME in KWONLY first
    mov rdi, rax  # rdi = NAME node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 64  # rbx = cursor past the name and ","
    jmp .Pdef_param  # another parameter starts here
.Pdef_kwonly_push:  # a plain keyword-only name in rax: wrap and stash
    mov r10, rax  # r10 = NAME node (survives the KWONLY alloc below)
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 43  # rdi = tag KWONLY
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = KWONLY node (r10/rbx survive)
    mov [rax + 24], r10  # child 0 = name
    mov rdi, rax  # rdi = KWONLY node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 64  # rbx = cursor past the name and ","
    jmp .Pdef_param  # another parameter starts here
.Pdef_name_close:  # a plain named parameter, ")" follows at rbx+32
    cmp r15d, 1  # past the star?
    je .Pdef_kwonly_close  # yes: wrap the NAME in KWONLY first
    mov rdi, rax  # rdi = NAME node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 64  # rbx = cursor past the name and ")"
    jmp .Pdef_ret  # the list ends here: still check for "->"
.Pdef_kwonly_close:  # a plain keyword-only name in rax at the end: wrap it
    mov r10, rax  # r10 = NAME node (survives the KWONLY alloc below)
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 43  # rdi = tag KWONLY
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = KWONLY node (r10/rbx survive)
    mov [rax + 24], r10  # child 0 = name
    mov rdi, rax  # rdi = KWONLY node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    add rbx, 64  # rbx = cursor past the name and ")"
    jmp .Pdef_ret  # the list ends here: still check for "->"
.Pdef_default:  # "NAME =" at rbx: parse the default value after rbx+64
    push rax  # spill the NAME node (pairs with the pad below)
    sub rsp, 8  # pad: two slots keep calls 16-aligned
    lea rdi, [rbx + 64]  # rdi = cursor past the name and "="
    call .Pexpr  # rax = default value, rdx = cursor past it
    test rax, rax  # value refused?
    jz .Pdef_deffail  # yes: unwind with 0 (pops the spill first)
    mov rbx, rdx  # rbx = cursor after the value
    add rsp, 8  # drop the pad
    pop rdi  # rdi = NAME node again (stack balanced)
    mov r10, rdi  # r10 = NAME node (survives Palloc: only r8/r9 die besides inputs)
    mov r11, rax  # r11 = VALUE node (survives Palloc the same way)
    mov esi, [r10 + 8]  # esi = name line (low half of info)
    cmp r15d, 1  # past the star?
    je .Pdef_makekwdef  # yes: a KWDEFAULT node
    mov rdi, 40  # rdi = tag DEFAULT
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = DEFAULT node (r10/r11/rbx survive)
    mov [rax + 24], r10  # child 0 = name
    mov [rax + 32], r11  # child 1 = value
    mov rdi, rax  # rdi = DEFAULT node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Pdef_default_sep  # check the separator after the default
.Pdef_makekwdef:  # a keyword-only default: NAME in r10, VALUE in r11
    mov rdi, 44  # rdi = tag KWDEFAULT
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = KWDEFAULT node (r10/r11/rbx survive)
    mov [rax + 24], r10  # child 0 = name
    mov [rax + 32], r11  # child 1 = value
    mov rdi, rax  # rdi = KWDEFAULT node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Pdef_default_sep  # check the separator after the default
.Pdef_deffail:  # a default value refused: drop the spills, unwind with 0
    add rsp, 8  # drop the pad
    pop rax  # drop the NAME spill (rdx already the offender)
    jmp .Pdef_fail  # unwind with 0 (frame pushes restored there)
.Pdef_default_sep:  # separator at rbx after a default value: "," or ")"
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_bad  # no: junk after the default
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk after the default
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    je .Pdef_comma  # yes: another parameter may follow
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pdef_close  # yes: the list ends here
    jmp .Pdef_bad  # anything else: junk after the default
.Pdef_name_annot:  # ":" at rbx+32 (after NAME at rbx): parse and discard the type
    push rax  # spill the NAME node (pairs with the pad below)
    sub rsp, 8  # pad: keep calls 16-aligned
    lea rdi, [rbx + 64]  # rdi = cursor past the name and ":"
    call .Pexpr  # rax = type node (discarded), rdx = cursor past it
    test rax, rax  # type refused?
    jz .Pdef_adeffail  # yes: unwind with 0 (pops the spill first)
    mov rbx, rdx  # rbx = cursor after the type
    add rsp, 8  # drop the pad
    pop rax  # rax = NAME node again
    sub rbx, 32  # rbx = operator minus one token: re-dispatch below
    jmp .Pdef_annot_sep  # share the post-annotation operator check
.Pdef_adeffail:  # annotation refused: drop the spills, unwind with 0
    add rsp, 8  # drop the pad
    pop rax  # drop the NAME spill (rdx already the offender)
    jmp .Pdef_fail  # unwind with 0 (frame pushes restored there)
.Pdef_annot_sep:  # operator at rbx+32 after an annotation, NAME node in rax
    cmp qword ptr [rbx + 32], 4  # OP kind?
    jne .Pdef_bad  # no: junk after the annotation
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk after the annotation
    mov rcx, [rbx + 32 + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x3d  # "=" default?
    je .Pdef_default  # yes: parse the default value (NAME in rax)
    cmp byte ptr [rcx], 0x2f  # "/" positional-only?
    je .Pdef_unsup_rbx  # yes: positional-only params are refused
    cmp byte ptr [rcx], 0x2c  # "," comma?
    je .Pdef_name_comma  # yes: a plain parameter (kwonly handled inside)
    cmp byte ptr [rcx], 0x29  # ")" close paren?
    je .Pdef_name_close  # yes: the list ends here (kwonly handled inside)
    jmp .Pdef_bad  # anything else: junk after the annotation
.Pdef_comma:  # "," at rbx: trailing ")" ends, else another parameter
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdef_param  # no: a parameter starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_param  # no: a parameter starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pdef_param  # no: a parameter starts here
    jmp .Pdef_close  # yes: trailing comma, the list ends here
.Pdef_close:  # ")" at rbx: the parameter list ends here
    add rbx, 32  # rbx = cursor past ")"
.Pdef_ret:  # cursor past ")": maybe a "->" return annotation
    cmp qword ptr [rbx], 4  # OP kind (maybe "->")?
    jne .Pdef_colon  # no: parse the colon and the body
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdef_colon  # no: parse the colon and the body
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2d  # "-" minus (maybe "->")?
    jne .Pdef_colon  # no: parse the colon and the body
    cmp qword ptr [rbx + 32], 4  # OP kind next?
    jne .Pdef_bad  # no: junk after ")"
    cmp qword ptr [rbx + 32 + 16], 1  # single-byte operator?
    jne .Pdef_bad  # no: junk after ")"
    mov rax, [rbx + 32 + 24]  # rax = next operator text pointer
    cmp byte ptr [rax], 0x3e  # ">" close angle (the "->" second half)?
    jne .Pdef_bad  # no: junk after ")"
    mov rax, [rbx + 24]  # rax = minus text pointer
    inc rax  # rax = where ">" must start (like "**" adjacency)
    cmp qword ptr [rbx + 32 + 24], rax  # adjacent?
    jne .Pdef_bad  # no: "def f() - > x:" is not "->", like CPython
    lea rdi, [rbx + 64]  # rdi = cursor past "->"
    call .Pexpr  # rax = return-type node (discarded), rdx = cursor past it
    test rax, rax  # type refused?
    jz .Pdef_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the type
    jmp .Pdef_colon  # parse the colon and the body
.Pdef_colon:  # parameters collected above r13: colon, then the body
    mov rdi, rbx  # rdi = cursor at the colon
    inc qword ptr [rip + func_depth]  # one function deeper
    call .Psuite_colon  # rax = body-block, rdx = cursor past it
    dec qword ptr [rip + func_depth]  # back to the outer depth
    test rax, rax  # block refused?
    jz .Pdef_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = body-block
    mov rbx, rdx  # rbx = cursor after the block
    push r14  # spill the name leaf (pairs with the body spill below)
    push r15  # spill the body block (seven pushes: calls stay aligned)
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = parameter count
    lea rcx, [rax + 2]  # rcx = name plus body plus parameters
    mov rax, [rsp + 8]  # rax = name leaf (below the body spill)
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 8  # rdi = tag DEF
    xor edx, edx  # rdx = aux 0
    call .Palloc  # rax = DEF node (stack spills survive: untouched)
    pop r15  # r15 = body block again
    pop r14  # r14 = name leaf again
    mov [rax + 24], r14  # child 0 = name
    mov [rax + 32], r15  # child 1 = body
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = parameter index (the node itself counts)
.Pdef_fill:  # copy one parameter per pass (children past the first two)
    lea rcx, [r14 + 2]  # rcx = child index (past name and body)
    cmp rcx, [r15 + 16]  # index past the children?
    jae .Pdef_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = parameter index
    call .Ptmp_get  # rax = parameter node (leaf: regs survive)
    mov [r15 + 24 + rcx*8], rax  # child[index] = parameter
    inc r14  # next parameter
    jmp .Pdef_fill  # fill it
.Pdef_filled:  # definition complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = DEF node
    mov rdx, rbx  # rdx = cursor after the block
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the DEF node
.Pdef_nested:  # a "def" inside a function at rdi (no frame yet)
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdef_simplebad:  # a "def" inside a simple statement at rdi (no frame yet)
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pdef_unsup_rbx:  # a refused "def" shape at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdef_bad:  # junk in the header at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pdef_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pclass:  # "class" at rdi: a minimal user-defined class (any number of bases)
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Pclass_simplebad  # yes: compounds never start a simple statement
    cmp qword ptr [rip + func_depth], 0  # already inside a function?
    jne .Pclass_nested  # yes: nested classes are refused
    cmp qword ptr [rip + class_depth], 0  # already inside a class?
    jne .Pclass_nested  # yes: nested classes are refused
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the base node under construction
    push r14  # r14 keeps the name leaf
    push r15  # r15 keeps the body block
    call .Ptmp_mark  # rax = temp depth for the base list
    push rax  # mark on the machine stack (r12 is the array end here)
    xor r13d, r13d  # no base yet
    lea rbx, [rdi + 32]  # rbx = cursor past "class"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pclass_unsup_rbx  # no: a class name must follow
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r14, rax  # r14 keeps the name leaf
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 4  # OP kind (maybe "(")?
    jne .Pclass_colon  # no: a colon must follow the name
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_colon  # no: a colon must follow the name
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Pclass_colon  # no: a colon must follow the name
    add rbx, 32  # rbx = cursor past "("
    cmp qword ptr [rbx], 4  # OP kind (maybe ")")?
    jne .Pclass_base  # no: a base name may follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_base  # no: a base name may follow (junk refuses there)
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pclass_base  # no: a base name may follow (junk refuses there)
    add rbx, 32  # yes: empty parens, rbx = cursor past ")"
    jmp .Pclass_colon  # a colon must follow
.Pclass_base:  # a base at rbx: one plain NAME or dotted chain, then ")"
    cmp qword ptr [rbx], 1  # NAME kind (a base)?
    jne .Pclass_unsup_rbx  # no: stars, calls, and numbers are refused
    mov eax, [rbx + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14 survive: callee-saved)
    mov rcx, [rbx + 24]  # rcx = base text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = base text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r13, rax  # r13 keeps the base node
    add rbx, 32  # rbx = cursor past the base head
.Pclass_dot:  # dotted parts: "." NAME extends the base into an ATTR node
    cmp qword ptr [rbx], 4  # OP kind (maybe ".")?
    jne .Pclass_base_end  # no: the base is complete
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_base_end  # no: the base is complete (junk refuses there)
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    jne .Pclass_base_end  # no: the base is complete (junk refuses there)
    cmp qword ptr [rbx + 32], 1  # NAME kind after the dot?
    jne .Pclass_dot_unsup  # no: a name must follow the dot
    mov eax, [rbx + 32 + 8]  # eax = dotted-part line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14 survive: callee-saved)
    mov rcx, [rbx + 32 + 24]  # rcx = dotted-part text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 32 + 16]  # rcx = dotted-part text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r15, rax  # r15 keeps the dotted-part leaf (body comes later)
    mov eax, [r13 + 8]  # eax = receiver line (low half of info)
    mov rsi, rax  # rsi = line for the ATTR node
    mov rdi, 25  # rdi = tag ATTR
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (receiver, name)
    call .Palloc  # rax = ATTR node (rbx/r13/r14/r15 survive: callee-saved)
    mov [rax + 24], r13  # child 0 = receiver
    mov [rax + 32], r15  # child 1 = dotted-part leaf
    mov r13, rax  # r13 keeps the extended base
    add rbx, 64  # rbx = cursor past ".NAME"
    jmp .Pclass_dot  # another dotted part may follow
.Pclass_base_end:  # one base complete in r13: ")" closes, "," continues the list
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pclass_unsup_rbx  # no: junk after the base
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_unsup_rbx  # no: junk after the base
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Pclass_base_last  # yes: stash the final base and close
    cmp byte ptr [rax], 0x2c  # "," comma?
    jne .Pclass_unsup_rbx  # no: only ")" or "," may follow a base
    mov rdi, r13  # rdi = finished base node
    call .Ptmp_push  # stash it above the mark (leaf: regs survive)
    add rbx, 32  # rbx = cursor past ","
    cmp qword ptr [rbx], 4  # OP kind (maybe ")")?
    jne .Pclass_base  # no: another base name must follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_base  # no: another base name must follow (junk refuses there)
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Pclass_base  # no: another base name must follow (junk refuses there)
    add rbx, 32  # yes: trailing comma, rbx = cursor past ")"
    jmp .Pclass_colon  # a colon must follow
.Pclass_base_last:  # ")" at rbx: stash the final base, close the list
    mov rdi, r13  # rdi = finished base node
    call .Ptmp_push  # stash it above the mark (leaf: regs survive)
    add rbx, 32  # rbx = cursor past ")"
    jmp .Pclass_colon  # a colon must follow
.Pclass_colon:  # cursor at the colon: parse the body suite
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pclass_bad  # no: a colon must open the suite
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pclass_bad  # no: a colon must open the suite
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Pclass_bad  # no: a colon must open the suite
    mov rdi, rbx  # rdi = cursor at the colon
    inc qword ptr [rip + class_depth]  # one class deeper (defs stay allowed)
    call .Psuite_colon  # rax = body-block, rdx = cursor past it
    dec qword ptr [rip + class_depth]  # back to the outer depth
    test rax, rax  # block refused?
    jz .Pclass_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 = body-block
    mov rbx, rdx  # rbx = cursor after the block
    mov rax, [rip + tmp_off]  # rax = temp depth now
    sub rax, [rsp]  # rax = base count above the mark
    mov r10, rax  # r10 = count (mov preserves flags; the setup below clobbers them)
    mov esi, [r14 + 8]  # esi = name line (low half of info)
    mov rdi, 50  # rdi = tag CLASS
    xor edx, edx  # rdx = aux 0
    test r10, r10  # no bases?
    jz .Pclass_alloc2  # yes: two children (name, body)
    cmp r10, 1  # exactly one base?
    je .Pclass_alloc1  # yes: the old three-child (base ...) shape
    lea rcx, [r10 + 2]  # rcx = children (name + bases + body)
    call .Palloc  # rax = CLASS node (r10/r14/r15 survive)
    mov r13, rax  # r13 = CLASS node
    mov [r13 + 24], r14  # child 0 = name
    xor r11d, r11d  # r11 = base index
.Pclass_mfill:  # copy one stashed base pointer per pass
    cmp r11, r10  # index past the bases?
    jae .Pclass_mfilled  # no: every base copied
    mov rdi, [rsp]  # rdi = mark (machine-stack top)
    mov rsi, r11  # rsi = index
    call .Ptmp_get  # rax = base node (leaf: regs survive)
    mov [r13 + 32 + r11*8], rax  # child[index+1] = base
    inc r11  # next base
    jmp .Pclass_mfill  # copy it
.Pclass_mfilled:  # every base copied: the body closes the node
    mov [r13 + 32 + r10*8], r15  # child[count+1] = body
    mov rdi, [rsp]  # rdi = mark (machine-stack top)
    call .Ptmp_reset  # forget the stashed base pointers
    mov rax, r13  # rax = CLASS node
    jmp .Pclass_alloc_done  # share the tail
.Pclass_alloc1:  # exactly one base: the old three-child shape
    mov rdi, [rsp]  # rdi = mark (machine-stack top)
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = the base node (leaf: regs survive)
    mov r13, rax  # r13 = base node
    mov rdi, [rsp]  # rdi = mark (machine-stack top)
    call .Ptmp_reset  # forget the stashed base pointer
    mov rax, r14  # rax = name leaf
    mov esi, [rax + 8]  # esi = name line (low half of info)
    mov rdi, 50  # rdi = tag CLASS
    xor edx, edx  # rdx = aux 0
    mov rcx, 3  # rcx = three children (name, base, body)
    call .Palloc  # rax = CLASS node (r13/r14/r15 survive: callee-saved)
    mov [rax + 24], r14  # child 0 = name
    mov [rax + 32], r13  # child 1 = base
    mov [rax + 40], r15  # child 2 = body
    jmp .Pclass_alloc_done  # share the tail
.Pclass_alloc2:  # no base at r13: two children
    mov rcx, 2  # rcx = two children (name, body)
    call .Palloc  # rax = CLASS node (r14/r15 survive: callee-saved)
    mov [rax + 24], r14  # child 0 = name
    mov [rax + 32], r15  # child 1 = body
.Pclass_alloc_done:  # CLASS node in rax, cursor in rbx
    mov rdx, rbx  # rdx = cursor after the block
    add rsp, 8  # drop the mark
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the CLASS node
.Pclass_nested:  # a "class" inside a function or class at rdi (no frame yet)
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pclass_simplebad:  # a "class" inside a simple statement at rdi (no frame yet)
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pclass_unsup_rbx:  # a refused "class" shape at rbx
    mov rdx, rbx  # rdx = offending token
    add rsp, 8  # drop the mark
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pclass_dot_unsup:  # junk after a base dot at rbx+32
    lea rdx, [rbx + 32]  # rdx = offending token (not a name)
    add rsp, 8  # drop the mark
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pclass_bad:  # junk in the header at rbx
    mov rdx, rbx  # rdx = offending token
    add rsp, 8  # drop the mark
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pclass_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    add rsp, 8  # drop the mark
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Preturn:  # "return" at rdi: optional value, functions only
    cmp qword ptr [rip + func_depth], 0  # inside a function?
    jne .Preturn_ok  # yes: returns are allowed here
    mov rdx, rdi  # no: rdx = offending token
    jmp .Pfail_unsup  # refuse with "unsupported" (return outside function)
.Preturn_ok:  # a return inside a function at rdi
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the return token
    push r14  # r14 keeps the value node
    push r15  # placeholder callee-saved
    mov r13, rdi  # r13 = return token for the line number
    lea rbx, [rdi + 32]  # rbx = cursor past "return"
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    je .Preturn_bare  # yes: a bare return
    mov rdi, rbx  # rdi = cursor for the value
    call .Pexpr_tuple  # rax = value (tuples allowed), rdx = cursor
    test rax, rax  # value refused?
    jz .Preturn_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = value node
    mov rbx, rdx  # rbx = cursor after the value
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Preturn_bad  # no: trailing junk after the statement
    mov eax, [r13 + 8]  # eax = return line (low half of info)
    mov rsi, rax  # rsi = line for the RETURN node
    mov rdi, 9  # rdi = tag RETURN
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = RETURN node (rbx/r13/r14 survive)
    mov [rax + 24], r14  # child 0 = value
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the RETURN node
.Preturn_bare:  # a bare return at rbx: no value child
    mov eax, [r13 + 8]  # eax = return line (low half of info)
    mov rsi, rax  # rsi = line for the RETURN node
    mov rdi, 9  # rdi = tag RETURN
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = RETURN node (rbx/r13 survive)
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the bare RETURN node
.Preturn_bad:  # trailing junk at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Preturn_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Ppass:  # "pass" at rdi: a bare pass statement (class bodies only in the frontend)
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Ppass_simple  # yes: same-line suites still parse it (the frontend refuses outside classes)
    lea rbx, [rdi + 32]  # rbx = cursor past "pass"
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Ppass_bad  # no: trailing junk after the statement
    mov eax, [rdi + 8]  # eax = pass line (low half of info)
    mov rsi, rax  # rsi = line for the PASS node
    mov rdi, 52  # rdi = tag PASS
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = PASS node (rbx survives: callee-saved)
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    ret  # back to the caller with the PASS node (no frame used)
.Ppass_simple:  # "pass" inside a same-line simple statement at rdi
    lea rbx, [rdi + 32]  # rbx = cursor past "pass"
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Ppass_bad_simple  # no: trailing junk after the statement
    mov eax, [rdi + 8]  # eax = pass line (low half of info)
    mov rsi, rax  # rsi = line for the PASS node
    mov rdi, 52  # rdi = tag PASS
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = no children
    call .Palloc  # rax = PASS node (rbx survives: callee-saved)
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    ret  # back to the suite with the PASS node
.Ppass_bad:  # trailing junk at rbx (indented block entry, no frame yet)
    mov rdx, rbx  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Ppass_bad_simple:  # trailing junk at rbx (same-line entry, no frame yet)
    mov rdx, rbx  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Pdel:  # "del" at rdi: subscript deletion of one plain index
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the base name leaf
    push r14  # r14 keeps the index node
    push r15  # placeholder callee-saved
    lea rbx, [rdi + 32]  # rbx = cursor past "del"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pdel_unsup  # no: only del d[k] / del a[i] is supported
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r13, rax  # r13 keeps the base name leaf
    add rbx, 32  # rbx = cursor past the name
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdel_unsup  # no: a subscript must follow the name
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdel_unsup  # no: a subscript must follow the name
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5b  # "[" open bracket?
    jne .Pdel_unsup  # no: a subscript must follow the name
    add rbx, 32  # rbx = cursor past "["
    cmp qword ptr [rbx], 4  # OP kind (maybe an absent lower bound)?
    jne .Pdel_expr  # no: a lower-bound expression starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdel_expr  # no: a lower-bound expression starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Pdel_expr  # no: a lower-bound expression starts here
    mov r15, r13  # r15 = base (mirrors .Ppost_sub: base lives in r15)
    xor r13d, r13d  # r13 = 0: no lower bound
    add rbx, 32  # rbx = cursor past ":"
    mov r14, rbx  # r14 = cursor for the slice rest
    jmp .Pdel_rest  # parse the upper bound and step
.Pdel_expr:  # a plain first index at rbx: parse it
    mov rdi, rbx  # rdi = cursor for the index
    call .Pexpr  # rax = index, rdx = cursor past it
    test rax, rax  # index refused?
    jz .Pdel_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = index node
    mov rbx, rdx  # rbx = cursor after the index
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pdel_bad  # no: junk inside the brackets
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pdel_bad  # no: junk inside the brackets
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x5d  # "]" close bracket?
    je .Pdel_close  # yes: a single plain index
    cmp al, 0x3a  # ":" colon?
    je .Pdel_slice  # yes: slice deletion lowers to a slice store of []
    cmp al, 0x2c  # "," comma?
    je .Pdel_unsup  # yes: multiple indices are refused
    jmp .Pdel_bad  # anything else: junk inside the brackets
.Pdel_close:  # "]" at rbx: base in r13, index in r14
    add rbx, 32  # rbx = cursor past "]"
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Pdel_bad  # no: trailing junk after the statement
    mov eax, [r13 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the DEL node
    mov rdi, 10  # rdi = tag DEL
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = DEL node (rbx/r13/r14 survive)
    mov [rax + 24], r13  # child 0 = base name
    mov [rax + 32], r14  # child 1 = index
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the DEL node
.Pdel_slice:  # ":" at rbx with lower bound in r14, base NAME leaf in r13
    mov r15, r13  # r15 = base (mirrors .Ppost_sub: base lives in r15)
    mov r13, r14  # r13 = lower bound node
    add rbx, 32  # rbx = cursor past ":"
    mov r14, rbx  # r14 = cursor for the slice rest
    jmp .Pdel_rest  # share the slice-rest path below
.Pdel_rest:  # slice rest at r14: r13 = lower, r15 = base
    cmp qword ptr [r14], 4  # OP kind?
    jne .Pdel_hi  # no: an upper-bound expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pdel_hi  # no: an upper-bound expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Pdel_step  # yes: no upper bound, parse the step
    cmp al, 0x5d  # "]" close bracket?
    je .Pdel_nostep  # yes: no upper bound and no step
    jmp .Pdel_hi  # anything else: an upper-bound expression starts here
.Pdel_hi:  # an upper bound at r14: parse it
    mov rdi, r14  # rdi = cursor for the bound
    call .Pexpr  # rax = bound, rdx = cursor past it
    test rax, rax  # bound refused?
    jz .Pdel_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rax  # rbx = upper-bound node (cursor lives in r14 below)
    mov r14, rdx  # r14 = cursor after the bound
    cmp qword ptr [r14], 4  # OP kind?
    jne .Pdel_bad  # no: junk inside brackets
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pdel_bad  # no: junk inside brackets
    mov rax, [r14 + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x3a  # ":" colon?
    je .Pdel_step2  # yes: parse the step
    cmp al, 0x5d  # "]" close bracket?
    je .Pdel_nostep2  # yes: no step
    jmp .Pdel_bad  # anything else (a comma mixes tuple and slice): junk
.Pdel_step:  # ":" at r14, no upper bound: parse the step
    add r14, 32  # r14 = cursor past ":"
    xor ebx, ebx  # rbx = 0: no upper bound
    jmp .Pdel_step_bound  # share the step-bound path
.Pdel_step2:  # ":" at r14 with an upper bound in rbx: parse the step
    add r14, 32  # r14 = cursor past ":"
    jmp .Pdel_step_bound  # share the step-bound path
.Pdel_step_bound:  # step bound at r14: rbx = upper (0 absent)
    cmp qword ptr [r14], 4  # OP kind (maybe a missing step)?
    jne .Pdel_step_expr  # no: a step expression starts here
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pdel_step_expr  # no: a step expression starts here
    mov rax, [r14 + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x5d  # "]" close bracket?
    jne .Pdel_step_expr  # no: a step expression starts here
    jmp .Pdel_step_absent  # yes: no step bound
.Pdel_step_expr:  # a step expression at r14: parse it
    mov rdi, r14  # rdi = cursor for the bound
    call .Pexpr  # rax = step, rdx = cursor past it
    test rax, rax  # step refused?
    jz .Pdel_fail  # yes: unwind with 0 (rdx already the offender)
    push rax  # spill the step (validated with rcx below, no call)
    mov r14, rdx  # r14 = cursor after the step
    cmp qword ptr [r14], 4  # OP kind?
    jne .Pdel_pop1_bad  # no: junk inside brackets (one spill to drop)
    cmp qword ptr [r14 + 16], 1  # single-byte operator?
    jne .Pdel_pop1_bad  # no: junk inside brackets
    mov rcx, [r14 + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x5d  # "]" close bracket?
    jne .Pdel_pop1_bad  # no: junk inside brackets
    push r14  # spill the "]" cursor (seven pushes: still aligned)
    jmp .Pdel_build  # share the slice build
.Pdel_pop1_bad:  # one spill to drop before failing at r14
    add rsp, 8  # drop the step spill
    jmp .Pdel_bad  # refuse with "bad token"
.Pdel_step_absent:  # "]" at r14: no step bound
    push 0  # spill step 0 (pairs with the cursor push below)
    push r14  # spill the "]" cursor (seven pushes: still aligned)
    jmp .Pdel_build  # share the slice build
.Pdel_build:  # stack holds [step, cursor]: r15 base, r13 lo, rbx hi
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (stack spills survive: untouched)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov [rax + 40], rbx  # child 2 = upper (0 when absent)
    pop r14  # r14 = "]" cursor
    add r14, 32  # r14 = cursor past "]"
    pop qword ptr [rax + 48]  # child 3 = step (0 when absent)
    mov rbx, rax  # rbx = SLICE node (upper bound dead from here)
    jmp .Pdel_wrap  # wrap the slice in a DEL node
.Pdel_nostep:  # "]" at r14: r13 = lower, r15 = base, no upper, no step
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov qword ptr [rax + 40], 0  # child 2 = no upper bound
    mov qword ptr [rax + 48], 0  # child 3 = no step
    mov rbx, rax  # rbx = SLICE node
    add r14, 32  # r14 = cursor past "]"
    jmp .Pdel_wrap  # wrap the slice in a DEL node
.Pdel_nostep2:  # "]" at r14: rbx = upper, r13 = lower, r15 = base
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the SLICE node
    mov rdi, 32  # rdi = tag SLICE
    xor edx, edx  # rdx = aux 0
    mov rcx, 4  # rcx = four children
    call .Palloc  # rax = SLICE node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base
    mov [rax + 32], r13  # child 1 = lower (0 when absent)
    mov [rax + 40], rbx  # child 2 = upper
    mov qword ptr [rax + 48], 0  # child 3 = no step
    mov rbx, rax  # rbx = SLICE node
    add r14, 32  # r14 = cursor past "]"
    jmp .Pdel_wrap  # wrap the slice in a DEL node
.Pdel_wrap:  # SLICE node in rbx, "]" cursor in r14, base in r15
    cmp qword ptr [r14], 5  # NEWLINE kind?
    jne .Pdel_wrap_bad  # no: trailing junk after the statement
    mov eax, [r15 + 8]  # eax = base line (low half of info)
    mov rsi, rax  # rsi = line for the DEL node
    mov rdi, 10  # rdi = tag DEL
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = DEL node (rbx/r14/r15 survive)
    mov [rax + 24], r15  # child 0 = base name
    mov [rax + 32], rbx  # child 1 = slice
    add r14, 32  # r14 = cursor past NEWLINE
    mov rdx, r14  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the DEL node
.Pdel_wrap_bad:  # junk after the "]" at r14: rbx is dead, reuse it
    mov rbx, r14  # rbx = offending token for the shared fail path
    jmp .Pdel_bad  # refuse with "bad token"
.Pdel_unsup:  # a refused "del" shape at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pdel_bad:  # junk in the deletion at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pdel_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Ptry:  # "try" at rdi: guarded block with one or more handlers
    cmp qword ptr [rip + simple_only], 0  # simple-only mode?
    jne .Ptry_simplebad  # yes: compounds never start a simple statement
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the body block
    push r15  # r15 keeps the TRY node
    lea rbx, [rdi + 32]  # rbx = cursor past "try"
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = body-block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Ptry_fail  # yes: unwind with 0 (rdx already the offender)
    mov r14, rax  # r14 = body-block
    mov rbx, rdx  # rbx = cursor after the block
    call .Ptmp_mark  # rax = temp depth for the handlers
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = body-block
    call .Ptmp_push  # stash it above the mark (first child of TRY)
.Ptry_handler:  # one handler at rbx: "except" [kind] ":" suite
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Ptry_nohandler  # no: handlers end here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_except]  # compare against "except"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for "except" (rdi survives)
    test eax, eax  # "except"?
    jz .Ptry_nohandler  # no: handlers end here
    add rbx, 32  # rbx = cursor past "except"
    cmp qword ptr [rbx], 4  # OP kind (a bare ":" )?
    jne .Ptry_kind  # no: a kind name starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_kind  # no: a kind name starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Ptry_kind  # no: a kind name starts here
    xor r14d, r14d  # r14 = 0: a bare handler catches everything
    jmp .Ptry_colon  # share the colon-and-suite path
.Ptry_kind:  # a handler kind at rbx: a name or a "(...)" tuple
    cmp qword ptr [rbx], 4  # OP kind (a parenthesized tuple)?
    jne .Ptry_name  # no: a single kind name starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_name  # no: a single kind name starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Ptry_name  # no: a single kind name starts here (or refused below)
    jmp .Ptry_tuple  # yes: a tuple of kind names
.Ptry_name:  # a single handler kind at rbx: must name a supported kind
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Ptry_unsup  # no: only bare, named, or tuple handlers exist
    call .Pkind_known  # rax = 1 for a supported kind (rbx survives)
    test eax, eax  # supported?
    jz .Ptry_unsup  # no: only supported kinds catch
    jmp .Ptry_kind_ok  # yes: build its NAME leaf
.Pkind_known:  # rax = 1 when the NAME at rbx names a supported kind
    mov rdi, rbx  # rdi = candidate token (.Ptok_is keeps it)
    lea rsi, [rip + k_Exception]  # compare against "Exception"
    mov edx, 9  # nine bytes
    call .Ptok_is  # rax = 1 for "Exception"
    test eax, eax  # "Exception"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_TypeError]  # compare against "TypeError"
    mov edx, 9  # nine bytes
    call .Ptok_is  # rax = 1 for "TypeError"
    test eax, eax  # "TypeError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_IndexError]  # compare against "IndexError"
    mov edx, 10  # ten bytes
    call .Ptok_is  # rax = 1 for "IndexError"
    test eax, eax  # "IndexError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_KeyError]  # compare against "KeyError"
    mov edx, 8  # eight bytes
    call .Ptok_is  # rax = 1 for "KeyError"
    test eax, eax  # "KeyError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_ValueError]  # compare against "ValueError"
    mov edx, 10  # ten bytes
    call .Ptok_is  # rax = 1 for "ValueError"
    test eax, eax  # "ValueError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_RuntimeError]  # compare against "RuntimeError"
    mov edx, 12  # twelve bytes
    call .Ptok_is  # rax = 1 for "RuntimeError"
    test eax, eax  # "RuntimeError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_ZeroDivisionError]  # compare against "ZeroDivisionError"
    mov edx, 17  # seventeen bytes
    call .Ptok_is  # rax = 1 for "ZeroDivisionError"
    test eax, eax  # "ZeroDivisionError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_OverflowError]  # compare against "OverflowError"
    mov edx, 13  # thirteen bytes
    call .Ptok_is  # rax = 1 for "OverflowError"
    test eax, eax  # "OverflowError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_MemoryError]  # compare against "MemoryError"
    mov edx, 11  # eleven bytes
    call .Ptok_is  # rax = 1 for "MemoryError"
    test eax, eax  # "MemoryError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_RecursionError]  # compare against "RecursionError"
    mov edx, 14  # fourteen bytes
    call .Ptok_is  # rax = 1 for "RecursionError"
    test eax, eax  # "RecursionError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_FileNotFoundError]  # compare against "FileNotFoundError"
    mov edx, 17  # seventeen bytes
    call .Ptok_is  # rax = 1 for "FileNotFoundError"
    test eax, eax  # "FileNotFoundError"?
    jnz .Pkind_yes  # yes: a supported kind
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_NotImplementedError]  # compare against "NotImplementedError"
    mov edx, 19  # nineteen bytes
    call .Ptok_is  # rax = 1 for "NotImplementedError"
    test eax, eax  # "NotImplementedError"?
    jnz .Pkind_yes  # yes: a supported kind
    xor eax, eax  # rax = 0: no supported kind matched
    ret  # back to the handler check (rbx survives: only read)
.Pkind_yes:  # the NAME at rbx is a supported kind
    mov eax, 1  # rax = 1 means known
    ret  # back to the handler check
.Ptry_kind_ok:  # a supported kind at rbx: build its NAME leaf
    mov eax, [rbx + 8]  # eax = kind line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r13/r14 survive)
    mov rcx, [rbx + 24]  # rcx = kind text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = kind text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r14, rax  # r14 keeps the kind leaf
    add rbx, 32  # rbx = cursor past the kind
    jmp .Ptry_colon  # share the colon-and-suite path
.Ptry_tuple:  # "(" at rbx: a tuple of kind names (possibly empty)
    push r12  # r12 keeps the element mark
    add rbx, 32  # rbx = cursor past "("
    cmp qword ptr [rbx], 4  # OP kind (a ")" for the empty tuple)?
    jne .Ptry_tmark  # no: kind names start here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_tmark  # no: kind names start here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Ptry_tmark  # no: kind names start here
    mov eax, [rbx + 8]  # eax = ")" line (low half of info)
    mov rsi, rax  # rsi = line for the TUPLE node
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    xor ecx, ecx  # rcx = zero children (never matches, like CPython)
    call .Palloc  # rax = TUPLE node (rbx/r12 survive: callee-saved)
    mov r14, rax  # r14 keeps the kind tuple
    add rbx, 32  # rbx = cursor past ")"
    pop r12  # restore r12
    jmp .Ptry_colon  # share the colon-and-suite path
.Ptry_tmark:  # first kind name at rbx: mark the element stack
    call .Ptmp_mark  # rax = temp depth for the kind leaves
    mov r12, rax  # r12 = mark
    xor r14d, r14d  # r14 = 0: no comma seen yet
.Ptry_tloop:  # one kind name at rbx: must name a supported kind
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Ptry_tunsup  # no: only kind names live in tuples
    call .Pkind_known  # rax = 1 for a supported kind (rbx/r12/r14 survive)
    test eax, eax  # supported?
    jz .Ptry_tunsup  # no: only supported kinds catch
    mov eax, [rbx + 8]  # eax = kind line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx/r12/r14 survive: callee-saved)
    mov rcx, [rbx + 24]  # rcx = kind text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = kind text length
    mov [rax + 32], rcx  # child 1 = text length
    mov rdi, rax  # rdi = kind leaf
    call .Ptmp_push  # stash it above the mark (rbx/r12/r14 survive)
    add rbx, 32  # rbx = cursor past the kind
    cmp qword ptr [rbx], 4  # OP kind (a "," or ")" )?
    jne .Ptry_tunsup  # no: only a comma or paren may follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_tunsup  # no: only a comma or paren may follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2c  # "," comma?
    je .Ptry_tcomma  # yes: another kind name may follow
    cmp byte ptr [rax], 0x29  # ")" close paren?
    je .Ptry_tend  # yes: the tuple ends here
    jmp .Ptry_tunsup  # no: only a comma or paren may follow
.Ptry_tcomma:  # "," at rbx: a trailing ")" ends, else another kind name
    mov r14d, 1  # r14 = 1: a comma was seen
    add rbx, 32  # rbx = cursor past the comma
    cmp qword ptr [rbx], 4  # OP kind (a trailing ")" )?
    jne .Ptry_tloop  # no: another kind name starts here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_tloop  # no: another kind name starts here
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x29  # ")" close paren?
    jne .Ptry_tloop  # no: another kind name starts here
    jmp .Ptry_tend  # yes: trailing comma, the tuple ends here
.Ptry_tend:  # ")" at rbx: close the tuple (or a parenthesized single)
    add rbx, 32  # rbx = cursor past ")"
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r12  # rax = kind count
    cmp rax, 1  # one kind?
    jne .Ptry_tbuild  # no: wrap every kind in a TUPLE node
    cmp r14d, 0  # comma seen?
    jne .Ptry_tbuild  # yes: "(A,)" is a one-tuple, like CPython
    mov rdi, r12  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = the kind leaf (leaf: regs survive)
    mov r14, rax  # r14 keeps the kind leaf, like .Ptry_kind_ok
    mov rdi, r12  # rdi = mark
    call .Ptmp_reset  # forget the temp pointer
    pop r12  # restore r12
    jmp .Ptry_colon  # share the colon-and-suite path
.Ptry_tbuild:  # kinds collected above r12: wrap them in TUPLE
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r12  # rax = kind count
    mov r14, rax  # r14 = count for the fill loop
    mov rdi, r12  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first kind leaf (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-kind line (low half of info)
    mov rdi, 28  # rdi = tag TUPLE
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = kind count
    call .Palloc  # rax = TUPLE node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Ptry_tfill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Ptry_tfilled  # no: every slot filled
    mov rdi, r12  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = kind leaf (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = kind leaf
    inc r14  # next slot
    jmp .Ptry_tfill  # fill it
.Ptry_tfilled:  # tuple complete
    mov r14, r15  # r14 keeps the kind tuple, like .Ptry_kind_ok
    mov rdi, r12  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    pop r12  # restore r12
    jmp .Ptry_colon  # share the colon-and-suite path
.Ptry_tunsup:  # a refused tuple shape at rbx
    pop r12  # restore r12 (the mark dies with the parse)
    jmp .Ptry_unsup  # refuse with "unsupported"
.Ptry_colon:  # colon at rbx, kind in r14 (0 = bare): parse the suite
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Ptry_unsup  # no: a colon must follow (covers "as")
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_unsup  # no: a colon must follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Ptry_unsup  # no: a colon must follow
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = handler block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Ptry_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 keeps the handler block
    mov rbx, rdx  # rbx = cursor after the block
    mov esi, [r15 + 8]  # esi = block line (low half of info)
    mov rdi, 12  # rdi = tag HANDLER
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = HANDLER node (rbx/r13/r14/r15 survive)
    mov [rax + 24], r14  # child 0 = kind leaf (0 when bare)
    mov [rax + 32], r15  # child 1 = handler block
    mov rdi, rax  # rdi = HANDLER node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    jmp .Ptry_handler  # parse the next handler, if any
.Ptry_nohandler:  # no (more) handlers at rbx: need at least one, then build
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = entries (body plus handlers)
    cmp rax, 1  # body alone?
    je .Ptry_unsup  # yes: try without except is refused
    cmp qword ptr [rbx], 1  # NAME kind (a trailing else/finally)?
    jne .Ptry_build  # no: the statement ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_else]  # compare against "else"
    mov edx, 4  # four bytes
    call .Ptok_is  # rax = 1 for "else" (rdi survives)
    test eax, eax  # "else"?
    jnz .Ptry_else  # yes: parse the clean-path arm
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_finally]  # compare against "finally"
    mov edx, 7  # seven bytes
    call .Ptok_is  # rax = 1 for "finally" (rdi survives)
    test eax, eax  # "finally"?
    jnz .Ptry_unsup  # yes: try-finally is refused
    jmp .Ptry_build  # anything else: the statement ends here
.Ptry_else:  # "else" at rbx: the clean-path arm of a try with handlers
    add rbx, 32  # rbx = cursor past "else"
    cmp qword ptr [rbx], 4  # OP kind (a colon)?
    jne .Ptry_unsup  # no: a colon must follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Ptry_unsup  # no: a colon must follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3a  # ":" colon?
    jne .Ptry_unsup  # no: a colon must follow
    mov rdi, rbx  # rdi = cursor at the colon
    call .Psuite_colon  # rax = else block, rdx = cursor past it
    test rax, rax  # block refused?
    jz .Ptry_fail  # yes: unwind with 0 (rdx already the offender)
    mov r15, rax  # r15 keeps the else block
    mov rbx, rdx  # rbx = cursor after the block
    mov esi, [r15 + 8]  # esi = block line (low half of info)
    mov rdi, 51  # rdi = tag ELSE
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = ELSE node (rbx/r13/r15 survive: callee-saved)
    mov [rax + 24], r15  # child 0 = else block
    mov rdi, rax  # rdi = ELSE node
    call .Ptmp_push  # stash it above the mark (rbx cursor survives)
    cmp qword ptr [rbx], 1  # NAME kind (a trailing finally)?
    jne .Ptry_build  # no: the statement ends here
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_finally]  # compare against "finally"
    mov edx, 7  # seven bytes
    call .Ptok_is  # rax = 1 for "finally" (rdi survives)
    test eax, eax  # "finally"?
    jnz .Ptry_unsup  # yes: try-finally is refused
    jmp .Ptry_build  # anything else: the statement ends here
.Ptry_build:  # body plus handlers collected above r13: wrap in TRY
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = child count
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = body block node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = body line (low half of info)
    mov rdi, 11  # rdi = tag TRY
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = child count
    call .Palloc  # rax = TRY node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Ptry_fill:  # copy one child per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Ptry_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = child node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = child
    inc r14  # next slot
    jmp .Ptry_fill  # fill it
.Ptry_filled:  # statement complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = TRY node
    mov rdx, rbx  # rdx = cursor after the statement
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the TRY node
.Ptry_simplebad:  # a "try" inside a simple statement at rdi (no frame yet)
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_bad  # refuse with "bad token"
.Ptry_unsup:  # a refused "try" shape at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Ptry_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Praise:  # "raise" at rdi: an explicit raise of a named kind
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the kind leaf
    push r15  # r15 keeps the RAISE node
    lea rbx, [rdi + 32]  # rbx = cursor past "raise"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Praise_unsup  # no: only "raise Kind" forms exist (bare refused)
    mov eax, [rbx + 8]  # eax = kind line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = kind text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = kind text length
    mov [rax + 32], rcx  # child 1 = text length
    mov r14, rax  # r14 keeps the kind leaf
    add rbx, 32  # rbx = cursor past the kind
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    je .Praise_bare  # yes: "raise Kind" with no arguments
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Praise_unsup  # no: only a call or the newline may follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Praise_unsup  # no: only a call or the newline may follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x28  # "(" open paren?
    jne .Praise_unsup  # no: only a call or the newline may follow
    call .Ptmp_mark  # rax = temp depth for the arguments
    mov r13, rax  # r13 = mark
    mov rdi, r14  # rdi = kind leaf
    call .Ptmp_push  # stash it above the mark (first RAISE child)
    mov rdi, rbx  # rdi = cursor at "("
    xor r10d, r10d  # r10d = keywords refused in raise arguments
    call .Pargs  # rax = -1 on failure (rdx = offender), else the mark
    cmp rax, -1  # arguments refused?
    je .Praise_fail  # yes: unwind with 0 (rdx already the offender)
    mov rbx, rdx  # rbx = cursor after the arguments
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    jne .Praise_unsup  # no: trailing junk ("from" lands here too)
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = child count (kind plus arguments)
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = kind leaf (leaf: regs survive)
    mov esi, [rax + 8]  # esi = kind line (low half of info)
    mov rdi, 13  # rdi = tag RAISE
    xor edx, edx  # rdx = aux 0
    mov rcx, r14  # rcx = child count
    call .Palloc  # rax = RAISE node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Praise_fill:  # copy one child per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Praise_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = child node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = child
    inc r14  # next slot
    jmp .Praise_fill  # fill it
.Praise_filled:  # raise complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = RAISE node
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the RAISE node
.Praise_bare:  # "raise Kind" at rbx: kind leaf in r14, no arguments
    mov eax, [r14 + 8]  # eax = kind line (low half of info)
    mov rsi, rax  # rsi = line for the RAISE node
    mov rdi, 13  # rdi = tag RAISE
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = RAISE node (rbx/r14 survive)
    mov [rax + 24], r14  # child 0 = kind leaf
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the RAISE node
.Praise_unsup:  # a refused "raise" shape at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Praise_fail:  # a sub-parse refused: rax = -1/0, rdx = offending token
    xor eax, eax  # normalize to 0
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pimport:  # "import" at rdi: one or more plain module aliases
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the current alias node
    push r15  # r15d keeps the statement mode (0 = import)
    call .Ptmp_mark  # rax = temp depth for the aliases
    mov r13, rax  # r13 = mark for the alias pointers
    xor r15d, r15d  # r15d = 0: plain import (star is junk here)
    lea rbx, [rdi + 32]  # rbx = cursor past "import"
    jmp .Pial_loop  # parse the alias list
.Pfrom:  # "from" at rdi: leading dots, a plain module, plain import names
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the temp-stack mark
    push r14  # r14 keeps the current alias node
    push r15  # r15d keeps the statement mode (1 = from)
    call .Ptmp_mark  # rax = temp depth for the module plus aliases
    mov r13, rax  # r13 = mark for the collected pointers
    mov r15d, 1  # r15d = 1: from-import (star is refused here)
    xor r10d, r10d  # r10d = level: leading-dot count (leaf calls only below, so it survives the alias loop)
    lea rbx, [rdi + 32]  # rbx = cursor past "from"
.Pf_dots:  # one leading dot per pass
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pf_maybeimport  # no: the module (or junk) follows
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pf_maybeimport  # no: the module (or junk) follows
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    jne .Pf_maybeimport  # no: the module (or junk) follows
    inc r10d  # one more level
    add rbx, 32  # rbx = cursor past the dot
    jmp .Pf_dots  # check for another dot
.Pf_maybeimport:  # dots done: "import" here means the module is absent
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pf_modname  # no: a module name (or junk) follows
    test r10d, r10d  # any dots?
    jz .Pf_modname  # no: "import" here names the module (junk caught later)
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_import]  # compare against "import"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for the keyword (r10/rbx survive: only r8 dies besides inputs)
    test eax, eax  # "import"?
    jz .Pf_modname  # no: a module name (or junk) follows
    mov esi, [rbx + 8]  # esi = "import" line for the empty module leaf
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = empty NAME node (r10/rbx survive: only rdi/rsi/rdx/rcx/r8/r9 die)
    lea rcx, [rip + k_import]  # rcx = valid text pointer (length 0 prints nothing)
    mov [rax + 24], rcx  # child 0 = text pointer
    mov qword ptr [rax + 32], 0  # child 1 = zero text length, spelling "(name )"
    mov rdi, rax  # rdi = empty module leaf to collect
    call .Ptmp_push  # stash it as the first FROM child
    jmp .Pf_keyword  # the "import" keyword follows
.Pf_modname:  # module name at rbx
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pial_bad  # no: junk where the module goes
    call .Pi_name  # rax = module NAME leaf (rbx survives)
    mov r14, rax  # r14 keeps the module leaf
    add rbx, 32  # rbx = cursor past the module
    mov rdi, r14  # rdi = module leaf to collect
    call .Ptmp_push  # stash it as the first FROM child
    test r10d, r10d  # relative import?
    jnz .Pf_reldot  # yes: dotted parts after dots stay refused
    call .Pial_dot  # extend across adjacent dotted parts (absolute only)
    jmp .Pf_keyword  # the "import" keyword must follow
.Pf_reldot:  # a possible dot where the module goes, on a relative import
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pf_keyword  # no: the "import" keyword must follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pf_keyword  # no: the "import" keyword must follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    je .Pial_unsup  # yes: dotted parts after relative dots are refused
    jmp .Pf_keyword  # otherwise: the keyword check reports the junk
.Pf_keyword:  # "import" keyword at rbx
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pial_bad  # no: junk where "import" goes
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_import]  # compare against "import"
    mov edx, 6  # six bytes
    call .Ptok_is  # rax = 1 for the keyword (rdi survives)
    test eax, eax  # "import"?
    jz .Pial_bad  # no: junk where "import" goes
    add rbx, 32  # rbx = cursor past "import"
    jmp .Pial_loop  # parse the alias list
.Pial_dot:  # extend the NAME leaf in r14 across adjacent ".NAME" parts
    # Absolute dotted modules (``import a.b``, ``from a.b import x``)
    # spell one ``(name a.b)`` leaf: the tokens are adjacent in the
    # file image (``a`` at P, ``.`` at P+len, ``b`` right after), so
    # the leaf length grows to span them, exactly like floats
    # reassemble from adjacent INT/OP/NAME tokens. Spaced dots stay
    # refused; from-alias dots never reach here (a syntax error).
    # rbx advances past every dotted part; r10/r13/r14/r15 survive.
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pial_dot_out  # no: no dotted parts follow
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pial_dot_out  # no: no dotted parts follow
    mov rax, [rbx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x2e  # "." dot?
    jne .Pial_dot_out  # no: no dotted parts follow
    mov rcx, [r14 + 24]  # rcx = leaf text pointer
    add rcx, [r14 + 32]  # rcx = leaf text end
    cmp rax, rcx  # dot adjacent to the leaf text?
    jne .Pial_dot_unsup  # no: spaced dots stay refused
    cmp qword ptr [rbx + 32], 1  # NAME kind after the dot?
    jne .Pial_dot_unsup  # no: junk where the dotted part goes
    mov rcx, [rbx + 32 + 24]  # rcx = next name text pointer
    mov rdx, rax  # rdx = dot pointer
    inc rdx  # rdx = expected next name start
    cmp rcx, rdx  # name adjacent to the dot?
    jne .Pial_dot_unsup  # no: spaced dots stay refused
    add rdx, [rbx + 32 + 16]  # rdx = next name end
    mov rax, [r14 + 24]  # rax = leaf text pointer
    sub rdx, rax  # rdx = combined "a.b" length
    mov [r14 + 32], rdx  # leaf length spans the dotted parts
    add rbx, 64  # rbx = cursor past "." and the name
    jmp .Pial_dot  # another dotted part may follow
.Pial_dot_out:  # no (more) dotted parts at rbx
    ret  # back to the import loop with the extended leaf
.Pial_dot_unsup:  # spaced dots (or junk after a dot) inside .Pial_dot
    add rsp, 8  # drop this routine's return address: the refusal below
    jmp .Pial_unsup  # never returns, so the caller is not resumed
.Pial_loop:  # one alias at rbx: a NAME, maybe dotted, maybe "as NAME"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pial_noname  # no: dot, star, or junk
    call .Pi_name  # rax = NAME leaf (rbx survives)
    mov r14, rax  # r14 keeps the alias leaf
    add rbx, 32  # rbx = cursor past the name
    test r15d, r15d  # from-import mode?
    jnz .Pial_noaliasdot  # yes: dotted aliases stay refused (a syntax error anyway)
    call .Pial_dot  # extend across adjacent dotted parts (plain import only)
.Pial_noaliasdot:  # alias leaf complete in r14
    cmp qword ptr [rbx], 1  # NAME kind (maybe "as")?
    jne .Pial_push  # no: a bare alias
    mov rdi, rbx  # rdi = candidate token
    lea rsi, [rip + k_as]  # compare against "as"
    mov edx, 2  # two bytes
    call .Ptok_is  # rax = 1 for "as" (rdi survives)
    test eax, eax  # "as"?
    jz .Pial_push  # no: a bare alias
    add rbx, 32  # rbx = cursor past "as"
    cmp qword ptr [rbx], 1  # NAME kind?
    jne .Pial_bad  # no: junk where the local name goes
    push r14  # stash the module leaf across the build
    call .Pi_name  # rax = local NAME leaf (rbx survives)
    push rax  # stash the local leaf across the allocation
    mov esi, [r14 + 8]  # esi = module line (low half of info)
    mov rdi, 47  # rdi = tag AS
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children
    call .Palloc  # rax = AS node (clobbers rdi/rsi/rdx/rcx only)
    pop rcx  # rcx = local name leaf
    mov [rax + 32], rcx  # child 1 = local name
    pop rcx  # rcx = module name leaf
    mov [rax + 24], rcx  # child 0 = module name
    mov r14, rax  # r14 = AS node
    add rbx, 32  # rbx = cursor past the local name
.Pial_push:  # alias complete in r14
    mov rdi, r14  # rdi = alias node to collect
    call .Ptmp_push  # stash it above the mark
    cmp qword ptr [rbx], 5  # NEWLINE kind?
    je .Pial_done  # yes: the statement ends here
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pial_bad  # no: junk after the alias
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pial_bad  # no: junk after the alias
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2c  # "," comma?
    je .Pial_comma  # yes: another alias follows
    cmp al, 0x2e  # "." dot?
    je .Pial_unsup  # yes: dotted names are refused
    cmp al, 0x2a  # "*" star?
    jne .Pial_bad  # no: junk after the alias
    test r15d, r15d  # from-import mode?
    jnz .Pial_unsup  # yes: "from m import *" is refused
    jmp .Pial_bad  # no: a star opens no plain import
.Pial_comma:  # "," at rbx: another alias follows
    add rbx, 32  # rbx = cursor past ","
    jmp .Pial_loop  # parse it
.Pial_noname:  # no NAME at rbx: dot, star, or junk
    cmp qword ptr [rbx], 4  # OP kind?
    jne .Pial_bad  # no: NEWLINE, EOF, or a literal starts nothing here
    cmp qword ptr [rbx + 16], 1  # single-byte operator?
    jne .Pial_bad  # no: junk where the alias goes
    mov rax, [rbx + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2e  # "." dot?
    je .Pial_unsup  # yes: dotted names are refused
    cmp al, 0x2a  # "*" star?
    jne .Pial_bad  # no: junk where the alias goes
    test r15d, r15d  # from-import mode?
    jnz .Pial_unsup  # yes: "from m import *" is refused
    jmp .Pial_bad  # no: a star opens no plain import
.Pial_done:  # NEWLINE at rbx: wrap the collected children
    mov rax, [rip + tmp_off]  # rax = depth now
    sub rax, r13  # rax = child count (module plus aliases, or aliases)
    mov r14, rax  # r14 = count for the node
    mov rdi, r13  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first child (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-child line (low half of info)
    test r15d, r15d  # from-import mode?
    jz .Pial_is_import  # no: an IMPORT node
    mov rdi, 49  # rdi = tag FROM
    jmp .Pial_alloc  # share the allocation
.Pial_is_import:  # plain-import mode: an IMPORT node
    mov rdi, 48  # rdi = tag IMPORT
.Pial_alloc:  # rdi = tag, rsi = line, r14 = count
    test r15d, r15d  # from-import mode?
    jz .Pial_noaux  # no: an IMPORT node, aux stays 0
    mov edx, r10d  # yes: aux keeps the dot level (r10d survives the alias loop)
    jmp .Pial_aux  # share the allocation
.Pial_noaux:  # plain-import aux
    xor edx, edx  # rdx = aux 0
.Pial_aux:  # aux ready in edx
    mov rcx, r14  # rcx = child count
    call .Palloc  # rax = node (clobbers rdi/rsi/rdx/rcx only)
    mov r15, rax  # r15 keeps the node across .Ptmp_get calls
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pial_fill:  # copy one pointer per pass
    cmp r14, [r15 + 16]  # index past the children?
    jae .Pial_filled  # no: every slot filled
    mov rdi, r13  # rdi = mark
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = child node (leaf: regs survive)
    mov [r15 + 24 + r14*8], rax  # child[index] = child
    inc r14  # next slot
    jmp .Pial_fill  # fill it
.Pial_filled:  # statement node complete
    mov rdi, r13  # rdi = mark
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r15  # rax = node
    add rbx, 32  # rbx = cursor past NEWLINE
    mov rdx, rbx  # rdx = cursor past NEWLINE
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the IMPORT/FROM node
.Pial_unsup:  # a refused import shape at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pial_bad:  # junk in the import at rbx
    mov rdx, rbx  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pi_name:  # build a NAME leaf for the token at rbx: rax = node
    mov eax, [rbx + 8]  # eax = name line (low half of info)
    mov rsi, rax  # rsi = line for the NAME node
    mov rdi, 14  # rdi = tag NAME
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NAME node (rbx survives: callee-saved)
    mov rcx, [rbx + 24]  # rcx = name text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov rcx, [rbx + 16]  # rcx = name text length
    mov [rax + 32], rcx  # child 1 = text length
    ret  # back to the alias parser with the leaf
.Pfstring:  # parse an f-string at rdi (rdi = "f" NAME token)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the scan cursor
    push r13  # r13 keeps the literal-chunk start
    push r14  # r14 keeps the content end
    push r15  # r15 keeps the STR token
    sub rsp, 80  # room: 32-byte field save plus six local qwords
    lea r15, [rdi + 32]  # r15 = STR token (adjacent, checked by the caller)
    mov rbx, [r15 + 24]  # rbx = content pointer
    mov r13, rbx  # r13 = literal-chunk start
    mov r14, [r15 + 16]  # r14 = content length
    add r14, rbx  # r14 = content end
    mov rdi, rbx  # rdi = content start for the mini-tokenizer
    mov rsi, r14  # rsi = content end
    mov edx, [r15 + 8]  # edx = STR line for the mini tokens
    mov r10, r15  # r10 = STR token for mini errors
    call .Pmini_tok  # rax = mini-token array base (0 = refused)
    test rax, rax  # mini-tokenizer refused?
    jz .Pf_fail  # yes: unwind with 0 (rdx already the offender)
    mov [rbp - 80], rax  # local 0 = mini base
    mov rax, [rip + arena_ptr]  # rax = arena cursor past the minis
    mov [rbp - 72], rax  # local 1 = mini end (exclusive)
    call .Ptmp_mark  # rax = temp depth for the parts
    mov [rbp - 64], rax  # local 2 = mark
    mov qword ptr [rbp - 56], 0  # local 3 = brace depth
    mov qword ptr [rbp - 48], 0  # local 4 = bracket depth
    mov qword ptr [rbp - 40], 0  # local 5 = paren depth
    jmp .Pf_scan  # scan the content for literals and fields
.Pf_scan:  # one content byte at rbx: literals, fields, and errors
    cmp rbx, r14  # cursor past the content?
    jae .Pf_done  # yes: flush the trailing literal, build the node
    mov al, [rbx]  # al = content byte
    cmp al, 0x27  # single quote?
    je .Pf_string  # yes: skip the nested string
    cmp al, 0x22  # double quote?
    je .Pf_string  # yes: skip the nested string
    cmp al, 0x7b  # "{" open brace?
    je .Pf_open  # yes: a field starts, or a literal "{{"
    cmp al, 0x7d  # "}" close brace?
    je .Pf_close  # yes: a field ends, or a literal "}}"
    cmp al, 0x21  # "!" bang?
    je .Pf_bang  # yes: maybe a conversion (refused) or "!="
    cmp al, 0x3a  # ":" colon?
    je .Pf_colon  # yes: maybe a format spec (refused) or slice
    cmp al, 0x5b  # "[" open bracket?
    je .Pf_sqopen  # yes: slices inside fields hide their colons
    cmp al, 0x5d  # "]" close bracket?
    je .Pf_sqclose  # yes: leaving a bracket
    cmp al, 0x28  # "(" open paren?
    je .Pf_paropen  # yes: calls inside fields hide their colons
    cmp al, 0x29  # ")" close paren?
    je .Pf_parclose  # yes: leaving a call
    inc rbx  # past an ordinary byte
    jmp .Pf_scan  # check the next byte
.Pf_string:  # a nested string at rbx: skip it quote-aware
    mov cl, al  # cl = quote byte
    inc rbx  # past the opening quote
.Pf_strloop:  # one string byte at rbx
    cmp rbx, r14  # string runs past the content?
    jae .Pf_scan_bad  # yes: the quote never closes
    mov al, [rbx]  # al = string byte
    cmp al, 0x5c  # backslash?
    je .Pf_stresc  # yes: skip both bytes unread
    cmp al, cl  # the closing quote?
    je .Pf_strend  # yes: back to the content scan
    inc rbx  # past an ordinary byte
    jmp .Pf_strloop  # check the next byte
.Pf_stresc:  # a backslash at rbx: the next byte is literal
    add rbx, 2  # past both bytes
    cmp rbx, r14  # escape runs past the content?
    ja .Pf_scan_bad  # yes: the quote never closes
    jmp .Pf_strloop  # check the next byte
.Pf_strend:  # the closing quote at rbx: back to the scan
    inc rbx  # past the closing quote
    jmp .Pf_scan  # check the next byte
.Pf_open:  # "{" at rbx: field start, nested brace, or literal "{{"
    mov rax, [rbp - 56]  # rax = brace depth
    test rax, rax  # inside a field?
    jnz .Pf_nested_open  # yes: one level deeper
    lea rcx, [rbx + 1]  # rcx = byte after "{"
    cmp rcx, r14  # room for a doubled brace?
    jae .Pf_field_open  # no: a field starts here
    cmp byte ptr [rcx], 0x7b  # next byte another "{"?
    je .Pf_lit_brace  # yes: a literal "{{", skip both
    jmp .Pf_field_open  # no: a field starts here
.Pf_nested_open:  # "{" inside a field: one level deeper
    inc qword ptr [rbp - 56]  # brace depth plus one
    inc rbx  # past the brace
    jmp .Pf_scan  # check the next byte
.Pf_lit_brace:  # a literal "{{" at rbx: skip both bytes
    add rbx, 2  # past both braces
    jmp .Pf_scan  # check the next byte
.Pf_field_open:  # a field starts at rbx: flush the literal, mark the start
    cmp rbx, r13  # literal chunk non-empty?
    je .Pf_noflush  # no: nothing to flush
    call .Pf_lit_flush  # stash the LIT node for [r13, rbx)
.Pf_noflush:  # literal flushed: the field starts past "{"
    inc qword ptr [rbp - 56]  # brace depth 0 to 1
    lea r13, [rbx + 1]  # r13 = field start
    inc rbx  # past "{"
    jmp .Pf_scan  # check the next byte
.Pf_close:  # "}" at rbx: field end, nested close, or literal "}}"
    mov rax, [rbp - 56]  # rax = brace depth
    test rax, rax  # inside a field?
    jnz .Pf_field_close  # yes: maybe the field ends here
    lea rcx, [rbx + 1]  # rcx = byte after "}"
    cmp rcx, r14  # room for a doubled brace?
    jae .Pf_scan_bad  # no: a stray "}" ends nothing
    cmp byte ptr [rcx], 0x7d  # next byte another "}"?
    je .Pf_lit_rbrace  # yes: a literal "}}", skip both
    jmp .Pf_scan_bad  # no: a stray "}" ends nothing
.Pf_field_close:  # "}" inside a field: end it at depth 1, else dedent
    cmp rax, 1  # field-top brace?
    jne .Pf_nested_close  # no: one level up
    call .Pf_field  # parse the field [r13, rbx), stash the FIELD node
    test eax, eax  # field refused?
    jz .Pf_fail  # yes: unwind with 0 (rdx already the offender)
    dec qword ptr [rbp - 56]  # brace depth 1 to 0
    lea r13, [rbx + 1]  # r13 = next literal-chunk start
    inc rbx  # past "}"
    jmp .Pf_scan  # check the next byte
.Pf_nested_close:  # "}" nested deeper: one level up
    dec qword ptr [rbp - 56]  # brace depth minus one
    inc rbx  # past the brace
    jmp .Pf_scan  # check the next byte
.Pf_lit_rbrace:  # a literal "}}" at rbx: skip both bytes
    add rbx, 2  # past both braces
    jmp .Pf_scan  # check the next byte
.Pf_bang:  # "!" at rbx: conversion (refused) unless "!=" or nested
    cmp qword ptr [rbp - 56], 1  # field-top position?
    jne .Pf_bang_next  # no: a literal or nested byte, keep it
    cmp qword ptr [rbp - 48], 0  # inside brackets?
    jne .Pf_bang_next  # yes: keep it, the expression decides
    cmp qword ptr [rbp - 40], 0  # inside parens?
    jne .Pf_bang_next  # yes: keep it, the expression decides
    lea rcx, [rbx + 1]  # rcx = byte after "!"
    cmp rcx, r14  # room for another byte?
    jae .Pf_unsup  # no: a trailing "!" converts nothing, refuse
    cmp byte ptr [rcx], 0x3d  # next byte "=" ("!=")?
    je .Pf_bang_next  # yes: not-equal, keep it
    jmp .Pf_unsup  # no: a conversion, refuse
.Pf_bang_next:  # an ordinary "!" at rbx: keep it
    inc rbx  # past the byte
    jmp .Pf_scan  # check the next byte
.Pf_colon:  # ":" at rbx: format spec (refused) unless nested or sliced
    cmp qword ptr [rbp - 56], 1  # field-top position?
    jne .Pf_colon_next  # no: a literal or nested byte, keep it
    cmp qword ptr [rbp - 48], 0  # inside brackets?
    jne .Pf_colon_next  # yes: a slice, keep it
    cmp qword ptr [rbp - 40], 0  # inside parens?
    jne .Pf_colon_next  # yes: keep it, the expression decides
    jmp .Pf_unsup  # no: a format spec, refuse
.Pf_colon_next:  # an ordinary ":" at rbx: keep it
    inc rbx  # past the byte
    jmp .Pf_scan  # check the next byte
.Pf_sqopen:  # "[" at rbx: track it inside fields only
    cmp qword ptr [rbp - 56], 0  # inside a field?
    je .Pf_sqnext  # no: a literal byte, keep it
    inc qword ptr [rbp - 48]  # yes: one bracket deeper
.Pf_sqnext:  # past the byte either way
    inc rbx  # past the byte
    jmp .Pf_scan  # check the next byte
.Pf_sqclose:  # "]" at rbx: leave a tracked bracket
    cmp qword ptr [rbp - 56], 0  # inside a field?
    je .Pf_sqnext  # no: a literal byte, keep it
    cmp qword ptr [rbp - 48], 0  # any bracket open?
    je .Pf_sqnext  # no: keep it, the expression decides
    dec qword ptr [rbp - 48]  # yes: one bracket up
    jmp .Pf_sqnext  # share the advance
.Pf_paropen:  # "(" at rbx: track it inside fields only
    cmp qword ptr [rbp - 56], 0  # inside a field?
    je .Pf_sqnext  # no: a literal byte, keep it
    inc qword ptr [rbp - 40]  # yes: one paren deeper
    jmp .Pf_sqnext  # share the advance
.Pf_parclose:  # ")" at rbx: leave a tracked paren
    cmp qword ptr [rbp - 56], 0  # inside a field?
    je .Pf_sqnext  # no: a literal byte, keep it
    cmp qword ptr [rbp - 40], 0  # any paren open?
    je .Pf_sqnext  # no: keep it, the expression decides
    dec qword ptr [rbp - 40]  # yes: one paren up
    jmp .Pf_sqnext  # share the advance
.Pf_lit_flush:  # stash a LIT node for the raw chunk [r13, rbx)
    mov rax, [rip + arena_ptr]  # rax = free buffer address
    mov rcx, rbx  # rcx = raw chunk end
    sub rcx, r13  # rcx = raw byte count
    lea rdx, [rax + rcx]  # rdx = cursor past the reserve
    cmp rdx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rdx  # bump past the reserve (shrinks below)
    mov rsi, r13  # rsi = raw read hunter
    mov rdi, rax  # rdi = collapsed write hunter
    mov r8, rax  # r8 = buffer start for the node
.Pf_copy:  # copy one chunk byte per pass, collapsing doubled braces
    cmp rsi, rbx  # hunter past the raw chunk?
    jae .Pf_copied  # yes: the buffer is complete
    mov r9b, [rsi]  # r9b = raw byte
    cmp r9b, 0x7b  # "{" open brace?
    je .Pf_cdbl  # yes: maybe a doubled brace
    cmp r9b, 0x7d  # "}" close brace?
    je .Pf_cdbl  # yes: maybe a doubled brace
    mov [rdi], r9b  # copy the ordinary byte
    inc rsi  # past the raw byte
    inc rdi  # past the buffer byte
    jmp .Pf_copy  # copy the next byte
.Pf_cdbl:  # a brace at rsi: collapse a double, copy a lone one as-is
    lea rax, [rsi + 1]  # rax = byte after the brace
    cmp rax, rbx  # room for a doubled brace?
    jae .Pf_csingle  # no: copy the lone brace
    mov r10b, [rsi + 1]  # r10b = the next byte
    cmp r10b, r9b  # doubled?
    jne .Pf_csingle  # no: copy the lone brace
    mov [rdi], r9b  # yes: emit one brace
    add rsi, 2  # past both raw braces
    inc rdi  # past the buffer byte
    jmp .Pf_copy  # copy the next byte
.Pf_csingle:  # a lone brace (defensive: the scanner pairs them outside)
    mov [rdi], r9b  # copy it as-is
    inc rsi  # past the raw byte
    inc rdi  # past the buffer byte
    jmp .Pf_copy  # copy the next byte
.Pf_copied:  # the buffer [r8, rdi) is complete: shrink, wrap in LIT
    mov [rip + arena_ptr], rdi  # shrink past the collapsed bytes
    mov rcx, rdi  # rcx = buffer end
    sub rcx, r8  # rcx = collapsed byte length
    push r8  # spill the buffer pointer (pairs with the length spill)
    push rcx  # spill the collapsed length (seven pushes: aligned)
    mov esi, [r15 + 8]  # esi = STR line (low half of info)
    mov rdi, 37  # rdi = tag LIT
    xor edx, edx  # rdx = aux 0
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = LIT node (stack spills survive: untouched)
    pop rcx  # rcx = collapsed length again
    pop r8  # r8 = buffer pointer again
    mov [rax + 24], r8  # child 0 = buffer pointer
    mov [rax + 32], rcx  # child 1 = collapsed length
    mov rdi, rax  # rdi = LIT node
    call .Ptmp_push  # stash it above the mark (rbx/r13/r14/r15 survive)
    ret  # back to the scanner (LIT stashed)
.Pf_field:  # parse the field bytes [r13, rbx) into a FIELD node
    mov rax, [rbp - 80]  # rax = mini-token hunter (local 0 = mini base)
.Pf_find_lo:  # find the first mini token at or past the field start
    cmp qword ptr [rax], 8  # EOF kind (the array always ends here)?
    je .Pf_field_bad  # yes: no tokens in the field (empty braces)
    mov rcx, [rax + 24]  # rcx = token text pointer
    cmp rcx, r13  # token at or past the field start?
    jae .Pf_find_hi  # yes: this token opens the field
    add rax, 32  # no: past this token
    jmp .Pf_find_lo  # check the next token
.Pf_find_hi:  # field tokens start at rax: find the first past the field end
    mov rdx, rax  # rdx = end hunter
.Pf_hi_loop:  # advance while tokens start inside the field
    cmp qword ptr [rdx], 8  # EOF kind?
    je .Pf_got_range  # yes: the field runs to the mini end... see below
    mov rcx, [rdx + 24]  # rcx = token text pointer
    cmp rcx, rbx  # token past the field end?
    jae .Pf_got_range  # yes: the range is complete
    add rdx, 32  # no: past this token
    jmp .Pf_hi_loop  # check the next token
.Pf_got_range:  # field tokens are [rax, rdx): rdx may be the mini EOF
    cmp rax, rdx  # any field tokens?
    je .Pf_field_bad  # no: empty braces
    mov r13, rax  # r13 = lo (field byte start no longer needed)
    mov [rbp - 72], rdx  # local 1 = hi (mini end no longer needed)
    mov rcx, [rdx]  # save the hi token bytes (four qwords)
    mov [rbp - 112], rcx  # save word 0
    mov rcx, [rdx + 8]  # save word 1
    mov [rbp - 104], rcx  # save word 1
    mov rcx, [rdx + 16]  # save word 2
    mov [rbp - 96], rcx  # save word 2
    mov rcx, [rdx + 24]  # save word 3
    mov [rbp - 88], rcx  # save word 3
    mov qword ptr [rdx], 8  # kind EOF: terminate the field here
    mov rcx, [r15 + 8]  # rcx = STR line (low half of info)
    mov [rdx + 8], rcx  # line for the terminator
    mov qword ptr [rdx + 16], 0  # no text length
    mov qword ptr [rdx + 24], 0  # no text pointer
    mov rdi, r13  # rdi = lo (first field token)
    call .Pexpr_tuple  # rax = field expression, rdx = cursor past it
    mov r13, rax  # r13 keeps the expression (0 when refused)
    mov rax, [rbp - 72]  # rax = hi again
    mov rcx, [rbp - 112]  # restore word 0
    mov [rax], rcx  # restore word 0
    mov rcx, [rbp - 104]  # restore word 1
    mov [rax + 8], rcx  # restore word 1
    mov rcx, [rbp - 96]  # restore word 2
    mov [rax + 16], rcx  # restore word 2
    mov rcx, [rbp - 88]  # restore word 3
    mov [rax + 24], rcx  # restore word 3
    test r13, r13  # expression refused?
    jz .Pf_field_fail  # yes: unwind with 0 (rdx already the offender)
    cmp rdx, rax  # cursor past every field token?
    jne .Pf_field_bad_dx  # no: trailing junk inside the braces
    mov esi, [r15 + 8]  # esi = STR line (low half of info)
    mov rdi, 38  # rdi = tag FIELD
    xor edx, edx  # rdx = aux 0
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = FIELD node (r13/rbx/r14/r15 survive)
    mov [rax + 24], r13  # child 0 = field expression
    mov rdi, rax  # rdi = FIELD node
    call .Ptmp_push  # stash it above the mark (scan regs survive)
    mov eax, 1  # rax = 1 means parsed
    ret  # back to the scanner (FIELD stashed)
.Pf_field_bad:  # no field tokens in [r13, rbx): blame the STR token
    mov rdx, r15  # rdx = offending token
    lea rax, [rip + msg_bad_token]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_bad_token_end - msg_bad_token  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    xor eax, eax  # rax = 0 means refused
    ret  # back to the scanner with 0 (caller unwinds)
.Pf_field_bad_dx:  # trailing junk: rdx is the offender, node in r13... drop it
    mov rax, [rdx]  # rax = offending token kind
    cmp rax, 4  # OP kind?
    jne .Pf_field_bad_op  # no: genuine junk, bad token below
    cmp qword ptr [rdx + 16], 1  # single-byte operator?
    jne .Pf_field_bad_op  # no: e.g. "==", still junk below
    mov rax, [rdx + 24]  # rax = operator text pointer
    cmp byte ptr [rax], 0x3d  # the byte "="?
    je .Pf_field_unsup  # yes: debug-equals or "=..."; unsupported, like the frontend
.Pf_field_bad_op:  # trailing junk that is not "=": bad token, like before
    lea rax, [rip + msg_bad_token]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_bad_token_end - msg_bad_token  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    xor eax, eax  # rax = 0 means refused
    ret  # back to the scanner with 0 (caller unwinds)
.Pf_field_unsup:  # "=" after the field expression: a refused construct
    lea rax, [rip + msg_unsup]  # rax = prefix bytes
    mov [rip + err_ptr], rax  # remember the prefix
    mov rax, msg_unsup_end - msg_unsup  # rax = prefix count
    mov [rip + err_len], rax  # remember the count
    xor eax, eax  # rax = 0 means refused
    ret  # back to the scanner with 0 (caller unwinds)
.Pf_field_fail:  # the expression refused: rdx set by the callee
    xor eax, eax  # rax = 0 means refused
    ret  # back to the scanner with 0 (caller unwinds)
.Pf_done:  # the content is scanned: depth must be zero, then build FSTR
    cmp qword ptr [rbp - 56], 0  # brace depth back to zero?
    jne .Pf_scan_bad  # no: an unclosed "{" remains
    cmp rbx, r13  # trailing literal chunk non-empty?
    je .Pf_build  # no: nothing to flush
    call .Pf_lit_flush  # stash the LIT node for [r13, rbx)
.Pf_build:  # parts collected above the mark: wrap in FSTR
    mov rax, [rip + tmp_off]  # rax = depth now
    mov rcx, [rbp - 64]  # rcx = mark (local 2)
    sub rax, rcx  # rax = part count
    test rax, rax  # any parts?
    jz .Pf_empty  # no: an empty f-string
    mov r13, rax  # r13 = count for the node
    mov rdi, rcx  # rdi = mark
    xor esi, esi  # rsi = index 0
    call .Ptmp_get  # rax = first part node (leaf: regs survive)
    mov esi, [rax + 8]  # esi = first-part line (low half of info)
    jmp .Pf_alloc  # share the FSTR allocation
.Pf_empty:  # an empty f-string, lined at the STR token
    mov esi, [r15 + 8]  # esi = STR line (low half of info)
    xor r13d, r13d  # r13 = zero parts
.Pf_alloc:  # rsi = line, r13 = count: allocate and fill the FSTR node
    mov rdi, 36  # rdi = tag FSTR
    xor edx, edx  # rdx = aux 0
    mov rcx, r13  # rcx = part count
    call .Palloc  # rax = FSTR node (clobbers rdi/rsi/rdx/rcx only)
    mov r13, rax  # r13 keeps the node across .Ptmp_get calls
    mov rdi, [rbp - 64]  # rdi = mark (local 2)
    xor r14d, r14d  # r14 = fill index (the node itself holds the count)
.Pf_fill:  # copy one part per pass
    cmp r14, [r13 + 16]  # index past the children?
    jae .Pf_filled  # no: every slot filled
    mov rdi, [rbp - 64]  # rdi = mark (local 2; the call clobbers rdi)
    mov rsi, r14  # rsi = index
    call .Ptmp_get  # rax = part node (leaf: regs survive)
    mov [r13 + 24 + r14*8], rax  # child[index] = part
    inc r14  # next slot
    jmp .Pf_fill  # fill it
.Pf_filled:  # f-string complete
    mov rdi, [rbp - 64]  # rdi = mark (local 2)
    call .Ptmp_reset  # forget the temp pointers
    mov rax, r13  # rax = FSTR node
    lea rdx, [r15 + 32]  # rdx = cursor past the STR token
    add rsp, 80  # drop the field save plus the six locals
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the atom with the FSTR node
.Pf_unsup:  # a conversion or format spec: blame the STR token
    mov rdx, r15  # rdx = offending token
    add rsp, 80  # drop the field save plus the six locals
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_unsup  # refuse with "unsupported"
.Pf_scan_bad:  # a scan error (depth, quote, brace): blame the STR token
    mov rdx, r15  # rdx = offending token
    add rsp, 80  # drop the field save plus the six locals
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pf_fail:  # a sub-parse refused: rax = 0, rdx = offending token
    add rsp, 80  # drop the field save plus the six locals
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)
.Pemit:  # write (rsi, rdx) to stdout: falls to cannot-write on shortfall
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when every byte landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    ret  # back to the printer
.Pemit_c:  # write the NUL-terminated string at rsi to stdout
    push rbx  # save rbx (the length hunter)
    mov rbx, rsi  # rbx = hunter
.Pemit_clen:  # measure one byte per pass
    cmp byte ptr [rbx], 0  # NUL terminator?
    je .Pemit_cgo  # yes: the length is known
    inc rbx  # past the byte
    jmp .Pemit_clen  # measure the next byte
.Pemit_cgo:  # length is rbx - rsi: write it
    mov rdx, rbx  # rdx = string end
    sub rdx, rsi  # rdx = byte length
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when every byte landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    pop rbx  # restore rbx
    ret  # back to the printer
.Pemit_esc:  # write (rsi, rdx) with oracle-compatible escapes to stdout
    push rbx  # save rbx (the run hunter)
    push r14  # save r14 (the chunk end)
    push r15  # save r15 (scratch holder)
    mov rbx, rsi  # rbx = run start
    mov r14, rsi  # r14 = chunk end
    add r14, rdx  # r14 = exclusive content end
.Pesc_loop:  # classify one content byte
    cmp rbx, r14  # run start past the content?
    jae .Pesc_out  # yes: every byte written
    mov al, [rbx]  # al = content byte
    cmp al, 0x5c  # backslash?
    je .Pesc_back  # yes: decode the escape, then emit
    cmp al, 0x22  # double quote?
    je .Pesc_quote  # yes: emit it escaped
    cmp al, 0x20  # control byte?
    jb .Pesc_ctrl  # yes: emit it hexed
    cmp al, 0x7f  # DEL?
    je .Pesc_ctrl  # yes: emit it hexed
    inc rbx  # past the ordinary byte
    jmp .Pesc_loop  # check the next byte
.Pesc_flrun:  # write [rsi, rbx); shared by all three handlers below
    mov rdx, rbx  # rdx = run end
    sub rdx, rsi  # rdx = run byte count
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when every byte landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    ret  # back to the handler (rbx/r14 survive: write_all spares them)
.Pesc_back:  # backslash at rbx: flush the run, decode [rbx+1], emit
    call .Pesc_flrun  # flush [rsi, rbx); rbx still aims at the backslash
    mov al, [rbx + 1]  # al = escaped byte (exists: no trailing slash)
    cmp al, 0x6e  # "n"?
    je .Pesc_copy2  # output spelling equals the source pair
    cmp al, 0x74  # "t"?
    je .Pesc_copy2  # output spelling equals the source pair
    cmp al, 0x72  # "r"?
    je .Pesc_copy2  # output spelling equals the source pair
    cmp al, 0x5c  # backslash?
    je .Pesc_copy2  # output spelling equals the source pair
    cmp al, 0x22  # double quote?
    je .Pesc_copy2  # output spelling equals the source pair
    cmp al, 0x27  # single quote?
    je .Pesc_squote  # decodes to a bare quote: emit just it
    cmp al, 0x30  # "0"?
    je .Pesc_hexv  # decodes to NUL: hex it below (al already 0x30? no: map first)
    cmp al, 0x61  # "a"?
    je .Pesc_hexv_a  # decodes to BEL
    cmp al, 0x62  # "b"?
    je .Pesc_hexv_b  # decodes to BS
    cmp al, 0x66  # "f"?
    je .Pesc_hexv_f  # decodes to FF
    cmp al, 0x76  # "v"?
    je .Pesc_hexv_v  # decodes to VT
    jmp .Pesc_bunk  # unknown escape: emit \\, treat next byte as ordinary
.Pesc_copy2:  # source pair spells itself (n/t/r/\/"): write [rbx, rbx+2)
    mov rdx, 2  # two bytes
    mov rsi, rbx  # arg = source pair (write_all borrows it)
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when both bytes landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    add rbx, 2  # past both bytes
    mov rsi, rbx  # rsi = next run start (write_all clobbered it)
    jmp .Pesc_loop  # check the next byte
.Pesc_squote:  # \' decodes to a bare quote: emit one byte
    mov rdx, 1  # one byte
    lea rsi, [rbx + 1]  # arg = the quote itself
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when it landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    add rbx, 2  # past both bytes
    mov rsi, rbx  # rsi = next run start
    jmp .Pesc_loop  # check the next byte
.Pesc_hexv:  # "0" decodes to NUL: fall into the hex emitter with value 0
    xor eax, eax  # al = NUL value (upper bytes clear for the nibble math)
    jmp .Pesc_hex2  # escape pair: skip the second byte now
.Pesc_hexv_a:  # "a" decodes to BEL
    mov al, 0x07  # al = BEL value
    jmp .Pesc_hex2  # escape pair: skip the second byte now
.Pesc_hexv_b:  # "b" decodes to BS
    mov al, 0x08  # al = BS value
    jmp .Pesc_hex2  # escape pair: skip the second byte now
.Pesc_hexv_f:  # "f" decodes to FF
    mov al, 0x0c  # al = FF value
    jmp .Pesc_hex2  # escape pair: skip the second byte now
.Pesc_hexv_v:  # "v" decodes to VT
    mov al, 0x0b  # al = VT value
    jmp .Pesc_hex2  # escape pair: skip the second byte now
.Pesc_hex2:  # two-char escape: advance past the second byte now (hexemit advances one more below)
    inc rbx  # rbx aims past the pair; the trailer inc finishes the pair
    jmp .Pesc_hexemit  # emit the value hexed
.Pesc_bunk:  # unknown escape: emit \\, then treat [rbx+1] as ordinary
    mov word ptr [rip + esc_cell], 0x5c5c  # cell = two backslashes
    lea rsi, [rip + esc_cell]  # arg = escape cell
    mov edx, 2  # two bytes
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when both bytes landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    inc rbx  # past the backslash only; the next byte goes through the loop
    mov rsi, rbx  # rsi = next run start
    jmp .Pesc_loop  # check the next byte
.Pesc_quote:  # raw double quote at rbx: flush, then emit \"
    call .Pesc_flrun  # flush [rsi, rbx)
    mov word ptr [rip + esc_cell], 0x225c  # cell = backslash, quote (little-endian)
    lea rsi, [rip + esc_cell]  # arg = escape cell
    mov edx, 2  # two bytes
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when both bytes landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    inc rbx  # past the quote
    mov rsi, rbx  # rsi = next run start
    jmp .Pesc_loop  # check the next byte
.Pesc_ctrl:  # control byte or DEL at rbx: flush, then emit \xNN of its value
    call .Pesc_flrun  # flush [rsi, rbx)
    mov al, [rbx]  # al = control byte value
.Pesc_hexemit:  # al = byte value: emit \xNN via the hex cell
    movzx ecx, al  # ecx = value for the nibbles
    mov edx, ecx  # edx = value copy for the low nibble
    shr ecx, 4  # ecx = high nibble
    and edx, 0x0f  # edx = low nibble
    cmp ecx, 9  # high a digit?
    jbe .Pesc_hdigit  # yes: add '0'
    add ecx, 87  # else add 'a' - 10
    jmp .Pesc_hdone  # join the low nibble
.Pesc_hdigit:  # high nibble is a digit
    add ecx, 48  # add '0'
.Pesc_hdone:  # ecx = high hex char; same for the low nibble
    cmp edx, 9  # low a digit?
    jbe .Pesc_ldigit  # yes: add '0'
    add edx, 87  # else add 'a' - 10
    jmp .Pesc_ldone  # join the write
.Pesc_ldigit:  # low nibble is a digit
    add edx, 48  # add '0'
.Pesc_ldone:  # ecx/edx = hex chars: fill the cell and write it
    lea rdi, [rip + esc_hex]  # rdi = hex cell
    mov byte ptr [rdi], 0x5c  # backslash
    mov byte ptr [rdi + 1], 0x78  # "x"
    mov byte ptr [rdi + 2], cl  # high hex char
    mov byte ptr [rdi + 3], dl  # low hex char
    mov rsi, rdi  # arg = hex cell
    mov edx, 4  # four bytes
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when every byte landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    inc rbx  # past the control byte (or the escape pair's second half below)
    mov rsi, rbx  # rsi = next run start
    jmp .Pesc_loop  # check the next byte
.Pesc_out:  # every byte classified: flush the trailing run
    mov rdx, rbx  # rdx = run end
    sub rdx, rsi  # rdx = run byte count
    mov rdi, 1  # stdout fd
    call write_all  # rax = 0 when every byte landed
    test eax, eax  # full write?
    jnz .Lwrite_fail  # no: spell cannot-write, exit 1
    pop r15  # restore r15
    pop r14  # restore r14
    pop rbx  # restore rbx
    ret  # back to the printer
.Pprint:  # print the inline sexp for the node in rdi (preserves rbx/r12-r15)
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the node
    push r13  # r13 keeps the child index
    push r14  # r14 keeps the child count
    push r15  # r15 keeps a working child
    mov rbx, rdi  # rbx = node
    mov rax, [rbx]  # rax = tag id
    cmp rax, 14  # NAME tag?
    je .Ppr_name  # yes: a name leaf
    cmp rax, 15  # NUM tag?
    je .Ppr_num  # yes: an integer leaf
    cmp rax, 16  # FLOAT tag?
    je .Ppr_float  # yes: a float leaf
    cmp rax, 17  # STR tag?
    je .Ppr_str  # yes: a string leaf
    cmp rax, 18  # BOOL tag?
    je .Ppr_bool  # yes: a boolean leaf
    cmp rax, 19  # NONE tag?
    je .Ppr_none  # yes: the None leaf
    cmp rax, 2  # ASSIGN tag?
    je .Ppr_assign  # yes: an assignment
    cmp rax, 3  # AUG tag?
    je .Ppr_aug  # yes: an augmented assignment
    cmp rax, 4  # EXPRST tag?
    je .Ppr_exprst  # yes: a bare call
    cmp rax, 39  # DOC tag?
    je .Ppr_doc  # yes: a docstring
    cmp rax, 5  # IF tag?
    je .Ppr_if  # yes: a branch
    cmp rax, 6  # WHILE tag?
    je .Ppr_while  # yes: a loop
    cmp rax, 7  # FOR tag?
    je .Ppr_for  # yes: an iteration
    cmp rax, 8  # DEF tag?
    je .Ppr_def  # yes: a definition
    cmp rax, 9  # RETURN tag?
    je .Ppr_return  # yes: a return
    cmp rax, 10  # DEL tag?
    je .Ppr_del  # yes: a deletion
    cmp rax, 11  # TRY tag?
    je .Ppr_try  # yes: a guarded block
    cmp rax, 12  # HANDLER tag?
    je .Ppr_handler  # yes: an except clause
    cmp rax, 13  # RAISE tag?
    je .Ppr_raise  # yes: an explicit raise
    cmp rax, 1  # BLOCK tag?
    je .Ppr_block  # yes: a statement block
    cmp rax, 21  # UNARY tag?
    je .Ppr_unary  # yes: a unary operation
    cmp rax, 20  # BINOP tag?
    je .Ppr_binop  # yes: a binary operation
    cmp rax, 22  # BOOLOP tag?
    je .Ppr_boolop  # yes: an and/or chain
    cmp rax, 23  # CMP tag?
    je .Ppr_cmp  # yes: a comparison
    cmp rax, 24  # CALL tag?
    je .Ppr_call  # yes: a call
    cmp rax, 25  # ATTR tag?
    je .Ppr_attr  # yes: a method callee
    cmp rax, 26  # KW tag?
    je .Ppr_kw  # yes: a keyword argument
    cmp rax, 27  # LIST tag?
    je .Ppr_list  # yes: a list display
    cmp rax, 28  # TUPLE tag?
    je .Ppr_tuple  # yes: a tuple display
    cmp rax, 29  # DICT tag?
    je .Ppr_dict  # yes: a dict display
    cmp rax, 30  # PAIR tag?
    je .Ppr_pair  # yes: a dict pair
    cmp rax, 31  # INDEX tag?
    je .Ppr_index  # yes: a subscript
    cmp rax, 32  # SLICE tag?
    je .Ppr_slice  # yes: a slice
    cmp rax, 33  # LISTCOMP tag?
    je .Ppr_listcomp  # yes: a list comprehension
    cmp rax, 34  # DICTCOMP tag?
    je .Ppr_dictcomp  # yes: a dict comprehension
    cmp rax, 35  # COMP tag?
    je .Ppr_comp  # yes: a generator clause
    cmp rax, 36  # FSTR tag?
    je .Ppr_fstr  # yes: an f-string
    cmp rax, 37  # LIT tag?
    je .Ppr_lit  # yes: a literal chunk
    cmp rax, 38  # FIELD tag?
    je .Ppr_field  # yes: an interpolation
    cmp rax, 40  # DEFAULT tag?
    je .Ppr_default  # yes: a positional default
    cmp rax, 41  # VARARG tag?
    je .Ppr_vararg  # yes: a *args param
    cmp rax, 42  # STAR tag?
    je .Ppr_star  # yes: a bare * or a *arg
    cmp rax, 43  # KWONLY tag?
    je .Ppr_kwonly  # yes: a keyword-only param
    cmp rax, 44  # KWDEFAULT tag?
    je .Ppr_kwdefault  # yes: a defaulted keyword-only param
    cmp rax, 45  # KWARG tag?
    je .Ppr_kwarg  # yes: a **kwargs param
    cmp rax, 46  # DSTAR tag?
    je .Ppr_dstar  # yes: a ** unpacking
    cmp rax, 47  # AS tag?
    je .Ppr_as  # yes: an import alias
    cmp rax, 48  # IMPORT tag?
    je .Ppr_import  # yes: an import statement
    cmp rax, 49  # FROM tag?
    je .Ppr_from  # yes: a from-import statement
    cmp rax, 50  # CLASS tag?
    je .Ppr_class  # yes: a class definition
    cmp rax, 51  # ELSE tag?
    je .Ppr_else  # yes: a try-else arm
    cmp rax, 52  # PASS tag?
    je .Ppr_pass  # yes: a bare pass statement
    cmp rax, 53  # CMPCHAIN tag?
    je .Ppr_cmpchain  # yes: a chained comparison
    ud2  # unreachable: the parser only builds tags 1..53
.Ppr_name:  # a NAME leaf: "(name TEXT)"
    lea rsi, [rip + s_name]  # "(name " with the trailing space
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = name text pointer
    mov rdx, [rbx + 32]  # rdx = name text length
    call .Pemit  # write the name bytes
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_num:  # a NUM leaf: "(num DIGITS)"
    lea rsi, [rip + s_num]  # "(num " with the trailing space
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = digit text pointer
    mov rdx, [rbx + 32]  # rdx = digit text length
    call .Pemit  # write the digit bytes
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_float:  # a FLOAT leaf: "(float TEXT)"
    lea rsi, [rip + s_float]  # "(float " with the trailing space
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = literal start pointer
    mov rdx, [rbx + 32]  # rdx = literal byte length
    call .Pemit  # write the literal bytes
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_str:  # a STR leaf: "(str "...")"
    lea rsi, [rip + s_str]  # "(str "" with the trailing quote
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = content pointer
    mov rdx, [rbx + 32]  # rdx = content length
    call .Pemit_esc  # write the contents escaped
    lea rsi, [rip + s_str_end]  # quote plus closer
    call .Pemit_c  # write the tail
    jmp .Pprint_out  # done with this node
.Ppr_lit:  # a LIT chunk: "(lit "...")"
    lea rsi, [rip + s_lit]  # "(lit "" with the trailing quote
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = chunk pointer
    mov rdx, [rbx + 32]  # rdx = chunk length
    call .Pemit_esc  # write the chunk escaped
    lea rsi, [rip + s_str_end]  # quote plus closer
    call .Pemit_c  # write the tail
    jmp .Pprint_out  # done with this node
.Ppr_bool:  # a BOOL leaf: "(bool True|False)"
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (0 False, 1 True)
    test rax, rax  # False?
    jz .Ppr_false  # yes: spell False
    lea rsi, [rip + s_true]  # "(bool True)" whole spelling
    call .Pemit_c  # write it
    jmp .Pprint_out  # done with this node
.Ppr_false:  # a False leaf: "(bool False)"
    lea rsi, [rip + s_false]  # "(bool False)" whole spelling
    call .Pemit_c  # write it
    jmp .Pprint_out  # done with this node
.Ppr_none:  # the None leaf: "(none)"
    lea rsi, [rip + s_none]  # "(none)" whole spelling
    call .Pemit_c  # write it
    jmp .Pprint_out  # done with this node
.Ppr_kids:  # print " <child>" for children [r13, r14) of rbx: no frame
    cmp r13, r14  # index past the children?
    jae .Ppr_kids_out  # yes: every child printed
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 24 + r13*8]  # rdi = child node
    call .Pprint  # print the child (preserves rbx/r13/r14)
    inc r13  # next child
    jmp .Ppr_kids  # print it
.Ppr_kids_out:  # every child printed
    ret  # back to the tag block
.Ppr_assign:  # "(assign TARGET VALUE)"
    lea rsi, [rip + s_assign]  # "(assign" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_aug:  # "(augassign OP TARGET VALUE)"
    lea rsi, [rip + s_augassign]  # "(augassign" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (1 +=, 2 -=, 3 *=, 4 **=, 5 /=, 6 //=, 7 %=, 8 |=, 9 ^=, 10 &=, 11 <<=, 12 >>=)
    cmp rax, 1  # "+="?
    je .Ppr_aplus  # yes: spell " +"
    cmp rax, 2  # "-="?
    je .Ppr_aminus  # yes: spell " -"
    cmp rax, 3  # "*="?
    je .Ppr_astar  # yes: spell " *"
    cmp rax, 4  # "**="?
    je .Ppr_apow  # yes: spell " **"
    cmp rax, 5  # "/="?
    je .Ppr_aslash  # yes: spell " /"
    cmp rax, 6  # "//="?
    je .Ppr_afloordiv  # yes: spell " //"
    cmp rax, 7  # "%="?
    je .Ppr_apct  # yes: spell " %"
    cmp rax, 8  # "|="?
    je .Ppr_apipe  # yes: spell " |"
    cmp rax, 9  # "^="?
    je .Ppr_acaret  # yes: spell " ^"
    cmp rax, 10  # "&="?
    je .Ppr_aamp  # yes: spell " &"
    cmp rax, 11  # "<<="?
    je .Ppr_ashl  # yes: spell " <<"
    cmp rax, 12  # ">>="?
    je .Ppr_ashr  # yes: spell " >>"
    jmp .Ppr_ashr  # otherwise: spell " >>" (unreachable: parser builds 1..12 only)
.Ppr_aplus:  # spell " +"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_plus]  # "+" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_aminus:  # spell " -"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_minus]  # "-" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_astar:  # spell " *"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_star]  # "*" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_apow:  # spell " **"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pow]  # "**" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_aslash:  # spell " /"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_slash]  # "/" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_afloordiv:  # spell " //"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_floordiv]  # "//" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_apct:  # spell " %"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pct]  # "%" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_apipe:  # spell " |"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pipe]  # "|" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_acaret:  # spell " ^"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_caret]  # "^" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_aamp:  # spell " &"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_amp]  # "&" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_ashl:  # spell " <<"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_shl]  # "<<" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_ashr:  # spell " >>"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_shr]  # ">>" spelling
    call .Pemit_c  # write it
    jmp .Ppr_aug_kids  # share the children path
.Ppr_aug_kids:  # target and value follow the operator
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_exprst:  # "(expr CALL)"
    lea rsi, [rip + s_expr]  # "(expr" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_doc:  # a DOC leaf: "(doc "...")"
    lea rsi, [rip + s_doc]  # "(doc "" with the trailing quote
    call .Pemit_c  # write the head
    mov rsi, [rbx + 24]  # rsi = content pointer
    mov rdx, [rbx + 32]  # rdx = content length
    call .Pemit_esc  # write the contents escaped
    lea rsi, [rip + s_str_end]  # quote plus closer
    call .Pemit_c  # write the tail
    jmp .Pprint_out  # done with this node
.Ppr_pass:  # a PASS leaf: "(pass)"
    lea rsi, [rip + s_pass]  # "(pass)" whole spelling
    call .Pemit_c  # write it
    jmp .Pprint_out  # done with this node
.Ppr_if:  # "(if TEST THEN ELSE)"
    lea rsi, [rip + s_if]  # "(if" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_while:  # "(while TEST BODY)"
    lea rsi, [rip + s_while]  # "(while" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_for:  # "(for TARGET ITER BODY)"
    lea rsi, [rip + s_for]  # "(for" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_block:  # "(block STMTS...)" (empty blocks print "(block)")
    lea rsi, [rip + s_block]  # "(block" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_return:  # "(return)" or "(return VALUE)"
    lea rsi, [rip + s_return]  # "(return" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_del:  # "(del BASE INDEX)"
    lea rsi, [rip + s_del]  # "(del" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_try:  # "(try BODY HANDLERS...)"
    lea rsi, [rip + s_try]  # "(try" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_handler:  # "(handler KIND BLOCK)": KIND is text, "*" or a tuple
    lea rsi, [rip + s_handler]  # "(handler" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 24]  # rax = kind child (0 when bare)
    test rax, rax  # bare?
    jz .Ppr_bare  # yes: spell "*"
    cmp qword ptr [rax], 28  # TUPLE tag (a tuple of kinds)?
    je .Ppr_handler_tuple  # yes: print the whole tuple node
    mov rsi, [rax + 24]  # rsi = kind text pointer
    mov rdx, [rax + 32]  # rdx = kind text length
    call .Pemit  # write the kind bytes
    jmp .Ppr_handler_body  # share the body path
.Ppr_handler_tuple:  # a tuple of kinds: spell "(tuple (name A) ...)"
    mov rdi, rax  # rdi = kind tuple node
    call .Pprint  # print the tuple (preserves rbx)
    jmp .Ppr_handler_body  # share the body path
.Ppr_bare:  # a bare handler: spell "*"
    lea rsi, [rip + s_star]  # "*" spelling
    call .Pemit_c  # write it
.Ppr_handler_body:  # the block follows the kind
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 32]  # rdi = block node
    call .Pprint  # print the block (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_else:  # "(else BLOCK)": the clean-path arm of a try
    lea rsi, [rip + s_else]  # "(else" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_raise:  # "(raise KIND ARGS...)"
    lea rsi, [rip + s_raise]  # "(raise" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_def:  # "(def NAME (PARAMS) BODY)"
    lea rsi, [rip + s_def]  # "(def " head with the trailing space
    call .Pemit_c  # write the head
    mov rax, [rbx + 24]  # rax = name leaf
    mov rsi, [rax + 24]  # rsi = def-name text pointer
    mov rdx, [rax + 32]  # rdx = def-name text length
    call .Pemit  # write the def-name bytes
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_open]  # "(" params opener
    call .Pemit_c  # write the opener
    mov r13, 2  # r13 = first parameter index (past name and body)
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_params  # print the bare parameter names
    lea rsi, [rip + s_close]  # ")" params closer
    call .Pemit_c  # write the closer
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 32]  # rdi = body block
    call .Pprint  # print the body (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_params:  # print params [r13, r14) of rbx: bare NAMEs, whole nodes else
    cmp r13, r14  # index past the parameters?
    jae .Ppr_params_out  # yes: every parameter printed
    cmp r13, 2  # first parameter?
    je .Ppr_param_first  # yes: no leading separator
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
.Ppr_param_first:  # print one bare name or one whole param node
    mov rax, [rbx + 24 + r13*8]  # rax = parameter node
    cmp qword ptr [rax], 14  # NAME tag?
    jne .Ppr_param_node  # no: a complex param, print the whole node
    mov rsi, [rax + 24]  # rsi = name text pointer
    mov rdx, [rax + 32]  # rdx = name text length
    call .Pemit  # write the name bytes (preserves rbx/r13/r14)
    inc r13  # next parameter
    jmp .Ppr_params  # print it
.Ppr_param_node:  # a complex param node: print it whole
    mov rdi, rax  # rdi = param node
    call .Pprint  # print the whole node (preserves rbx/r13/r14)
    inc r13  # next parameter
    jmp .Ppr_params  # print it
.Ppr_params_out:  # every parameter printed
    ret  # back to the def block
.Ppr_class:  # "(class NAME BODY)", "(class NAME (base BASE) BODY)", or "(class NAME (bases B...) BODY)"
    lea rsi, [rip + s_class]  # "(class " head with the trailing space
    call .Pemit_c  # write the head
    mov rax, [rbx + 24]  # rax = name leaf
    mov rsi, [rax + 24]  # rsi = class-name text pointer
    mov rdx, [rax + 32]  # rdx = class-name text length
    call .Pemit  # write the class-name bytes
    cmp qword ptr [rbx + 16], 2  # no base child?
    je .Ppr_class_nobase  # yes: the body follows the name
    cmp qword ptr [rbx + 16], 3  # exactly one base child?
    jne .Ppr_class_multi  # no: two or more bases spell (bases ...)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_base]  # "(base" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 32]  # rdi = base node
    call .Pprint  # print the base (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 40]  # rdi = body block
    call .Pprint  # print the body (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_class_multi:  # four or more children: "(bases B...)" then the body
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_bases]  # "(bases" head
    call .Pemit_c  # write the head
    mov r14, [rbx + 16]  # r14 = child count
    sub r14, 2  # r14 = base count (name and body excluded)
    xor r13d, r13d  # r13 = base index
.Ppr_class_mloop:  # print " <base>" for each base
    cmp r13, r14  # index past the bases?
    jae .Ppr_class_mdone  # no: every base printed
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 32 + r13*8]  # rdi = base[index] node
    call .Pprint  # print the base (preserves rbx/r13/r14)
    inc r13  # next base
    jmp .Ppr_class_mloop  # print it
.Ppr_class_mdone:  # every base printed: close, then the final child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 16]  # rax = child count
    mov rdi, [rbx + rax*8 + 16]  # rdi = body block (child[count-1])
    call .Pprint  # print the body (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_class_nobase:  # no base: "(class NAME BODY)"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 32]  # rdi = body block
    call .Pprint  # print the body (preserves rbx)
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_binop:  # "(binop OP LEFT RIGHT)"
    lea rsi, [rip + s_binop]  # "(binop" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (1+ 2- 3* 4/ 5// 6% 7| 8^ 9& 10** 11<< 12>>)
    cmp rax, 1  # "+"?
    je .Ppr_bplus  # yes: spell " +"
    cmp rax, 2  # "-"?
    je .Ppr_bminus  # yes: spell " -"
    cmp rax, 3  # "*" star?
    je .Ppr_bstar  # yes: spell " *"
    cmp rax, 4  # "/"?
    je .Ppr_bslash  # yes: spell " /"
    cmp rax, 5  # "//"?
    je .Ppr_bfloordiv  # yes: spell " //"
    cmp rax, 6  # "%"?
    je .Ppr_bpct  # yes: spell " %"
    cmp rax, 7  # "|"?
    je .Ppr_bpipe  # yes: spell " |"
    cmp rax, 8  # "^"?
    je .Ppr_bcaret  # yes: spell " ^"
    cmp rax, 9  # "&"?
    je .Ppr_bamp  # yes: spell " &"
    cmp rax, 10  # "**"?
    je .Ppr_bpow  # yes: spell " **"
    cmp rax, 11  # "<<"?
    je .Ppr_bshl  # yes: spell " <<"
    cmp rax, 12  # ">>"?
    je .Ppr_bshr  # yes: spell " >>"
    jmp .Ppr_bamp  # otherwise: spell " &" (unreachable: no other aux)
.Ppr_bplus:  # spell " +"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_plus]  # "+" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bminus:  # spell " -"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_minus]  # "-" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bstar:  # spell " *"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_star]  # "*" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bslash:  # spell " /"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_slash]  # "/" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bfloordiv:  # spell " //"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_floordiv]  # "//" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bpct:  # spell " %"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pct]  # "%" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bpipe:  # spell " |"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pipe]  # "|" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bcaret:  # spell " ^"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_caret]  # "^" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bamp:  # spell " &"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_amp]  # "&" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bshl:  # spell " <<" (slice shifts)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_shl]  # "<<" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bshr:  # spell " >>" (slice shifts)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_shr]  # ">>" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_bpow:  # spell " **" (slice power)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_pow]  # "**" spelling
    call .Pemit_c  # write it
    jmp .Ppr_binop_kids  # share the children path
.Ppr_binop_kids:  # left and right follow the operator
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_unary:  # "(unary OP OPERAND)"
    lea rsi, [rip + s_unary]  # "(unary" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (1 -, 2 not, 3 ~)
    cmp rax, 1  # "-"?
    je .Ppr_uminus  # yes: spell " -"
    cmp rax, 3  # "~"?
    je .Ppr_utilde  # yes: spell " ~"
    jmp .Ppr_unot  # otherwise: spell " not"
.Ppr_uminus:  # spell " -"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_minus]  # "-" spelling
    call .Pemit_c  # write it
    jmp .Ppr_unary_kids  # share the children path
.Ppr_utilde:  # spell " ~" (slice shifts)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_tilde]  # "~" spelling
    call .Pemit_c  # write it
    jmp .Ppr_unary_kids  # share the children path
.Ppr_unot:  # spell " not"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_not]  # "not" spelling
    call .Pemit_c  # write it
    jmp .Ppr_unary_kids  # share the children path
.Ppr_unary_kids:  # the operand follows the operator
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_boolop:  # "(boolop and|or OPERANDS...)"
    lea rsi, [rip + s_boolop]  # "(boolop" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (1 and, 2 or)
    cmp rax, 1  # "and"?
    je .Ppr_band  # yes: spell " and"
    jmp .Ppr_bor  # otherwise: spell " or"
.Ppr_band:  # spell " and"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_and]  # "and" spelling
    call .Pemit_c  # write it
    jmp .Ppr_boolop_kids  # share the children path
.Ppr_bor:  # spell " or"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_or]  # "or" spelling
    call .Pemit_c  # write it
    jmp .Ppr_boolop_kids  # share the children path
.Ppr_boolop_kids:  # the operands follow the operator
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_cmp:  # "(cmp OP LEFT RIGHT)"
    lea rsi, [rip + s_cmp]  # "(cmp" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux id (1< 2<= 3== 4!= 5> 6>= 7is 8is-not 9in 10not-in)
    call .Ppr_cmp_op  # spell " <op>" (shares the chain path below)
    jmp .Ppr_cmp_kids  # share the children path
.Ppr_cmp_op:  # spell " <op>" for the aux id in rax: no frame of its own
    cmp rax, 6  # above ">="?
    ja .Ppr_cmp_word  # yes: a word operator (is/is-not/in/not-in)
    cmp rax, 3  # "=="?
    je .Ppr_ceq  # yes: spell " =="
    cmp rax, 4  # "!="?
    je .Ppr_cne  # yes: spell " !="
    cmp rax, 1  # "<"?
    je .Ppr_clt  # yes: spell " <"
    cmp rax, 2  # "<="?
    je .Ppr_cle  # yes: spell " <="
    cmp rax, 5  # ">"?
    je .Ppr_cgt  # yes: spell " >"
    jmp .Ppr_cge  # otherwise: spell " >="
.Ppr_ceq:  # spell " =="
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_eq]  # "==" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cne:  # spell " !="
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_ne]  # "!=" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_clt:  # spell " <"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_lt]  # "<" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cle:  # spell " <="
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_le]  # "<=" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cgt:  # spell " >"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_gt]  # ">" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cge:  # spell " >="
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_ge]  # ">=" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cmp_word:  # a word operator: is/is-not/in/not-in
    cmp rax, 7  # "is"?
    je .Ppr_cis  # yes: spell " is"
    cmp rax, 8  # "is-not"?
    je .Ppr_cisnot  # yes: spell " is-not"
    cmp rax, 9  # "in"?
    je .Ppr_cin  # yes: spell " in"
    jmp .Ppr_cnotin  # otherwise: spell " not-in"
.Ppr_cis:  # spell " is"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_is]  # "is" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cisnot:  # spell " is-not"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_isnot]  # "is-not" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cin:  # spell " in"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_in]  # "in" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cnotin:  # spell " not-in"
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    lea rsi, [rip + s_notin]  # "not-in" spelling
    call .Pemit_c  # write it
    ret  # back to the operator user
.Ppr_cmp_kids:  # left and right follow the operator
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_cmpchain:  # "(cmp-chain OP... OPERAND...)"
    lea rsi, [rip + s_cmpchain]  # "(cmp-chain" head
    call .Pemit_c  # write the head
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = aux op count
    mov r15, rax  # r15 = op count (frame-saved across .Pemit_c)
    mov r14, [rbx + 16]  # r14 = operand count (frame-saved)
    xor r13d, r13d  # r13 = op index
.Ppr_cc_op:  # spell one operator per pass
    cmp r13, r15  # index past the op count?
    jae .Ppr_cc_kids  # no: every operator spelled
    lea rax, [r14 + r13]  # rax = operands + index: the op slot
    mov rax, [rbx + rax*8 + 24]  # rax = raw op id trailing the children
    call .Ppr_cmp_op  # spell " <op>" (frame regs survive the call)
    inc r13  # next operator
    jmp .Ppr_cc_op  # spell it
.Ppr_cc_kids:  # the operands follow the operators
    xor r13d, r13d  # r13 = first child index
    call .Ppr_kids  # print " <child>" for each of the r14 children
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_call:  # "(call CALLEE ARGS...)"
    lea rsi, [rip + s_call]  # "(call" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_attr:  # "(attr RECEIVER METHOD)": method is bare text
    lea rsi, [rip + s_attr]  # "(attr" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 24]  # rdi = receiver node
    call .Pprint  # print the receiver (preserves rbx)
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 32]  # rax = method-name leaf
    mov rsi, [rax + 24]  # rsi = method-name text pointer
    mov rdx, [rax + 32]  # rdx = method-name text length
    call .Pemit  # write the method-name bytes
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_kw:  # "(kw (name KEY) VALUE)"
    lea rsi, [rip + s_kw]  # "(kw" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_star:  # "(star)" bare or "(star EXPR)" unpacking
    lea rsi, [rip + s_starxp]  # "(star" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count (0 bare, 1 unpacking)
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_dstar:  # "(dstar EXPR)"
    lea rsi, [rip + s_dstar]  # "(dstar" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_import:  # "(import ALIAS...)"
    lea rsi, [rip + s_import]  # "(import" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_from:  # "(from LEVEL (name MOD) ALIAS...)"
    lea rsi, [rip + s_from]  # "(from" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 8]  # rax = info word
    shr rax, 32  # rax = dot level
    lea rsi, [rip + numbuf + 32]  # rsi = scratch end, digits grow down
    mov rcx, 10  # rcx = decimal divisor
    test rax, rax  # level zero?
    jnz .Pfr_loop  # no: divide out the digits
    dec rsi  # yes: the single digit 0
    mov byte ptr [rsi], 0x30  # spell zero
    jmp .Pfr_done  # print the one byte
.Pfr_loop:  # peel one decimal digit per pass
    xor edx, edx  # clear the high half for div
    div rcx  # rax = quotient, rdx = digit
    add dl, 0x30  # digit to ASCII
    dec rsi  # grow down one byte
    mov [rsi], dl  # store the digit
    test rax, rax  # quotient exhausted?
    jnz .Pfr_loop  # no: peel the next digit
.Pfr_done:  # rsi points at the first digit
    lea rdx, [rip + numbuf + 32]  # rdx = scratch end
    sub rdx, rsi  # rdx = digit count
    call .Pemit  # write the digits (rbx survives: write_all spares it)
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_as:  # "(as MOD LOCAL)"
    lea rsi, [rip + s_as]  # "(as" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 24]  # rax = child 0 (module NAME leaf)
    mov rsi, [rax + 24]  # rsi = module text pointer
    mov rdx, [rax + 32]  # rdx = module text length
    call .Pemit  # write the module bytes
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 32]  # rax = child 1 (local NAME leaf)
    mov rsi, [rax + 24]  # rsi = local text pointer
    mov rdx, [rax + 32]  # rdx = local text length
    call .Pemit  # write the local bytes
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_default:  # "(default (name NAME) VALUE)"
    lea rsi, [rip + s_default]  # "(default" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_vararg:  # "(vararg (name NAME))"
    lea rsi, [rip + s_vararg]  # "(vararg" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_kwonly:  # "(kwonly (name NAME))"
    lea rsi, [rip + s_kwonly]  # "(kwonly" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_kwdefault:  # "(kwdefault (name NAME) VALUE)"
    lea rsi, [rip + s_kwdefault]  # "(kwdefault" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_kwarg:  # "(kwarg (name NAME))"
    lea rsi, [rip + s_kwarg]  # "(kwarg" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_list:  # "(list ELEMS...)" (empty lists print "(list)")
    lea rsi, [rip + s_list]  # "(list" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_tuple:  # "(tuple ELEMS...)" (empty tuples print "(tuple)")
    lea rsi, [rip + s_tuple]  # "(tuple" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_dict:  # "(dict PAIRS...)" (empty dicts print "(dict)")
    lea rsi, [rip + s_dict]  # "(dict" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_pair:  # "(pair KEY VALUE)"
    lea rsi, [rip + s_pair]  # "(pair" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_index:  # "(index BASE INDEX)"
    lea rsi, [rip + s_index]  # "(index" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_slice:  # "(slice BASE LO HI STEP)": absent bounds print "_"
    lea rsi, [rip + s_slice]  # "(slice" head
    call .Pemit_c  # write the head
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rdi, [rbx + 24]  # rdi = base node
    call .Pprint  # print the base (preserves rbx)
    mov r13, 1  # r13 = first bound index
.Ppr_slice_loop:  # one bound per pass: node or "_" for absent
    cmp r13, 4  # index past the bounds?
    jae .Ppr_slice_out  # yes: every bound printed
    lea rsi, [rip + s_space]  # " " separator
    call .Pemit_c  # write the separator
    mov rax, [rbx + 24 + r13*8]  # rax = bound child (0 when absent)
    test rax, rax  # absent?
    jz .Ppr_slice_under  # yes: spell "_"
    mov rdi, rax  # rdi = bound node
    call .Pprint  # print the bound (preserves rbx/r13)
    inc r13  # next bound
    jmp .Ppr_slice_loop  # print it
.Ppr_slice_under:  # an absent bound: spell "_"
    lea rsi, [rip + s_under]  # "_" spelling
    call .Pemit_c  # write it
    inc r13  # next bound
    jmp .Ppr_slice_loop  # print it
.Ppr_slice_out:  # every bound printed
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_listcomp:  # "(listcomp ELT COMP)"
    lea rsi, [rip + s_listcomp]  # "(listcomp" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_dictcomp:  # "(dictcomp KEY VALUE COMP)"
    lea rsi, [rip + s_dictcomp]  # "(dictcomp" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_comp:  # "(comp TARGET ITER IFS...)"
    lea rsi, [rip + s_comp]  # "(comp" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_fstr:  # "(fstr PARTS...)" (empty f-strings print "(fstr)")
    lea rsi, [rip + s_fstr]  # "(fstr" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Ppr_field:  # "(field EXPR)"
    lea rsi, [rip + s_field]  # "(field" head
    call .Pemit_c  # write the head
    xor r13d, r13d  # r13 = first child index
    mov r14, [rbx + 16]  # r14 = child count
    call .Ppr_kids  # print " <child>" for each child
    lea rsi, [rip + s_close]  # ")" closer
    call .Pemit_c  # write the closer
    jmp .Pprint_out  # done with this node
.Pprint_out:  # shared return for the printer frame
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the parent node or the parse driver
.Pmini_tok:  # tokenize f-string bytes [rdi, rsi): rdx line, r10 strtok
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the cursor
    push r13  # r13 keeps the line number
    push r14  # r14 keeps the content end
    push r15  # r15 keeps the mini-token base
    push r10  # spill the STR token (no calls in the loop, alignment safe)
    mov rbx, rdi  # rbx = cursor starts at the content
    mov r13, rdx  # r13 = line for every mini token
    mov r14, rsi  # r14 = content end
    mov r15, [rip + arena_ptr]  # r15 = mini-token base
.Pmini_loop:  # one mini token at rbx
    cmp rbx, r14  # cursor past the content?
    jae .Pmini_eof  # yes: terminate the array
    mov al, [rbx]  # al = content byte
    cmp al, 0x20  # space?
    je .Pmini_space  # yes: skip it
    cmp al, 0x09  # tab?
    je .Pmini_space  # yes: skip it
    cmp al, 0x23  # "#" hash?
    je .Pmini_bad  # yes: comments never appear inside fields
    cmp al, 0x0d  # carriage return?
    je .Pmini_bad  # yes: files are LF-only
    cmp al, 0x80  # high byte?
    jae .Pmini_bad  # yes: ASCII-only (the tokenizer already refused these)
    cmp al, 0x5f  # underscore?
    je .Pmini_name  # yes: NAME token
    cmp al, 0x41  # below uppercase A?
    jb .Pmini_notupper  # maybe lowercase or a digit
    cmp al, 0x5a  # at or below uppercase Z?
    jbe .Pmini_name  # yes: NAME token
.Pmini_notupper:  # not uppercase: try lowercase
    cmp al, 0x61  # below lowercase a?
    jb .Pmini_notname  # maybe a digit
    cmp al, 0x7a  # at or below lowercase z?
    jbe .Pmini_name  # yes: NAME token
.Pmini_notname:  # not a letter: try digits
    cmp al, 0x30  # below "0"?
    jb .Pmini_notint  # maybe a quote or operator
    cmp al, 0x39  # at or below "9"?
    jbe .Pmini_int  # yes: INT token
.Pmini_notint:  # not a digit: try quotes
    cmp al, 0x27  # single quote?
    je .Pmini_str  # yes: STR token
    cmp al, 0x22  # double quote?
    je .Pmini_str  # yes: STR token
    lea rcx, [rbx + 1]  # rcx = second byte position
    cmp rcx, r14  # room for a two-byte operator?
    jae .Pmini_single  # no: single only
    mov ax, [rbx]  # ax = two bytes, first byte low
    cmp ax, 0x2f2f  # "//" floor-divide?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d3d  # "==" equal?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d21  # "!=" not-equal?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d3c  # "<=" less-or-equal?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d3e  # ">=" greater-or-equal?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d2b  # "+=" plus-assign?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d2d  # "-=" minus-assign?
    je .Pmini_op2  # yes: two-byte OP
    cmp ax, 0x3d2a  # "*=" times-assign?
    je .Pmini_op2  # yes: two-byte OP
    jmp .Pmini_single  # no pair matched: try one byte
.Pmini_op2:  # a two-byte operator at rbx: emit OP, advance two
    mov r8d, 4  # r8d = OP kind id
    mov r9, rbx  # r9 = text pointer
    mov r10d, 2  # r10d = two bytes
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the new token
    mov [rax], r8  # +0 kind id
    mov [rax + 8], r13  # +8 source line
    mov [rax + 16], r10  # +16 text length
    mov [rax + 24], r9  # +24 text pointer
    add rbx, 2  # past both bytes
    jmp .Pmini_loop  # next token
.Pmini_single:  # one operator byte in al: check the admitted singles
    cmp al, 0x2b  # "+"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x2d  # "-"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x2a  # "*" (power "**" is refused by the expression parser)?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x2f  # "/"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x25  # "%"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x3c  # "<"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x3e  # ">"?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x3d  # "="?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x21  # "!" (only valid inside "!=", kept lenient)?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x2c  # "," comma?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x3a  # ":" colon?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x2e  # "." dot?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x28  # "(" open paren?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x29  # ")" close paren?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x5b  # "[" open bracket?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x5d  # "]" close bracket?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x7b  # "{" open brace?
    je .Pmini_op1  # yes: single OP below
    cmp al, 0x7d  # "}" close brace?
    je .Pmini_op1  # yes: single OP below
    jmp .Pmini_bad  # anything else: no mini token starts here
.Pmini_op1:  # a single-byte operator at rbx: emit OP, advance one
    mov r8d, 4  # r8d = OP kind id
    mov r9, rbx  # r9 = text pointer
    mov r10d, 1  # r10d = one byte
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the new token
    mov [rax], r8  # +0 kind id
    mov [rax + 8], r13  # +8 source line
    mov [rax + 16], r10  # +16 text length
    mov [rax + 24], r9  # +24 text pointer
    inc rbx  # past the byte
    jmp .Pmini_loop  # next token
.Pmini_space:  # whitespace between mini tokens
    inc rbx  # past the space or tab
    jmp .Pmini_loop  # next token
.Pmini_name:  # NAME token starts at rbx
    mov r8, rbx  # r8 = end hunter
    inc r8  # first byte already classified
.Pmini_name_loop:  # extend over letters, digits, underscores
    cmp r8, r14  # hunter past the content?
    jae .Pmini_name_emit  # yes: the whole tail is the name
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x5f  # underscore?
    je .Pmini_name_next  # yes: keep it
    cmp cl, 0x41  # below uppercase A?
    jb .Pmini_name_cklo  # maybe lowercase or a digit
    cmp cl, 0x5a  # at or below uppercase Z?
    jbe .Pmini_name_next  # yes: keep it
.Pmini_name_cklo:  # not uppercase: try lowercase, then digits
    cmp cl, 0x61  # below lowercase a?
    jb .Pmini_name_ckdg  # maybe a digit
    cmp cl, 0x7a  # at or below lowercase z?
    jbe .Pmini_name_next  # yes: keep it
    jmp .Pmini_name_emit  # anything else ends the name
.Pmini_name_ckdg:  # not a letter: digits continue too
    cmp cl, 0x30  # below "0"?
    jb .Pmini_name_emit  # ends the name
    cmp cl, 0x39  # at or below "9"?
    jbe .Pmini_name_next  # yes: keep it
    jmp .Pmini_name_emit  # anything else ends the name
.Pmini_name_next:  # one more name byte
    inc r8  # past it
    jmp .Pmini_name_loop  # check the next byte
.Pmini_name_emit:  # name is [rbx, r8): emit NAME
    mov r9, rbx  # r9 = text pointer
    mov r10, r8  # r10 = end hunter
    sub r10, rbx  # r10 = byte length
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the new token
    mov qword ptr [rax], 1  # +0 NAME kind id
    mov [rax + 8], r13  # +8 source line
    mov [rax + 16], r10  # +16 text length
    mov [rax + 24], r9  # +24 text pointer
    mov rbx, r8  # rbx = past the name
    jmp .Pmini_loop  # next token
.Pmini_int:  # INT token starts at rbx
    mov r8, rbx  # r8 = end hunter
    inc r8  # first digit already classified
.Pmini_int_loop:  # extend over digits only
    cmp r8, r14  # hunter past the content?
    jae .Pmini_int_emit  # yes: the whole tail is digits
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x30  # below "0"?
    jb .Pmini_int_emit  # ends the number
    cmp cl, 0x39  # at or below "9"?
    ja .Pmini_int_emit  # ends the number
    inc r8  # one more digit
    jmp .Pmini_int_loop  # check the next byte
.Pmini_int_emit:  # digits are [rbx, r8): emit INT
    mov r9, rbx  # r9 = text pointer
    mov r10, r8  # r10 = end hunter
    sub r10, rbx  # r10 = byte length
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the new token
    mov qword ptr [rax], 2  # +0 INT kind id
    mov [rax + 8], r13  # +8 source line
    mov [rax + 16], r10  # +16 text length
    mov [rax + 24], r9  # +24 text pointer
    mov rbx, r8  # rbx = past the digits
    jmp .Pmini_loop  # next token
.Pmini_str:  # a quoted string at rbx: al holds the opening quote
    mov r9b, al  # r9b = quote byte (no calls in the scan)
    lea r8, [rbx + 1]  # r8 = content hunter
.Pmini_str_loop:  # hunt the closing quote inside the content
    cmp r8, r14  # hunter past the content?
    jae .Pmini_bad  # yes: never closed
    mov cl, [r8]  # cl = candidate byte
    cmp cl, 0x5c  # backslash escape?
    je .Pmini_str_esc  # yes: skip both bytes unread
    cmp cl, r9b  # the closing quote?
    je .Pmini_str_found  # yes: emit the contents
    inc r8  # ordinary content byte
    jmp .Pmini_str_loop  # check the next byte
.Pmini_str_esc:  # backslash: the next byte is literal, whatever it is
    add r8, 2  # past both bytes (loop top re-checks the bound)
    cmp r8, r14  # escape runs past the content?
    ja .Pmini_bad  # yes: never closed
    jmp .Pmini_str_loop  # check what follows
.Pmini_str_found:  # string contents are (rbx, r8): emit STR
    lea r9, [rbx + 1]  # r9 = content pointer
    mov r10, r8  # r10 = closing quote position
    sub r10, r9  # r10 = content length
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the new token
    mov qword ptr [rax], 3  # +0 STR kind id
    mov [rax + 8], r13  # +8 source line
    mov [rax + 16], r10  # +16 text length
    mov [rax + 24], r9  # +24 text pointer
    lea rbx, [r8 + 1]  # rbx = past the closing quote
    jmp .Pmini_loop  # next token
.Pmini_eof:  # the content is tokenized: append the EOF terminator
    mov rax, [rip + arena_ptr]  # rax = free mini-token slot
    lea rcx, [rax + 32]  # rcx = cursor past the slot
    cmp rcx, [rip + arena_end]  # past the arena?
    ja .Lno_memory  # yes: spell out-of-memory, exit 1
    mov [rip + arena_ptr], rcx  # bump past the terminator
    mov [rip + mini_base], r15  # remember the mini array for error clamping
    mov [rip + mini_end], rcx  # exclusive mini end (terminator included)
    mov qword ptr [rax], 8  # +0 EOF kind id
    mov [rax + 8], r13  # +8 source line
    mov qword ptr [rax + 16], 0  # +16 no text length
    mov qword ptr [rax + 24], 0  # +24 no text pointer
    mov rax, r15  # rax = mini-token base
    pop r10  # drop the STR spill
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the f-string with the mini base
.Pmini_bad:  # a bad byte in the field at rbx: blame the STR token
    mov rdx, [rsp]  # rdx = STR token (top of the mini frame)
    xor eax, eax  # rax = 0 means refused
    pop r10  # drop the STR spill
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the f-string with 0 (rdx = offender)
.Pn_bad:  # no valid number at r15
    mov rdx, r15  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Pat_bad:  # no atom starts at rdi
    mov rdx, rdi  # rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    jmp .Pfail_bad  # refuse with "bad token"
.Punary:  # parse an optional unary prefix at rdi: no frame, tail-calls
    cmp qword ptr [rdi], 4  # OP kind?
    jne .Punary_notop  # no: maybe "not", else power
    cmp qword ptr [rdi + 16], 1  # single-byte operator?
    jne .Ppower  # no: power starts here
    mov rax, [rdi + 24]  # rax = operator text pointer
    mov al, [rax]  # al = the operator byte
    cmp al, 0x2d  # "-" minus?
    je .Punary_minus  # yes: negate the operand
    cmp al, 0x2b  # "+" plus?
    je .Punary_unsup  # yes: unary plus is refused
    cmp al, 0x7e  # "~" invert?
    je .Punary_invert  # yes: slice-shifts inverts the operand
    jmp .Ppower  # anything else: power starts here
.Punary_notop:  # not an operator: check "not", else power
    cmp qword ptr [rdi], 1  # NAME kind?
    jne .Ppower  # no: power starts here
    lea rsi, [rip + k_not]  # compare against "not"
    mov edx, 3  # three bytes
    call .Ptok_is  # rax = 1 for "not" (rdi survives: read-only)
    test eax, eax  # "not"?
    jz .Ppower  # no: power starts here
    jmp .Pnot  # yes: parse a "not" chain (tail-call, rdi intact)
.Punary_minus:  # "-" at rdi: negate the operand, INT64_MIN spelled whole
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the minus token
    push r13  # r13 keeps the operand line for the node
    push r14  # placeholder callee-saved
    push r15  # r15 keeps the operand node
    mov rbx, rdi  # rbx = minus token for the line number
    lea rax, [rdi + 32]  # rax = candidate INT token
    cmp qword ptr [rax], 2  # INT kind?
    jne .Punary_rec  # no: recurse for a general operand
    cmp qword ptr [rax + 16], 19  # nineteen digits?
    jne .Punary_rec  # no: recurse for a general operand
    mov rdi, [rax + 24]  # rdi = digit text pointer
    lea rsi, [rip + lit_i64min]  # compare against "9223372036854775808"
    mov ecx, 19  # nineteen bytes to match
.Pum_cmp:  # compare one digit per pass (leaf loop, no calls inside)
    mov r8b, [rdi]  # r8b = file digit
    cmp r8b, [rsi]  # same as the reference digit?
    jne .Punary_rec  # no: a general operand, not INT64_MIN
    inc rdi  # past the file digit
    inc rsi  # past the reference digit
    dec ecx  # one fewer to check
    jnz .Pum_cmp  # check the next digit
    # Power binds tighter than unary, so "-LIT ** e" negates the power:
    # the literal is not directly under the minus, and a bare 2**63 is
    # out of range — refuse it via the general path below, like the
    # reference does, instead of spelling INT64_MIN here.
    lea rax, [rbx + 64]  # rax = cursor after "-" and the 19 digits
    cmp qword ptr [rax], 4  # OP kind?
    jne .Pum_i64min  # no: genuinely INT64_MIN under unary minus
    cmp qword ptr [rax + 16], 1  # single-byte operator?
    jne .Pum_i64min  # no: genuinely INT64_MIN
    mov rcx, [rax + 24]  # rcx = operator text pointer
    cmp byte ptr [rcx], 0x2a  # "*" star?
    jne .Pum_i64min  # no: genuinely INT64_MIN
    inc rcx  # rcx = where the second star must start (adjacency)
    cmp qword ptr [rax + 32], 4  # next token an OP too?
    jne .Pum_i64min  # no: genuinely INT64_MIN
    cmp qword ptr [rax + 32 + 16], 1  # next single-byte?
    jne .Pum_i64min  # no: genuinely INT64_MIN
    cmp qword ptr [rax + 32 + 24], rcx  # adjacent stars?
    jne .Pum_i64min  # no: genuinely INT64_MIN
    mov rcx, [rax + 32 + 24]  # rcx = next operator text pointer
    cmp byte ptr [rcx], 0x2a  # second star ("**" power)?
    je .Punary_rec  # yes: not INT64_MIN's spelling, refuse the literal below
.Pum_i64min:  # the digits really are INT64_MIN under unary minus
    mov rdi, 15  # rdi = tag NUM for the INT64_MIN literal
    mov esi, [rax + 8]  # esi = INT line (low half of info)
    xor edx, edx  # rdx = aux 0 (no text length stored here: ch holds it)
    mov rcx, 2  # rcx = two children (pointer, length)
    call .Palloc  # rax = NUM node (clobbers rdi/rsi/rdx/rcx only)
    mov rcx, [rbx + 32 + 24]  # rcx = digit text pointer
    mov [rax + 24], rcx  # child 0 = text pointer
    mov qword ptr [rax + 32], 19  # child 1 = text length
    mov r15, rax  # r15 keeps the NUM node for the UNARY wrapper
    mov eax, [rbx + 8]  # eax = minus line (low half of info)
    mov rsi, rax  # rsi = line for the UNARY node
    mov rdi, 21  # rdi = tag UNARY
    mov edx, 1  # rdx = aux 1 for "-"
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = UNARY node (rbx/r15 survive: callee-saved)
    mov [rax + 24], r15  # child 0 = INT64_MIN literal
    lea rdx, [rbx + 64]  # rdx = cursor past "-" and the digits
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the UNARY-wrapped INT64_MIN node
.Punary_rec:  # a general operand: recurse, then wrap in UNARY minus
    lea rdi, [rbx + 32]  # rdi = cursor past "-"
    call .Punary  # rax = operand, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Punary_fail  # yes: unwind with 0
    mov r15, rax  # r15 keeps the operand node
    mov r14, rdx  # r14 keeps the cursor (.Palloc clobbers rdx)
    mov eax, [rbx + 8]  # eax = minus line (low half of info)
    mov rsi, rax  # rsi = line for the UNARY node
    mov rdi, 21  # rdi = tag UNARY
    mov edx, 1  # rdx = aux 1 for "-"
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = UNARY node (clobbers rdi/rsi/rdx/rcx only)
    mov [rax + 24], r15  # child 0 = operand
    mov rdx, r14  # rdx = cursor past the operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the UNARY node (rdx = cursor)
# ---- slice shifts: unary ~ (aux 3), mirroring minus without INT64_MIN ----
.Punary_invert:  # "~" at rdi: invert the operand below
    push rbp  # save rbp for the frame chain
    mov rbp, rsp  # rbp marks this frame
    push rbx  # rbx keeps the tilde token
    push r13  # r13 keeps the operand line for the node
    push r14  # placeholder callee-saved
    push r15  # r15 keeps the operand node
    mov rbx, rdi  # rbx = tilde token for the line number
    lea rdi, [rbx + 32]  # rdi = cursor past "~"
    call .Punary  # rax = operand, rdx = cursor past it
    test rax, rax  # operand refused?
    jz .Punary_fail  # yes: unwind with 0 (shared frame shape)
    mov r15, rax  # r15 keeps the operand node
    mov r14, rdx  # r14 keeps the cursor (.Palloc clobbers rdx)
    mov eax, [rbx + 8]  # eax = tilde line (low half of info)
    mov rsi, rax  # rsi = line for the UNARY node
    mov rdi, 21  # rdi = tag UNARY
    mov edx, 3  # rdx = aux 3 for "~"
    mov rcx, 1  # rcx = one child
    call .Palloc  # rax = UNARY node (rbx/r15 survive: callee-saved)
    mov [rax + 24], r15  # child 0 = operand
    mov rdx, r14  # rdx = cursor past the operand
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back to the caller with the UNARY node (rdx = cursor)
.Punary_unsup:  # a refused unary prefix at rdi
    mov rdx, rdi  # rdx = offending token
    jmp .Pfail_unsup  # refuse with "unsupported"
.Punary_fail:  # the operand refused: rax = 0, rdx = offending token
    pop r15  # restore r15
    pop r14  # restore r14
    pop r13  # restore r13
    pop rbx  # restore rbx
    pop rbp  # restore rbp
    ret  # back up the chain with 0 (rdx untouched)

.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety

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
    mov rax, [rip + tok_count]  # rax = token count
    imul rax, rax, 32  # rax = array byte size (32 bytes each)
    mov rbx, [rip + tok_base]  # rbx = walk cursor
    lea rbp, [rbx + rax]  # rbp = array end
.Ldump:  # replay the array to stdout, one line per token
    cmp rbx, rbp  # cursor past the array?
    jae .Ldone  # yes: every token printed, exit 0
    mov eax, [rbx]  # eax = kind id (low half of the qword)
    cmp eax, 1  # NAME?
    je .Ld_name  # WORD text shape below
    cmp eax, 2  # INT?
    je .Ld_int  # WORD text shape below
    cmp eax, 3  # STR?
    je .Ld_str  # WORD text shape below
    cmp eax, 4  # OP?
    je .Ld_op  # WORD text shape below
    cmp eax, 5  # NEWLINE?
    je .Ld_newline  # bare marker shape below
    cmp eax, 6  # INDENT?
    je .Ld_indent  # bare marker shape below
    cmp eax, 7  # DEDENT?
    je .Ld_dedent  # bare marker shape below
    jmp .Ld_eof  # anything else is EOF (only kind 8 exists)
.Ld_name:  # NAME <text> line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_name]  # "NAME " with the trailing space
    mov edx, 5  # five bytes
    call write_all  # write the kind word (short write aborts below)
    test eax, eax  # full word landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    mov rsi, [rbx + 24]  # token text pointer
    mov edx, [rbx + 16]  # token text length (low half: lines are short)
    call write_all  # write the raw name bytes
    test eax, eax  # all bytes landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_nl]  # one newline byte
    mov edx, 1  # one byte
    call write_all  # end the line
    test eax, eax  # newline landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_int:  # INT <digits> line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_int]  # "INT " with the trailing space
    mov edx, 4  # four bytes
    call write_all  # write the kind word
    test eax, eax  # full word landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    mov rsi, [rbx + 24]  # token text pointer
    mov edx, [rbx + 16]  # token text length (low half: lines are short)
    call write_all  # write the raw digit bytes
    test eax, eax  # all bytes landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_nl]  # one newline byte
    mov edx, 1  # one byte
    call write_all  # end the line
    test eax, eax  # newline landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_str:  # STR <bytes> line (empty strings print "STR " plus newline)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_str]  # "STR " with the trailing space
    mov edx, 4  # four bytes
    call write_all  # write the kind word
    test eax, eax  # full word landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    mov rsi, [rbx + 24]  # token text pointer
    mov edx, [rbx + 16]  # token text length (low half: lines are short)
    call write_all  # write the raw content bytes (zero is fine)
    test eax, eax  # all bytes landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_nl]  # one newline byte
    mov edx, 1  # one byte
    call write_all  # end the line
    test eax, eax  # newline landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_op:  # OP <text> line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_op]  # "OP " with the trailing space
    mov edx, 3  # three bytes
    call write_all  # write the kind word
    test eax, eax  # full word landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    mov rsi, [rbx + 24]  # token text pointer
    mov edx, [rbx + 16]  # token text length (low half: lines are short)
    call write_all  # write the one or two punctuation bytes
    test eax, eax  # all bytes landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    mov rdi, 1  # stdout fd
    lea rsi, [rip + ch_nl]  # one newline byte
    mov edx, 1  # one byte
    call write_all  # end the line
    test eax, eax  # newline landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_newline:  # NEWLINE line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_newline]  # whole line including the newline
    mov edx, 8  # eight bytes
    call write_all  # write the marker line
    test eax, eax  # full line landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_indent:  # INDENT line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_indent]  # whole line including the newline
    mov edx, 7  # seven bytes
    call write_all  # write the marker line
    test eax, eax  # full line landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_dedent:  # DEDENT line
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_dedent]  # whole line including the newline
    mov edx, 7  # seven bytes
    call write_all  # write the marker line
    test eax, eax  # full line landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token
.Ld_eof:  # EOF line (kind 8, the only one left)
    mov rdi, 1  # stdout fd
    lea rsi, [rip + w_eof]  # whole line including the newline
    mov edx, 4  # four bytes
    call write_all  # write the marker line
    test eax, eax  # full line landed?
    jnz .Lwrite_fail  # no: spell it, exit 1
    add rbx, 32  # past this token
    jmp .Ldump  # next token (falls out: EOF is last)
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
    .ascii "usage: tok.elf <file>\n"  # exact stderr bytes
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
.section .bss  # zeroed writable section for arena and scan state
.p2align 3  # align every following qword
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
.section .note.GNU-stack,"",@progbits  # mark stack non-executable for safety

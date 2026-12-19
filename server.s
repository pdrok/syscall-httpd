.section .text
.global _start

_start:
    # rt_sigaction(SIGPIPE, &ignore_sigpipe, NULL, 8)
    movl $13, %eax
    movl $13, %edi
    leaq .Lignore_sigpipe(%rip), %rsi
    xorl %edx, %edx
    movl $8, %r10d
    syscall
    testq %rax, %rax
    js   .Lfatal
    
    # Explicitly ignoring SIGCHLD lets Linux reap exited children
    movl $13, %eax              # rt_sigaction
    movl $17, %edi              # SIGCHLD
    leaq .Lignore_sigpipe(%rip), %rsi  # Reuse the SIG_IGN action
    xorl %edx, %edx
    movl $8, %r10d
    syscall
    testq %rax, %rax
    js    .Lfatal

    # Open public/ and keep its directory descriptor.
    movl $257, %eax             # openat
    movl $-100, %edi            # AT_FDCWD
    leaq .Lpublic_dir(%rip), %rsi
    movl $0x30000, %edx         # O_RDONLY | O_DIRECTORY | O_NOFOLLOW
    xorl %r10d, %r10d
    syscall
    testq %rax, %rax
    js    .Lfatal
    movl  %eax, .Lroot_fd(%rip)

    # socket(AF_INET, SOCK_STREAM, 0)
    movl $41, %eax
    movl $2, %edi
    movl $1, %esi
    xorl %edx, %edx
    syscall
    testq %rax, %rax
    js   .Lfatal
    movl %eax, %ebx 		# Save listening socket for every accept
    movl %ebx, %edi

    # bind(fd, &address, 16)
    movl $49, %eax
    leaq .Laddress(%rip), %rsi
    movl $16, %edx
    syscall
    testq %rax, %rax
    js   .Lfatal

    # listen(fd, 1)
    movl  $50, %eax
    movl  $1, %esi
    movl  %ebx, %edi
    syscall
    testq %rax, %rax
    js    .Lfatal

    movl $39, %eax              # getpid()
    syscall
    movq  %rax, %r14            # Remember the listener's PID

.Laccept:
    movl  $43, %eax		# accept(listener, NULL, NULL)
    movl  %ebx, %edi
    xorl  %esi, %esi
    xorl  %edx, %edx
    syscall
    cmpq  $-4, %rax		# EINTR: retry
    je    .Laccept
    cmpq  $-103, %rax		# ECONNABORTED: wait for another client
    je    .Laccept
    testq %rax, %rax
    js    .Lfatal
    movl  %eax, %r15d           # Accept client socket
    movl  $57, %eax             # fork()
    syscall
    testq %rax, %rax
    js    .Lfork_failed
    jz    .Lworker              # fork returns 0 in the child

    # Parent: close its copy of the client socket and keep listening
    movl $3, %eax
    movl %r15d, %edi
    syscall
    jmp    .Laccept

.Lfork_failed:
    movl $3, %eax
    movl %r15d, %edi
    syscall
    jmp .Lfatal

.Lworker:
    # Stop this child if the listener dies, even during a blocking read.
    movl $110, %eax             # getppid()
    syscall
    cmpq  %r14, %rax
    jne   .Lworker_exit

    movl  $157, %eax            # prctl()
    movl  $1, %edi              # PR_SET_PDEATHSIG
    movl  $15, %esi             # SIGTERM
    xorl  %edx, %edx
    xorl  %r10d, %r10d
    xorl  %r8d, %r8d
    syscall
    testq %rax, %rax
    js    .Lworker_exit

    movl  $110, %eax            # Recheck in case the parent died during setup
    syscall
    cmpq  %r14, %rax
    jne   .Lworker_exit

    movl  $3, %eax              # Child closes its copy of the listener
    movl  %ebx, %edi
    syscall
    movl %r15d, %edi            # Client socket for read
    movl $-1, %r12d             # No file open yet
    leaq  .Lbuffer(%rip), %rsi  # where read stores the next bytes
    movq  %rsi, %r13		# where scanning for \r\n\r\n starts
    leaq  .Lbuffer_end(%rip), %r14
.Lread:
    # read(client_fd, next_free_byte, remaining_space)
    movq  %r14, %rdx
    subq  %rsi, %rdx
    jz    .Lerror		# Buffer filled before headers ended
    xorl  %eax, %eax		# Syscall 0: read
    syscall
    testq  %rax, %rax
    jle    .Lerror		# Read failed or client disconnected
    addq  %rax, %rsi		# Advance past the bytes just read

    # Look for "\r\n\r\n", the blank line ending the HTTP headers.
    # Only check positions where all four bytes are available.
    leaq   -3(%rsi), %rax
.Lscan:
    cmpq   %rax, %r13
    jae    .Lread
    cmpl   $0x0a0d0a0d, (%r13)	# Four bytes: 0d 0a 0d 0a
    je     .Lrespond
    incq   %r13
    jmp    .Lscan

.Lrespond:
    xorl    %r9d, %r9d             # No decoded path yet
    movb    $0, .Lhead_only(%rip)
    leaq    .Lbuffer(%rip), %rsi
    leaq    5(%rsi), %rax           # First byte after "GET /"
    cmpq    %rax, %r13
    jbe     .Lnot_found
    cmpl    $0x20544547, (%rsi)     # "GET "
    je      .Lneed_slash

    cmpl    $0x44414548, (%rsi)     # "HEAD"
    jne     .Lnot_found
    cmpb    $32, 4(%rsi)
    jne     .Lnot_found
    movb    $1, .Lhead_only(%rip)
    incq    %rsi                    # HEAD is one byte longer than GET
    incq    %rax
    cmpq    %rax, %r13
    jbe     .Lnot_found

.Lneed_slash:
    cmpb    $47, 4(%rsi)
    jne     .Lnot_found
    movq    %rax, %rdx              # Read cursor: after the slash
    leaq    .Lbuffer+5(%rip), %rsi  # Same decoded path location for both methods
    movq    %rsi, %r9

.Lpath_byte:
    cmpq   %r13, %rdx
    jae    .Lnot_found
    movzbl (%rdx), %eax
    incq   %rdx
    cmpb   $47, %al             # A literal '/' separates directories
    je     .Lstore_path_byte
    cmpb   $32, %al             # Space ends the request target
    je     .Lpath_end
    cmpb   $63, %al		# '?' begins a query string; ignore it
    je     .Lpath_end
    jb     .Lpath_low_byte
    jmp    .Lstore_byte

.Lpath_low_byte:
    cmpb   $32, %al
    jb     .Lnot_found
    cmpb   $37, %al		# '%' begins a two-digit hex escape
    jne    .Lstore_byte
    leaq   2(%rdx), %rax
    cmpq   %r13, %rax
    ja     .Lnot_found

    movzbl (%rdx), %eax
    call   .Lhex
    cmpl   $15, %eax
    ja     .Lnot_found
    movl   %eax, %r8d
    shll   $4, %r8d

    movzbl 1(%rdx), %eax
    call   .Lhex
    cmpl   $15, %eax
    ja     .Lnot_found
    orl    %r8d, %eax
    addq   $2, %rdx

.Lstore_byte:
    testb  %al, %al		# Reject an encoded NUL (%00)
    jz     .Lnot_found
    cmpb   $47, %al		# Reject an encoded slash (%2F)
    je     .Lnot_found
.Lstore_path_byte:
    movb   %al, (%r9)
    incq   %r9
    jmp    .Lpath_byte

.Lpath_end:
    movq   %r9, %rax
    subq   %rsi, %rax
    jz     .Ldefault_index
    leaq   .Lresponse_binary(%rip), %rbp

    cmpq   $3, %rax
    jb     .Lterminate_name
    cmpw   $0x6a2e, -3(%r9)     # ".j"
    jne    .Ltype_four
    cmpb   $115, -1(%r9)       # 's' completes ".js"
    jne    .Ltype_four
    leaq   .Lresponse_js(%rip), %rbp
    jmp    .Lterminate_name

.Ltype_four:
    cmpq   $4, %rax
    jb     .Lterminate_name
    movl   -4(%r9), %edx

.macro MIME4 suffix, header
    cmpl $\suffix, %edx
    jne  1f
    leaq \header(%rip), %rbp
    jmp  .Lterminate_name
1:
.endm

    MIME4 0x6d74682e, .Lresponse        # .htm
    MIME4 0x7373632e, .Lresponse_css    # .css
    MIME4 0x676e702e, .Lresponse_png    # .png
    MIME4 0x67706a2e, .Lresponse_jpeg   # .jpg
    MIME4 0x6776732e, .Lresponse_svg    # .svg
    MIME4 0x6669672e, .Lresponse_gif    # .gif
    MIME4 0x7478742e, .Lresponse_text   # .txt

    cmpq  $5, %rax
    jb    .Lterminate_name
    cmpl  $0x6d74682e, -5(%r9)          # ".html"
    jne   .Ltype_jpeg
    cmpb  $108, -1(%r9)                 # 'l' completes ".html"
    jne   .Lterminate_name
    leaq  .Lresponse(%rip), %rbp
    jmp   .Lterminate_name

.Ltype_jpeg:
    cmpl  $0x65706a2e, -5(%r9)          # ".jpe"
    jne   .Lterminate_name
    cmpb  $103, -1(%r9)                 # 'g' completes ".jpeg"
    jne   .Lterminate_name
    leaq  .Lresponse_jpeg(%rip), %rbp

.Lterminate_name:
    movb  $0, (%r9)
    jmp   .Ltry_open


.Ldefault_index:
    leaq   .Lresponse(%rip), %rbp       # The default index used the HTML header
    leaq   .Lindex_html(%rip), %rsi
    call   .Lopen_file
    cmpq   $-2, %rax		  # -ENOENT: index.html is missing
    jne    .Lopened
    leaq   .Lindex_htm(%rip), %rsi

.Ltry_open:
    call   .Lopen_file

.Lopened: 
    testq  %rax, %rax
    js     .Lnot_found
    movl   %eax, %r12d   	  # Save the file descriptor

    # fstat(file_fd, &stat): serve only an ordinary file.
    movl   $5, %eax
    movl   %r12d, %edi
    leaq   .Lstat(%rip), %rsi
    syscall
    testq   %rax, %rax
    js      .Lreject_file
    movl    .Lstat+24(%rip), %eax	# st_mode on Linux x86-64
    andl    $0xf000, %eax
    cmpl    $0x8000, %eax		# S_IFREG
    jne     .Lreject_file

    movq    .Lstat+48(%rip), %rax       # st_size on Linux x86-64
    movq    %rax, .Lbody_left(%rip)

    # Copy the header prefix selected by the MIME check.
    leaq    .Lheader_buffer(%rip), %rdi
    movq    %rbp, %rsi
    movl    -4(%rbp), %ecx
    rep     movsb

    # Divide by 10 repeatedly to write the decimal digits backwards.
    subq    $32, %rsp
    leaq    32(%rsp), %rsi
    movl    $10, %r8d
.Llength_digit:
    xorl    %edx, %edx
    divq    %r8
    addb    $48, %dl                    # Remainder 0-9 becomes ASCII '0'-'9'
    decq    %rsi
    movb    %dl, (%rsi)
    testq   %rax, %rax
    jne     .Llength_digit

    leaq    32(%rsp), %rcx
    subq    %rsi, %rcx
    rep     movsb
    addq    $32, %rsp
    
    movq    .Lstat+88(%rip), %rax       # st_mtime: Unix seconds on Linux x86-64
    call    .Lappend_last_modified      # rdi advances past the date
    movl    $0x0a0d0a0d, (%rdi)         # End the last header line and the hEnd the last header line and the header block
    leaq    4(%rdi), %rdx
    leaq    .Lheader_buffer(%rip), %rsi
    subq    %rsi, %rdx                  # Total header length
    jmp     .Lwrite_header
# %rsi = NUL-terminated path relative to public/.
.Lopen_file:
    movl    $437, %eax                  # Linux x86-64 openat2
    movl    .Lroot_fd(%rip), %edi
    leaq    .Lopen_how(%rip), %rdx
    movl    $24, %r10d                  # sizeof(struct open_how)
    syscall
    ret
.Lreject_file:
    movl     $3, %eax			# close(file_fd)
    movl     %r12d, %edi
    syscall
.Lnot_found:
    movl    $-1, %r12d		# No file body to send
    leaq    .L404(%rip), %rsi
    movl    $(.L404_end - .L404), %edx

.Lwrite_header:
    pushq    %rsi                        # Save the HTTP header pointer and length
    pushq    %rdx

    movl     $0x20303032, %eax          # "200"
    testl    %r12d, %r12d
    jns      .Llog_status
    movl     $0x20343034, %eax

.Llog_status:
    leaq     .Llog_buffer(%rip), %rsi
    movl     %eax, (%rsi)
    movb     $47, 4(%rsi)               # '/'
    leaq     5(%rsi), %rdx              # End of the log entry so far

    leaq     .Lbuffer+5(%rip), %r8      # Start of the decoded filename
    cmpq     %r8, %r9
    jbe      .Llog_end

.Llog_copy:
    movzbl  (%r8), %eax
    cmpb    $32, %al
    jb      .Llog_replace
    cmpb    $126, %al
    jbe     .Llog_store

.Llog_replace:
    movb    $63, %al                    # Replace non-printable bytes with '?'

.Llog_store:
    movb    %al, (%rdx)
    incq    %rdx
    incq    %r8
    cmpq    %r9, %r8
    jb      .Llog_copy

.Llog_end:
    movb    $10, (%rdx)                 # NewLine
    incq    %rdx
    subq    %rsi, %rdx
    movl    $1, %eax                    # write(stderr, log line, length)
    movl    $2, %edi
    syscall

    popq    %rdx
    popq    %rsi
    movl    %r15d, %edi                 # Client socket for write

.Lwrite_more:
    movl    $1, %eax		        # write(client_fd, header, bytes_left)
    syscall
    testq   %rax, %rax
    jle     .Lerror
    addq    %rax, %rsi
    subq    %rax, %rdx
    jne     .Lwrite_more

    cmpb    $0, .Lhead_only(%rip)
    jne     .Ldone                      # HEAD sends no body
    testl   %r12d, %r12d
    js      .Ldone                      # The existing 404 has no body
.Lsend_file:
    movq    .Lbody_left(%rip), %r10
    testq   %r10, %r10
    je      .Ldone                      # Includes empty files
    cmpq    $65536, %r10
    jbe     .Lsend_chunk
    movl    $65536, %r10d
.Lsend_chunk:
    movl    $40, %eax                   # sendfile
    movl    %r15d, %edi
    movl    %r12d, %esi
    xorl    %edx, %edx
    syscall
    testq   %rax, %rax
    jle     .Lerror                     # Error or file shrank before transfer finished
    subq    %rax, .Lbody_left(%rip)
    jmp     .Lsend_file
.Ldone:
    jmp     .Lnext_client

# Convert an ASCII hex digit in eax to 0-15; return 16 if invalid.
.Lhex:
    leal    -48(%rax), %ecx
    cmpl    $9, %ecx
    jbe     .Lhex_done
    orl     $32, %eax		        # Fold uppercase letters to lowercase
    leal    -97(%rax), %ecx
    cmpl    $5, %ecx
    ja      .Lhex_invalid
    addl    $10, %ecx

.Lhex_done:
    movl     %ecx, %eax
    ret
.Lhex_invalid:
    movl     $16, %eax
    ret


.Lerror:
.Lnext_client:
.Lworker_exit:
    movl    $60, %eax		# exit(0): Linux closes the worker's descriptors
    xorl    %edi, %edi
    syscall
# Input: rax = signed Unix seconds; rdi = end of Content-Length.
# Output: rdi advances past Last-Modified, or stays unchanged if the
# timestamp falls outside UTC years 0001-9999
.Lappend_last_modified:
    movabsq $-62135596800, %rcx         # Start of year 0001
    cmpq    %rcx, %rax
    jl      .Lmtime_return
    movabsq $253402300800, %rcx         # Start of year 10000, excluded
    cmpq    %rcx, %rax
    jge     .Lmtime_return

    # Split the timestamp into an epoch day and seconds since midnight.
    cqto
    movl    $86400, %ecx
    idivq   %rcx
    testq   %rdx, %rdx
    jns     .Lmtime_day_ready
    decq    %rax                        # idiv rounds toward zero; round down instead
    addl    $86400, %edx

.Lmtime_day_ready:
    pushq   %rbx
    pushq   %r10
    pushq   %r11
    movl    %edx, %r10d                 # Seconds of day
    movq    %rax, %r11                  # Days since 1970-01-01

    # Copy a fixed-width template, then fill in the date fields.
    movq    %rdi, %rbx
    leaq    .Lmtime_template(%rip), %rsi
    movl    $(.Lmtime_template_end - .Lmtime_template), %ecx
    rep     movsb

    # Sunday = 0, 1970-01-01 was Thursday, so add 4.
    leaq    4(%r11), %rax
    cqto
    movl    $7, %ecx
    idivq   %rcx
    testl   %edx, %edx
    jns     .Lmtime_weekday_ready
    addl    $7, %edx

.Lmtime_weekday_ready:
    leaq    .Lmtime_weekdays(%rip), %rax
    movl    (%rax, %rdx,4), %eax
    movl    %eax, 17(%rbx)              # Three-letter weekday and comma

    movl    %r10d, %eax
    xorl    %edx, %edx
    movl    $3600, %ecx
    divl    %ecx
    movl    %edx, %r10d
    leaq    34(%rbx), %r8               # Hours
    call    .Lmtime_two_digits


    movl    %r10d, %eax
    xorl    %edx, %edx
    movl    $60, %ecx
    divl    %ecx
    movl    %edx, %r10d
    leaq    37(%rbx), %r8               # Minutes
    call    .Lmtime_two_digits

    movl    %r10d, %eax
    leaq    40(%rbx), %r8               # Seconds
    call    .Lmtime_two_digits

    # Skip whole 400-year cycles before counting individuals years.
    leaq    719162(%r11), %rax          # Days since 0001-01-01
    xorl    %edx, %edx
    movl    $146097, %ecx               # Days in a Gregorian 400-year cycle
    divl    %ecx
    imull   $400, %eax, %r10d
    incl    %r10d                       # Candidate year
    movl    %edx, %r11d                 # Days remaining in this cycle

.Lmtime_year:
    xorl    %esi, %esi                  # Leap-year flag
    testl   $3, %r10d                   # Divisible by 4?
    jnz     .Lmtime_year_days
    movl    %r10d, %eax
    xorl    %edx, %edx
    movl    $100, %ecx
    divl    %ecx
    testl   %edx, %edx
    jnz     .Lmtime_leap                # Not a century year
    testl   $3, %eax
    jnz     .Lmtime_year_days
.Lmtime_leap:
    movl    $1, %esi
.Lmtime_year_days:
    leal    365(%rsi), %eax
    cmpl    %eax, %r11d
    jb      .Lmtime_have_year
    subl    %eax, %r11d
    incl    %r10d
    jmp     .Lmtime_year

.Lmtime_have_year:
    leaq    .Lmtime_month_days(%rip), %rcx
    xorl    %edx, %edx
.Lmtime_month:
    movzbl  (%rcx,%rdx), %eax
    cmpl    $1, %edx                    # February is month index 1
    jne     .Lmtime_month_days_ready
    addl    %esi, %eax
.Lmtime_month_days_ready:
    cmpl    %eax, %r11d
    jb      .Lmtime_have_month
    subl    %eax, %r11d
    incl    %edx
    jmp     .Lmtime_month

.Lmtime_have_month:
    leaq    .Lmtime_month_names(%rip), %rax
    movl    (%rax,%rdx,4), %eax
    movl    %eax, 25(%rbx)              # Month name and trailing space

    leal    1(%r11), %eax               # Convert zero-based day to day of month
    leaq    22(%rbx), %r8
    call    .Lmtime_two_digits

    movl    %r10d, %eax
    xorl    %edx, %edx
    movl    $100, %ecx
    divl    %ecx
    
    movl    %edx, %r10d                 # Save the last two year digits
    leaq    29(%rbx), %r8
    call    .Lmtime_two_digits

    movl    %r10d, %eax
    leaq    31(%rbx), %r8               # Last two year digits
    call    .Lmtime_two_digits
    popq    %r11
    popq    %r10
    popq    %rbx
.Lmtime_return:
    ret

# Write eax (0-99) as exactly two ASCII digits at r8.
.Lmtime_two_digits:
    xorl    %edx, %edx
    movl    $10, %ecx
    divl    %ecx
    addb    $48, %al
    addb    $48, %dl
    movb    %al, (%r8)
    movb    %dl, 1(%r8)
    ret
.Lfatal:
    movl    $60, %eax           # exit(1): listener could not start or continue
    movl    $1, %edi
    syscall
.section .rodata
.balign 4
.Laddress:
    .word  2			# AF_INET, in native byte order
    .byte  0x1f, 0x90		# Port 8080, in network byte order
    .byte  0, 0, 0, 0		# 0.0.0.0: all IPv4 interfaces
    .zero  8			# Padding to make the address 16 bytes
.balign 8
.Lignore_sigpipe:
    .quad  1, 0, 0, 0		# SIG_IGN, flags, restorer, signal mask

.Lpublic_dir:
    .asciz "public"
.balign 8
.Lopen_how:
    .quad 0x800                 # flags: O_RDONLY | O_NONBLOCK
    .quad 0                     # mode: no file creation
    .quad 0x0d                  # BENEATH | NO_SYMLINKS | NO_XDEV

.macro HTTP_OK name, type
    .long 1f - \name
\name:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: \type\r\n"
    .ascii "Connection: close\r\n"
    .ascii "Content-Length: "
1:
.endm

HTTP_OK .Lresponse,         "text/html; charset=utf-8"
HTTP_OK .Lresponse_css,     "text/css; charset=utf-8"
HTTP_OK .Lresponse_js,      "text/javascript; charset=utf-8"
HTTP_OK .Lresponse_png,     "image/png"
HTTP_OK .Lresponse_jpeg,    "image/jpeg"
HTTP_OK .Lresponse_svg,     "image/svg+xml"
HTTP_OK .Lresponse_gif,     "image/gif"
HTTP_OK .Lresponse_text,    "text/plain; charset=utf-8"
HTTP_OK .Lresponse_binary,  "application/octet-stream"
.Lindex_html:
    .asciz "index.html"
.Lindex_htm:
    .asciz "index.htm"

.L404:
    .ascii "HTTP/1.1 404 Not Found\r\n"
    .ascii "Content-Length: 0\r\n"
    .ascii "Connection: close\r\n"
    .ascii "\r\n"
.L404_end:
.Lmtime_template:
    .ascii "\r\nLast-Modified: Sun, 00 Jan 0000 00:00:00 GMT"
.Lmtime_template_end:

.Lmtime_weekdays:
    .ascii "Sun,Mon,Tue,Wed,Thu,Fri,Sat,"

.Lmtime_month_names:
    .ascii "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec "

.Lmtime_month_days:
    .byte 31,28,31,30,31,30,31,31,30,31,30,31
.section .bss
.balign 4
.Lroot_fd:
   .skip 4
.Lbuffer:
    .skip 4096

.Lbuffer_end:
.balign 8
.Lstat:
    .skip 144
.Llog_buffer:
    .skip 4096
.balign 8
.Lbody_left:
    .skip 8
.Lhead_only:
    .skip 1
.Lheader_buffer:
    .skip 256
.section .note.GNU-stack,"",@progbits

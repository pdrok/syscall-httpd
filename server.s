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
    xorl   %r9d, %r9d           # No decoded path yet
    leaq   .Lbuffer(%rip), %rsi # Start of the HTTP request
    leaq   5(%rsi), %rax
    cmpq   %rax, %r13    	# r13 points to the header terminator
    jbe    .Lnot_found
    cmpl   $0x20544547, (%rsi)	# "Get " in little-endian byte order
    jne    .Lnot_found
    cmpb   $47, 4(%rsi) 	# require the initial '/'
    jne    .Lnot_found
    addq   $5, %rsi

    # Decode the filename in place. Decoding never makes it longer
    movq   %rsi, %rdx		# Read cursor
    movq   %rsi, %r9		# Write cursor
.Lpath_byte:
    cmpq   %r13, %rdx
    jae    .Lnot_found
    movzbl (%rdx), %eax
    incq   %rdx
    cmpb   $32, %al             # Space ends the request target
    je     .Lpath_end
    cmpb   $63, %al		# '?' begins a query string; ignore it
    je     .Lpath_end
    jb     .Lpath_low_byte
    jmp    .Lstore_byte

.Lpath_low_byte:
    cmpb   $32, %al
    jb     .Lnot_found
    cmpb   $37, %al		# '%' begins a two-digits hex escape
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
    testb  %al, %al		# Reject an encoded NULL (%00)
    jz     .Lnot_found
    cmpb   $47, %al		# Reject '/' after encoding
    je     .Lnot_found
    movb   %al, (%r9)
    incq   %r9
    jmp    .Lpath_byte

.Lpath_end:
    leaq   .Lresponse(%rip), %rbp  # Default to the HTML header, including for /
    movq   %r9, %rax
    subq   %rsi, %rax		# Decoded filename length
    jz     .Ldefault_index	# Empty filename means /
    cmpq   $4, %rax
    jb     .Lnot_found
    je     .Lcheck_htm

    cmpl   $0x6d74682e, -5(%r9)  # ".htm" before the last byte?
    jne    .Lcheck_htm
    cmpb   $108, -1(%r9)	 # final 'l' completes ".html"
    je     .Lterminate_name

.Lcheck_htm:
    cmpl   $0x6d74682e, -4(%r9)	 # ".htm"
    je     .Lterminate_name
    cmpl   $0x7373632e, -4(%r9)  # ".css"
    jne    .Lnot_found
    leaq   .Lresponse_css(%rip), %rbp

.Lterminate_name:
    movb   $0, (%r9)		# NUL-terminate the filename for openat
    jmp    .Ltry_open
.Ldefault_index:
    leaq   .Lindex_html(%rip), %rsi
    call   .Lopen_html
    cmpq   $-2, %rax		  # -ENOENT: index.html is missing
    jne    .Lopened
    leaq   .Lindex_htm(%rip), %rsi

.Ltry_open:
    call   .Lopen_html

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

    movq %rbp, %rsi                             # Selected HTML or CSS header
    movl $(.Lresponse_end - .Lresponse), %edx   # HTML header length
    leaq .Lresponse_css(%rip), %rax
    cmpq %rax, %rsi
    jne  .Lwrite_header
    movl $(.Lresponse_css_end - .Lresponse_css), %edx
    jmp  .Lwrite_header

# Input: %rsi = NUL-terminated filename. Result: %rax = fd or -errno.
.Lopen_html:
    movl    $257, %eax			# openat
    movl    $-100, %edi			# AT_FDCWD: current working directory
    movl    $0x20800, %edx		# O_RDONLY | O_NOFOLLOW | O_NONBLOCK
    xorl    %r10d, %r10d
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
    movl    $1, %eax		# write(client_fd, header, bytes_left)
    syscall
    testq   %rax, %rax
    jle     .Lerror
    addq    %rax, %rsi
    subq    %rax, %rdx
    jne     .Lwrite_more

    testl   %r12d, %r12d
    js      .Ldone		# The 404 response has no body

.Lsend_file:
    movl    $40, %eax
    movl    %r15d, %edi
    movl    %r12d, %esi
    xorl    %edx, %edx
    movl    $65536, %r10d
    syscall
    testq   %rax, %rax
    js      .Lerror
    jne     .Lsend_file 	# Keep sending until EOF

.Ldone:
    jmp     .Lnext_client

# Convert an ASCII hex digit in eax to 0-15; return 16 if invalid.
.Lhex:
    leal    -48(%rax), %ecx
    cmpl    $9, %ecx
    jbe     .Lhex_done
    orl     $32, %eax		# Fold uppercase letters to lowercase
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
    movl    $60, %eax		# exit(0): Linux closes the worker's descriptos
    xorl    %edi, %edi
    syscall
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

.Lresponse:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: text/html; charset=utf-8\r\n"
    .ascii "Connection: close\r\n"
    .ascii "\r\n"
.Lresponse_end:

.Lresponse_css:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-type: text/css; charset=utf-8\r\n"
    .ascii "Connection: close\r\n"
    .ascii "\r\n"
.Lresponse_css_end:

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

.section .bss
.Lbuffer:
    .skip 4096

.Lbuffer_end:
.balign 8
.Lstat:
    .skip 144
.Llog_buffer:
    .skip 4096
.section .note.GNU-stack,"",@progbits

.section .text
.global _start

_start:
    # socker(AF_INET, SOCK_STREAM, 0)
    movl $41, %eax
    movl $2, %edi
    movl $1, %esi
    xorl %edx, %edx
    syscall
    testq %rax, %rax
    js   .Lerror
    movl %eax, %edi 		# listening socket fd

    # bind(fd, &address, 16)
    movl $49, %eax
    leaq .Laddress(%rip), %rsi
    movl $16, %edx
    syscall
    testq %rax, %rax
    js   .Lerror

    # listen(fd, 1)
    movl  $50, %eax
    movl  $1, %esi
    syscall
    testq %rax, %rax
    js    .Lerror

     # accept(fd, NULL, NULL): wait for one client
    movl  $43, %eax
    xorl  %esi, %esi
    xorl  %edx, %edx
    syscall
    testq %rax, %rax
    js    .Lerror
    movl  %eax, %edi		# Connected socket fd, used by read and white

    leaq  .Lbuffer(%rip), %rsi	# Where the next read will store bytes
    movq  %rsi, %r13		# Where to scan for the end of the headers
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

    # Look fo "\r\n\r\n", the blank line ending the HTTP headers.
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
    movl %edi, %r15d		# Save the client socket fd

    # openat(AT_FDCWD, "index.html", O_RDONLY, 0)
    movl  $257, %eax
    movl  $-100, %edi		# AT_FDCWD: relative to the working directory
    leaq  .Lfilename(%rip), %rsi
    xorl  %edx, %edx		# O_RDONLY
    xorl  %r10d, %r10d
    syscall
    testq %rax, %rax
    js    .Lerror
    movl  %eax, %r12d		# Save the HTML file fd

    # Send the HTTP header before the file contents.
    movl  %r15d, %edi
    leaq  .Lresponse(%rip), %rsi
    movl  $(.Lresponse_end - .Lresponse), %edx
.Lwrite_header:
    movl  $1, %eax		# write(client_fd, header, bytes_left)
    syscall
    testq %rax, %rax
    jle   .Lerror
    addq  %rax, %rsi
    subq  %rax, %rdx
    jne   .Lwrite_header

.Lsend_file:
    # sendfile(client_fd, html_fd, NULL, 65536)
    movl  $40, %eax
    movl  %r15d, %edi
    movl  %r12d, %esi
    xorl  %edx, %edx		# NULL: use and advance the file's offset
    movl  $65536, %r10d		# Send up to 64 KiB per call
    syscall
    testq %rax, %rax
    js    .Lerror
    jne	  .Lsend_file 		# Positive: bytes sent; zero: end of file

    xorl  %edi, %edi
    jmp   .Lexit		# Exiting closes the socket and the file
.Lerror:
    movl   $1, %edi		# Exit status 1: error
.Lexit:
    movl   $60, %eax		# exit(status); Linux closes both sockets
    syscall

.section .rodata
.balign 4
.Laddress:
    .word  2			# AF_INET, in native byte order
    .byte  0x1f, 0x90		# Port 8080, in network byte order
    .byte  0, 0, 0, 0		# 127.0.0.1
    .zero  8			# Padding to make the address 16 bytes

.Lfilename:
    .asciz "index.html"

.Lresponse:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: text/html; charset=utf-8\r\n"
    .ascii "Connection: close\r\n"
    .ascii "\r\n"
.Lresponse_end:

.section .bss
.Lbuffer:
    .skip 4096

.Lbuffer_end:

.section .note.GNU-stack,"",@progbits

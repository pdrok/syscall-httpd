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
    leaq   .Lresponse(%rip), %rsi
    movl   $(.Lresponse_end - .Lresponse), %edx

.Lwrite:
    # write(client_fd, response_bytes, bytes_left)
    movl   $1, %eax
    syscall
    testq  %rax, %rax
    jle    .Lerror
    addq   %rax, %rsi		# Advance by the number actually written
    subq   %rax, %rdx
    jne    .Lwrite

    xorl   %edi, %edi		# Exit status 0: sucess
    jmp    .Lexit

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

.Lresponse:
    .ascii "HTTP/1.1 200 OK\r\n"
    .ascii "Content-Type: text/plain\r\n"
    .ascii "Content-Length: 14\r\n"
    .ascii "Connection: close\r\n"
    .ascii "\r\n"
    .ascii "Hello, world!\n"
.Lresponse_end:

.section .bss
.Lbuffer:
    .skip 4096

.Lbuffer_end:

.section .note.GNU-stack,"",@progbits

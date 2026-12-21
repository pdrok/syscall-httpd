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
    call    .Lread_ims
    movq    %rax, .Lims_time(%rip)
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
    leaq    -1(%rax), %rbx          # Raw target begins at its first slash
    movq    %rax, %rdx              # Read cursor starts after that slash
    leaq    .Lpath_buffer(%rip), %rsi   # Decode into a separate buffer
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
    leaq    -1(%rdx), %r14      # Raw path end at the space or '?'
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
    movl    .Lroot_fd(%rip), %r14d      # "/" uses the open document root
    jmp     .Ldirectory_index

.Ltry_open:
    movl    .Lroot_fd(%rip), %edi
    call    .Lopen_file
    testq   %rax, %rax
    js      .Lnot_found
    movl    %eax, %r12d

    call    .Lfile_type
    cmpl    $0x8000, %eax               # S_IFREG: Regular file
    je      .Lregular_file
    cmpl    $0x4000, %eax
    jne     .Lreject_file

    cmpb    $47, -1(%r9)                # Does the decoded path end in '/'?
    jne     .Lredirect_directory
    movl    %r12d, %r14d                # Keep the directory fd for index lookup

.Ldirectory_index:
    leaq    .Lindex_html(%rip), %rsi
    call    .Lopen_index
    testl   %eax, %eax
    jns     .Lindex_found

    leaq    .Lindex_htm(%rip), %rsi
    call    .Lopen_index
    testl   %eax, %eax
    js      .Lnot_found

.Lindex_found:
    leaq    .Lresponse(%rip), %rbp      # Use the HTML response header
.Lregular_file:
    movq    .Lims_time(%rip), %rax
    movabsq  $0x8000000000000000, %rcx
    cmpq    %rcx, %rax
    je      .Lnormal_response           # Missing or invalid date: send the normal response
    cmpq    %rax, .Lstat+88(%rip)      # st_mtime <= request date?
    jle     .Lnot_modified
.Lnormal_response:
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
# %edi = directory fd, %rsi = NUL-terminated relative filename
.Lopen_file:
    movl    $437, %eax                  # Linux x86-64 openat2
    leaq    .Lopen_how(%rip), %rdx
    movl    $24, %r10d
    syscall
    ret
# %r12d = open fd. Return file type in %eax, or a negative error.
.Lfile_type:
    movl    $5, %eax                    # fstat
    movl    %r12d, %edi
    leaq    .Lstat(%rip), %rsi
    syscall
    testq   %rax, %rax
    js      .Lfile_type_done
    movl    .Lstat+24(%rip), %eax       # st_mode
    andl    $0xf000, %eax
.Lfile_type_done:
    ret

# %r14d = directory fd, %rsi = index filename.
# On success, %r12d is the index fd and .Lstat describes that file.
.Lopen_index:
    movl    %r14d, %edi
    call    .Lopen_file
    testq   %rax, %rax
    js      .Lopen_index_done
    movl    %eax, %r12d

    call    .Lfile_type
    cmpl    $0x8000, %eax
    je      .Lopen_index_done

    movl    $3, %eax                    # Close a candidate that isn;t a regular file
    movl    %r12d, %edi
    syscall
    movl    $-1, %eax

.Lopen_index_done:
    ret

.Lredirect_directory:
    # %rbx = raw target start; %r14 = end of raw path (space or '?').
    leaq    .Lheader_buffer(%rip), %rdi
    leaq    .L301_prefix(%rip), %rsi
    movl    $(.L301_prefix_end - .L301_prefix), %ecx
    rep     movsb
    movq    %rbx, %rsi

.Lredirect_byte:
    cmpq    %r13, %rsi                  # Stop at the end the request headers
    jae     .Lreject_file
    cmpq    %r14, %rsi
    jne     .Lredirect_read
    movb    $47, (%rdi)                 # Insert '/' before the query or final space
    incq    %rdi

.Lredirect_read:
    movzbl  (%rsi), %eax
    cmpb    $32, %al
    je      .Lredirect_done
    jb      .Lreject_file               # Don't copy control bytes into Location
    cmpb    $126, %al
    ja      .Lreject_file
    cmpb    $92, %al                    # Reject a literal backslash
    je      .Lreject_file
    cmpb    $35, %al                    # Reject a literal fragment marker
    je      .Lreject_file
    movb    %al, (%rdi)
    incq    %rsi
    incq    %rdi
    jmp     .Lredirect_byte

.Lredirect_done:
    movl    $0x0a0d0a0d, (%rdi)         # End the headers
    leaq    4(%rdi), %rdx
    leaq    .Lheader_buffer(%rip), %rsi
    subq    %rsi, %rdx
    jmp     .Lwrite_header              # .Lbody_left is still zero: no body
.Lnot_modified:
    # The 200 path has not run, so .Lbody_left is still zero.
    leaq    .Lheader_buffer(%rip), %rdi
    leaq    .L304_prefix(%rip), %rsi
    movl    $(.L304_prefix_end - .L304_prefix), %ecx
    rep     movsb

    movq    .Lstat+88(%rip), %rax
    call    .Lappend_last_modified
    movl    $0x0a0d0a0d, (%rdi)         # End the headers: no Content-Length or body

    leaq    4(%rdi), %rdx
    leaq    .Lheader_buffer(%rip), %rsi
    subq    %rsi, %rdx
    jmp     .Lwrite_header
.Lreject_file:
    movl     $3, %eax			# close(file_fd)
    movl     %r12d, %edi
    syscall
.Lnot_found:
    movl    $-1, %r12d		# No file body to send
    leaq    .L404(%rip), %rsi
    movl    $(.L404_end - .L404), %edx

.Lwrite_header:
    pushq    %rsi                       # Save the HTTP header pointer and length
    pushq    %rdx                       # Read "200", "304", or "404" from the response

    movl 9(%rsi), %eax                  
.Llog_status:
    leaq     .Llog_buffer(%rip), %rsi
    movl     %eax, (%rsi)
    movb     $47, 4(%rsi)               # '/'
    leaq     5(%rsi), %rdx              # End of the log entry so far

    leaq     .Lpath_buffer(%rip), %r8   # Start of the decoded path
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
# Return Unix seconds in %rax, or INT64_MIN if the condition is unusable.
# %r13 points at the CR of the last header sline (or of the request line).
.Lread_ims:
    leaq    .Lbuffer(%rip), %rsi
    movq    %rsi, %rcx
    xorl    %r10d, %r10d            # No If-Modified-since value yet
    jmp     .Lims_scan_line         # Skip the request line

.Lims_next_line:
    cmpq    %r13, %rcx
    je      .Lims_finish
    leaq    2(%rcx), %rsi
    movq    %rsi, %rcx
    cmpb    $32, (%rsi)
    je      .Lims_invalid           # Do not use conditions with folded headers
    cmpb    $9, (%rsi)
    je      .Lims_invalid

.Lims_scan_line:
    cmpw    $0x0a0d, (%rcx)         # CRLF; guaranted at %r13
    je      .Lims_line_end
    incq    %rcx
    jmp     .Lims_scan_line

.Lims_line_end:
    leaq    .Lbuffer(%rip), %rax
    cmpq    %rax, %rsi
    je      .Lims_next_line

    leaq    .Lims_name(%rip), %rdi
    movl    $17, %edx               # Length of If-Modified-Since
    call    .Lims_match_name
    test    %rax, %rax
    jne     .Lims_field

    leaq    .Linm_name(%rip), %rdi
    movl    $13, %edx               # Length of If-None-Match
    call    .Lims_match_name
    testq   %rax, %rax
    jne     .Lims_invalid           # If-None-Match takes precedence
    jmp     .Lims_next_line
.Lims_field:
    testq   %r10, %r10
    jne     .Lims_invalid           # Ignore duplicate If-Modified-Since fields
    movq    %rax, %r10
    movq    %rcx, %r11              # End of the field value
    jmp     .Lims_next_line

.Lims_finish:
    testq   %r10, %r10
    je      .Lims_invalid
    movq    %r10, %rsi

.Lims_trim_left:
    cmpq    %r11, %rsi
    je      .Lims_invalid
    cmpb    $32, (%rsi)
    je      .Lims_skip_left
    cmpb    $9, (%rsi)
    jne     .Lims_trim_right

.Lims_skip_left:
    incq    %rsi
    jmp     .Lims_trim_left

.Lims_trim_right:
    cmpb    $32, -1(%r11)
    je      .Lims_skip_right
    cmpb    $9, -1(%r11)
    jne     .Lims_check_length

.Lims_skip_right:
    decq    %r11
    jmp     .Lims_trim_right
.Lims_check_length:
    subq    %rsi, %r11
    cmpq    $29, %r11
    jne     .Lims_invalid
    jmp     .Lparse_ims_date

# %rsi = line start, %rcx = RC, %rdi = lowercase name, %rdx = name length.
# Return a pointer past the colon or match, otherwise zero.
.Lims_match_name:
    leaq    (%rsi,%rdx), %r8
    cmpq    %rcx, %r8
    jae     .Lims_name_miss
    cmpb    $58, (%r8)
    jne     .Lims_name_miss
    xorl    %eax, %eax

.Lims_name_byte:
    movzbl  (%rsi,%rax), %r9d
    orb     $32, %r9b               # Match the header name regardless of case
    cmpb    (%rdi,%rax), %r9b
    jne     .Lims_name_miss
    incq    %rax
    cmpq    %rdx, %rax
    jb      .Lims_name_byte
    leaq    1(%r8), %rax
    ret

.Lims_name_miss:
    xorl    %eax, %eax
    ret
# Parse two ASCII digits at the given offset into %eax
.macro IMS_2 offset
    movzbl  \offset(%rsi), %eax
    sub     $48, %eax
    cmpl    $9, %eax
    ja      .Lims_invalid
    
    movzbl  \offset+1(%rsi), %ecx
    subl    $48, %ecx
    cmpl    $9, %ecx
    ja      .Lims_invalid
    
    imull   $10, %eax, %eax
    addl    %ecx, %eax
.endm

# Parse IMF-fixdate: "Sun, 06 Nov 1994 08:49:37 GMT" (29 bytes).
.Lparse_ims_date:
    cmpb    $32, 4(%rsi)
    jne     .Lims_invalid
    cmpb    $32, 7(%rsi)
    jne     .Lims_invalid
    cmpb    $32, 11(%rsi)
    jne     .Lims_invalid
    cmpb    $32, 16(%rsi)
    jne     .Lims_invalid
    cmpb    $58, 19(%rsi)
    jne     .Lims_invalid
    cmpb    $58, 22(%rsi)
    jne     .Lims_invalid
    cmpl    $0x544d4720, 25(%rsi)       # " GMT"
    jne     .Lims_invalid

    IMS_2   5
    leal    -1(%rax), %r8d              # Zero-based day of month
    IMS_2   12
    imull   $100, %eax, %r10d
    IMS_2   14
    addl    %eax, %r10d                 # Year 1-9999
    jz      .Lims_invalid
    IMS_2   17
    cmpl    $23, %eax
    ja      .Lims_invalid
    imull   $3600, %eax, %r11d
    IMS_2   20
    cmpl    $59, %eax
    ja      .Lims_invalid
    imull   $60, %eax, %eax
    addl    %eax, %r11d
    IMS_2   23
    cmpl    $60, %eax
    ja      .Lims_invalid
    addl    %eax, %r11d                 # Seconds since midnight

    leaq    .Lmtime_month_names(%rip), %rcx
    movl    8(%rsi), %eax               # Three-letter month and trailing space
    xorl    %r9d, %r9d

.Lims_find_month:
    cmpl    (%rcx,%r9,4), %eax
    je      .Lims_month_found
    incl    %r9d
    cmpl    $12, %r9d
    jb      .Lims_find_month
    jmp     .Lims_invalid
.Lims_month_found:
    # Days in previus years: 365*y + y/4 - y/100 + y+400.
    leal    -1(%r10), %eax
    imull   $365, %eax, %edi
    movl    %eax, %ecx
    shrl    $2, %ecx
    addl    %ecx, %edi
    xorl    %edx, %edx
    movl    $100, %ecx
    divl    %ecx
    subl    %eax, %edi
    shrl    $2, %eax
    addl    %eax, %edi

    # Reuse the year register fo rthe leap-day flag.
    movl    %r10d, %eax
    xorl    %r10d, %r10d
    testl   $3, %eax                # Is the year divisible by 4?
    jne     .Lims_count_months      # If not, February has 28 days
    xorl    %edx, %edx
    divl    %ecx
    testl   %edx, %edx
    jne     .Lims_leap
    testl   $3, %eax
    jne     .Lims_count_months

.Lims_leap:
    movl   $1, %r10d

.Lims_count_months:
    leaq    .Lmtime_month_days(%rip), %rcx
    xorl    %edx, %edx

.Lims_count_month:
    movzbl  (%rcx,%rdx), %eax
    cmpl    $1, %edx
    jne     .Lims_month_length
    add     %r10d, %eax
.Lims_month_length:
    cmpl    %r9d, %edx
    je      .Lims_check_day
    addl    %eax, %edi
    incl    %edx
    jmp     .Lims_count_month

.Lims_check_day:
    cmpl    %eax, %r8d
    jae     .Lims_invalid           # Days since 0001-01-01 (a Monday)
    addl    %r8d, %edi
    leal    1(%rdi), %eax
    xorl    %edx, %edx
    movl    $7, %ecx
    divl    %ecx
    leaq    .Lmtime_weekdays(%rip), %rcx
    movl    (%rcx, %rdx, 4), %eax
    cmpl    %eax, (%rsi)            # validate the weekday and comma
    jne     .Lims_invalid

    leaq    -719162(%rdi), %rax     # Days since the Unix epoch
    imulq   $86400, %rax, %rax
    addq    %r11, %rax
    ret

.Lims_invalid:
    movabsq $0x8000000000000000, %rax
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
.Lims_name:
    .ascii "if-modified-since"

.Linm_name:
    .ascii  "if-none-match"
.L301_prefix:
    .ascii  "HTTP/1.1 301 Moved Permanently\r\n"
    .ascii  "Content-Length: 0\r\nConnection: close\r\nLocation: "
.L301_prefix_end:
.L304_prefix:
    .ascii  "HTTP/1.1 304 Not Modified\r\nConnection: close"
.L304_prefix_end:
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
.Lims_time:
    .skip 8
.Lbody_left:
    .skip 8
.Lhead_only:
    .skip 1
.Lpath_buffer:
    .skip 4096
.Lheader_buffer:
    .skip 4224                      # Room for Location plus a full request target
.section .note.GNU-stack,"",@progbits

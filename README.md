# syscall-httpd

A static HTTP server written in Linux x86-64 assembly, using only system calls.

A learning project that serves files and subdirectories from `public/` without a C library. It supports `GET` and `HEAD`, common MIME types, `Content-Length`, and `Last-Modified`. Each connection runs in a separate process, and request logs go to stderr.

## Build and run

Requires Linux x86-64 (kernel 5.6 or later) and GNU `binutils` (`as` and `ld`).

From the project directory, put an `index.html` file in `public/`, then run:

```sh
as --64 server.s -o server.o && ld server.o -o server
./server
```

Open <http://localhost:8080/> or run `curl -I http://localhost:8080/` to inspect the headers. Press **Ctrl+C** to stop the server.

The server listens on all IPv4 interfaces on port `8080`. Use it on a trusted network, and put only files you intend to share in `public/`.


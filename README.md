
[fd-fairy](fd-fairy-p.png)

fd-fairy is an Emacs dynamic module for connected `AF_UNIX=/=SOCK_STREAM`
sockets with `SCM_RIGHTS` file-descriptor passing.  It provides a
process-like Elisp object modeled on `make-network-process`, plus the one
capability Emacs's built-in process machinery lacks: sending and receiving
file descriptors as ancillary data.

The module was built for a Wayland client, where `wl_shm.create_pool` and
related protocols require passing shared-memory file descriptors over the
Wayland socket, but the transport is protocol-agnostic.


<a id="org1229f2e"></a>

# Status

Early-stage but usable:

-   synchronous connect/send/close;
-   asynchronous receive through a reader thread and a wakeup pipe;
-   process facade with buffer, filter, sentinel, status, and plist;
-   fd handles and explicit/GC close;
-   JSON-free binary transport, including partial reads and fd ordering.

M4 hardening is still pending: `:nowait`, server/accept support, an optional
writer thread, backpressure tuning, and portability work.  See `DESIGN.org`.


<a id="orgdd2c349"></a>

# Naming

The project and Emacs feature are `fd-fairy`.  The Rust crate is
`emacs-fd-fairy` and its shared library is `libfd_fairy.so`.

The public process API intentionally keeps the descriptive
`unix-domain-process-*` names, because the object it creates is an AF\_UNIX
process.  For example:

    (make-unix-domain-process ...)
    (unix-domain-process-send ...)
    (unix-domain-process-accept ...)


<a id="org4438cd8"></a>

# Requirements

-   Emacs 28.2 or newer (built with module support);
-   a Rust toolchain with Cargo;
-   `maak` for the repository tasks, or use `cargo` directly.


<a id="orge1bf10d"></a>

# Build

    maak build

This produces:

    target/debug/libfd_fairy.so

Use `cargo build --release` for the optimized library.

    maak guix

uses `guix time-machine` to build the pinned channels and upstream
release, printing a guix store path.


<a id="orgd0f4cba"></a>

# Loading

Put this repository on `load-path` and load the facade:

    (add-to-list 'load-path "/path/to/fd-fairy")
    (require 'fd-fairy)

The facade searches next to `fd-fairy.el`, then in `target/debug` and
`target/release`.  If the library lives elsewhere, set:

    (setq fd-fairy-module-file "/path/to/libfd_fairy.so")

or set the `FD_FAIRY_MODULE` environment variable.  The legacy
`UDP_MODULE` variable is still accepted.


<a id="org23c5293"></a>

# Usage

    (require 'fd-fairy)
    
    (let* ((proc (make-unix-domain-process
                  :name "example"
                  :service "/tmp/example.sock"
                  :filter (lambda (proc bytes fds)
                            ;; BYTES is a unibyte string.
                            ;; FDS are fd handles received with it.
                            ...)))
           (fd (unix-domain-process-open-file "/tmp/shared-memory")))
      (unwind-protect
          (progn
            (unix-domain-process-send proc payload (list fd))
            (unix-domain-process-accept proc 0.1))
        (unix-domain-process-close-fd fd)
        (unix-domain-process-close proc)))

`payload` must be a unibyte string.  The filter receives
`(PROC BYTES FDS)`; this is the one deliberate difference from
`make-network-process` filters.  A sentinel receives `(PROC EVENT)`.


<a id="org90f5aca"></a>

# Public API

Constructor:

    (make-unix-domain-process
     :name NAME
     :service SOCKET-PATH  ; or :socket-path
     :buffer BUFFER
     :filter FUNCTION
     :sentinel FUNCTION
     :coding CODING
     :family 'local
     :noquery BOOL
     :plist PLIST)

Process operations:

-   `(unix-domain-process-send PROC DATA &optional FDS)`
-   `(unix-domain-process-accept PROC &optional TIMEOUT)`
-   `(unix-domain-process-close PROC)`
-   `(unix-domain-process-live-p PROC)`
-   `(unix-domain-process-status PROC)`
-   `(unix-domain-process-get PROC PROP)` / `(unix-domain-process-put PROC PROP VALUE)`

File descriptors:

-   `(unix-domain-process-open-file PATH)`
-   `(unix-domain-process-write-fd FD DATA &optional OFFSET)`
-   `(unix-domain-process-close-fd FD)`
-   `(unix-domain-process-fd-number FD)`
-   `(unix-domain-process-fd-p OBJECT)`


<a id="org03284e3"></a>

# Architecture

The Rust module owns the socket and a reader thread.  The reader thread never
calls Lisp.  It queues received bytes and descriptors and writes a coalesced
byte to a pipe process created by the Elisp facade.  The pipe filter runs on
Emacs's main thread, drains the queue, and calls the user's filter or inserts
into the process buffer.  A bounded queue keeps a slow Emacs from consuming
unbounded memory.


<a id="orgb55ab60"></a>

# Testing

    maak test          # 15 module tests + 4 ewc fd-passing tests
    maak test-module   # module tests only
    maak test-ewc      # vendored ewc proof-of-concept tests only

The tests use a Python fixture server and a sender fixture; no compositor is
required.  `maak load` opens an Emacs with the facade loaded, and
`maak demo` runs the live ewx Wayland shm demo.


<a id="org83d5582"></a>

# Examples and the Wayland client

`examples/ewx/` contains a vendored, provisional copy of the `ewc` Wayland
proof of concept wired to this module.  It demonstrates the fd-passing
behavior needed by Wayland and is not the future user-facing client.

The separate [elwl](https://git.gay/agnes-li/elwl) project is the Wayland client that depends on fd-fairy
through its public Lisp API.


<a id="org39f77fa"></a>

# Limitations

-   AF\_UNIX, `SOCK_STREAM`, and local family only.
-   Binary coding only; text coding is not implemented.
-   No `:nowait` and no server/accept support yet.
-   The Elisp facade's API names retain `unix-domain-process-*` for continuity.
-   Received descriptors are owned by the caller; close them explicitly when
    possible.  They are also closed by GC if dropped.


<a id="org1b2d8cb"></a>

# License

fd-fairy is free software: you can redistribute it and/or modify it under the
terms of the GNU General Public License as published by the Free Software
Foundation, either version 3 of the License, or (at your option) any later
version.

It is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
A PARTICULAR PURPOSE.  See the `COPYING` file for the full text.


<a id="org7d71409"></a>

# Design

See `DESIGN.org` for the architecture, milestones, wire details, and open
questions.


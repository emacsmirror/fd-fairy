;;; fd-fairy.el --- AF_UNIX processes with SCM_RIGHTS fd passing -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Agnes

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Agnes <agnes.li@mf.me>
;; Maintainer: Agnes <agnes.li@mf.me>
;; Assisted-by: DeepSeek:V4.1-Flash-1017
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.2"))
;; Keywords: processes comm
;; URL: https://git.gay/agnes-li/fd-fairy

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://gnu.org>.

;;; Commentary:

;; A small facade over the `fd-fairy' dynamic module, providing
;; `fd-fairy-process-make': a process-like object for a connected AF_UNIX
;; SOCK_STREAM socket that can send and receive file descriptors as ancillary
;; data.
;;
;; Architecture: the module owns the socket and a reader thread.  The reader
;; pushes events onto a queue and writes one coalesced byte to a pipe process
;; created here.  The pipe process's filter runs on Emacs's main thread, drains
;; the queue, and calls the user's filter or inserts into the process buffer.
;; Lisp is never called from the reader thread.
;;
;; Usage:
;;
;;   (setq proc (fd-fairy-process-make
;;               :name "wl"
;;               :service "/run/user/1000/wayland-0"
;;               :filter (lambda (proc bytes fds) ...)))
;;   (fd-fairy-process-send proc bytes (list fd-handle))
;;   (fd-fairy-process-accept proc 0.1)
;;   (fd-fairy-process-close proc)
;;
;; The filter receives (PROC BYTES FDS), where FDS is the list of fd handles
;; received in the same read, in arrival order.  This is the one deliberate
;; deviation from `make-network-process' filters.
;;
;; See DESIGN.org for the full design.

;;; Code:

(require 'cl-lib)

(declare-function fd-fairy-up-connect "ext:libfd_fairy" (path))
(declare-function fd-fairy-up-start "ext:libfd_fairy" (conn pipe-process))
(declare-function fd-fairy-up-send "ext:libfd_fairy" (conn data fds))
(declare-function fd-fairy-up-recv "ext:libfd_fairy" (conn))
(declare-function fd-fairy-up-clear-wakeup "ext:libfd_fairy" (conn))
(declare-function fd-fairy-up-status "ext:libfd_fairy" (conn))
(declare-function fd-fairy-up-close "ext:libfd_fairy" (conn))
(declare-function fd-fairy-up-live-p "ext:libfd_fairy" (conn))
(declare-function fd-fairy-up-open-file "ext:libfd_fairy" (path))
(declare-function fd-fairy-up-write-fd "ext:libfd_fairy" (handle data offset))
(declare-function fd-fairy-up-fd-number "ext:libfd_fairy" (handle))
(declare-function fd-fairy-up-close-fd "ext:libfd_fairy" (handle))
(declare-function fd-fairy-up-fd-p "ext:libfd_fairy" (value))

(defgroup fd-fairy nil
  "AF_UNIX processes with file-descriptor passing."
  :group 'processes)

(defcustom fd-fairy-module-file nil
  "Absolute path to the fd-fairy dynamic module, or nil.
When nil, the module is looked for in target/debug and target/release next to
this file, then in FD_FAIRY_MODULE and the legacy UDP_MODULE environment
variable."
  :type '(choice (const nil) file)
  :group 'fd-fairy)

(defcustom fd-fairy-build-directory
  (expand-file-name "fd-fairy"
                    (or (getenv "XDG_CACHE_HOME")
                        (expand-file-name "~/.cache")))
  "Root directory for hash-keyed local fd-fairy Cargo builds."
  :type 'directory
  :group 'fd-fairy)

(defcustom fd-fairy-cargo-program "cargo"
  "Cargo executable used by `fd-fairy-build-module'."
  :type 'string
  :group 'fd-fairy)

;; The pipe must not keep the process facade alive: Emacs keeps every process
;; in a global list, so a strong reference from the pipe's filter to the facade
;; would be a permanent cycle.  The pipe filter looks the facade up here, and
;; the value is weak, allowing GC to collect a dropped facade.
(defvar fd-fairy-process--by-pipe (make-hash-table :test #'eq :weakness 'value)
  "Map wakeup pipe processes to their `fd-fairy-process' facades.")

(defun fd-fairy--source-directory ()
  "Return the directory containing fd-fairy.el and its Rust source."
  (file-name-directory
   (or (locate-library "fd-fairy")
       load-file-name
       buffer-file-name
       default-directory)))

(defun fd-fairy--module-names ()
  "Return plausible shared-library filenames for this platform."
  (let ((suffix (or module-file-suffix ".so")))
    (delete-dups
     (list (concat "libfd_fairy" suffix)
           "libfd_fairy.so"
           "libfd_fairy.dylib"
           "fd_fairy.dll"))))

(defun fd-fairy--ensure-emacs-version ()
  "Signal unless this Emacs satisfies fd-fairy's minimum version."
  (unless (version<= "28.2" emacs-version)
    (error "Emacs 28.2 or newer is required (running %s)" emacs-version)))

(defun fd-fairy--source-hash (&optional source)
  "Return a stable hash of SOURCE's Rust inputs and platform identity.
Return nil when the Rust source is not available."
  (let* ((source (or source (fd-fairy--source-directory)))
         (manifest (expand-file-name "Cargo.toml" source))
         (lock (expand-file-name "Cargo.lock" source))
         (src (expand-file-name "src" source))
         (files (append
                 (when (file-readable-p manifest) (list manifest))
                 (when (file-readable-p lock) (list lock))
                 (when (file-directory-p src)
                   (directory-files-recursively src "\\.rs\\'")))))
    (when (and (file-readable-p manifest) files)
      (let ((payload
             (mapconcat
              (lambda (file)
                (concat (file-relative-name file source) "\0"
                        (with-temp-buffer
                          (insert-file-contents-literally file)
                          (buffer-string))
                        "\0"))
              (sort (delete-dups files) #'string<)
              "")))
        (substring
         (secure-hash 'sha256
                      (concat system-configuration "\0"
                              (or module-file-suffix "") "\0" payload))
         0 16)))))

(defun fd-fairy--build-directory (&optional source)
  "Return the hash-keyed build directory for SOURCE, or nil."
  (let ((hash (fd-fairy--source-hash source)))
    (and hash (expand-file-name hash fd-fairy-build-directory))))

(defun fd-fairy--built-module-paths ()
  "Return module paths under the current source's hash build directory."
  (let ((directory (fd-fairy--build-directory))
        (names (fd-fairy--module-names)))
    (when directory
      (append
       (mapcar (lambda (name)
                 (expand-file-name (concat "release/" name) directory))
               names)
       (mapcar (lambda (name)
                 (expand-file-name (concat "debug/" name) directory))
               names)
       ;; Compatibility with Cargo's conventional target/ layout.
       (mapcar (lambda (name)
                 (expand-file-name (concat "target/release/" name)
                                   directory))
               names)
       (mapcar (lambda (name)
                 (expand-file-name (concat "target/debug/" name)
                                   directory))
               names)))))

(defun fd-fairy--stale-build-p ()
  "Return non-nil if an obsolete local build cache exists."
  (let* ((names (fd-fairy--module-names))
         (current (fd-fairy--build-directory))
         (root fd-fairy-build-directory))
    (or
     ;; Pre-hash cache layout.
     (cl-some
      (lambda (name)
        (or (file-exists-p
             (expand-file-name (concat "release/" name) root))
            (file-exists-p
             (expand-file-name (concat "target/release/" name) root))))
      names)
     ;; Hash directories for a different source/Emacs identity.
     (when (file-directory-p root)
       (cl-some
        (lambda (directory)
          (and (not (equal directory current))
               (string-match-p "\\`[0-9a-f]+\\'" (file-name-nondirectory directory))
               (cl-some
                (lambda (name)
                  (or (file-exists-p
                       (expand-file-name (concat "release/" name) directory))
                      (file-exists-p
                       (expand-file-name (concat "target/release/" name)
                                         directory))))
                names)))
        (directory-files root t "\\`[0-9a-f]+\\'"))))))

(defun fd-fairy-process--module-candidates ()
  "Return candidate shared-library paths for the dynamic module."
  (let* ((here (fd-fairy--source-directory))
         (names (fd-fairy--module-names)))
    (delq nil
          (append
           (list fd-fairy-module-file
                 (getenv "FD_FAIRY_MODULE")
                 (getenv "UDP_MODULE"))
           (mapcar (lambda (name) (expand-file-name name here)) names)
           (fd-fairy--built-module-paths)
           (mapcar (lambda (name)
                     (expand-file-name (concat "target/debug/" name) here))
                   names)
           (mapcar (lambda (name)
                     (expand-file-name (concat "target/release/" name) here))
                   names)))))

(defun fd-fairy-process--load-module ()
  "Load the fd-fairy dynamic module if it is not loaded yet."
  (fd-fairy--ensure-emacs-version)
  (unless (fboundp 'fd-fairy-up-connect)
    (let ((file (cl-find-if #'file-exists-p
                            (fd-fairy-process--module-candidates))))
      (unless file
        (if (fd-fairy--stale-build-p)
            (error "The fd-fairy build cache is stale for the current source; run M-x fd-fairy-build-module")
          (error "Cannot find the fd-fairy module.  Run M-x fd-fairy-build-module, or set `fd-fairy-module-file' or FD_FAIRY_MODULE")))
      (module-load file))))

(defun fd-fairy-process--ensure-module ()
  "Load the dynamic module on first use."
  (unless (fboundp 'fd-fairy-up-connect)
    (fd-fairy-process--load-module)))

(defun fd-fairy-build-module ()
  "Build the fd-fairy Rust module with Cargo.
The release library is written under a hash-keyed subdirectory of
`fd-fairy-build-directory'.  This command deliberately does not download
prebuilt binaries."
  (interactive)
  (fd-fairy--ensure-emacs-version)
  (let* ((source (fd-fairy--source-directory))
         (manifest (expand-file-name "Cargo.toml" source))
         (cargo (executable-find fd-fairy-cargo-program))
         (build-directory (or (fd-fairy--build-directory source)
                              (error "Cannot hash fd-fairy Rust source")))
         (target (or (cl-find-if #'file-exists-p
                                 (fd-fairy--built-module-paths))
                     (expand-file-name
                      (concat "release/"
                              (if (eq system-type 'windows-nt)
                                  "fd_fairy.dll"
                                "libfd_fairy.so"))
                      build-directory)))
         (default-directory source)
         (process-environment
          (cons (concat "CARGO_TARGET_DIR=" build-directory)
                process-environment))
         (buffer (get-buffer-create "*fd-fairy-build*")))
    (unless (file-exists-p manifest)
      (error "The fd-fairy Rust source is missing: %s" manifest))
    (unless cargo
      (error "Cargo not found; install a Rust toolchain or set `fd-fairy-cargo-program'"))
    (make-directory build-directory t)
    (with-current-buffer buffer
      (erase-buffer))
    (message "Building fd-fairy in %s..." build-directory)
    (let ((status (call-process cargo nil buffer t
                                "build" "--release"
                                "--manifest-path" manifest)))
      (unless (zerop status)
        (display-buffer buffer)
        (error "The fd-fairy build failed with status %s; see %s"
               status (buffer-name buffer)))
      (setq target (or (cl-find-if #'file-exists-p
                                   (fd-fairy--built-module-paths))
                       target))
      (message "Built %s" target)
      target)))

(cl-defstruct (fd-fairy-process (:constructor fd-fairy-process--make)
                                (:copier nil))
  "A connected AF_UNIX stream with file-descriptor passing.
See `fd-fairy-process-make'."
  (handle nil :documentation "Opaque Rust connection handle.")
  (name nil :documentation "Process name.")
  (buffer nil :documentation "Output buffer, or nil.")
  (filter nil :documentation "Output filter (proc bytes fds).")
  (sentinel nil :documentation "Status-change sentinel (proc event).")
  (status nil :documentation "One of `open' or `closed'.")
  (error nil :documentation "Error text after a failed connection, or nil.")
  (socket-path nil :documentation "The AF_UNIX path used to connect.")
  (pipe nil :documentation "Wakeup pipe process.")
  (plist nil :documentation "Arbitrary properties, as in `process-get'.")
  (draining nil :documentation "Reentrancy guard for the drain loop."))

(defun fd-fairy-process--validate-function (_keyword value)
  "Signal an error unless VALUE is a function or nil."
  (unless (or (null value) (functionp value))
    (signal 'wrong-type-argument (list 'functionp value))))

(defun fd-fairy-process-make (&rest args)
  "Create and connect an AF_UNIX stream process.
ARGS is a plist of keyword arguments:

Accepted keyword arguments:

  :name        NAME       Process name; defaults to the socket basename.
  :service     PATH       Socket path (alias: :socket-path, :remote).
  :buffer      BUFFER     Buffer or buffer name for output, or nil.
  :filter      FUNCTION   Called as (FUNCTION PROC BYTES FDS) on the main
                          thread.  FDS is a list of fd handles in arrival order.
  :sentinel    FUNCTION   Called as (FUNCTION PROC EVENT-STRING).
  :coding      CODING     Only `binary'/`no-conversion'/nil are accepted.
  :family      FAMILY     If given, must be `local'.
  :noquery     BOOL       Accepted for compatibility; the socket is closed on
                          garbage collection regardless.
  :plist       PLIST      Initial `fd-fairy-process-get' properties.

Returns a `fd-fairy-process' structure.  Connecting is synchronous.  Incoming
data is delivered asynchronously via the filter or buffer."
  (fd-fairy-process--ensure-module)
  (let ((name nil)
        (buffer nil)
        (filter nil)
        (sentinel nil)
        (coding 'binary)
        (socket-path nil)
        (family nil)
        (noquery t)
        (plist nil))
    (while args
      (let ((key (pop args)))
        (unless args
          (error "Missing value for keyword %S" key))
        (let ((value (pop args)))
          (pcase key
            (:name (setq name value))
            (:buffer (setq buffer value))
            (:filter (setq filter value))
            (:sentinel (setq sentinel value))
            (:coding (setq coding value))
            (:service (setq socket-path value))
            (:socket-path (setq socket-path value))
            (:remote (setq socket-path value))
            (:family (setq family value))
            (:noquery (setq noquery value))
            (:plist (setq plist value))
            (_ (error "Unknown keyword argument %S" key))))))

    (ignore noquery)
    (unless socket-path
      (error "fd-fairy-process-make: :service or :socket-path is required"))
    (unless (stringp socket-path)
      (signal 'wrong-type-argument (list 'stringp socket-path)))
    (when (and family (not (eq family 'local)))
      (error "Only :family 'local is supported, got %S"
             family))
    (unless (memq coding '(binary no-conversion nil))
      (error "Only binary coding is supported, got %S"
             coding))
    (fd-fairy-process--validate-function :filter filter)
    (fd-fairy-process--validate-function :sentinel sentinel)

    (when (stringp buffer)
      (setq buffer (get-buffer-create buffer)))
    (when (and buffer (not (bufferp buffer)))
      (signal 'wrong-type-argument (list 'bufferp buffer)))

    (let* ((name (or name (file-name-nondirectory socket-path)))
           (handle (fd-fairy-up-connect (expand-file-name socket-path)))
           (proc (fd-fairy-process--make
                  :handle handle
                  :name name
                  :buffer buffer
                  :filter filter
                  :sentinel sentinel
                  :status 'open
                  :socket-path socket-path
                  :plist plist)))
      (condition-case err
          (let ((pipe (make-pipe-process
                       :name (format " %s" name)
                       :noquery t
                       :filter #'fd-fairy-process--pipe-filter)))
            (setf (fd-fairy-process-pipe proc) pipe)
            (puthash pipe proc fd-fairy-process--by-pipe)
            (fd-fairy-up-start handle pipe)
            (when sentinel
              (funcall sentinel proc "open\n")))
        (error
         (fd-fairy-process--teardown proc)
         (signal (car err) (cdr err))))
      proc)))

(defun fd-fairy-process--pipe-filter (pipe _string)
  "Wakeup pipe filter: drain PIPE's associated unix-domain process.
If the facade has been garbage-collected, delete the orphaned pipe."
  (let ((proc (gethash pipe fd-fairy-process--by-pipe)))
    (if proc
        (fd-fairy-process--drain proc)
      (when (process-live-p pipe)
        (delete-process pipe)))))

(defun fd-fairy-process-live-p (proc)
  "Return non-nil if PROC is an open unix-domain process."
  (and (fd-fairy-process-p proc)
       (eq (fd-fairy-process-status proc) 'open)
       (let ((handle (fd-fairy-process-handle proc)))
         (and handle (fd-fairy-up-live-p handle)))))

(defun fd-fairy-process--dispatch (proc bytes fds)
  "Deliver BYTES and FDS to PROC's filter or buffer."
  (let ((filter (fd-fairy-process-filter proc))
        (buffer (fd-fairy-process-buffer proc)))
    (cond
     (filter
      ;; Match Emacs's process-filter behavior: a filter error is reported but
      ;; does not wedge the process or lose subsequent output.
      (condition-case err
          (funcall filter proc bytes fds)
        (error
         (message "fd-fairy-process filter error: %S" err))))
     ((buffer-live-p buffer)
      (condition-case err
          (with-current-buffer buffer
            (save-excursion
              (goto-char (point-max))
              (insert bytes)))
        (error
         (message "fd-fairy-process buffer error: %S" err)))
      (mapc #'fd-fairy-process-close-fd fds))
     (t
      (mapc #'fd-fairy-process-close-fd fds)))))

(defun fd-fairy-process--teardown (proc)
  "Delete PROC's wakeup pipe and close its socket.  Does not call the sentinel."
  (let ((pipe (fd-fairy-process-pipe proc))
        (handle (fd-fairy-process-handle proc)))
    (setf (fd-fairy-process-pipe proc) nil)
    ;; Close the socket BEFORE deleting the pipe.  The module may write one
    ;; final wakeup byte during teardown; deleting the pipe first would turn
    ;; that write into SIGPIPE.  `fd-fairy-up-close' is idempotent: the
    ;; module's close returns early when the connection is already closed,
    ;; so a second teardown (for example after a remote close) is harmless.
    (when handle
      (fd-fairy-up-close handle))
    (when pipe
      (remhash pipe fd-fairy-process--by-pipe)
      (when (process-live-p pipe)
        (delete-process pipe)))))

(defun fd-fairy-process--finish (proc status)
  "Mark PROC closed because of remote EOF or error STATUS, and notify."
  (unless (eq (fd-fairy-process-status proc) 'closed)
    (setf (fd-fairy-process-status proc) 'closed)
    (when (consp status)
      (setf (fd-fairy-process-error proc) (cdr status)))
    (fd-fairy-process--teardown proc)
    (when (fd-fairy-process-sentinel proc)
      (funcall (fd-fairy-process-sentinel proc) proc
               "connection broken by remote peer\n")))
  nil)

(defun fd-fairy-process--drain (proc)
  "Drain PROC's receive queue and dispatch events.  Return non-nil if any."
  (when (and (fd-fairy-process-p proc)
             (not (fd-fairy-process-draining proc)))
    (setf (fd-fairy-process-draining proc) t)
    (unwind-protect
        (let ((handle (fd-fairy-process-handle proc))
              (received nil))
          (when handle
            (cl-labels
                ((drain-events ()
                   (let ((did nil))
                     (cl-loop for event = (fd-fairy-up-recv handle)
                              while event
                              do (setq did t)
                              do (pcase event
                                   (`(data ,bytes ,fds)
                                    (fd-fairy-process--dispatch
                                     proc bytes fds))))
                     did)))
              (setq received (drain-events))
              ;; Clear the coalesced wakeup latch.  If events raced in between
              ;; the empty pop and the clear, drain them without waiting for a
              ;; second wakeup.
              (while (fd-fairy-up-clear-wakeup handle)
                (setq received (or (drain-events) received)))
              ;; EOF and errors are reported by status, not by a queued event.
              (let ((status (fd-fairy-up-status handle)))
                (unless (eq status 'open)
                  (fd-fairy-process--finish proc status)))))
          received)
      (setf (fd-fairy-process-draining proc) nil))))

(defun fd-fairy-process-accept (proc &optional timeout)
  "Wait for output on PROC, at most TIMEOUT seconds.
Runs the filter or buffer insertion and returns non-nil if output arrived.
This is the `accept-process-output' analogue for unix-domain processes."
  (unless (fd-fairy-process-p proc)
    (signal 'wrong-type-argument (list 'fd-fairy-process-p proc)))
  (let* ((pipe (fd-fairy-process-pipe proc))
         (got (and pipe
                   (process-live-p pipe)
                   (accept-process-output pipe timeout))))
    (or got (fd-fairy-process--drain proc))))

(defun fd-fairy-process-send (proc data &optional fds)
  "Send DATA over PROC, attaching FDS to the same sendmsg call.

DATA must be a unibyte string.  FDS is a list of fd handles (as returned by
`fd-fairy-process-open-file' or received by a filter).  Ownership of the
descriptors remains with the caller.  This function does not close them.

There is no equivalent of `process-send-string' for this object; use this
function instead."
  (unless (fd-fairy-process-p proc)
    (signal 'wrong-type-argument (list 'fd-fairy-process-p proc)))
  (unless (fd-fairy-process-live-p proc)
    (error "Process %s is not running" (fd-fairy-process-name proc)))
  (unless (stringp data)
    (signal 'wrong-type-argument (list 'stringp data)))
  (dolist (fd fds)
    (unless (fd-fairy-up-fd-p fd)
      (signal 'wrong-type-argument (list 'fd-fairy-process-fd-p fd))))
  (fd-fairy-up-send (fd-fairy-process-handle proc) data fds)
  nil)

(defun fd-fairy-process-close (proc)
  "Close PROC.  Idempotent.

Calls PROC's sentinel with \"deleted\\n\" if it was open."
  (when (fd-fairy-process-p proc)
    (let ((was-open (eq (fd-fairy-process-status proc) 'open)))
      (setf (fd-fairy-process-status proc) 'closed)
      (fd-fairy-process--teardown proc)
      (when (and was-open (fd-fairy-process-sentinel proc))
        (funcall (fd-fairy-process-sentinel proc) proc "deleted\n"))
      nil)))

(defun fd-fairy-process-open-file (path)
  "Open PATH read-write and return an owned fd handle.
The descriptor is closed by `fd-fairy-process-close-fd' or on GC."
  (fd-fairy-process--ensure-module)
  (fd-fairy-up-open-file (expand-file-name path)))

(defun fd-fairy-process-write-fd (fd data &optional offset)
  "Write DATA to FD at OFFSET using pwrite.  Return the number of bytes.
DATA must be a unibyte string; OFFSET defaults to zero."
  (unless (stringp data)
    (signal 'wrong-type-argument (list 'stringp data)))
  (when (multibyte-string-p data)
    (signal 'wrong-type-argument (list 'unibyte-string-p data)))
  (fd-fairy-process--ensure-module)
  (let ((offset (or offset 0)))
    (unless (and (integerp offset) (>= offset 0))
      (error "Invalid file offset %S" offset))
    (fd-fairy-up-write-fd fd data offset)))

(defun fd-fairy-process-fd-number (fd)
  "Return the integer descriptor number of FD.
Signals an error if the handle has already been closed."
  (fd-fairy-process--ensure-module)
  (fd-fairy-up-fd-number fd))

(defun fd-fairy-process-close-fd (fd)
  "Close the fd handle FD.  Idempotent."
  (fd-fairy-process--ensure-module)
  (fd-fairy-up-close-fd fd)
  nil)

(defun fd-fairy-process-fd-p (object)
  "Return non-nil if OBJECT is a user-ptr that can be used as an fd handle."
  (fd-fairy-process--ensure-module)
  (fd-fairy-up-fd-p object))

(defun fd-fairy-process-get (proc prop)
  "Return PROC's property PROP, like `process-get'."
  (plist-get (fd-fairy-process-plist proc) prop))

(defun fd-fairy-process-put (proc prop value)
  "Set PROC's property PROP to VALUE, like `process-put'."
  (setf (fd-fairy-process-plist proc)
        (plist-put (fd-fairy-process-plist proc) prop value))
  value)

(provide 'fd-fairy)

;;; fd-fairy.el ends here

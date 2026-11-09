;;; fd-fairy.el --- AF_UNIX processes with SCM_RIGHTS fd passing -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Jo

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: Jo <agnes.li@mf.me>
;; Maintainer: Jo <agnes.li@mf.me>
;; Version: 0.1.0
;; Package-Requires: ((emacs "28.2"))
;; Keywords: processes comm
;; URL: https://git.gay/agnes-li/fd-fairy

;; This file is part of fd-fairy.

;; fd-fairy is free software: you can redistribute it and/or modify it under
;; the terms of the GNU General Public License as published by the Free
;; Software Foundation, either version 3 of the License, or (at your option)
;; any later version.

;; fd-fairy is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
;; more details.

;; You should have received a copy of the GNU General Public License along with
;; fd-fairy.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A small facade over the `fd-fairy' dynamic module, providing
;; `make-unix-domain-process': a process-like object for a connected AF_UNIX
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
;;   (setq proc (make-unix-domain-process
;;               :name "wl"
;;               :service "/run/user/1000/wayland-0"
;;               :filter (lambda (proc bytes fds) ...)))
;;   (unix-domain-process-send proc bytes (list fd-handle))
;;   (unix-domain-process-accept proc 0.1)
;;   (unix-domain-process-close proc)
;;
;; The filter receives (PROC BYTES FDS), where FDS is the list of fd handles
;; received in the same read, in arrival order.  This is the one deliberate
;; deviation from `make-network-process' filters.
;;
;; See DESIGN.org for the full design.

;;; Code:

(require 'cl-lib)

(declare-function up-connect "fd-fairy" (path))
(declare-function up-start "fd-fairy" (conn pipe-process))
(declare-function up-send "fd-fairy" (conn data fds))
(declare-function up-recv "fd-fairy" (conn))
(declare-function up-clear-wakeup "fd-fairy" (conn))
(declare-function up-status "fd-fairy" (conn))
(declare-function up-close "fd-fairy" (conn))
(declare-function up-live-p "fd-fairy" (conn))
(declare-function up-open-file "fd-fairy" (path))
(declare-function up-write-fd "fd-fairy" (handle data offset))
(declare-function up-fd-number "fd-fairy" (handle))
(declare-function up-close-fd "fd-fairy" (handle))
(declare-function up-fd-p "fd-fairy" (value))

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

(defvaralias 'unix-domain-process-module-file 'fd-fairy-module-file)

(defcustom fd-fairy-build-directory
  (expand-file-name "fd-fairy"
                    (or (getenv "XDG_CACHE_HOME")
                        (expand-file-name "~/.cache")))
  "Directory used for local fd-fairy Cargo builds."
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
(defvar unix-domain-process--by-pipe (make-hash-table :test #'eq :weakness 'value)
  "Map wakeup pipe processes to their `unix-domain-process' facades.")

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

(defun fd-fairy--built-module-paths ()
  "Return release/debug module paths under `fd-fairy-build-directory'."
  (let ((names (fd-fairy--module-names)))
    (append
     (mapcar (lambda (name)
               (expand-file-name (concat "target/release/" name)
                                 fd-fairy-build-directory))
             names)
     (mapcar (lambda (name)
               (expand-file-name (concat "target/debug/" name)
                                 fd-fairy-build-directory))
             names))))

(defun unix-domain-process--module-candidates ()
  "Return candidate shared-library paths for the dynamic module."
  (let* ((here (fd-fairy--source-directory))
         (names (fd-fairy--module-names)))
    (delq nil
          (append
           (list fd-fairy-module-file
                 (getenv "FD_FAIRY_MODULE")
                 (getenv "UDP_MODULE"))
           (fd-fairy--built-module-paths)
           (mapcar (lambda (name) (expand-file-name name here)) names)
           (mapcar (lambda (name)
                     (expand-file-name (concat "target/debug/" name) here))
                   names)
           (mapcar (lambda (name)
                     (expand-file-name (concat "target/release/" name) here))
                   names)))))

(defun unix-domain-process--load-module ()
  "Load the fd-fairy dynamic module if it is not loaded yet."
  (unless (fboundp 'up-connect)
    (let ((file (cl-find-if #'file-exists-p
                            (unix-domain-process--module-candidates))))
      (unless file
        (error "Cannot find the fd-fairy module. Run M-x fd-fairy-build-module, or set `fd-fairy-module-file' or FD_FAIRY_MODULE"))
      (module-load file))))

(defun unix-domain-process--ensure-module ()
  "Load the dynamic module on first use."
  (unless (fboundp 'up-connect)
    (unix-domain-process--load-module)))

(defun fd-fairy-build-module ()
  "Build the fd-fairy Rust module with Cargo.
The release library is written under `fd-fairy-build-directory'.  This
command deliberately does not download prebuilt binaries."
  (interactive)
  (let* ((source (fd-fairy--source-directory))
         (manifest (expand-file-name "Cargo.toml" source))
         (cargo (executable-find fd-fairy-cargo-program))
         (build-directory (expand-file-name fd-fairy-build-directory))
         (target (or (cl-find-if #'file-exists-p
                                 (fd-fairy--built-module-paths))
                     (expand-file-name
                      (concat "target/release/"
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
      (error "fd-fairy Rust source is missing: %s" manifest))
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
        (error "fd-fairy build failed with status %s; see %s"
               status (buffer-name buffer)))
      (setq target (or (cl-find-if #'file-exists-p
                                   (fd-fairy--built-module-paths))
                       target))
      (message "Built %s" target)
      target)))

(cl-defstruct (unix-domain-process (:constructor unix-domain-process--make)
                                   (:copier nil))
  "A connected AF_UNIX stream with file-descriptor passing.
See `make-unix-domain-process'."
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

(defun unix-domain-process--validate-function (_keyword value)
  "Signal an error unless VALUE is a function or nil."
  (unless (or (null value) (functionp value))
    (signal 'wrong-type-argument (list 'functionp value))))

(defun make-unix-domain-process (&rest args)
  "Create and connect an AF_UNIX stream process.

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
  :plist       PLIST      Initial `unix-domain-process-get' properties.

Returns a `unix-domain-process' structure.  Connecting is synchronous; incoming
data is delivered asynchronously via the filter or buffer."
  (unix-domain-process--ensure-module)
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
      (error "make-unix-domain-process: :service or :socket-path is required"))
    (unless (stringp socket-path)
      (signal 'wrong-type-argument (list 'stringp socket-path)))
    (when (and family (not (eq family 'local)))
      (error "make-unix-domain-process: only :family 'local is supported, got %S"
             family))
    (unless (memq coding '(binary no-conversion nil))
      (error "make-unix-domain-process: only binary coding is supported, got %S"
             coding))
    (unix-domain-process--validate-function :filter filter)
    (unix-domain-process--validate-function :sentinel sentinel)

    (when (stringp buffer)
      (setq buffer (get-buffer-create buffer)))
    (when (and buffer (not (bufferp buffer)))
      (signal 'wrong-type-argument (list 'bufferp buffer)))

    (let* ((name (or name (file-name-nondirectory socket-path)))
           (handle (up-connect (expand-file-name socket-path)))
           (proc (unix-domain-process--make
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
                       :filter #'unix-domain-process--pipe-filter)))
            (setf (unix-domain-process-pipe proc) pipe)
            (puthash pipe proc unix-domain-process--by-pipe)
            (up-start handle pipe)
            (when sentinel
              (funcall sentinel proc "open\n")))
        (error
         (unix-domain-process--teardown proc)
         (signal (car err) (cdr err))))
      proc)))

(defun unix-domain-process--pipe-filter (pipe _string)
  "Wakeup pipe filter: drain PIPE's associated unix-domain process.
If the facade has been garbage-collected, delete the orphaned pipe."
  (let ((proc (gethash pipe unix-domain-process--by-pipe)))
    (if proc
        (unix-domain-process--drain proc)
      (when (process-live-p pipe)
        (delete-process pipe)))))

(defun unix-domain-process-live-p (proc)
  "Return non-nil if PROC is an open unix-domain process."
  (and (unix-domain-process-p proc)
       (eq (unix-domain-process-status proc) 'open)
       (let ((handle (unix-domain-process-handle proc)))
         (and handle (up-live-p handle)))))

(defun unix-domain-process--fd-number (fd)
  "Return the integer descriptor for FD, which may be a handle or an integer."
  (cond
   ((integerp fd) fd)
   ((up-fd-p fd) (up-fd-number fd))
   (t (signal 'wrong-type-argument
              (list 'integer-or-fd-handle-p fd)))))

(defun unix-domain-process--dispatch (proc bytes fds)
  "Deliver BYTES and FDS to PROC's filter or buffer."
  (let ((filter (unix-domain-process-filter proc))
        (buffer (unix-domain-process-buffer proc)))
    (cond
     (filter
      ;; Match Emacs's process-filter behavior: a filter error is reported but
      ;; does not wedge the process or lose subsequent output.
      (condition-case err
          (funcall filter proc bytes fds)
        (error
         (message "unix-domain-process filter error: %S" err))))
     ((buffer-live-p buffer)
      (condition-case err
          (with-current-buffer buffer
            (save-excursion
              (goto-char (point-max))
              (insert bytes)))
        (error
         (message "unix-domain-process buffer error: %S" err)))
      (mapc #'unix-domain-process-close-fd fds))
     (t
      (mapc #'unix-domain-process-close-fd fds)))))

(defun unix-domain-process--teardown (proc)
  "Delete PROC's wakeup pipe and close its socket.  Does not call the sentinel."
  (let ((pipe (unix-domain-process-pipe proc))
        (handle (unix-domain-process-handle proc)))
    (setf (unix-domain-process-pipe proc) nil)
    ;; Close the socket BEFORE deleting the pipe.  The module may write one
    ;; final wakeup byte during teardown; deleting the pipe first would turn
    ;; that write into SIGPIPE.
    (when handle
      (ignore-errors (up-close handle)))
    (when pipe
      (remhash pipe unix-domain-process--by-pipe)
      (when (process-live-p pipe)
        (delete-process pipe)))))

(defun unix-domain-process--finish (proc status)
  "Mark PROC closed because of remote EOF or error STATUS, and notify."
  (unless (eq (unix-domain-process-status proc) 'closed)
    (setf (unix-domain-process-status proc) 'closed)
    (when (consp status)
      (setf (unix-domain-process-error proc) (cdr status)))
    (unix-domain-process--teardown proc)
    (when (unix-domain-process-sentinel proc)
      (funcall (unix-domain-process-sentinel proc) proc
               "connection broken by remote peer\n")))
  nil)

(defun unix-domain-process--drain (proc)
  "Drain PROC's receive queue and dispatch events.  Return non-nil if any."
  (when (and (unix-domain-process-p proc)
             (not (unix-domain-process-draining proc)))
    (setf (unix-domain-process-draining proc) t)
    (unwind-protect
        (let ((handle (unix-domain-process-handle proc))
              (received nil))
          (when handle
            (cl-labels
                ((drain-events ()
                   (let ((did nil))
                     (cl-loop for event = (up-recv handle)
                              while event
                              do (setq did t)
                              do (pcase event
                                   (`(data ,bytes ,fds)
                                    (unix-domain-process--dispatch
                                     proc bytes fds))))
                     did)))
              (setq received (drain-events))
              ;; Clear the coalesced wakeup latch.  If events raced in between
              ;; the empty pop and the clear, drain them without waiting for a
              ;; second wakeup.
              (while (up-clear-wakeup handle)
                (setq received (or (drain-events) received)))
              ;; EOF and errors are reported by status, not by a queued event.
              (let ((status (up-status handle)))
                (unless (eq status 'open)
                  (unix-domain-process--finish proc status)))))
          received)
      (setf (unix-domain-process-draining proc) nil))))

(defun unix-domain-process-accept (proc &optional timeout)
  "Wait for output on PROC, at most TIMEOUT seconds.
Runs the filter or buffer insertion and returns non-nil if output arrived.
This is the `accept-process-output' analogue for unix-domain processes."
  (unless (unix-domain-process-p proc)
    (signal 'wrong-type-argument (list 'unix-domain-process-p proc)))
  (let* ((pipe (unix-domain-process-pipe proc))
         (got (and pipe
                   (process-live-p pipe)
                   (accept-process-output pipe timeout))))
    (or got (unix-domain-process--drain proc))))

(defun unix-domain-process-send (proc data &optional fds)
  "Send DATA over PROC, attaching FDS to the same sendmsg call.

DATA must be a unibyte string.  FDS is a list of fd handles (as returned by
`unix-domain-process-open-file' or received by a filter) or raw integer
descriptors.  Ownership of the descriptors remains with the caller; this
function does not close them.

There is no equivalent of `process-send-string' for this object; use this
function instead."
  (unless (unix-domain-process-p proc)
    (signal 'wrong-type-argument (list 'unix-domain-process-p proc)))
  (unless (unix-domain-process-live-p proc)
    (error "Process %s is not running" (unix-domain-process-name proc)))
  (unless (stringp data)
    (signal 'wrong-type-argument (list 'stringp data)))
  (up-send (unix-domain-process-handle proc)
           data
           (mapcar #'unix-domain-process--fd-number fds))
  nil)

(defun unix-domain-process-close (proc)
  "Close PROC.  Idempotent.

Calls PROC's sentinel with \"deleted\\n\" if it was open."
  (when (unix-domain-process-p proc)
    (let ((was-open (eq (unix-domain-process-status proc) 'open)))
      (setf (unix-domain-process-status proc) 'closed)
      (unix-domain-process--teardown proc)
      (when (and was-open (unix-domain-process-sentinel proc))
        (funcall (unix-domain-process-sentinel proc) proc "deleted\n"))
      nil)))

(defun unix-domain-process-open-file (path)
  "Open PATH read-write and return an owned fd handle.
The descriptor is closed by `unix-domain-process-close-fd' or on GC."
  (unix-domain-process--ensure-module)
  (up-open-file (expand-file-name path)))

(defun unix-domain-process-write-fd (fd data &optional offset)
  "Write DATA to FD at OFFSET using pwrite.  Return the number of bytes.
DATA must be a unibyte string; OFFSET defaults to zero."
  (unless (stringp data)
    (signal 'wrong-type-argument (list 'stringp data)))
  (when (multibyte-string-p data)
    (signal 'wrong-type-argument (list 'unibyte-string-p data)))
  (unix-domain-process--ensure-module)
  (let ((offset (or offset 0)))
    (unless (and (integerp offset) (>= offset 0))
      (error "Invalid file offset %S" offset))
    (up-write-fd fd data offset)))

(defun unix-domain-process-fd-number (fd)
  "Return the integer descriptor number of FD.
Signals an error if the handle has already been closed."
  (unix-domain-process--ensure-module)
  (up-fd-number fd))

(defun unix-domain-process-close-fd (fd)
  "Close the fd handle FD.  Idempotent."
  (unix-domain-process--ensure-module)
  (up-close-fd fd)
  nil)

(defun unix-domain-process-fd-p (object)
  "Return non-nil if OBJECT is a user-ptr that can be used as an fd handle."
  (unix-domain-process--ensure-module)
  (up-fd-p object))

(defun unix-domain-process-get (proc prop)
  "Return PROC's property PROP, like `process-get'."
  (plist-get (unix-domain-process-plist proc) prop))

(defun unix-domain-process-put (proc prop value)
  "Set PROC's property PROP to VALUE, like `process-put'."
  (setf (unix-domain-process-plist proc)
        (plist-put (unix-domain-process-plist proc) prop value))
  value)

(provide 'fd-fairy)

;;; fd-fairy.el ends here

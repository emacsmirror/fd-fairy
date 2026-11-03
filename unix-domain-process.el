;;; unix-domain-process.el --- AF_UNIX processes with SCM_RIGHTS fd passing -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Jo

;; This file is part of process-send-message.

;;; Commentary:

;; A small facade over the `process-send-message' dynamic module, providing
;; `make-unix-domain-process': a process-like object for a connected AF_UNIX
;; SOCK_STREAM socket that can send file descriptors as ancillary data.
;;
;; This is M1: the transport can connect, send (with fds), and close.  The
;; asynchronous receive side (reader thread, filter/sentinel delivery for
;; incoming data, accept-process-output equivalent) is M2.  The :filter and
;; :sentinel keywords are accepted and stored now; :sentinel is called with
;; "open\n" and "deleted\n", but :filter is not called for incoming data until
;; M2.
;;
;; The public API deliberately mirrors `make-network-process' where it can:
;;
;;   (make-unix-domain-process :name "wl" :service "/run/user/1000/wayland-0")
;;   (unix-domain-process-send proc bytes (list fd-handle))
;;   (unix-domain-process-close proc)
;;
;; See DESIGN.org for the full design.

;;; Code:

(require 'cl-lib)

(declare-function up-connect "process-send-message" (path))
(declare-function up-send "process-send-message" (conn data fds))
(declare-function up-close "process-send-message" (conn))
(declare-function up-live-p "process-send-message" (conn))
(declare-function up-open-file "process-send-message" (path))
(declare-function up-fd-number "process-send-message" (handle))
(declare-function up-close-fd "process-send-message" (handle))
(declare-function up-fd-p "process-send-message" (value))

(defgroup unix-domain-process nil
  "AF_UNIX processes with file-descriptor passing."
  :group 'processes)

(defcustom unix-domain-process-module-file nil
  "Absolute path to the process-send-message module, or nil.
When nil, the module is looked for in target/debug and target/release next to
this file, and then in the value of the UDP_MODULE environment variable."
  :type '(choice (const nil) file)
  :group 'unix-domain-process)

(defun unix-domain-process--module-candidates ()
  "Return candidate shared-library paths for the dynamic module."
  (let* ((here (file-name-directory
                (or load-file-name buffer-file-name default-directory)))
         (suffix (or module-file-suffix ".so"))
         (name (concat "libprocess_send_message" suffix)))
    (delq nil
          (list unix-domain-process-module-file
                (getenv "UDP_MODULE")
                (expand-file-name (concat "target/debug/" name) here)
                (expand-file-name (concat "target/release/" name) here)))))

(defun unix-domain-process--load-module ()
  "Load the process-send-message dynamic module if it is not loaded yet."
  (unless (fboundp 'up-connect)
    (let ((file (cl-find-if #'file-exists-p
                            (unix-domain-process--module-candidates))))
      (unless file
        (error "Cannot find the process-send-message module; set `unix-domain-process-module-file' or UDP_MODULE"))
      (module-load file))))

(unix-domain-process--load-module)

(cl-defstruct (unix-domain-process (:constructor unix-domain-process--make)
                                   (:copier nil))
  "A connected AF_UNIX stream with optional file-descriptor passing.
See `make-unix-domain-process'."
  (handle nil :documentation "Opaque Rust connection handle.")
  (name nil :documentation "Process name.")
  (buffer nil :documentation "Output buffer, or nil.")
  (filter nil :documentation "Output filter (proc bytes fds); called from M2 on.")
  (sentinel nil :documentation "Status-change sentinel (proc event).")
  (status nil :documentation "One of `open' or `closed'.")
  (socket-path nil :documentation "The AF_UNIX path used to connect.")
  (pipe nil :documentation "Wakeup pipe process (reserved for M2).")
  (plist nil :documentation "Arbitrary properties, as in `process-get'.")
  (draining nil :documentation "Reentrancy guard (reserved for M2)."))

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
  :filter      FUNCTION   Called as (FUNCTION PROC BYTES FDS).  In M1 this is
                          stored but not called; asynchronous output is M2.
  :sentinel    FUNCTION   Called as (FUNCTION PROC EVENT-STRING).
  :coding      CODING     Only `binary'/`no-conversion'/nil are accepted.
  :family      FAMILY     If given, must be `local'.
  :noquery     BOOL       Accepted for compatibility; the socket is closed on
                          garbage collection regardless.
  :plist       PLIST      Initial `unix-domain-process-get' properties.

Returns a `unix-domain-process' structure.  Connecting is synchronous."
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
      (when sentinel
        (funcall sentinel proc "open\n"))
      proc)))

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

(defun unix-domain-process-send (proc data &optional fds)
  "Send DATA over PROC, attaching FDS to the same sendmsg call.

DATA must be a unibyte string.  FDS is a list of fd handles (as returned by
`unix-domain-process-open-file') or raw integer descriptors.  Ownership of the
descriptors remains with the caller; this function does not close them.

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
    (let ((was-live (unix-domain-process-live-p proc)))
      (setf (unix-domain-process-status proc) 'closed)
      (let ((handle (unix-domain-process-handle proc)))
        (when handle
          (ignore-errors (up-close handle))))
      (when (and was-live (unix-domain-process-sentinel proc))
        (funcall (unix-domain-process-sentinel proc) proc "deleted\n"))
      nil)))

(defun unix-domain-process-open-file (path)
  "Open PATH read-write and return an owned fd handle.
The descriptor is closed by `unix-domain-process-close-fd' or on GC."
  (up-open-file (expand-file-name path)))

(defun unix-domain-process-fd-number (fd)
  "Return the integer descriptor number of FD.
Signals an error if the handle has already been closed."
  (up-fd-number fd))

(defun unix-domain-process-close-fd (fd)
  "Close the fd handle FD.  Idempotent."
  (up-close-fd fd)
  nil)

(defun unix-domain-process-fd-p (object)
  "Return non-nil if OBJECT is a user-ptr that can be used as an fd handle."
  (up-fd-p object))

(defun unix-domain-process-get (proc prop)
  "Return PROC's property PROP, like `process-get'."
  (plist-get (unix-domain-process-plist proc) prop))

(defun unix-domain-process-put (proc prop value)
  "Set PROC's property PROP to VALUE, like `process-put'."
  (setf (unix-domain-process-plist proc)
        (plist-put (unix-domain-process-plist proc) prop value))
  value)

(provide 'unix-domain-process)

;;; unix-domain-process.el ends here

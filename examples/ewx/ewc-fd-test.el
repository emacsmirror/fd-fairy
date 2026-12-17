;;; ewc-fd-test.el --- FD-passing tests for the vendored ewc -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Agnes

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

;; Tests for the M3 proof of concept: the vendored ewc copy must buffer
;; partial Wayland messages and pass/receive file descriptors through the
;; fd-fairy module.
;;
;; Run with: maak test-ewc

;;; Code:

(require 'ert)
(require 'json)
(require 'subr-x)
(require 'ewc)

(defconst ewc-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst ewc-test--fixture
  (expand-file-name "fixture_create_pool_server.py" ewc-test--directory))

(defconst ewc-test--wayland-xml
  (or (getenv "WAYLAND_XML")
      (let ((directory
             (string-trim
              (shell-command-to-string
               "pkg-config --variable=pkgdatadir wayland-client"))))
        (expand-file-name "wayland.xml" directory))))

(defvar ewc-test--protocols
  (list (eval (ewc-read-protocol ewc-test--wayland-xml) t)))

(defun ewc-test--objects ()
  (ewc-objects-make :protocols ewc-test--protocols))

(defun ewc-test--message (id opcode body)
  "Build a Wayland message for ID and OPCODE with BODY."
  (concat (bindat-pack ewc-msg-head
                       (list (cons 'id id)
                             (cons 'opcode opcode)
                             (cons 'len (+ 8 (length body)))))
          body))

(defun ewc-test--wait-for (predicate seconds)
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defun ewc-test--start-server (socket-path result-path)
  (make-process
   :name "ewc-fixture"
   :command (list "python3" ewc-test--fixture socket-path result-path)
   :connection-type 'pipe
   :noquery t
   :buffer (generate-new-buffer " *ewc-fixture*")))

(ert-deftest ewc-pack-create-pool ()
  "create-pool packs the fd placeholder and returns the fd separately."
  (let* ((objects (ewc-test--objects))
         (shm (ewc-object-add :objects objects
                              :protocol 'wayland :interface 'wl-shm))
         (packed (ewc-pack shm 'create-pool
                           '((id . 2) (fd . 9) (size . 4096))))
         (bytes (car packed)))
    (should (equal (cdr packed) '(9)))
    (should (= (length bytes) 16))
    (let ((header (bindat-unpack ewc-msg-head bytes)))
      (should (= (bindat-get-field header 'id) (ewc-object-id shm)))
      (should (= (bindat-get-field header 'opcode) 0))
      (should (= (bindat-get-field header 'len) 16)))
    (let ((body (bindat-unpack
                 (bindat-type (id uint 32 t)
                              (size uint 32 t))
                 bytes 8)))
      (should (= (bindat-get-field body 'id) 2))
      (should (= (bindat-get-field body 'size) 4096)))))

(ert-deftest ewc-request-sends-fd ()
  "A create-pool request carries its descriptor over SCM_RIGHTS."
  (let* ((directory (make-temp-file "ewc-fd-" t))
         (socket-path (expand-file-name "sock" directory))
         (result-path (expand-file-name "result.json" directory))
         (shm-path (expand-file-name "shm" directory))
         (server nil)
         (objects nil)
         (fd nil))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'binary))
            (with-temp-file shm-path
              (set-buffer-multibyte nil)
              (insert "shm-content")))
          (setq server (ewc-test--start-server socket-path result-path))
          (should (ewc-test--wait-for
                   (lambda () (file-exists-p socket-path)) 5))
          (setq objects (ewc-connect ewc-test--protocols socket-path))
          (let* ((shm (ewc-object-add :objects objects
                                      :protocol 'wayland :interface 'wl-shm))
                 (pool (ewc-object-add :objects objects
                                       :protocol 'wayland :interface 'wl-shm-pool)))
            (setq fd (fd-fairy-process-open-file shm-path))
            (ewc-request shm 'create-pool
                         (list (cons 'id (ewc-object-id pool))
                               (cons 'fd fd)
                               (cons 'size 11))))
          (should (ewc-test--wait-for
                   (lambda () (file-exists-p result-path)) 5))
          (let ((data (json-read-file result-path)))
            (should (= (alist-get 'opcode data) 0))
            (should (= (alist-get 'size data) 16))
            (should (= (alist-get 'fd_count data) 1))
            (should (= (alist-get 'pool_size data) 11))
            (should (equal (aref (alist-get 'fd_contents data) 0)
                           "shm-content"))))
      (when fd
        (fd-fairy-process-close-fd fd))
      (when objects
        (ewc-disconnect))
      (when server
        (delete-process server))
      (delete-directory directory t))))

(ert-deftest ewc-filter-buffers-partial-message-with-fd ()
  "A split message is buffered and its fd lands in the event arguments."
  (let* ((objects (ewc-test--objects))
         (keyboard (ewc-object-add :objects objects
                                   :protocol 'wayland :interface 'wl-keyboard))
         (file (make-temp-file "ewc-fd-"))
         (fd (fd-fairy-process-open-file file))
         (got nil)
         (filter (ewc-filter objects)))
    (unwind-protect
        (progn
          (setf (ewc-listener keyboard 'keymap)
                (lambda (_object arguments)
                  (setq got arguments)))
          (let* ((header (bindat-pack ewc-msg-head
                                      (list (cons 'id (ewc-object-id keyboard))
                                            (cons 'opcode 0)
                                            (cons 'len 16))))
                 (body (bindat-pack
                        (bindat-type (format uint 32 t)
                                     (size uint 32 t))
                        (list (cons 'format 1)
                              (cons 'size 123))))
                 (message (concat header body)))
            (funcall filter nil (substring message 0 10) nil)
            (should-not got)
            (funcall filter nil (substring message 10) (list fd))
            (should got)
            (should (= (alist-get 'format got) 1))
            (should (= (alist-get 'size got) 123))
            (should (eq (alist-get 'fd got) fd))))
      (fd-fairy-process-close-fd fd)
      (delete-file file))))

(ert-deftest ewc-filter-parses-multiple-messages ()
  "Two complete messages in one read are dispatched separately."
  (let* ((objects (ewc-test--objects))
         (shm (ewc-object-add :objects objects
                              :protocol 'wayland :interface 'wl-shm))
         (values nil)
         (filter (ewc-filter objects)))
    (setf (ewc-listener shm 'format)
          (lambda (_object arguments)
            (push (alist-get 'format arguments) values)))
    (let* ((body-0 (bindat-pack (bindat-type (format uint 32 t))
                                (list (cons 'format 0))))
           (body-1 (bindat-pack (bindat-type (format uint 32 t))
                                (list (cons 'format 1))))
           (message-0 (ewc-test--message (ewc-object-id shm) 0 body-0))
           (message-1 (ewc-test--message (ewc-object-id shm) 0 body-1)))
      (funcall filter nil (concat message-0 message-1) nil)
      (should (equal (nreverse values) '(0 1))))))

(provide 'ewc-fd-test)

;;; ewc-fd-test.el ends here

;;; fd-fairy-test.el --- M1 tests -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Agnes

;; SPDX-License-Identifier: GPL-3.0-or-later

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

;; Run with: maak test
;;
;; These tests exercise the synchronous M1 transport: connect, send bytes,
;; attach fds with SCM_RIGHTS, close, and fd-handle lifecycle.  Asynchronous
;; receive is M2 and is not tested here.

;;; Code:

(require 'ert)
(require 'json)
(require 'fd-fairy)

(defconst udp-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst udp-test--fixture
  (expand-file-name "fixture_server.py" udp-test--directory))

(defconst udp-test--sender-fixture
  (expand-file-name "fixture_sender.py" udp-test--directory))

(defun udp-test--wait-for (predicate seconds)
  "Wait until PREDICATE returns non-nil, up to SECONDS.  Return its value.
Process output (and therefore pipe filters) while waiting."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.02))
    (funcall predicate)))

(defun udp-test--start-server (socket-path result-path)
  "Start the Python fixture server for SOCKET-PATH, writing result to RESULT-PATH."
  (make-process
   :name "udp-fixture"
   :command (list "python3" udp-test--fixture socket-path result-path)
   :connection-type 'pipe
   :noquery t
   :buffer (generate-new-buffer " *udp-fixture*")))

(defun udp-test--start-sender (socket-path &rest arguments)
  "Start the Python sender fixture for SOCKET-PATH with ARGUMENTS."
  (make-process
   :name "udp-sender"
   :command (append (list "python3" udp-test--sender-fixture socket-path)
                    arguments)
   :connection-type 'pipe
   :noquery t
   :buffer (generate-new-buffer " *udp-sender*")))

(defmacro udp-test--with-sender (socket-path arguments &rest body)
  "Run BODY with a sender fixture listening on SOCKET-PATH."
  (declare (indent 2))
  `(let ((server (apply #'udp-test--start-sender ,socket-path ,arguments)))
     (unwind-protect
         (progn
           (should (udp-test--wait-for
                    (lambda () (file-exists-p ,socket-path)) 5))
           ,@body)
       (when (process-live-p server)
         (delete-process server)))))

(defun udp-test--wait-closed (proc seconds)
  "Wait until PROC's facade status is closed, up to SECONDS."
  (udp-test--wait-for
   (lambda () (eq (fd-fairy-process-status proc) 'closed))
   seconds))

(defmacro udp-test--with-server (socket-path result-path &rest body)
  "Run BODY with the fixture server listening on SOCKET-PATH."
  (declare (indent 2))
  `(let ((server (udp-test--start-server ,socket-path ,result-path)))
     (unwind-protect
         (progn
           (should (udp-test--wait-for
                    (lambda () (file-exists-p ,socket-path)) 5))
           ,@body)
       (when (process-live-p server)
         (delete-process server)))))

(defun udp-test--write-binary (path contents)
  "Write CONTENTS to PATH without any coding conversion."
  (let ((coding-system-for-write 'binary))
    (with-temp-file path
      (set-buffer-multibyte nil)
      (insert contents))))

(defun udp-test--result (path)
  "Read the JSON fixture result at PATH."
  (json-read-file path))

(ert-deftest udp-send-data-and-fd ()
  "A large payload and an fd arrive intact and in order."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (result-path (expand-file-name "result.json" dir))
         (shm-path (expand-file-name "shm" dir))
         (payload (concat (make-string 1048576 ?x)
                          (unibyte-string 0 1 2 3))))
    (unwind-protect
        (progn
          (udp-test--write-binary shm-path "shared-memory-content")
          (udp-test--with-server socket-path result-path
            (let ((proc (fd-fairy-process-make
                         :name "test"
                         :service socket-path)))
              (unwind-protect
                  (let ((fd (fd-fairy-process-open-file shm-path)))
                    (unwind-protect
                        (progn
                          (fd-fairy-process-send proc payload (list fd))
                          (fd-fairy-process-send
                           proc (unibyte-string ?t ?a ?i ?l)))
                      (fd-fairy-process-close-fd fd)))
                (fd-fairy-process-close proc))
              (should (udp-test--wait-for
                       (lambda () (file-exists-p result-path)) 5))
              (let ((data (udp-test--result result-path)))
                (should (= (alist-get 'bytes data) (+ (length payload) 4)))
                (should (= (alist-get 'fd_count data) 1))
                (should (equal (aref (alist-get 'fd_contents data) 0)
                               "shared-memory-content"))))))
      (delete-directory dir t))))

(ert-deftest udp-send-after-close-errors ()
  "Sending after close signals a Lisp error, not a crash."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (result-path (expand-file-name "result.json" dir)))
    (unwind-protect
        (udp-test--with-server socket-path result-path
          (let ((proc (fd-fairy-process-make :service socket-path)))
            (fd-fairy-process-close proc)
            (should-not (fd-fairy-process-live-p proc))
            (should-error (fd-fairy-process-send proc "x") :type 'error)))
      (delete-directory dir t))))

(ert-deftest udp-fd-handle-lifecycle ()
  "fd handles report a number, close once, and reject use after close."
  (let* ((dir (make-temp-file "udp-test-" t))
         (path (expand-file-name "file" dir)))
    (unwind-protect
        (progn
          (udp-test--write-binary path "x")
          (let ((fd (fd-fairy-process-open-file path)))
            (should (integerp (fd-fairy-process-fd-number fd)))
            (fd-fairy-process-close-fd fd)
            (should-error (fd-fairy-process-fd-number fd) :type 'error)
            ;; Closing twice is explicitly allowed.
            (fd-fairy-process-close-fd fd)))
      (delete-directory dir t))))

(ert-deftest udp-constructor-validation ()
  "Bad keywords and unsupported options fail before connecting."
  (should-error (fd-fairy-process-make) :type 'error)
  (should-error (fd-fairy-process-make :service "/tmp/nope" :coding 'utf-8)
                :type 'error)
  (should-error (fd-fairy-process-make :service "/tmp/nope" :family 'inet)
                :type 'error)
  (should-error (fd-fairy-process-make :service "/tmp/nope" :bogus t)
                :type 'error))

(ert-deftest udp-many-fds ()
  "Repeated fd sending does not leak descriptors or lose fds."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (result-path (expand-file-name "result.json" dir))
         (path (expand-file-name "shm" dir))
         (iterations 1000))
    (unwind-protect
        (progn
          (udp-test--write-binary path "payload")
          (udp-test--with-server socket-path result-path
            (let ((proc (fd-fairy-process-make :service socket-path)))
              (unwind-protect
                  (let ((before (length (directory-files "/proc/self/fd"))))
                    (dotimes (_ iterations)
                      (let ((fd (fd-fairy-process-open-file path)))
                        (fd-fairy-process-send proc "m" (list fd))
                        (fd-fairy-process-close-fd fd)))
                    (garbage-collect)
                    (should (<= (length (directory-files "/proc/self/fd"))
                                (+ before 3))))
                (fd-fairy-process-close proc))
              (should (udp-test--wait-for
                       (lambda () (file-exists-p result-path)) 5))
              (let ((data (udp-test--result result-path)))
                (should (= (alist-get 'bytes data) iterations))
                (should (= (alist-get 'fd_count data) iterations))
                (should (= (length (alist-get 'fd_contents data)) iterations))))))
      (delete-directory dir t))))

;;; M2: asynchronous receive

(ert-deftest udp-async-large-bytes ()
  "Reader thread delivers a large payload in arbitrary chunks."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (size 1048576)
         (chunks nil))
    (unwind-protect
        (udp-test--with-sender socket-path (list "bytes" (number-to-string size))
          (let ((proc (fd-fairy-process-make
                       :service socket-path
                       :filter (lambda (_proc bytes _fds)
                                 (push bytes chunks)))))
            (unwind-protect
                (progn
                  (should (udp-test--wait-closed proc 10))
                  (let ((received (apply #'concat (reverse chunks))))
                    (should (= (length received) size))
                    (should (> (length chunks) 10))
                    (should (= (aref received 0) 0))
                    (should (= (aref received 1000) (% 1000 251)))
                    (should (= (aref received (1- size)) (% (1- size) 251)))))
              (fd-fairy-process-close proc))))
      (delete-directory dir t))))

(ert-deftest udp-async-receive-fd ()
  "A received fd is delivered to the filter alongside its bytes."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (data-path (expand-file-name "shm" dir))
         (got nil))
    (unwind-protect
        (progn
          (udp-test--write-binary data-path "fd-content")
          (udp-test--with-sender socket-path (list "fd" data-path)
            (let ((proc (fd-fairy-process-make
                         :service socket-path
                         :filter (lambda (_proc bytes fds)
                                   (setq got (list bytes fds))))))
              (unwind-protect
                  (progn
                    (should (udp-test--wait-closed proc 10))
                    (should (equal (car got) "fd-payload"))
                    (should (= (length (cadr got)) 1))
                    (let* ((fd (car (cadr got)))
                           (content
                            (with-temp-buffer
                              (set-buffer-multibyte nil)
                              (insert-file-contents-literally
                               (format "/proc/self/fd/%d"
                                       (fd-fairy-process-fd-number fd)))
                              (buffer-string))))
                      (should (equal content "fd-content"))
                      (fd-fairy-process-close-fd fd)))
                (fd-fairy-process-close proc))))
      (delete-directory dir t)))))

(ert-deftest udp-async-sentinel-remote-close ()
  "Remote EOF calls the sentinel exactly once with the remote-close event."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (events nil))
    (unwind-protect
        (udp-test--with-sender socket-path (list "text" "bye" "0.05")
          (let ((proc (fd-fairy-process-make
                       :service socket-path
                       :sentinel (lambda (_proc event) (push event events)))))
            (unwind-protect
                (progn
                  (should (udp-test--wait-closed proc 10))
                  (should (equal (nreverse events)
                                 '("open\n"
                                   "connection broken by remote peer\n")))
                  (should-not (fd-fairy-process-live-p proc)))
              (fd-fairy-process-close proc))))
      (delete-directory dir t))))

(ert-deftest udp-async-close-from-filter ()
  "Closing the process inside its own filter is safe and idempotent."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (events nil)
         (closed nil)
         (proc nil))
    (unwind-protect
        (udp-test--with-sender socket-path
          (list "chunks" "one" "0.2" "two" "0")
          (setq proc (fd-fairy-process-make
                      :service socket-path
                      :sentinel (lambda (_proc event) (push event events))
                      :filter (lambda (p _bytes _fds)
                                (unless closed
                                  (setq closed t)
                                  (fd-fairy-process-close p)))))
          (should (udp-test--wait-for (lambda () closed) 10))
          ;; Let the sender try its second write against the closed socket.
          (accept-process-output nil 0.3)
          (should (equal (nreverse events) '("open\n" "deleted\n")))
          (should-not (fd-fairy-process-live-p proc)))
      (when (fd-fairy-process-p proc)
        (fd-fairy-process-close proc))
      (delete-directory dir t))))

(ert-deftest udp-async-filter-error ()
  "A signaling filter does not wedge the pipe or lose later output."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (calls 0)
         (events nil))
    (unwind-protect
        (udp-test--with-sender socket-path
          (list "chunks" "first" "0.2" "second" "0")
          (let ((proc (fd-fairy-process-make
                       :service socket-path
                       :sentinel (lambda (_proc event) (push event events))
                       :filter (lambda (_proc _bytes _fds)
                                 (setq calls (1+ calls))
                                 (when (= calls 1)
                                   (error "deliberate filter error"))))))
            (unwind-protect
                (progn
                  (should (udp-test--wait-closed proc 10))
                  (should (>= calls 2))
                  (should (equal (nreverse events)
                                 '("open\n"
                                   "connection broken by remote peer\n"))))
              (fd-fairy-process-close proc))))
      (delete-directory dir t))))

(ert-deftest udp-async-accept-timeout ()
  "`fd-fairy-process-accept' honors its timeout while idle."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir)))
    (unwind-protect
        (udp-test--with-sender socket-path (list "idle" "3")
          (let ((proc (fd-fairy-process-make :service socket-path)))
            (unwind-protect
                (let ((start (float-time)))
                  (should-not (fd-fairy-process-accept proc 0.1))
                  (should (< (- (float-time) start) 1.0)))
              (fd-fairy-process-close proc))))
      (delete-directory dir t))))

(ert-deftest udp-async-two-processes ()
  "Two processes deliver output independently and interleaved."
  (let* ((dir (make-temp-file "udp-test-" t))
         (a-socket (expand-file-name "a" dir))
         (b-socket (expand-file-name "b" dir))
         (a-data nil)
         (b-data nil))
    (unwind-protect
        (let ((a-server (udp-test--start-sender
                         a-socket "interleave" "A" "20" "0.01"))
              (b-server (udp-test--start-sender
                         b-socket "interleave" "B" "20" "0.01")))
          (unwind-protect
              (progn
                (should (udp-test--wait-for
                         (lambda () (and (file-exists-p a-socket)
                                         (file-exists-p b-socket)))
                         5))
                (let ((a-proc (fd-fairy-process-make
                               :service a-socket
                               :filter (lambda (_p bytes _fds)
                                         (setq a-data (concat a-data bytes)))))
                      (b-proc (fd-fairy-process-make
                               :service b-socket
                               :filter (lambda (_p bytes _fds)
                                         (setq b-data (concat b-data bytes))))))
                  (unwind-protect
                      (progn
                        (should (udp-test--wait-closed a-proc 10))
                        (should (udp-test--wait-closed b-proc 10))
                        (should (equal a-data (make-string 20 ?A)))
                        (should (equal b-data (make-string 20 ?B))))
                    (fd-fairy-process-close a-proc)
                    (fd-fairy-process-close b-proc))))
            (when (process-live-p a-server) (delete-process a-server))
            (when (process-live-p b-server) (delete-process b-server))))
      (delete-directory dir t))))

(ert-deftest udp-async-buffer ()
  "With no filter, bytes are inserted into the process buffer."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir))
         (buffer (generate-new-buffer " *udp-output*")))
    (unwind-protect
        (progn
          (with-current-buffer buffer
            (set-buffer-multibyte nil))
          (udp-test--with-sender socket-path (list "text" "buffered" "0.05")
            (let ((proc (fd-fairy-process-make
                         :service socket-path
                         :buffer buffer)))
              (unwind-protect
                  (progn
                    (should (udp-test--wait-closed proc 10))
                    (should (equal (with-current-buffer buffer (buffer-string))
                                   "buffered")))
                (fd-fairy-process-close proc)))))
      (kill-buffer buffer)
      (delete-directory dir t))))

(ert-deftest udp-async-gc-closes-socket ()
  "Dropping a facade and GCing it closes the socket and the wakeup pipe."
  (let* ((dir (make-temp-file "udp-test-" t))
         (socket-path (expand-file-name "sock" dir)))
    (unwind-protect
        (udp-test--with-sender socket-path (list "idle" "3")
          (let ((before (length (directory-files "/proc/self/fd"))))
            (let ((proc (fd-fairy-process-make :service socket-path)))
              (fd-fairy-process-put proc 'gc-test t)
              (setq proc nil))
            (garbage-collect)
            (accept-process-output nil 0.1)
            (garbage-collect)
            (accept-process-output nil 0.1)
            (should (<= (length (directory-files "/proc/self/fd"))
                        (+ before 2)))))
      (delete-directory dir t))))


(ert-deftest udp-write-fd-pwrite ()
  "pwrite writes binary data at an offset without truncating the file."
  (let* ((file (make-temp-file "udp-write-" nil ".data"))
         (fd (fd-fairy-process-open-file file)))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'binary))
            (write-region (make-string 8 0) nil file nil 'silent))
          (should (= (fd-fairy-process-write-fd
                      fd (unibyte-string 1 2 3 4) 2)
                     4))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally file)
            (should (equal (substring (buffer-string) 0 2) (make-string 2 0)))
            (should (equal (substring (buffer-string) 2 6)
                           (unibyte-string 1 2 3 4)))))
      (fd-fairy-process-close-fd fd)
      (delete-file file))))


(ert-deftest udp-build-cache-invalidation ()
  "Source changes move the build cache; old unhashed caches are detected."
  (let* ((root (make-temp-file "fd-fairy-cache-" t))
         (source (expand-file-name "source" root))
         (src (expand-file-name "src" source))
         (cache (expand-file-name "cache" root))
         (manifest (expand-file-name "Cargo.toml" source))
         (rust-file (expand-file-name "lib.rs" src)))
    (unwind-protect
        (progn
          (make-directory src t)
          (with-temp-file manifest
            (insert "[package]\nname = \"probe\"\nversion = \"0.0.0\"\n"))
          (with-temp-file rust-file
            (insert "pub fn value() -> u32 { 1 }\n"))
          (let ((fd-fairy-build-directory cache))
            (let ((first-hash (fd-fairy--source-hash source)))
              (should (stringp first-hash))
              (should (equal (file-name-directory
                              (fd-fairy--build-directory source))
                             (file-name-as-directory cache)))
              (with-temp-file rust-file
                (insert "pub fn value() -> u32 { 2 }\n"))
              (should-not (equal (fd-fairy--source-hash source)
                                 first-hash))
              (make-directory (expand-file-name "release" cache) t)
              (with-temp-file (expand-file-name "release/libfd_fairy.so" cache)
                (insert "stale"))
              (should (fd-fairy--stale-build-p))
              (delete-directory (expand-file-name "release" cache) t)
              (make-directory
               (expand-file-name "0123456789abcdef/release" cache) t)
              (with-temp-file
                  (expand-file-name
                   "0123456789abcdef/release/libfd_fairy.so" cache)
                (insert "older hash"))
              (should (fd-fairy--stale-build-p)))))
      (delete-directory root t))))

(provide 'fd-fairy-test)

;;; fd-fairy-test.el ends here

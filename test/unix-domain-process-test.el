;;; unix-domain-process-test.el --- M1 tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with: maak test
;;
;; These tests exercise the synchronous M1 transport: connect, send bytes,
;; attach fds with SCM_RIGHTS, close, and fd-handle lifecycle.  Asynchronous
;; receive is M2 and is not tested here.

;;; Code:

(require 'ert)
(require 'json)
(require 'unix-domain-process)

(defconst udp-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst udp-test--fixture
  (expand-file-name "fixture_server.py" udp-test--directory))

(defun udp-test--wait-for (predicate seconds)
  "Wait until PREDICATE returns non-nil, up to SECONDS.  Return its value."
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (sleep-for 0.01))
    (funcall predicate)))

(defun udp-test--start-server (socket-path result-path)
  "Start the Python fixture server for SOCKET-PATH, writing result to RESULT-PATH."
  (make-process
   :name "udp-fixture"
   :command (list "python3" udp-test--fixture socket-path result-path)
   :connection-type 'pipe
   :noquery t
   :buffer (generate-new-buffer " *udp-fixture*")))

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
            (let ((proc (make-unix-domain-process
                         :name "test"
                         :service socket-path)))
              (unwind-protect
                  (let ((fd (unix-domain-process-open-file shm-path)))
                    (unwind-protect
                        (progn
                          (unix-domain-process-send proc payload (list fd))
                          (unix-domain-process-send
                           proc (unibyte-string ?t ?a ?i ?l)))
                      (unix-domain-process-close-fd fd)))
                (unix-domain-process-close proc))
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
          (let ((proc (make-unix-domain-process :service socket-path)))
            (unix-domain-process-close proc)
            (should-not (unix-domain-process-live-p proc))
            (should-error (unix-domain-process-send proc "x") :type 'error)))
      (delete-directory dir t))))

(ert-deftest udp-fd-handle-lifecycle ()
  "fd handles report a number, close once, and reject use after close."
  (let* ((dir (make-temp-file "udp-test-" t))
         (path (expand-file-name "file" dir)))
    (unwind-protect
        (progn
          (udp-test--write-binary path "x")
          (let ((fd (unix-domain-process-open-file path)))
            (should (integerp (unix-domain-process-fd-number fd)))
            (unix-domain-process-close-fd fd)
            (should-error (unix-domain-process-fd-number fd) :type 'error)
            ;; Closing twice is explicitly allowed.
            (unix-domain-process-close-fd fd)))
      (delete-directory dir t))))

(ert-deftest udp-constructor-validation ()
  "Bad keywords and unsupported options fail before connecting."
  (should-error (make-unix-domain-process) :type 'error)
  (should-error (make-unix-domain-process :service "/tmp/nope" :coding 'utf-8)
                :type 'error)
  (should-error (make-unix-domain-process :service "/tmp/nope" :family 'inet)
                :type 'error)
  (should-error (make-unix-domain-process :service "/tmp/nope" :bogus t)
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
            (let ((proc (make-unix-domain-process :service socket-path)))
              (unwind-protect
                  (let ((before (length (directory-files "/proc/self/fd"))))
                    (dotimes (_ iterations)
                      (let ((fd (unix-domain-process-open-file path)))
                        (unix-domain-process-send proc "m" (list fd))
                        (unix-domain-process-close-fd fd)))
                    (garbage-collect)
                    (should (<= (length (directory-files "/proc/self/fd"))
                                (+ before 3))))
                (unix-domain-process-close proc))
              (should (udp-test--wait-for
                       (lambda () (file-exists-p result-path)) 5))
              (let ((data (udp-test--result result-path)))
                (should (= (alist-get 'bytes data) iterations))
                (should (= (alist-get 'fd_count data) iterations))
                (should (= (length (alist-get 'fd_contents data)) iterations))))))
      (delete-directory dir t))))

(provide 'unix-domain-process-test)

;;; unix-domain-process-test.el ends here

(define-module (maak)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (maak maak)
  #:export (default all build test test-module test-ewc demo load clean))

;;; process-send-message build tasks

(define emacs (or (getenv "EMACS") "emacs"))
(define cargo (or (getenv "CARGO") "cargo"))
(define crate "process_send_message")
(define test-file "test/unix-domain-process-test.el")

(define (module-path)
  "Absolute path to the development build of the dynamic module."
  (string-append (getcwd) "/target/debug/lib" crate ".so"))

(define (build)
  "Build the dynamic module with cargo."
  ($ (list (string-append cargo " build"))))

(define (test-module)
  "Build the module and run the module's ERT suite."
  (build)
  ($ (list (format #f "UDP_MODULE=~a ~a -Q --batch -L . -l ~a -f ert-run-tests-batch-and-exit"
                   (module-path) emacs test-file))))

(define (test-ewc)
  "Build the module and run the vendored ewc FD-passing tests."
  (build)
  ($ (list (format #f "UDP_MODULE=~a ~a -Q --batch -L . -L examples/ewx -l examples/ewx/ewc-fd-test.el -f ert-run-tests-batch-and-exit"
                   (module-path) emacs))))

(define (test)
  "Build the module and run both ERT suites."
  (build)
  (test-module)
  (test-ewc))

(define (demo)
  "Build the module and run the live ewx shm demo."
  (build)
  ($ (list (format #f "UDP_MODULE=~a ~a -Q --batch -L . -L examples/ewx -l examples/ewx/ewc-shm-demo.el"
                   (module-path) emacs))))

(define (load)
  "Build the module and start an Emacs with the facade loaded."
  (build)
  ($ (list (format #f "UDP_MODULE=~a ~a -Q -L . -l unix-domain-process.el"
                   (module-path) emacs))))

(define (clean)
  "Remove cargo build artifacts."
  ($ (list (string-append cargo " clean"))))

(define (all)
  "Default build target (same as `build')."
  (build))

(define (default)
  "Task run when no task is named (same as `build')."
  (build))

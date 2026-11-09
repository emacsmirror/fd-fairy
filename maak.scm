(define-module (maak)
  #:declarative? #t
  #:use-module (ice-9 format)
  #:use-module (maak maak)
  #:export (default all build test test-module test-ewc test-melpa demo load
             guix clean checkdoc package-lint))

;;; fd-fairy build tasks

(define emacs (or (getenv "EMACS") "emacs"))
(define cargo (or (getenv "CARGO") "cargo"))
(define crate "fd_fairy")
(define test-file "test/fd-fairy-test.el")

(define (module-path)
  "Absolute path to the development build of the dynamic module."
  (string-append (getcwd) "/target/debug/lib" crate ".so"))

(define (build)
  "Build the dynamic module with cargo."
  ($ (list (string-append cargo " build"))))

(define (test-module)
  "Build the module and run the module's ERT suite."
  (unless (getenv "FD_FAIRY_MODULE")
    (build))
  ($ (list (format #f "FD_FAIRY_MODULE=~a ~a -Q --batch -L . -l ~a -f ert-run-tests-batch-and-exit"
                   (or (getenv "FD_FAIRY_MODULE") (module-path)) emacs test-file))))

(define (test-ewc)
  "Build the module and run the vendored ewc FD-passing tests."
  (unless (getenv "FD_FAIRY_MODULE")
    (build))
  ($ (list (format #f "FD_FAIRY_MODULE=~a ~a -Q --batch -L . -L examples/ewx -l examples/ewx/ewc-fd-test.el -f ert-run-tests-batch-and-exit"
                   (or (getenv "FD_FAIRY_MODULE") (module-path)) emacs))))

(define (test)
  "Build the module and run both ERT suites."
  (unless (getenv "FD_FAIRY_MODULE")
    (build))
  (test-module)
  (test-ewc))

(define (test-melpa)
  "Build and install the package through a temporary MELPA recipe in a Guix container."
  ($ (list (format #f "MELPA_DIR=~a bash scripts/melpa-test.sh"
                   (or (getenv "MELPA_DIR") "../melpa")))))

(define (demo)
  "Build the module and run the live ewx shm demo."
  (build)
  ($ (list (format #f "FD_FAIRY_MODULE=~a ~a -Q --batch -L . -L examples/ewx -l examples/ewx/ewc-shm-demo.el"
                   (module-path) emacs))))

(define (load)
  "Build the module and start an Emacs with the facade loaded."
  (build)
  ($ (list (format #f "FD_FAIRY_MODULE=~a ~a -Q -L . -l fd-fairy.el"
                   (module-path) emacs))))

(define (checkdoc)
  "Run checkdoc over the package Elisp."
  ($ (list (format #f "~a -Q --batch -L . -l scripts/checkdoc.el fd-fairy.el"
                   emacs))))

(define (package-lint)
  "Run package-lint over the package."
  ($ (list (format #f "~a -Q --batch -L . -l scripts/package-lint.el fd-fairy.el"
                   emacs))))

(define (guix)
  "Build the guix package (this builds pinned channels and pulls from upstream)."
  ($ (list (format #f "~a time-machine -C channels.scm -- build -f guix.scm"
                   (or (getenv "GUIX") "guix")))))

(define (clean)
  "Remove cargo build artifacts."
  ($ (list (string-append cargo " clean"))))

(define (all)
  "Default build target (same as `build')."
  (build))

(define (default)
  "Task run when no task is named (same as `build')."
  (build))

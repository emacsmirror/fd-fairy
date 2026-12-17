(define-module (fd-fairy)
  #:export (lookup-cargo-inputs))

(use-modules
 (gnu packages emacs)
 (gnu packages freedesktop)
 (gnu packages pkg-config)
 (gnu packages python)
 ((guix licenses) #:prefix license:)
 (guix build-system cargo)
 (guix build-system emacs)
 (guix gexp)
 (guix git-download)
 (guix packages)
 (llama packages build-tools))

(define commit "e09ff60b0df8cc929e04857208b8f02a547bb32c")
(define sha256 "1gmgr1x9s1m5pgi030dfxcr23yj7vgpzwpqxj8asmidfrsl2b152")

(define fd-fairy
  (package
    (name "fd-fairy")
    (version "0.1.0")
    (source (origin
              (method git-fetch)
              (uri (git-reference
                     (url "https://git.gay/agnes-li/fd-fairy.git")
                     (commit commit)))
              (sha256
               (base32 sha256))))
    (build-system cargo-build-system)
    (arguments
     (list #:install-source? #f
           #:phases
           #~(modify-phases %standard-phases
               (add-after 'install 'install-lib
                 (lambda _
                   (install-file "target/release/libfd_fairy.so"
                                 (string-append #$output "/lib")))))))
    (native-inputs (list emacs))
    (inputs (cargo-inputs 'fd-fairy #:module '(fd-fairy)))
    (home-page "https://git.gay/agnes-li/fd-fairy")
    (synopsis "An Emacs dynamic module for SCM_RIGHTS fd passing over AF_UNIX/SOCK_STREAM")
    (description "It provides a process-like Elisp object modeled on
@code{make-network-process}, plus the one capability Emacs's built-in
process machinery lacks: sending and receiving file descriptors as
ancillary data.

The module was built for a Wayland client, where @code{wl_shm.create_pool}
and related protocols require passing shared-memory file descriptors
over the Wayland socket, but the transport is protocol-agnostic.")
    (license license:gpl3+)))

(define-public emacs-fd-fairy
  (package
    (name "emacs-fd-fairy")
    (version "0.1.0")
    (source (origin
              (method git-fetch)
              (uri (git-reference
                    (url "https://git.gay/agnes-li/fd-fairy.git")
                    (commit commit)))
              (sha256
               (base32 sha256))))
    (build-system emacs-build-system)
    (arguments
     (list
      #:emacs emacs
      #:phases
      #~(modify-phases %standard-phases
          (replace 'check
            (lambda* (#:key inputs #:allow-other-keys)
              (setenv "FD_FAIRY_MODULE" (string-append (assoc-ref inputs "fd-fairy")
                                                       "/lib/libfd_fairy.so"))
              (invoke "maak" "test")))
          (add-after 'install 'install-emacs-module
            (lambda* (#:key inputs #:allow-other-keys)
              (with-directory-excursion #$output
                (install-file
                 (string-append (assoc-ref inputs "fd-fairy") "/lib/libfd_fairy.so")
                 (string-append "share/emacs/site-lisp/fd-fairy-" #$version))))))))
    (native-inputs (list emacs maak pkg-config python))
    (inputs (list fd-fairy wayland wayland-protocols wlr-protocols))
    (home-page "https://git.gay/agnes-li/fd-fairy")
    (synopsis "An Emacs dynamic module for SCM_RIGHTS fd passing over AF_UNIX/SOCK_STREAM")
    (description "It provides a process-like Elisp object modeled on
@code{make-network-process}, plus the one capability Emacs's built-in
process machinery lacks: sending and receiving file descriptors as
ancillary data.

The module was built for a Wayland client, where @code{wl_shm.create_pool}
and related protocols require passing shared-memory file descriptors
over the Wayland socket, but the transport is protocol-agnostic.")
    (license license:gpl3+)))

;;;
;;; This file is managed by ‘guix import’.  Do NOT add definitions manually.
;;;

;;;
;;; Rust libraries fetched from crates.io and non-workspace development
;;; snapshots.
;;;

(define qqqq-separator 'begin-of-crates)

(define rust-anyhow-1.0.104
  (crate-source "anyhow" "1.0.104"
                "0w34jjcm02p5g9kvsjr1dvpw0zs2fi7igi6nr414fkm5gz85w2ik"))

(define rust-bitflags-2.13.2
  (crate-source "bitflags" "2.13.2"
                "01hbgjwvid66850fzi76mvn5f2bqycx6sf165ng1kfjqq9bl1v9x"))

(define rust-ctor-0.6.3
  (crate-source "ctor" "0.6.3"
                "03jrw316acxl3vld3wvl5m8jkj0mwwbssx7i06sb5blg4ww02kj2"))

(define rust-ctor-proc-macro-0.0.7
  (crate-source "ctor-proc-macro" "0.0.7"
                "1havwah6iryn0ang09y12xxr45jsp7ff27zflz4mhgk017ghlmjj"))

(define rust-darling-0.21.3
  (crate-source "darling" "0.21.3"
                "1h281ah78pz05450r71h3gwm2n24hy8yngbz58g426l4j1q37pww"))

(define rust-darling-core-0.21.3
  (crate-source "darling_core" "0.21.3"
                "193ya45qgac0a4siwghk0bl8im8h89p3cald7kw8ag3yrmg1jiqj"))

(define rust-darling-macro-0.21.3
  (crate-source "darling_macro" "0.21.3"
                "10ac85n4lnx3rmf5rw8lijl2c0sbl6ghcpgfmzh0s26ihbghi0yk"))

(define rust-dtor-0.1.1
  (crate-source "dtor" "0.1.1"
                "00fkcw8zn0g10m4k8b0qgmn304g47xqwn1ihhzyjra48n3p04ka0"))

(define rust-dtor-proc-macro-0.0.6
  (crate-source "dtor-proc-macro" "0.0.6"
                "19fg0mivy9qyvbwmqj3ysj0qm5cay0gyp5fyw1imq89cj95cyy7n"))

(define rust-emacs-0.23.0
  (crate-source "emacs" "0.23.0"
                "15dcp58hkpi9kyq5r8qiz7kqpp3qpkl5455jgf0w65gi0rjk4nak"))

(define rust-emacs-macros-0.22.0
  (crate-source "emacs-macros" "0.22.0"
                "1nvsdakxnlbnharmygcg0hw38c3n5g7k2ask1rgyvda6mylsk0wp"))

(define rust-emacs-module-0.23.0
  (crate-source "emacs_module" "0.23.0"
                "07kwgvkykm6y7hysbrrff0s5jxsyc19d919k1fnbsgr7jy71rfx2"))

(define rust-errno-0.3.15
  (crate-source "errno" "0.3.15"
                "0xj7g0gdrgylxchyzxpfvvb5322j87zbhgal3pjr1fyfyiw6wpg3"))

(define rust-fnv-1.0.7
  (crate-source "fnv" "1.0.7"
                "1hc2mcqha06aibcaza94vbi81j6pr9a1bbxrxjfhc91zin8yr7iz"))

(define rust-ident-case-1.0.1
  (crate-source "ident_case" "1.0.1"
                "0fac21q6pwns8gh1hz3nbq15j8fi441ncl6w4vlnd1cmc55kiq5r"))

(define rust-libc-0.2.189
  (crate-source "libc" "0.2.189"
                "1whjfs375vlng2q6yrbzs73cvp5lm3w1n2gfqajb2vgf7zg3xbry"))

(define rust-linux-raw-sys-0.12.1
  (crate-source "linux-raw-sys" "0.12.1"
                "0lwasljrqxjjfk9l2j8lyib1babh2qjlnhylqzl01nihw14nk9ij"))

(define rust-proc-macro2-1.0.107
  (crate-source "proc-macro2" "1.0.107"
                "1nb6ly8kp65f724kj73ippc7lvydss24sm2vagk6qpklpg4pwplq"))

(define rust-quote-1.0.47
  (crate-source "quote" "1.0.47"
                "00ch0yyzvv6s671ik0kcsbw8nigdaj2g3fr61kcahwx48aqlvgqz"))

(define rust-rustix-1.1.6
  (crate-source "rustix" "1.1.6"
                "1ajqv2zxmfms30hhvp5bdzpixn5xqnz7s871vpa56h99wm16grz5"))

(define rust-strsim-0.11.1
  (crate-source "strsim" "0.11.1"
                "0kzvqlw8hxqb7y598w1s0hxlnmi84sg5vsipp3yg5na5d1rvba3x"))

(define rust-syn-2.0.119
  (crate-source "syn" "2.0.119"
                "15vjy620l91a3q4n4f4gzhnflmdr6pnm38v2m6cpk86i8av32a47"))

(define rust-syn-3.0.9
  (crate-source "syn" "3.0.9"
                "0fw28lhl90kls24q2h2sp39yjb0lsvz5cwh9fd3f3w3v9kp8v36p"))

(define rust-thiserror-2.0.21
  (crate-source "thiserror" "2.0.21"
                "17hq1lh5dyr3bkc7zzjrbrp4qgkvhc48kgq1n5fdxkindaw2rr89"))

(define rust-thiserror-impl-2.0.21
  (crate-source "thiserror-impl" "2.0.21"
                "0945n8agp7kg6n6b35yyjb4g5xv2q22vrw15h6jj1nw76a99flgy"))

(define rust-unicode-ident-1.0.24
  (crate-source "unicode-ident" "1.0.24"
                "0xfs8y1g7syl2iykji8zk5hgfi5jw819f5zsrbaxmlzwsly33r76"))

(define rust-windows-link-0.2.1
  (crate-source "windows-link" "0.2.1"
                "1rag186yfr3xx7piv5rg8b6im2dwcf8zldiflvb22xbzwli5507h"))

(define rust-windows-sys-0.61.2
  (crate-source "windows-sys" "0.61.2"
                "1z7k3y9b6b5h52kid57lvmvm05362zv1v8w0gc7xyv5xphlp44xf"))

(define ssss-separator 'end-of-crates)


;;;
;;; Cargo inputs.
;;;

(define-cargo-inputs
 lookup-cargo-inputs
 (fd-fairy =>
           (list rust-anyhow-1.0.104
                 rust-bitflags-2.13.2
                 rust-ctor-0.6.3
                 rust-ctor-proc-macro-0.0.7
                 rust-darling-0.21.3
                 rust-darling-core-0.21.3
                 rust-darling-macro-0.21.3
                 rust-dtor-0.1.1
                 rust-dtor-proc-macro-0.0.6
                 rust-emacs-0.23.0
                 rust-emacs-macros-0.22.0
                 rust-emacs-module-0.23.0
                 rust-errno-0.3.15
                 rust-fnv-1.0.7
                 rust-ident-case-1.0.1
                 rust-libc-0.2.189
                 rust-linux-raw-sys-0.12.1
                 rust-proc-macro2-1.0.107
                 rust-quote-1.0.47
                 rust-rustix-1.1.6
                 rust-strsim-0.11.1
                 rust-syn-2.0.119
                 rust-syn-3.0.9
                 rust-thiserror-2.0.21
                 rust-thiserror-impl-2.0.21
                 rust-unicode-ident-1.0.24
                 rust-windows-link-0.2.1
                 rust-windows-sys-0.61.2)))

emacs-fd-fairy

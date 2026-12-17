;;; melpa-test.el --- container test for the fd-fairy MELPA recipe -*- lexical-binding: t; -*-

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

;; Executed inside the Guix container created by scripts/melpa-test.sh.
;; It builds the temporary MELPA recipe, installs the resulting tarball,
;; native-compiles the installed Elisp, and builds/loads the Rust module.

;;; Code:

(require 'package)

(defvar fd-fairy-melpa-test--tmp (getenv "FD_FAIRY_TEST_TMP"))
(defvar fd-fairy-melpa-test--melpa (getenv "FD_FAIRY_TEST_MELPA"))
(defvar fd-fairy-melpa-test--repo (getenv "FD_FAIRY_TEST_REPO"))

(unless (and fd-fairy-melpa-test--tmp
             fd-fairy-melpa-test--melpa
             fd-fairy-melpa-test--repo)
  (error "FD_FAIRY_TEST_* environment variables are required"))

(setq package-build-directory fd-fairy-melpa-test--tmp
      package-build-recipes-dir (expand-file-name "recipes" fd-fairy-melpa-test--tmp)
      package-build-working-dir (expand-file-name "working" fd-fairy-melpa-test--tmp)
      package-build-archive-dir (expand-file-name "packages" fd-fairy-melpa-test--tmp)
      package-build-releases nil
      package-build-verbose nil)

(make-directory package-build-recipes-dir t)
(make-directory package-build-working-dir t)
(make-directory package-build-archive-dir t)

(load (expand-file-name "package-build.el" (concat fd-fairy-melpa-test--melpa
                                                   "/package-build"))
      nil t)

(package-build-archive "fd-fairy")

(let* ((archives (directory-files package-build-archive-dir t
                                  "\\`fd-fairy-.*\\.tar\\'"))
       (tarball (car (last archives)))
       (package-user-dir (expand-file-name "elpa" fd-fairy-melpa-test--tmp))
       (source-directory nil))
  (unless tarball
    (error "MELPA recipe produced no fd-fairy tarball"))
  (make-directory package-user-dir t)
  (setq package-user-dir package-user-dir)
  (package-initialize)
  (package-install-file tarball)
  (require 'fd-fairy)
  (setq source-directory
        (file-name-directory (or (locate-library "fd-fairy")
                                 (error "Installed fd-fairy was not found"))))
  (unless (native-comp-available-p)
    (error "This container's Emacs has no native compilation support"))
  (native-compile (expand-file-name "fd-fairy.el" source-directory))
  (setq fd-fairy-build-directory
        (expand-file-name "fd-fairy-module" fd-fairy-melpa-test--tmp))
  (let ((built (fd-fairy-build-module)))
    (unless (member built (fd-fairy--built-module-paths))
      (error "Built module is not in the persistent loader candidates: %S"
             built))
    ;; Simulate a fresh Emacs session: do not rely on this process's
    ;; module-file variable.  The persistent build-directory candidate must
    ;; be sufficient.
    (setq fd-fairy-module-file nil)
    (fd-fairy-process--ensure-module))
  (unless (fboundp 'fd-fairy-up-connect)
    (error "The locally built fd-fairy module did not load"))
  (princ "MELPA TEST OK: package install, native compile, and module build verified\n"))

;;; melpa-test.el ends here

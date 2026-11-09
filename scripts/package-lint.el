;;; package-lint.el --- batch package-lint for fd-fairy -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Jo

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Batch package-lint runner for the `maak package-lint' task.  Files to
;; check are passed on the command line; package metadata comes from
;; fd-fairy.el.

;;; Code:

(unless (require 'package-lint nil t)
  (error "package-lint is not installed; install it before running this task"))

(setq package-lint-main-file
      (expand-file-name "fd-fairy.el" default-directory))

(package-lint-batch-and-exit)

;;; package-lint.el ends here

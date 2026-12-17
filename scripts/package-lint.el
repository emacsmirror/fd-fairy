;;; package-lint.el --- batch package-lint for fd-fairy -*- lexical-binding: t; -*-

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

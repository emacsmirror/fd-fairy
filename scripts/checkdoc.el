;;; checkdoc.el --- batch checkdoc for fd-fairy -*- lexical-binding: t; -*-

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

;; Batch checkdoc runner for the `maak checkdoc' task.  Elisp files to check
;; are passed on the command line.

;;; Code:

(require 'checkdoc)

(let ((failed nil))
  (dolist (file command-line-args-left)
    (with-current-buffer (find-file-noselect file)
      (let ((checkdoc-pending-errors nil)
            (checkdoc-autofix-flag nil)
            (checkdoc-diagnostic-buffer
             (format " *fd-fairy-checkdoc-%s*" (file-name-nondirectory file))))
        (unwind-protect
            (condition-case err
                (progn
                  (checkdoc-current-buffer t)
                  (when checkdoc-pending-errors
                    (setq failed t)
                    (with-current-buffer (get-buffer-create
                                          checkdoc-diagnostic-buffer)
                      (princ (buffer-string)))))
              (error
               (setq failed t)
               (princ (format "%s: %s\n" file err))))
          (when (get-buffer checkdoc-diagnostic-buffer)
            (kill-buffer checkdoc-diagnostic-buffer))))))
  (kill-emacs (if failed 1 0)))

;;; checkdoc.el ends here

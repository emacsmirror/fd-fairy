;;; ewc-shm-demo.el --- M3 shm surface demo -*- lexical-binding: t; -*-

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

;; Minimal proof of concept: create a wl_shm pool whose fd is passed with
;; SCM_RIGHTS, make a wl_buffer, attach it to an xdg_toplevel, and let the
;; compositor display it.
;;
;; Run from this repository:
;;
;;   FD_FAIRY_MODULE=$PWD/target/debug/libfd_fairy.so \
;;     emacs -Q --batch -L . -L examples/ewx -l examples/ewx/ewc-shm-demo.el
;;
;; It uses WAYLAND_DISPLAY / XDG_RUNTIME_DIR from the environment.  The
;; square is green on a red background; EWC_DEMO_SECONDS controls how long
;; it stays on screen (default 5 seconds).

;;; Code:

(require 'ewc)

(defvar ewc-demo-width 320)
(defvar ewc-demo-height 200)
(defvar ewc-demo-seconds
  (string-to-number (or (getenv "EWC_DEMO_SECONDS") "5")))

(defun ewc-demo--pkgdatadir (package)
  (string-trim
   (shell-command-to-string
    (format "pkg-config --variable=pkgdatadir %s" package))))

(defun ewc-demo--protocols ()
  (list (eval (ewc-read-protocol
               (expand-file-name "wayland.xml"
                                 (ewc-demo--pkgdatadir "wayland-client")))
              t)
        (eval (ewc-read-protocol
               (expand-file-name "stable/xdg-shell/xdg-shell.xml"
                                 (ewc-demo--pkgdatadir "wayland-protocols")))
              t)))

(defun ewc-demo--pixels (width height)
  "Return unibyte ARGB8888 pixels: red background, green square."
  (let ((data (make-string (* width height 4) 0)))
    (dotimes (y height)
      (dotimes (x width)
        (let* ((index (+ (* y width) x))
               (offset (* index 4))
               (inside (and (>= x 40) (< x (- width 40))
                            (>= y 40) (< y (- height 40)))))
          ;; Little-endian ARGB8888: B, G, R, A.
          (aset data offset 0)
          (aset data (1+ offset) (if inside 255 0))
          (aset data (+ offset 2) (if inside 0 255))
          (aset data (+ offset 3) 255))))
    data))

(defun ewc-demo--write-pixels (path width height)
  (let ((coding-system-for-write 'binary))
    (with-temp-file path
      (set-buffer-multibyte nil)
      (insert (ewc-demo--pixels width height)))))

(defun ewc-demo--wait-for (predicate seconds)
  (let ((deadline (+ (float-time) seconds)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (ewc-accept 0.1))
    (funcall predicate)))

(defun ewc-demo--add (objects protocol interface)
  (ewc-object-add :objects objects :protocol protocol :interface interface))

(defun ewc-demo-run ()
  "Create and show a red/green wl_shm surface via xdg-shell."
  (let* ((objects (ewc-connect (ewc-demo--protocols)))
         ;; wl_shm emits a burst of format events on bind; ignore them.
         (registry (progn
                     (setf (ewc-listener-global objects 'wayland 'wl-shm 'format)
                           (lambda (_object _arguments) nil))
                     (ewc-get-registry objects
                                       'wl-shm 'wl-compositor 'xdg-wm-base)))
         (shm-path (make-temp-file "ewc-shm-" nil ".data")))
    (unwind-protect
        (progn
          (unless (ewc-demo--wait-for
                   (lambda ()
                     (and (ewc-get-interface 'wayland 'wl-shm)
                          (ewc-get-interface 'wayland 'wl-compositor)
                          (ewc-get-interface 'xdg-shell 'xdg-wm-base)))
                   5)
            (error "Compositor did not advertise wl_shm, wl_compositor, and xdg_wm_base"))
          (princ (format "globals: %s\n"
                         (mapcar (lambda (entry)
                                   (alist-get 'interface (cdr entry)))
                                 (ewc-object-data registry))))
          (let* ((shm (ewc-get-interface 'wayland 'wl-shm))
                 (compositor (ewc-get-interface 'wayland 'wl-compositor))
                 (xdg-wm-base (ewc-get-interface 'xdg-shell 'xdg-wm-base))
                 (width ewc-demo-width)
                 (height ewc-demo-height)
                 (stride (* width 4))
                 (size (* stride height))
                 (pool (ewc-demo--add objects 'wayland 'wl-shm-pool))
                 (buffer (ewc-demo--add objects 'wayland 'wl-buffer))
                 (surface (ewc-demo--add objects 'wayland 'wl-surface))
                 (xdg-surface (ewc-demo--add objects 'xdg-shell 'xdg-surface))
                 (xdg-toplevel (ewc-demo--add objects 'xdg-shell 'xdg-toplevel))
                 (configure-serial nil))
            ;; Ignore advisory events that this proof of concept does not use.
            (setf (ewc-listener shm 'format) (lambda (_object _args) nil))
            (setf (ewc-listener xdg-toplevel 'configure)
                  (lambda (_object _args) nil))
            (setf (ewc-listener xdg-toplevel 'close)
                  (lambda (_object _args) nil))
            (setf (ewc-listener xdg-wm-base 'ping)
                  (lambda (_object args)
                    (ewc-request xdg-wm-base 'pong
                                 (list (cons 'serial
                                             (alist-get 'serial args))))))
            (setf (ewc-listener xdg-surface 'configure)
                  (lambda (_object args)
                    (setq configure-serial (alist-get 'serial args))))

            (ewc-demo--write-pixels shm-path width height)
            (let ((fd (fd-fairy-process-open-file shm-path)))
              (unwind-protect
                  (ewc-request shm 'create-pool
                               (list (cons 'id (ewc-object-id pool))
                                     (cons 'fd fd)
                                     (cons 'size size)))
                (fd-fairy-process-close-fd fd)))
            (princ (format "create-pool: pool=%s size=%s\n"
                           (ewc-object-id pool) size))

            (ewc-request pool 'create-buffer
                         (list (cons 'id (ewc-object-id buffer))
                               (cons 'offset 0)
                               (cons 'width width)
                               (cons 'height height)
                               (cons 'stride stride)
                               (cons 'format 0)))
            (ewc-request compositor 'create-surface
                         (list (cons 'id (ewc-object-id surface))))
            (ewc-request xdg-wm-base 'get-xdg-surface
                         (list (cons 'id (ewc-object-id xdg-surface))
                               (cons 'surface (ewc-object-id surface))))
            (ewc-request xdg-surface 'get-toplevel
                         (list (cons 'id (ewc-object-id xdg-toplevel))))
            (let ((title "ewc: fd-passing shm demo"))
              (ewc-request xdg-toplevel 'set-title
                           (list (cons 'title-len (1+ (length title)))
                                 (cons 'title title))))
            (ewc-request xdg-toplevel 'set-app-id
                         (list (cons 'app-id-len (1+ (length "ewc-demo")))
                               (cons 'app-id "ewc-demo")))

            ;; Initial commit: the compositor answers with configure.
            (ewc-request surface 'commit nil)
            (unless (ewc-demo--wait-for (lambda () configure-serial) 5)
              (error "No xdg_surface.configure received"))
            (princ (format "configured: serial=%s\n" configure-serial))

            (ewc-request xdg-surface 'ack-configure
                         (list (cons 'serial configure-serial)))
            (ewc-request surface 'attach
                         (list (cons 'buffer (ewc-object-id buffer))
                               (cons 'x 0)
                               (cons 'y 0)))
            (ewc-request surface 'damage
                         (list (cons 'x 0) (cons 'y 0)
                               (cons 'width width) (cons 'height height)))
            (ewc-request surface 'commit nil)
            (princ (format "committed: buffer=%s surface=%s\n"
                           (ewc-object-id buffer)
                           (ewc-object-id surface)))
            (sit-for ewc-demo-seconds)))
      (ewc-disconnect)
      (ignore-errors (delete-file shm-path)))))

(ewc-demo-run)

(provide 'ewc-shm-demo)
;;; ewc-shm-demo.el ends here

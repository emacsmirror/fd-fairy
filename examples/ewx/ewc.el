;;; ewc.el --- A wayland client in elisp :)   -*- lexical-binding: t; -*-

;; Copyright (C) 2023  Michael Bauer

;; Author: Michael Bauer <michael-bauer@posteo.de>
;; Keywords: unix
;; Version: 0.1
;; Homepage: https://perma-curious/repo-ewx
;; Package-Requires: ((emacs "28.2"))

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; This is a wayland client implementation in elisp.
;;
;; VENDORED FOR M3: this file is a copy of ewx/ewc.el with the minimum
;; changes needed to use `unix-domain-process' (fd passing) and to buffer
;; partial Wayland messages.  It is a proof of concept, not the future
;; user-facing Wayland client.

;; If you want to learn more about the wayland protocols, server and
;; clients have a look at this book: https://wayland-book.com/

;; In short: Wayland is a set of protocols that are implemented by a
;; server (the wayland compositor) and clients that interact with
;; the server through the protocols.

;; A wayland protocol is written as xml and defines a set of
;; interfaces.
;; The interface can contain events and requests and acts as a
;; blueprint. It becomes alive as an object in the client (or server).

;; server -event-> client
;; client -request-> server

;; ewc-read tranlates the xml protocol into elisp:
;; (ewc-read "protocol-1.xml"            -> (...
;;           ("protocol-2.xml"               (protocol-2
;;            interface-1 interface-3))       (interface-1
;;                                             version                  
;;                                             ((event unpack-proc . listener) ...)
;;                                             ((request length-proc . pack-proc) ...))))

;; objects are implemented as ewc-object struct with:
;;   protocol and interface name
;;   numeric id and data slot
;;   they also link to their events, requests and the global objects

;; (ewc-object-data object) -> data
;; (setf (ewc-object-data object) data)

;; The global objects, the state of the wayland client, are kept in
;; an ewc-objects struct together with the protocols.

;; New objects are added wiht ewc-object-add.

;; A listener is an event callback:
;; (setf (ewc-listener object event) listener)

;; If an event is received the listener gets called:
;; (listener object . arguments)
;; The arguments depend on the event and are received with the event.

;; A request is issued with:
;; (ewc-request object request . arguments)

;; The initial client setup:
;; (ewc-connect) -> global-objects
;; (ewc-get-registry global-objects) -> registry-object

;;; Code:
(require 'cl-lib)
(require 'cl-macs)
(require 'seq)
(require 'map)
(require 'pcase)
(require 'subr-x)

(require 'bindat)
(require 'dom)
(require 'unix-domain-process)

;;; Read wayland xml protocols
;; enums are not implemented

;; wayland-scanner implemented as a macro. This makes compiling of the
;; wayland protocols possible, which is mainly relevant for the
;; contained bindat pack and unpack functions.
;; This needs the bindat shipped since emacs 28.2

;; Use it this way:
;; (defvar wayland-protocols
;;   (ewc-read "protocol1.xml"
;;             ("protocol2.xml" interface1 interface3)))

;; We use bindat internals
;; -> bindats state vars need to be defined
(defvar bindat-raw "")
(defvar bindat-idx 0)

(defvar ewc-debug nil
  "When non-nil, log Wayland objects, requests, and events.")

(defmacro ewc-read (&rest protocols)
  "Read wayland PROTOCOLS from  xml files into elisp.
Each PROTOCOL is either a path to a wayland xml protocol
or a list (path interface ...) restricting the interfaces
read to those specified.

Path should be a string and interface a symbol.

This is the elisp version of wayland-scanner."
  ;; (protocol ...)
  `(progn (defvar bindat-idx)
          (list ,@(mapcar (lambda (protocol)
                            (apply #'ewc-read-protocol (ensure-list protocol)))
                          protocols))))

(define-inline ewc-node-name (node)
  (inline-quote
   (intern (string-replace "_" "-" (dom-attr ,node 'name)))))

(defun ewc-read-protocol (protocol &rest select-interfaces)
  (let ((protocol (with-current-buffer (find-file-noselect protocol)
                    (libxml-parse-xml-region (point-min) (point-max)))))
    ;; (protocol interface ...)
    `(cons ',(ewc-node-name protocol)
           (list ,@(mapcar #'ewc-read-interface
                           (let ((interfaces (dom-by-tag protocol 'interface)))
                             (if select-interfaces
                                 (seq-filter
                                  (lambda (interface)
                                    (member (ewc-node-name interface) select-interfaces))
                                  interfaces)
                               interfaces)))))))

(defun ewc-read-interface (interface)
  ;; (interface version (event ...) (request ...) ((event . fd-args) ...))
  `(list
    ',(ewc-node-name interface)
    ,(string-to-number (dom-attr interface 'version))
    (list ,@(mapcar #'ewc-read-event (dom-by-tag interface 'event)))
    (list ,@(seq-map-indexed #'ewc-read-request (dom-by-tag interface 'request)))
    (list ,@(mapcar (lambda (event)
                      `(cons ',(ewc-node-name event)
                             ',(ewc-fd-args event)))
                    (dom-by-tag interface 'event)))))

(defun ewc-fd-args (node)
  "Return the names of fd-typed arguments of NODE, in wire order."
  (let (names)
    (dolist (arg (dom-by-tag node 'arg))
      (when (equal "fd" (dom-attr arg 'type))
        (push (ewc-node-name arg) names)))
    (nreverse names)))

(defun ewc-read-event (event)
  ;; (event unpack . listener)
  `(list ',(ewc-node-name event)
         ,(bindat--toplevel 'unpack (mapcan #'ewc-read-arg (dom-by-tag event 'arg)))))

(defun ewc-read-request (request opcode)
  (let ((spec (mapcan #'ewc-read-arg (dom-by-tag request 'arg))))
    ;; (request opcode length pack fd-args)
    `(list ',(ewc-node-name request)
           ,opcode
           ,(bindat--toplevel 'length spec)
           ,(bindat--toplevel 'pack spec)
           ',(ewc-fd-args request))))

;; TODO: Wayland uses cpu endianess. Detect it or make it configurable.
(defun ewc-read-arg (node)
  (let ((name (ewc-node-name node)))
    (pcase (dom-attr node 'type)
      ((and "new_id" (guard (not (dom-attr node 'interface))))
       `((interface-len uint 32 t)
         (interface strz)
         (_ align 4)
         (version uint 32 t)
         (,name uint 32 t)))
      ((or "uint" "object" "new_id")
       `((,name uint 32 t)))
      ("int"
       `((,name sint 32 t)))
      ("string"
       `((,(intern (format "%s-len" name)) uint 32 t)
         (,name strz)
         ;; Hack: If not constructed with list this leads to circular lists due to nconc.
         ;; Have a look at the expansion of this backquote and (elisp) Repeated Expansion.
         ,(list '_ 'align 4)))        
      ("fd"
       ;; Wayland fd arguments occupy ZERO bytes in the message body; the
       ;; descriptor travels entirely as SCM_RIGHTS ancillary data.  `unit'
       ;; keeps the argument name without consuming wire bytes.
       `((,name unit nil)))
      ("fixed"
       ;; Wayland fixed is signed 24.8.  Keep the raw integer for now.
       `((,name sint 32 t)))
      ("array"
       ;; uint32 length, that many bytes, then padding to 4 bytes.
       `((,(intern (format "%s-len" name)) uint 32 t)
         (,name vec ,(intern (format "%s-len" name)) u8)
         ,(list '_ 'align 4)))
      (_
       `((,name not-implemented))))))

;;; Objects
;; implementing the wayland interfaces.

(cl-defstruct (ewc-object (:constructor ewc-object-make)
                          (:copier nil))
  "A client side object implementing a wayland interface."
  (protocol nil :type symbol :read-only t)
  (interface nil :type symbol :read-only t)
  (id nil :type integer :read-only t)
  (data nil :read-only nil)
  (events nil :type list :read-only t)
  (requests nil :type list :read-only t)
  (event-fds nil :type list :read-only t)
  (objects nil :type ewc-objects :read-only t))
;; Add version?

(cl-defstruct (ewc-objects (:constructor ewc-objects-make)
                           (:copier nil))
  "Keep the current state.
new-id is the id of the next client initiated object.
table contains the list of `ewc-object's keyed by their id.
The protocols in use are a alist as returned by `ewc-read'."
  (new-id 0 :type integer)
  (table (make-hash-table) :type hash-table :read-only t)
  (protocols nil :type list :read-only t)
  ;; Unparsed stream bytes (messages may be split across reads).
  (buffer "" :type string)
  ;; Received descriptors, in arrival order, consumed by fd event arguments.
  (fds nil :type list))

(define-inline ewc-object-get (id objects)
  "Get object with ID from OBJECTS an `ewc-objects' struct."
  (inline-quote (gethash ,id (ewc-objects-table ,objects))))

(defun ewc-object-add (&rest arguments)
  "Add a new object implementing INTERFACE of PROTOCOL to OBJECTS
with optional ID or DATA.

Returns the newly created object.

OBJECTS is an `ewc-objects' struct.
PROTOCOL and INTERFACE are symbols.
DATA can be any value and ID is uint32.

Use optional ID for server initiated objects.

\(fn &key OBJECTS PROTOCOL INTERFACE ID DATA)"
  (pcase-let* (((map :objects :protocol :interface :id :data)
                arguments)
               (`(,_version ,events ,requests ,event-fds)
                (thread-last
                  (ewc-objects-protocols objects)
                  (alist-get protocol)
                  (alist-get interface)))
               (id (or id (cl-incf (ewc-objects-new-id objects))))
               (object (ewc-object-make
                        :protocol protocol
                        :interface interface
                        :id id
                        :data data
                        :events events
                        :requests requests
                        :event-fds event-fds
                        :objects objects)))
    (puthash id object (ewc-objects-table objects))
    (when ewc-debug
      (message "Added object id=%s interface=%s" id interface))
    object))

;; Objects created from the same protocols share the same listeners.

;; This sets the listener for all objects created from the same protocols.
;; define-inline makes ewc-listener usable with setf.
(define-inline ewc-listener (object event)
  "Return listener for event."
  (inline-quote
   (cdr (alist-get ,event (ewc-object-events ,object)))))

;; TODO: In flux; Other method to set listener without object
;;       Needed in ewl for output
;; cl-defmethod would be nicer, but how to combine with inline?
(define-inline ewc-listener-global (objects protocol interface event)
  "Return listener for EVENT of INTERFACE in PROTOCOL used in
OBJECTS a ewc-objects struct."
  (inline-quote
   (thread-last
     (ewc-objects-protocols ,objects)
     (alist-get ,protocol)
     (alist-get ,interface)
     (nth 1)
     (alist-get ,event)
     (cdr))))

;;; Parse and print wayland wire messages
(defvar ewc-msg-head
  (bindat-type (id uint 32 t)
               (opcode uint 16 t)
               (len uint 16 t)))

(defun ewc-event (objects str str-len idx)
  "Parse wayland event wire message STRing with STR-LENgth starting at IDX.
Lookup the object id in OBJECTS and dispatch to the events listener.
fd arguments are replaced with descriptors from OBJECTS's receive queue."
  (pcase-let*
      ((bindat-idx idx)
       (bindat-raw str)
       ((map id opcode _len) (funcall (bindat--type-ue ewc-msg-head)))
       (object (ewc-object-get id objects))
       (`(,event-name ,ue . ,listener)
        (nth opcode (ewc-object-events object))))
    (unless object
      (error "Unknown Wayland object id %s" id))
    (let ((fd-names (alist-get event-name (ewc-object-event-fds object))))
    (when ewc-debug
      (message "rx: id=%s opcode=%s" id opcode))
    ;;        nil listener should just ignore the message, but the unpack
    ;;        proc still has to run to advance bindat-idx.
      (let ((arguments (when ue (funcall ue))))
        (dolist (name fd-names)
          (let ((fd (pop (ewc-objects-fds objects))))
            (unless fd
              (error "No received file descriptor for argument %s" name))
            (setf (alist-get name arguments) fd)))
        (funcall (or listener (lambda (_ msg) (message "msg: %s" msg)))
                 object arguments)))
    (unless (or (= bindat-idx idx) (= str-len bindat-idx))
      (ewc-event objects bindat-raw str-len bindat-idx))))

(defun ewc-parse-buffered-events (objects)
  "Parse all complete Wayland messages buffered in OBJECTS."
  (let ((buffer (ewc-objects-buffer objects)))
    (while (and (>= (length buffer) 8)
                (let* ((header (bindat-unpack ewc-msg-head buffer))
                       (len (bindat-get-field header 'len)))
                  (when (< len 8)
                    (error "Invalid Wayland message length: %s" len))
                  (when (<= len (length buffer))
                    (let ((message (substring buffer 0 len)))
                      (setf (ewc-objects-buffer objects)
                            (substring buffer len))
                      (ewc-event objects message len 0)
                      t))))
      (setq buffer (ewc-objects-buffer objects)))))

(defun ewc-pack (object request arguments)
  "Return \(BYTES . FDS\) for REQUEST of OBJECT with ARGUMENTS.
FDS is the list of descriptors that must be sent as SCM_RIGHTS along with
BYTES."
  (pcase-let*
     ((`(,_ ,opcode ,le ,pe ,fd-names)
       (assq request (ewc-object-requests object)))
      (arguments (copy-tree arguments))
      (fds (mapcar (lambda (name)
                     (let ((fd (alist-get name arguments)))
                       (unless fd
                         (error "Missing fd argument %s" name))
                       fd))
                   fd-names)))
    (let* ((bindat-idx 0)
           ;; The length proc advances bindat-idx as a side effect.  Do not
           ;; use its return value: a trailing `align' field returns nil.
           (body-len (progn (when le (funcall le arguments)) bindat-idx))
           (len (+ 8 body-len))
           (bindat-idx 0)
           (bindat-raw (make-string len 0)))
      (funcall (bindat--type-pe ewc-msg-head)
               `((id . ,(ewc-object-id object))
                 (opcode . ,opcode)
                 (len . ,len)))
      (when pe (funcall pe arguments))
      (cons bindat-raw fds))))

;;; wl-display
(defun ewc-filter (objects)
  "Return a `unix-domain-process' filter for OBJECTS.
Messages are buffered until complete; fds are queued in arrival order."
  (lambda (_proc str fds)
    (with-current-buffer (get-buffer-create "*wayland*")
      (insert str))
    (setf (ewc-objects-buffer objects)
          (concat (ewc-objects-buffer objects) str))
    (when fds
      (setf (ewc-objects-fds objects)
            (append (ewc-objects-fds objects) fds)))
    (ewc-parse-buffered-events objects)))

(defvar ewc--connection)
(defvar ewc--objects)

(defun ewc-connect (protocols &optional socket)
  "Connect to wayland SOCKET using PROTOCOLS.
SOCKET defaults to the value of WAYLAND_DISPLAY.
Returns a `ewc-objects' struct with wl-display as object 1."
  ;; | ewc-init
  (let* ((runtime-dir (or (getenv "XDG_RUNTIME_DIR") "/run/user/1000"))
         (wayland-display (or socket (getenv "WAYLAND_DISPLAY") "wayland-0"))
         (socket-path (if (string-prefix-p "/" wayland-display)
                          wayland-display
                        (expand-file-name wayland-display runtime-dir)))
         (objects (ewc-objects-make :protocols protocols)))
    ;; by convention, wl-display is always the first object with id 1
    (ewc-add-interface 'wayland 'wl-display objects)
    (setq ewc--connection
          (make-unix-domain-process
           :name "emacs-wayland-client"
           :service socket-path
           :filter (ewc-filter objects))
          ewc--objects objects)
    objects))

(defun ewc-request (object request &optional arguments)
  "Issue REQUEST with ARGUMENTS of OBJECT an `ewc-object'.
fd arguments are sent as SCM_RIGHTS ancillary data."
  (when ewc-debug
    (message "Sending request %s to %s" request (ewc-object-id object)))
  (pcase-let ((`(,bytes . ,fds) (ewc-pack object request arguments)))
    (unix-domain-process-send ewc--connection bytes fds)))

(defun ewc-accept (&optional timeout)
  "Wait for and dispatch Wayland events for at most TIMEOUT seconds."
  (unix-domain-process-accept ewc--connection timeout))

(defun ewc-disconnect ()
  "Close the Wayland connection, if any."
  (when (and (boundp 'ewc--connection)
             (unix-domain-process-p ewc--connection))
    (unix-domain-process-close ewc--connection)))

;; TODO: Add cleanup fn

(defun ewc-add-interface (protocol interface &optional objects)
  (or objects (setq objects ewc--objects))
  (ewc-object-add :objects objects
                  :protocol protocol
                  :interface interface))

(defun ewc-get-interface (protocol interface)
  (thread-last (hash-table-values (ewc-objects-table ewc--objects))
       (cl-find-if (lambda (o)
                     (and (equal protocol (ewc-object-protocol o))
                          (equal interface (ewc-object-interface o)))))))

(defun ewc-symbolify (interface)
  (intern (string-replace "_" "-" interface)))

(defun ewc-find-protocol (objects interface)
  (car (cl-find-if (lambda (p)
               (cl-find-if (lambda (i)
                             (eql interface (car i)))
                           (cdr p)))
             (ewc-objects-protocols objects))))

;;; wl-registry
(defun ewc-get-registry (objects &rest bind)
  (let ((registry (ewc-object-add :objects objects
                                  :protocol 'wayland
                                  :interface 'wl-registry)))
    ;; Add global listener
    (setf (ewc-listener registry 'global)
          (lambda (object event)
            (if (and (cl-typep object 'ewc-object)
                     (consp event))
                (pcase-let (((map name interface version) event))
                  ;; Add interface to this registries data
                  (push `(,name (interface . ,interface) (version . ,version))
                        (ewc-object-data object))
                  ;; bind a new client object if requested by the caller
                  (when (cl-find (ewc-symbolify interface) bind)
                    (ewc-bind-global name interface version objects)))
              (message "error %s" object))))
    ;; Issue the request
    (ewc-request (ewc-get-interface 'wayland 'wl-display)
                 'get-registry `((registry . ,(ewc-object-id registry))))
    registry))

(defun ewc-find-registry-interface (interface)
  (cl-find-if (lambda (i)
                (equal interface
                       (ewc-symbolify (alist-get 'interface (cdr i)))))
              (ewc-object-data
               (ewc-get-interface 'wayland 'wl-registry))))

(defun ewc-bind-global (name interface version &optional objects)
  (or objects (setq objects ewc--objects))
  (when-let* ((registry (ewc-get-interface 'wayland 'wl-registry))
              (interface-sym (ewc-symbolify interface))
              (obj (ewc-object-add :objects objects
                                   :protocol (ewc-find-protocol objects interface-sym)
                                   :interface interface-sym)))
    (ewc-request registry 'bind
                 `((name . ,name)
                   (interface-len . ,(1+ (length interface)))
                   (interface . ,interface)
                   (version . ,version)
                   (id . ,(ewc-object-id obj))))
    obj))

(defun ewc-new-surface ()
  (let* ((registry (ewc-get-interface 'wayland 'wl-registry))
         (compositor (ewc-get-interface 'wayland 'wl-compositor))
         (surface (ewc-object-add :objects (ewc-object-objects registry)
                                  :protocol 'wayland
                                  :interface 'wl-surface)))
    ;; Add global listener
    (setf (ewc-listener registry 'global)
          (pcase-lambda (object (map name interface version))
            (push `(,name (interface . ,interface) (version . ,version))
                  (ewc-object-data object))
            (setf (ewc-object-data surface) name)))
    (ewc-request registry 'bind `((name . ,(car (ewc-find-registry-interface "wl_compositor")))
                                  (interface-len . ,(1+ (length "wl_compositor")))
                                  (interface . "wl_compositor")
                                  (version . ,(alist-get 'version (ewc-find-registry-interface "wl_compositor")))
                                  (id . ,(ewc-object-id compositor))))
    ;; Issue the request
    (ewc-request compositor 'create-surface `((id . ,(ewc-object-id surface))))
    surface))

(defun ewc-wrap-surface-in-layer (surface)
  (let ((registry (ewc-get-interface 'wayland 'wl-registry))
        (layer-shell (ewc-add-interface 'wlr-layer-shell-unstable-v1
                                        'zwlr-layer-shell-v1))
        (layer-surface (ewc-object-add :objects (ewc-object-objects surface)
                                       :protocol 'wlr-layer-shell-unstable-v1
                                       :interface 'zwlr-layer-surface-v1)))
    (ewc-request registry 'bind `((name . ,(car (ewc-find-registry-interface "zwlr_layer_shell_v1")))
                                  (interface-len . ,(1+ (length "zwlr_layer_shell_v1")))
                                  (interface . "zwlr_layer_shell_v1")
                                  (version . ,(alist-get 'version (ewc-find-registry-interface "zwlr_layer_shell_v1")))
                                  (id . ,(ewc-object-id layer-shell))))
    (ewc-request layer-shell 'get-layer-surface
                 `((id . ,(ewc-object-id layer-surface))
                   (surface . ,(ewc-object-id surface))
                   (layer . 2)
                   (output . nil)
                   (namespace-length . ,(1+ (length "panel_namespace")))
                   (namespace . "panel_namespace")))))

;; TODO: Is ewc-get-registry used? 
;; MAYBE: Abstract common pattern, see ewl.el, instead?

(provide 'ewc)
;;; ewc.el ends here

(defpackage #:qt6-quick
  (:nicknames #:qt6.quick)
  (:use #:cl)
  (:export #:app #:run-app #:quit-app #:post-to-ui #:root-object #:property))

(in-package #:qt6-quick)

(defstruct (app (:constructor %make-app (thread shutdown-timer))
                (:conc-name %app-))
  thread
  shutdown-timer
  root
  closing-p
  pending-callbacks)

(defvar *application-lock* (bt:make-lock "qt6-quick application"))
(defvar *application-running-p* nil)

(defun check-ui-thread (app)
  (unless (eq (%app-thread app) (bt:current-thread))
    (error "Use this Qt Quick app from a UI callback, or schedule work with QT6-QUICK:POST-TO-UI.")))

(defun root-object (app)
  "Return APP's engine-owned root window. Use it on the UI thread; do not delete it."
  (check-ui-thread app)
  (or (%app-root app) (error "The QML window is no longer available.")))

(defun property (app name)
  "Read a scalar property of APP's root QML window. NAME is case sensitive."
  (check-type name string)
  (qt6:with-qt-object (value (qt6:qobject-property (root-object app) name))
    (unless (qt6:qvariant-is-valid value)
      (error "The QML property ~S is absent or has no value." name))
    (let ((type (qt6:qvariant-type-id value)))
      (cond ((= type qt6:+q-meta-type--q-string+) (qt6:qvariant-to-string value))
            ((= type qt6:+q-meta-type--bool+) (qt6:qvariant-to-bool value))
            ((or (= type qt6:+q-meta-type--int+) (= type qt6:+q-meta-type--long-long+))
             (qt6:qvariant-to-long-long value))
            ((or (= type qt6:+q-meta-type--u-int+) (= type qt6:+q-meta-type--u-long-long+))
             (qt6:qvariant-to-u-long-long value))
            ((or (= type qt6:+q-meta-type--double+) (= type qt6:+q-meta-type--float+))
             (qt6:qvariant-to-double value))
            (t (error "QML property ~S has type ~A; use ROOT-OBJECT and the Qt bindings to read it."
                      name (qt6:qvariant-type-name value)))))))

(defun (setf property) (value app name)
  "Set a declared QML property from a Lisp string, boolean, integer, or float."
  (check-type name string)
  (let ((root (root-object app)))
    (when (minusp (qt6:qmetaobject-index-of-property (qt6:qobject-meta-object root) name))
      (error "No declared QML property named ~S." name))
    (qt6:with-qt-object
        (variant (etypecase value
                   (string (qt6:qvariant-new14 value))
                   (boolean (qt6:qvariant-new8 value))
                   ((signed-byte 32) (qt6:qvariant-new4 value))
                   ((signed-byte 64) (qt6:qvariant-new6 value))
                   ((unsigned-byte 64) (qt6:qvariant-new7 value))
                   (float (qt6:qvariant-new9 (coerce value 'double-float)))))
      (unless (qt6:qobject-set-property root name variant)
        (error "Cannot assign ~S to QML property ~S." value name))))
  value)

(defun post-to-ui (app function)
  "Queue FUNCTION to receive APP on the Qt UI thread and return immediately.
Signal an error if APP is no longer accepting work. Pending work is discarded
when APP closes."
  (bt:with-lock-held (*application-lock*)
    (unless (and (%app-root app) (not (%app-closing-p app)))
      (error "This Qt Quick app is no longer accepting UI work."))
    (let ((handle nil))
      (setf handle
            (qt6::%schedule-on-main-thread
             (lambda ()
               (when (bt:with-lock-held (*application-lock*)
                       (setf (%app-pending-callbacks app)
                             (delete handle (%app-pending-callbacks app)))
                       (not (%app-closing-p app)))
                 (funcall function app)))))
      (push handle (%app-pending-callbacks app))))
  nil)

(defun quit-app (app)
  "Close APP after the current UI callback returns. Call from the UI thread."
  (check-ui-thread app)
  (when (bt:with-lock-held (*application-lock*)
          (when (and (%app-root app) (not (%app-closing-p app)))
            (setf (%app-closing-p app) t)))
    (qt6:qtimer-start (%app-shutdown-timer app) 0))
  nil)

(defun call-with-application (arguments function)
  ;; Qt may reorder argv, so keep the original allocations until after destruction.
  (let ((strings nil)
        (count (length arguments)))
    (unwind-protect
         (cffi:with-foreign-objects ((argc :int) (argv :pointer (1+ count)))
           (setf (cffi:mem-ref argc :int) count)
           (loop for argument in arguments
                 for index from 0
                 for address = (cffi:foreign-string-alloc argument :encoding :utf-8)
                 do (push address strings)
                    (setf (cffi:mem-aref argv :pointer index) address))
           (setf (cffi:mem-aref argv :pointer count) (cffi:null-pointer))
           (qt6:with-qt-object (application (qt6:qguiapplication-new argc argv))
             (funcall function application)))
      (mapc #'cffi:foreign-string-free strings))))

(defun install-actions (app engine actions)
  (let ((context (qt6-qml:qqmlengine-root-context engine)))
    (dolist (entry actions)
      (destructuring-bind (name . callback) entry
        (let ((action (qt6:qaction-new4 engine)))
          (qt6-qml:qqmlcontext-set-context-property context name action)
          (qt6:qaction-connect-triggered action
                                        (lambda ()
                                          ;; Component.onCompleted can run before there is a root.
                                          (when (%app-root app)
                                            (funcall callback app)))))))))

(defun check-actions (actions)
  (let ((names (make-hash-table :test #'equal)))
    (dolist (entry actions)
      (destructuring-bind (name . callback) entry
        (unless (and (stringp name) (plusp (length name))
                     (or (alpha-char-p (char name 0)) (char= (char name 0) #\_))
                     (every (lambda (c) (or (alphanumericp c) (char= c #\_))) name))
          (error "Expected a QML identifier for a Lisp action, got ~S." name))
        (unless (or (functionp callback) (and (symbolp callback) (fboundp callback)))
          (error "Expected a Lisp function for QML action ~S, got ~S." name callback))
        (when (gethash name names)
          (error "QML action ~S is registered more than once." name))
        (setf (gethash name names) t)))))

(defun run-window (application file actions on-ready)
  (let* ((timer (qt6:qtimer-new2 application))
         (app (%make-app (bt:current-thread) timer))
         (engine (qt6-qml:qqmlapplicationengine-new)))
    (flet ((destroy-window ()
             (dolist (handle
                      (bt:with-lock-held (*application-lock*)
                        (setf (%app-root app) nil (%app-closing-p app) t)
                        (shiftf (%app-pending-callbacks app) nil)))
               (qt6:unregister-callback handle))
             (when engine
               (qt6:qt-delete engine)
               (setf engine nil))))
      (unwind-protect
           (progn
             (qt6:qguiapplication-set-quit-on-last-window-closed nil)
             (qt6:qtimer-set-single-shot timer t)
             ;; Tear down the scene graph with the event loop alive and outside QML callbacks.
             (qt6:qtimer-connect-timeout timer
                                        (lambda ()
                                          (unwind-protect (destroy-window)
                                            (qt6:qcoreapplication-quit))))
             (qt6:qguiapplication-connect-last-window-closed application
                                                           (lambda () (quit-app app)))
             (install-actions app engine actions)
             (qt6-qml:qqmlapplicationengine-load-with-file-path engine (namestring file))
             (let ((root (first (qt6-qml:qqmlapplicationengine-root-objects engine))))
               (unless root
                 (error "No root object was created from ~A. See the Qt QML diagnostics for errors or missing imports."
                        file))
               (unless (qt6:qobject-inherits root "QWindow")
                 (error "The root of ~A must be a QML Window or ApplicationWindow." file))
               (bt:with-lock-held (*application-lock*)
                 (setf (%app-root app) root)))
             (when on-ready (funcall on-ready app))
             (qt6:qguiapplication-exec))
        (destroy-window)))))

(defun process-main-thread-p ()
  #+darwin (not (zerop (cffi:foreign-funcall "pthread_main_np" :int)))
  #+(and sbcl (not darwin)) (sb-thread:main-thread-p)
  #-(or darwin sbcl)
  (error "This Lisp implementation does not expose a process main-thread check."))

(defun run-application (file arguments actions on-ready)
  (bt:with-lock-held (*application-lock*)
    (when *application-running-p*
      (error "A Qt Quick application is already running in this Lisp image."))
    (setf *application-running-p* t))
  (unwind-protect
       (progn
         (unless (qt6:qt-null-p (qt6:qcoreapplication-instance))
           (error "A Qt application already exists in this Lisp image."))
         (let (#+sbcl (float-modes (sb-int:get-floating-point-modes)))
           (unwind-protect
                (progn
                  (qt6:disable-foreign-float-traps)
                  (call-with-application
                   (or arguments (list (pathname-name file)))
                   (lambda (application)
                     (run-window application file actions on-ready))))
             #+sbcl (apply #'sb-int:set-floating-point-modes float-modes))))
    (bt:with-lock-held (*application-lock*)
      (setf *application-running-p* nil))))

#-darwin
(defun run-on-worker-thread (function)
  (let ((exit-code nil)
        (failure nil))
    (bt:join-thread
     (bt:make-thread
      (lambda ()
        (handler-case (setf exit-code (funcall function))
          (error (condition) (setf failure condition))))
      :name "cl-qt6 Qt Quick UI"))
    (when failure (error failure))
    exit-code))

(defun run-app (qml-file &key actions on-ready arguments
                               (ui-thread #+darwin :main #-darwin :worker))
  "Open QML-FILE and return the Qt exit code when it closes.
ACTIONS is an alist (QML-IDENTIFIER . FUNCTION). Each identifier is a QML
context object with a trigger() method. Its function receives the APP.
ON-READY receives the APP after the root window is loaded, before the event
loop starts. ARGUMENTS, if supplied, is a list of strings including argv[0].
UI-THREAD is :MAIN on macOS and defaults to :WORKER elsewhere. For :MAIN,
call from the process main thread. Run only one Qt app per Lisp image."
  (let ((file (or (uiop:file-exists-p qml-file)
                  (error "QML file not found: ~A." qml-file))))
    (check-actions actions)
    (ecase ui-thread
      (:main
       (unless (process-main-thread-p)
         (error "Start the Qt Quick app on the process main thread, e.g. from the SBCL command line, then attach SLY."))
       (run-application file arguments actions on-ready))
      (:worker
       #+darwin (error "Cocoa requires the process main thread. Use :UI-THREAD :MAIN.")
       #-darwin (run-on-worker-thread
                 (lambda () (run-application file arguments actions on-ready)))))))

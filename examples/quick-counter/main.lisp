;;;; Run with: sbcl --load examples/quick-counter/main.lisp --eval '(quick-counter:main)'

(require :asdf)
(asdf:load-system "cl-qt6/quick")

(defpackage #:quick-counter
  (:use #:cl)
  (:export #:main))

(in-package #:quick-counter)

(defparameter *qml-file* (merge-pathnames "Main.qml" *load-truename*))

(defun main (&key on-ready)
  (let ((count 0))
    (flet ((update-window (app)
             (setf (qt6-quick:property app "count") count)))
      (qt6-quick:run-app
       *qml-file*
       :actions (list (cons "lispIncrement"
                            (lambda (app)
                              (incf count)
                              (update-window app)))
                      (cons "lispReset"
                            (lambda (app)
                              (setf count 0)
                              (update-window app))))
       :on-ready (lambda (app)
                   (update-window app)
                   (when on-ready (funcall on-ready app)))))))

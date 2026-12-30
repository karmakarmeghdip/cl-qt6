;;;; Hello World Qt6 example in Common Lisp (analogous to examples/helloworld6)
(asdf:load-system :cl-qt6)

(defun main ()
  (qt6:make-qapplication)
  (let ((btn (qt6:qpushbutton-new3 "Hello from Common Lisp + Qt6!"))
        (counter 0))
    (qt6:qwidget-set-fixed-width btn 360)
    (qt6:qabstractbutton-connect-clicked
     btn
     (lambda ()
       (incf counter)
       (qt6:qabstractbutton-set-text
        btn
        (format nil "Clicked ~d time(s)!" counter))))
    (qt6:qwidget-show btn)
    (qt6:qapplication-exec)))

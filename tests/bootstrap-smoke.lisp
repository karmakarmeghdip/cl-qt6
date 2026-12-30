;;;; Run with QT_QPA_PLATFORM=offscreen sbcl --script tests/bootstrap-smoke.lisp
;;;; Use "missing-tools" on a minimal image with no native build dependencies.

(require :asdf)
(asdf:load-asd (merge-pathnames "../cl-qt6.asd" *load-truename*))
(asdf:load-system "cl-qt6/build")

(assert (not (find-package "CFFI")))
(when (equal (uiop:command-line-arguments) '("missing-tools"))
  (let ((message (handler-case (progn (cl-qt6.build:ensure-native) nil)
                   (error (condition) (princ-to-string condition)))))
    (assert (and message (search "Git is required" message)
                 (search "C++ compiler" message) (search "pkg-config" message)
                 (search "Qt6Widgets" message))
            () "Unexpected bootstrap diagnostic: ~S" message)
    (format t "~&~A~%" message)
    (uiop:quit 0)))

(let ((paths (cl-qt6.build:ensure-native :modules '(:network))))
  (assert (= 2 (length paths)))
  (loop for module in '("base" "network")
        for path in paths
        do (assert (uiop:file-exists-p path))
           (assert (string= (namestring path) (cl-qt6.native:library-path module)))))

(asdf:load-system "cl-qt6/network")

(qt6:with-qt-object (app (qt6:make-qapplication '("cl-qt6-bootstrap-smoke")))
  (assert (not (qt6:qt-null-p app)))
  (qt6:with-qt-object (button (qt6:qpushbutton-new3 "Hello, Qt!"))
    (qt6:qabstractbutton-connect-clicked
     button (lambda () (qt6:qabstractbutton-set-text button "Clicked")))
    (qt6:qwidget-show button)
    (qt6:qabstractbutton-click button)
    (assert (string= "Clicked" (qt6:qabstractbutton-text button))))
  (qt6:with-qt-object (manager (qt6-network:qnetworkaccessmanager-new))
    (assert (not (qt6:qt-null-p manager)))))

(format t "~&Widgets, Lisp callbacks and Qt Network passed.~%")

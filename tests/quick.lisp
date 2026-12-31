(defpackage #:cl-qt6.quick-tests
  (:use #:cl)
  (:export #:run-tests))

(in-package #:cl-qt6.quick-tests)

(defun arm-watchdog (app)
  ;; A native timer still runs if QML JavaScript fails to call back.
  (let ((timer (qt6:qtimer-new2 (qt6:qcoreapplication-instance))))
    (qt6:qtimer-set-single-shot timer t)
    (qt6:qtimer-connect-timeout timer (lambda () (qt6-quick:quit-app app)))
    (qt6:qtimer-start timer 10000)))

(defun run-tests ()
  (let* ((fixture (asdf:system-relative-pathname "cl-qt6/quick" "tests/quick-window.qml"))
         (counter (asdf:system-relative-pathname "cl-qt6/quick" "examples/quick-counter/Main.qml"))
         (platform (or (uiop:getenvp "QT_QPA_PLATFORM") "offscreen"))
         (arguments (list "qt6-quick-test" "-platform" platform))
         (action-ran nil)
         (posted-work-ran nil)
         (cancelled-work-ran nil)
         (counter-app nil))
    (assert
     (zerop
      (qt6-quick:run-app
       fixture :arguments arguments
       :on-ready
       (lambda (app)
         #+darwin (assert (plusp (cffi:foreign-funcall "pthread_main_np" :int)))
         (arm-watchdog app)
         (assert (zerop (qt6-quick:property app "count")))
         (assert (not (qt6-quick:property app "checked")))
         (setf (qt6-quick:property app "count") 41
               (qt6-quick:property app "checked") t
               (qt6-quick:property app "ratio") 2.5d0
               (qt6-quick:property app "message") "Hello, λ!"))
       :actions
       (list (cons "lispSmoke"
                   (lambda (app)
                     (assert (= (qt6-quick:property app "count") 41))
                     (assert (qt6-quick:property app "checked"))
                     (assert (= (qt6-quick:property app "ratio") 2.5d0))
                     (assert (string= (qt6-quick:property app "message") "Hello, λ!"))
                     (setf action-ran t)))))))
    (assert action-ran () "The QML Timer did not successfully invoke the Lisp action.")
    (assert
     (zerop
      (qt6-quick:run-app
       counter :arguments arguments
       :actions (list (cons "lispIncrement" #'identity) (cons "lispReset" #'identity))
       :on-ready
       (lambda (app)
         (setf counter-app app)
         (arm-watchdog app)
         (bt:join-thread
          (bt:make-thread
           (lambda ()
             (qt6-quick:post-to-ui
              app
              (lambda (app)
                (unwind-protect
                     (progn
                       (assert (string= (qt6-quick:property app "title") "Lisp Counter"))
                       (qt6-quick:post-to-ui app (lambda (app)
                                                  (declare (ignore app))
                                                  (setf cancelled-work-ran t)))
                       (setf posted-work-ran t))
                  (qt6-quick:quit-app app)))))))))))
    (assert posted-work-ran () "A worker thread did not successfully post work to Qt.")
    (assert (not cancelled-work-ran) () "Queued work ran after shutdown was requested.")
    (assert (handler-case (progn (qt6-quick:post-to-ui counter-app #'identity) nil)
              (error () t))
            () "A closed app accepted more UI work.")
    (format t "~&Qt Quick actions, scalar properties, cross-thread work and shutdown passed (~A).~%"
            platform)))

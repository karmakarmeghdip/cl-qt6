;;;; Subclassing / virtual override example (analogous to examples/subclass/main.go)
(asdf:load-system :cl-qt6)

(defun main ()
  (qt6:make-qapplication)
  (qt6:qguiapplication-set-application-display-name "Right-click to change color")
  (let* ((w (qt6:qgroupbox-new2))
         (colors (list qt6:+black+ qt6:+red+ qt6:+green+ qt6:+blue+))
         (color-idx 0))
    (qt6:qgroupbox-set-title w "QGroupBox in Common Lisp")
    (qt6:qwidget-set-fixed-width w 320)
    (qt6:qwidget-set-fixed-height w 240)

    (qt6:qgroupbox-override-virtual-paint-event
     w
     (lambda (super ev)
       (funcall super ev)
       (qt6:with-qt-object (painter (qt6:qpainter-new2 w))
         (qt6:with-qt-object (brush (qt6:qbrush-new12 (nth color-idx colors) qt6:+solid-pattern+))
           (qt6:qpainter-set-brush painter brush)
           (qt6:qpainter-draw-rect2 painter 80 60 160 120)
           (qt6:qpainter-end painter)))))

    (qt6:qgroupbox-override-virtual-context-menu-event
     w
     (lambda (super ev)
       (funcall super ev)
       (setf color-idx (mod (1+ color-idx) (length colors)))
       (qt6:qwidget-update w)))

    (qt6:qgroupbox-override-virtual-key-press-event
     w
     (lambda (super ev)
       (funcall super ev)
       (qt6:qgroupbox-set-title w (format nil "Keypress ~d" (qt6:qkeyevent-key ev)))))

    (qt6:qwidget-show w)
    (qt6:qapplication-exec)))

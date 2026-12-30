;;;; Automated headless Qt6 full-profile + subpackages test suite
;;;; Run with: QT_QPA_PLATFORM=offscreen sbcl --non-interactive --load tests/run-tests.lisp
(push (truename "./") asdf:*central-registry*)
(let ((*compile-verbose* nil)
      (*compile-print* nil))
  (handler-bind ((style-warning #'muffle-warning))
    (asdf:load-system :cl-qt6/all)))

(defvar *failures* 0)

(defmacro check (name form)
  `(handler-case
       (if ,form
           (format t "[PASS] ~a~%" ,name)
           (progn
             (incf *failures*)
             (format t "[FAIL] ~a (returned NIL)~%" ,name)))
     (error (e)
       (incf *failures*)
       (format t "[FAIL] ~a (error: ~a)~%" ,name e))))

(defun run-all-tests ()
  (let ((app (qt6:make-qapplication '("cl-qt6-test"))))
    (check "QApplication created" (not (qt6:qt-null-p app)))

    ;; 1. String marshalling (ASCII + Unicode UTF-8) & QPushButton
    (let ((btn (qt6:qpushbutton-new3 "Initial λ Text")))
      (check "UTF-8 string roundtrip"
             (string= (qt6:qabstractbutton-text btn) "Initial λ Text"))

      ;; 2. Multiple inheritance via virtbase (QPushButton -> QAbstractButton -> QWidget -> QObject & QPaintDevice)
      (qt6:qobject-set-object-name btn "my-btn")
      (check "QObject virtbase cast (objectName)"
             (string= (qt6:qobject-object-name btn) "my-btn"))
      (qt6:qwidget-resize btn 200 100)
      (check "QPaintDevice virtbase cast (width)"
             (> (qt6:qpaintdevice-width btn) 0))

      ;; 3. Signal connection + callback cleanup on qt-delete
      (let ((clicks 0)
            (before-cnt (hash-table-count qt6::*callback-table*)))
        (qt6:qabstractbutton-connect-clicked
         btn
         (lambda ()
           (incf clicks)
           (qt6:qabstractbutton-set-text btn (format nil "Clicked ~d" clicks))))
        (qt6:qabstractbutton-click btn)
        (qt6:qabstractbutton-click btn)
        (check "Signal clicked fires Lisp closure"
               (and (= clicks 2)
                    (string= (qt6:qabstractbutton-text btn) "Clicked 2")))
        (qt6:qt-delete btn)
        (check "Callback handles cleaned up on QObject::destroyed"
               (<= (hash-table-count qt6::*callback-table*) before-cnt))))

    ;; 4. Safe callback error boundary (error in signal does not unwind C++ stack)
    (let ((btn (qt6:qpushbutton-new3 "ErrTest"))
          (caught nil))
      (let ((qt6:*callback-error-handler* (lambda (c) (setf caught c))))
        (qt6:qabstractbutton-connect-clicked btn (lambda () (error "boom-inside-qt")))
        (qt6:qabstractbutton-click btn))
      (check "Callback error handler catches Lisp error safely"
             (and caught (search "boom-inside-qt" (princ-to-string caught))))
      (qt6:qt-delete btn))

    ;; 5. Layout, QMainWindow, QLabel, children array marshalling
    (let* ((win (qt6:qmainwindow-new2))
           (central (qt6:qwidget-new2))
           (layout (qt6:qvboxlayout-new central))
           (lbl (qt6:qlabel-new3 "Hello Label")))
      (qt6:qlabel-set-alignment lbl qt6:+align-center+)
      (qt6:qboxlayout-add-widget layout lbl)
      (qt6:qmainwindow-set-central-widget win central)
      (check "QObject children list marshalling"
             (>= (length (qt6:qobject-children central)) 2))
      (qt6:qt-delete win))

    ;; 6. Virtual method override + super + QPainter + value return (sizeHint)
    (let ((painted nil)
          (gb (qt6:qgroupbox-new2)))
      (qt6:qwidget-resize gb 160 120)
      (qt6:qgroupbox-override-virtual-paint-event
       gb
       (lambda (super ev)
         (funcall super ev)
         (qt6:with-qt-object (painter (qt6:qpainter-new2 gb))
           (qt6:with-qt-object (brush (qt6:qbrush-new12 qt6:+red+ qt6:+solid-pattern+))
             (qt6:qpainter-set-brush painter brush)
             (qt6:qpainter-draw-rect2 painter 10 10 40 40)
             (qt6:qpainter-end painter)))
         (setf painted t)))
      (qt6:qgroupbox-override-virtual-size-hint
       gb
       (lambda (super)
         (declare (ignore super))
         (qt6:qsize-new2 333 222)))
      (let ((sh (qt6:qwidget-size-hint gb)))
        (check "Virtual override returning QSize via virtualreturncopy"
               (and (= (qt6:qsize-width sh) 333)
                    (= (qt6:qsize-height sh) 222))))
      (let ((pm (qt6:qwidget-grab gb)))
        (check "Virtual override paintEvent + super + QPainter"
               (and painted (> (qt6:qpixmap-width pm) 0))))
      (qt6:qt-delete gb))

    ;; 7. miqt_map (alist <-> QVariantMap) and QStandardItemModel itemData
    (let* ((v1 (qt6:qvariant-new14 "hello-map"))
           (v2 (qt6:qvariant-new4 99))
           (vmap (qt6:qvariant-new20 (list (cons "greeting" v1) (cons "num" v2))))
           (out-alist (qt6:qvariant-to-map vmap)))
      (check "miqt_map (string -> QVariant*) roundtrip via QVariant"
             (and (= (length out-alist) 2)
                  (string= (qt6:qvariant-to-string (cdr (assoc "greeting" out-alist :test #'string=))) "hello-map")
                  (= (qt6:qvariant-to-int (cdr (assoc "num" out-alist :test #'string=))) 99))))

    (let* ((model (qt6:qstandarditemmodel-new2 1 1))
           (root (qt6:qmodelindex-new))
           (idx (qt6:qstandarditemmodel-index model 0 0 root))
           (val (qt6:qvariant-new14 "CellText")))
      (qt6:qabstractitemmodel-set-item-data model idx (list (cons qt6:+display-role+ val)))
      (let ((idata (qt6:qabstractitemmodel-item-data model idx)))
        (check "QAbstractItemModel itemData (int -> QVariant*) roundtrip"
               (string= (qt6:qvariant-to-string (cdr (assoc qt6:+display-role+ idata)))
                        "CellText")))
      (qt6:qt-delete model))

    ;; 8. miqt_array of tuple miqt_map (QGradient stops)
    (let* ((grad (qt6:qlineargradient-new))
           (c0 (qt6:qcolor-new3 255 0 0))
           (c1 (qt6:qcolor-new3 0 0 255)))
      (qt6:qgradient-set-stops grad (list (cons 0.0d0 c0) (cons 1.0d0 c1)))
      (let ((stops (qt6:qgradient-stops grad)))
        (check "QGradient stops (array of double . QColor tuples) roundtrip"
               (and (= (length stops) 2)
                    (= (qt6:qcolor-red (cdr (first stops))) 255)
                    (= (qt6:qcolor-blue (cdr (second stops))) 255)))))

    ;; 9. Subpackages: network (tuple return), svg, qml, cbor, sql, statemachine
    (let ((pair (qt6-network:qhostaddress-parse-subnet "192.168.1.0/24")))
      (check "qt6-network QHostAddress::parseSubnet tuple return"
             (and (string= (qt6-network:qhostaddress-to-string (car pair)) "192.168.1.0")
                  (= (cdr pair) 24))))

    (let ((svg (qt6-svg:qsvgrenderer-new3 "<svg xmlns='http://www.w3.org/2000/svg' width='64' height='64'><rect width='64' height='64' fill='red'/></svg>")))
      (check "qt6-svg QSvgRenderer loads inline SVG + QObject virtbase"
             (and (qt6-svg:qsvgrenderer-is-valid svg)
                  (progn (qt6:qobject-set-object-name svg "svg-obj")
                         (string= (qt6:qobject-object-name svg) "svg-obj"))))
      (qt6:qt-delete svg))

    (let ((val (bt:join-thread
                (bt:make-thread
                 (lambda ()
                   (let* ((js (qt6-qml:qjsengine-new))
                          (res (qt6-qml:qjsengine-evaluate js "6 * 7"))
                          (n (qt6-qml:qjsvalue-to-int res)))
                     (qt6:qt-delete js)
                     n))))))
      (check "qt6-qml QJSEngine evaluates JavaScript expression"
             (= val 42)))

    (let* ((v (qt6:qvariant-new14 "cbor-hello"))
           (cv (qt6-cbor:qcborvalue-from-variant v)))
      (check "qt6-cbor QCborValue::fromVariant"
             (string= (qt6-cbor:qcborvalue-to-string cv) "cbor-hello")))

    (let ((drivers (qt6-sql:qsqldatabase-drivers)))
      (check "qt6-sql QSqlDatabase::drivers returns list"
             (listp drivers)))

    (let* ((sm (qt6-statemachine:qstatemachine-new))
           (s1 (qt6-statemachine:qstate-new3 sm)))
      (qt6-statemachine:qstate-set-initial-state sm s1)
      (check "qt6-statemachine QStateMachine + cross-package QObject virtbase"
             (>= (length (qt6:qobject-children sm)) 1))
      (qt6:qt-delete sm))

    ;; 10. Event loop + QTimer + mainthread dispatch from background thread
    (let ((timer (qt6:qtimer-new))
          (main-thread-ran nil)
          (bg-result nil))
      (qt6:qtimer-set-single-shot timer t)
      (qt6:qtimer-connect-timeout
       timer
       (lambda ()
         (let ((worker
                 (bt:make-thread
                  (lambda ()
                    (setf bg-result
                          (qt6:call-on-main-thread-wait
                           (lambda ()
                             (setf main-thread-ran (qt6:main-thread-p))
                             42)))
                    (qt6:call-on-main-thread #'qt6:qcoreapplication-quit)))))
           (declare (ignore worker)))))
      (qt6:qtimer-start timer 10)
      (let ((rc (qt6:qapplication-exec)))
        (check "Event loop + QTimer + mainthread dispatch"
               (and (= rc 0) main-thread-ran (eql bg-result 42)))))

    (format t "~%Test summary: ~d failure(s)~%" *failures*)
    (sb-ext:exit :code (if (zerop *failures*) 0 1))))

(run-all-tests)

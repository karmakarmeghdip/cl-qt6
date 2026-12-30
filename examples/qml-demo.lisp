;;;; QtQuick 6 / QML live studio example in Common Lisp
;;;;
;;;; Run from shell (blocks until window is closed):
;;;;   sbcl --load examples/qml-demo.lisp --eval '(cl-qt6-qml-demo:main)'
;;;;
;;;; Or from a live REPL (non-blocking; runs Qt on a dedicated pthread):
;;;;   (load "examples/qml-demo.lisp")
;;;;   (cl-qt6-qml-demo:start-demo)
;;;;   ;; ... interact or call (cl-qt6-qml-demo:stop-demo) when done

(eval-when (:compile-toplevel :load-toplevel :execute)
  (when (and *load-truename* (not (asdf:find-system :cl-qt6/qml nil)))
    (pushnew (truename (make-pathname :directory (butlast (pathname-directory *load-truename*))))
             asdf:*central-registry*
             :test #'equal))
  (asdf:load-system :cl-qt6/qml))

(defpackage #:cl-qt6-qml-demo
  (:use #:cl)
  (:export #:main #:start-demo #:stop-demo #:*root* #:*engine*))

(in-package #:cl-qt6-qml-demo)

(defvar *app* nil)
(defvar *engine* nil)
(defvar *root* nil)
(defvar *action* nil)
(defvar *ui-thread* nil)
(defvar *ready-lock* (bt:make-lock "qml-ready"))
(defvar *ready-cv* (bt:make-condition-variable :name "qml-ready-cv"))
(defvar *ready-info* nil)

(defparameter *qml-source* "
import QtQuick
import QtQuick.Controls.Basic
import QtQuick.Layouts
import QtQuick.Window

ApplicationWindow {
    id: win
    width: 920
    height: 580
    visible: true
    title: \"Common Lisp × QtQuick6 Live Studio\"
    color: \"#090D16\"

    property string accentColor: \"#38BDF8\"
    property string statusText: \"Connected to SBCL via cl-qt6/qml\"
    property string lispInput: \"(loop for i from 1 to 8 collect (* i i))\"
    property string evalResult: \"Ready — click 'Eval in SBCL' or mutate live from Lisp!\"
    property int evalCount: 0
    property real freqA: 3.0
    property real freqB: 4.0
    property real phase: 0.0
    property real speed: 1.0

    Timer {
        interval: 16
        running: true
        repeat: true
        onTriggered: {
            win.phase += 0.025 * win.speed
            canvas.requestPaint()
        }
    }

    Rectangle {
        anchors.fill: parent
        gradient: Gradient {
            GradientStop { position: 0.0; color: \"#0B1020\" }
            GradientStop { position: 1.0; color: \"#111827\" }
        }

        ColumnLayout {
            anchors.fill: parent
            anchors.margins: 22
            spacing: 16

            Rectangle {
                Layout.fillWidth: true
                height: 64
                radius: 14
                color: \"#161F33\"
                border.color: \"#26334D\"
                border.width: 1

                RowLayout {
                    anchors.fill: parent
                    anchors.leftMargin: 18
                    anchors.rightMargin: 18
                    spacing: 12

                    Rectangle {
                        width: 12; height: 12; radius: 6
                        color: win.accentColor
                        SequentialAnimation on opacity {
                            loops: Animation.Infinite
                            NumberAnimation { to: 0.35; duration: 900; easing.type: Easing.InOutSine }
                            NumberAnimation { to: 1.0; duration: 900; easing.type: Easing.InOutSine }
                        }
                    }

                    ColumnLayout {
                        spacing: 2
                        Text {
                            text: \"Common Lisp × QtQuick6 Live Studio\"
                            color: \"#F8FAFC\"
                            font.pixelSize: 18
                            font.bold: true
                        }
                        Text {
                            text: win.statusText
                            color: \"#94A3B8\"
                            font.pixelSize: 12
                        }
                    }

                    Item { Layout.fillWidth: true }

                    Repeater {
                        model: [\"#38BDF8\", \"#A78BFA\", \"#34D399\", \"#FB7185\", \"#FBBF24\"]
                        Rectangle {
                            width: 22; height: 22; radius: 11
                            color: modelData
                            border.color: win.accentColor === modelData ? \"#FFFFFF\" : \"transparent\"
                            border.width: 2
                            scale: ma.containsMouse ? 1.15 : 1.0
                            Behavior on scale { NumberAnimation { duration: 120 } }
                            MouseArea {
                                id: ma
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: win.accentColor = modelData
                            }
                        }
                    }
                }
            }

            RowLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                spacing: 16

                Rectangle {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Layout.preferredWidth: 1.2
                    radius: 16
                    color: \"#101728\"
                    border.color: \"#26334D\"
                    border.width: 1

                    ColumnLayout {
                        anchors.fill: parent
                        anchors.margins: 16
                        spacing: 10

                        RowLayout {
                            Layout.fillWidth: true
                            Text {
                                text: \"Harmonic Lissajous Visualizer\"
                                color: \"#E2E8F0\"
                                font.pixelSize: 14
                                font.bold: true
                            }
                            Item { Layout.fillWidth: true }
                            Text {
                                text: \"a=\" + win.freqA.toFixed(1) + \"  b=\" + win.freqB.toFixed(1)
                                color: win.accentColor
                                font.family: \"monospace\"
                                font.pixelSize: 12
                            }
                        }

                        Canvas {
                            id: canvas
                            Layout.fillWidth: true
                            Layout.fillHeight: true
                            onPaint: {
                                var ctx = getContext(\"2d\")
                                var w = width
                                var h = height
                                ctx.clearRect(0, 0, w, h)

                                ctx.strokeStyle = \"rgba(148, 163, 184, 0.08)\"
                                ctx.lineWidth = 1
                                for (var gx = 0; gx < w; gx += 40) {
                                    ctx.beginPath(); ctx.moveTo(gx, 0); ctx.lineTo(gx, h); ctx.stroke()
                                }
                                for (var gy = 0; gy < h; gy += 40) {
                                    ctx.beginPath(); ctx.moveTo(0, gy); ctx.lineTo(w, gy); ctx.stroke()
                                }

                                var cx = w / 2
                                var cy = h / 2
                                var rx = w * 0.40
                                var ry = h * 0.38

                                ctx.strokeStyle = win.accentColor
                                ctx.lineWidth = 2.5
                                ctx.beginPath()
                                var steps = 420
                                for (var i = 0; i <= steps; i++) {
                                    var t = (i / steps) * Math.PI * 2
                                    var x = cx + rx * Math.sin(win.freqA * t + win.phase)
                                    var y = cy + ry * Math.sin(win.freqB * t)
                                    if (i === 0) ctx.moveTo(x, y)
                                    else ctx.lineTo(x, y)
                                }
                                ctx.stroke()

                                var dotT = win.phase * 0.6
                                var dx = cx + rx * Math.sin(win.freqA * dotT + win.phase)
                                var dy = cy + ry * Math.sin(win.freqB * dotT)
                                ctx.fillStyle = \"#FFFFFF\"
                                ctx.beginPath()
                                ctx.arc(dx, dy, 5, 0, Math.PI * 2)
                                ctx.fill()
                            }
                        }

                        GridLayout {
                            Layout.fillWidth: true
                            columns: 2
                            columnSpacing: 12
                            rowSpacing: 4

                            Text { text: \"Freq A\"; color: \"#94A3B8\"; font.pixelSize: 12 }
                            Slider {
                                Layout.fillWidth: true
                                from: 1; to: 9; stepSize: 0.5; value: win.freqA
                                onMoved: win.freqA = value
                            }

                            Text { text: \"Freq B\"; color: \"#94A3B8\"; font.pixelSize: 12 }
                            Slider {
                                Layout.fillWidth: true
                                from: 1; to: 9; stepSize: 0.5; value: win.freqB
                                onMoved: win.freqB = value
                            }

                            Text { text: \"Speed\"; color: \"#94A3B8\"; font.pixelSize: 12 }
                            Slider {
                                Layout.fillWidth: true
                                from: 0.0; to: 3.0; stepSize: 0.1; value: win.speed
                                onMoved: win.speed = value
                            }
                        }
                    }
                }

                Rectangle {
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Layout.preferredWidth: 1.0
                    radius: 16
                    color: \"#101728\"
                    border.color: \"#26334D\"
                    border.width: 1

                    ColumnLayout {
                        anchors.fill: parent
                        anchors.margins: 16
                        spacing: 12

                        RowLayout {
                            Layout.fillWidth: true
                            Text {
                                text: \"SBCL Live Lisp Bridge\"
                                color: \"#E2E8F0\"
                                font.pixelSize: 14
                                font.bold: true
                            }
                            Item { Layout.fillWidth: true }
                            Rectangle {
                                radius: 8
                                color: \"#1E293B\"
                                implicitWidth: countLbl.implicitWidth + 14
                                implicitHeight: 24
                                Text {
                                    id: countLbl
                                    anchors.centerIn: parent
                                    text: \"Evals: \" + win.evalCount
                                    color: win.accentColor
                                    font.pixelSize: 11
                                    font.bold: true
                                }
                            }
                        }

                        Text {
                            text: \"Expression (evaluated inside live SBCL via QAction signal):\"
                            color: \"#94A3B8\"
                            font.pixelSize: 12
                        }

                        TextField {
                            id: exprField
                            Layout.fillWidth: true
                            text: win.lispInput
                            color: \"#F8FAFC\"
                            font.family: \"monospace\"
                            font.pixelSize: 13
                            selectByMouse: true
                            background: Rectangle {
                                radius: 8
                                color: \"#0B1020\"
                                border.color: exprField.activeFocus ? win.accentColor : \"#334155\"
                                border.width: 1
                            }
                            onTextChanged: win.lispInput = text
                            onAccepted: {
                                lispBridge.text = \"eval\"
                                lispBridge.trigger()
                            }
                        }

                        RowLayout {
                            Layout.fillWidth: true
                            spacing: 8

                            Button {
                                Layout.fillWidth: true
                                text: \"Eval in SBCL\"
                                contentItem: Text {
                                    text: parent.text
                                    color: \"#090D16\"
                                    font.bold: true
                                    horizontalAlignment: Text.AlignHCenter
                                    verticalAlignment: Text.AlignVCenter
                                }
                                background: Rectangle {
                                    radius: 8
                                    color: parent.pressed ? Qt.darker(win.accentColor, 1.2) : win.accentColor
                                }
                                onClicked: {
                                    lispBridge.text = \"eval\"
                                    lispBridge.trigger()
                                }
                            }

                            Button {
                                text: \"Random Orbit\"
                                contentItem: Text {
                                    text: parent.text
                                    color: \"#E2E8F0\"
                                    horizontalAlignment: Text.AlignHCenter
                                    verticalAlignment: Text.AlignVCenter
                                }
                                background: Rectangle {
                                    radius: 8
                                    color: parent.pressed ? \"#334155\" : \"#1E293B\"
                                    border.color: \"#334155\"
                                }
                                onClicked: {
                                    lispBridge.text = \"random-orbit\"
                                    lispBridge.trigger()
                                }
                            }
                        }

                        Rectangle {
                            Layout.fillWidth: true
                            Layout.fillHeight: true
                            radius: 10
                            color: \"#0B1020\"
                            border.color: \"#1E293B\"

                            ScrollView {
                                anchors.fill: parent
                                anchors.margins: 12
                                TextArea {
                                    readOnly: true
                                    wrapMode: TextArea.Wrap
                                    text: win.evalResult
                                    color: \"#A5F3FC\"
                                    font.family: \"monospace\"
                                    font.pixelSize: 13
                                    background: null
                                }
                            }
                        }

                        Text {
                            text: \"Tip: Mutate properties live via (qt6:call-on-main-thread ...) from a REPL!\"
                            color: \"#64748B\"
                            font.pixelSize: 11
                        }
                    }
                }
            }
        }
    }
}
")

(defun handle-bridge-action ()
  (let ((cmd (qt6:qaction-text *action*)))
    (cond
      ((string= cmd "random-orbit")
       (let ((a (/ (+ 2 (random 15)) 2.0d0))
             (b (/ (+ 2 (random 15)) 2.0d0)))
         (qt6:qobject-set-property *root* "freqA" (qt6:qvariant-new9 a))
         (qt6:qobject-set-property *root* "freqB" (qt6:qvariant-new9 b))
         (qt6:qobject-set-property
          *root* "statusText"
          (qt6:qvariant-new14 (format nil "SBCL generated orbit a=~,1f b=~,1f" a b)))))
      (t
       (let* ((expr (qt6:qvariant-to-string
                     (qt6:qobject-property *root* "lispInput")))
              (cnt (1+ (qt6:qvariant-to-int
                        (qt6:qobject-property *root* "evalCount"))))
              (out (handler-case
                       (let ((*package* (find-package :cl-user)))
                         (format nil "~S" (eval (read-from-string expr))))
                     (error (e)
                       (format nil "ERROR: ~A" e)))))
         (qt6:qobject-set-property *root* "evalCount" (qt6:qvariant-new4 cnt))
         (qt6:qobject-set-property *root* "evalResult" (qt6:qvariant-new14 out)))))))

(defun start-demo ()
  "Launch the QtQuick 6 demo on a dedicated pthread and return status info."
  (when (and *ui-thread* (bt:thread-alive-p *ui-thread*))
    (return-from start-demo :already-running))
  (setf *ready-info* nil)
  (setf *ui-thread*
        (bt:make-thread
         (lambda ()
           ;; QtQuick/Mesa/OpenGL performs IEEE-754 float ops that trip SBCL's default traps.
           #+sbcl (sb-int:set-floating-point-modes :traps nil)
           (handler-case
               (progn
                 (setf *app* (qt6:make-qapplication '("cl-qt6-qml-demo")))
                 ;; Delete the QQmlApplicationEngine while the event loop is still running
                 ;; so QSGRenderThread shuts down cleanly before QApplication::exec() returns.
                 (qt6:qguiapplication-set-quit-on-last-window-closed nil)
                 (setf *engine* (qt6-qml:qqmlapplicationengine-new))
                 (setf *action* (qt6:qaction-new))
                 (let ((ctx (qt6-qml:qqmlengine-root-context *engine*)))
                   (qt6-qml:qqmlcontext-set-context-property ctx "lispBridge" *action*))
                 (qt6-qml:qqmlapplicationengine-load-data *engine* *qml-source*)
                 (let ((roots (qt6-qml:qqmlapplicationengine-root-objects *engine*)))
                   (setf *root* (first roots))
                   (when *root*
                     (qt6:qaction-connect-triggered *action* #'handle-bridge-action))
                   (qt6:qguiapplication-connect-last-window-closed
                    *app*
                    (lambda ()
                      (when *engine*
                        (ignore-errors (qt6:qt-delete *engine*))
                        (setf *engine* nil))
                      (when *action*
                        (ignore-errors (qt6:qt-delete *action*))
                        (setf *action* nil))
                      (setf *root* nil)
                      (qt6:call-on-main-thread #'qt6:qcoreapplication-quit)))
                   (bt:with-lock-held (*ready-lock*)
                     (setf *ready-info*
                           (list :status (if *root* :ok :no-root)
                                 :root-count (length roots)
                                 :title (when *root*
                                          (qt6:qvariant-to-string
                                           (qt6:qobject-property *root* "title")))))
                     (bt:condition-notify *ready-cv*)))
                 (qt6:qapplication-exec))
             (error (e)
               (bt:with-lock-held (*ready-lock*)
                 (setf *ready-info* (list :status :error :message (princ-to-string e)))
                 (bt:condition-notify *ready-cv*)))))
         :name "qt6-qml-demo-ui"))
  (bt:with-lock-held (*ready-lock*)
    (loop until *ready-info* do (bt:condition-wait *ready-cv* *ready-lock*)))
  *ready-info*)

(defun stop-demo ()
  "Quit the QtQuick 6 demo event loop and join its UI thread."
  (when (and *ui-thread* (bt:thread-alive-p *ui-thread*))
    (qt6:call-on-main-thread-wait
     (lambda ()
       (when *engine*
         (ignore-errors (qt6:qt-delete *engine*))
         (setf *engine* nil))
       (when *action*
         (ignore-errors (qt6:qt-delete *action*))
         (setf *action* nil))
       (setf *root* nil)))
    (qt6:call-on-main-thread #'qt6:qcoreapplication-quit)
    (bt:join-thread *ui-thread*))
  (setf *root* nil
        *engine* nil
        *action* nil
        *ui-thread* nil)
  t)

(defun main ()
  "Entry point for standalone execution; blocks until the demo window closes."
  (start-demo)
  (when (and *ui-thread* (bt:thread-alive-p *ui-thread*))
    (bt:join-thread *ui-thread*)))

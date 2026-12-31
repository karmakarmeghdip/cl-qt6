# Build a desktop app with Qt Quick and Common Lisp

In this tutorial, QML draws a counter window and handles its layout. Common
Lisp owns the count and decides what happens when you press **Add one** or
**Reset**. You can run the finished [counter example](../examples/quick-counter)
or follow the steps to build your own.

## 1. Install the Qt Quick dependencies

Start with cl-qt6 installed on [Linux](../README.md#install-on-linux-with-sbcl)
or [macOS](../README.md#install-on-macos-with-sbcl-experimental) with SBCL.
In addition to the base Widgets dependencies, install Qt's QML development
files (`Qt6Qml.pc`) and the runtime modules `QtQuick`, `QtQuick.Controls`,
and `QtQuick.Layouts` from the same Qt installation. On Arch Linux these are
provided by `qt6-declarative`. Other distributions may package the QML imports
separately from the development headers.

In a Quicklisp-enabled SBCL:

```lisp
(ql:quickload "cl-qt6/build")
(cl-qt6.build:ensure-native :modules '(:qml))
(ql:quickload "cl-qt6/quick")
```

`cl-qt6/quick` uses the existing `:qml` native library. The first build may take
a few minutes; subsequent loads reuse it.

## 2. Describe the window in QML

Save this as `Main.qml` (the full example is
[here](../examples/quick-counter/Main.qml)):

```qml
import QtQuick
import QtQuick.Controls
import QtQuick.Layouts

ApplicationWindow {
    id: window
    width: 360
    height: 220
    visible: true
    title: qsTr("Lisp Counter")
    property int count: 0

    ColumnLayout {
        anchors.centerIn: parent
        spacing: 16

        Label {
            Layout.alignment: Qt.AlignHCenter
            text: qsTr("Count: %1").arg(window.count)
            font.pixelSize: 28
        }

        RowLayout {
            Button {
                text: qsTr("Add one")
                onClicked: lispIncrement.trigger()
            }
            Button {
                text: qsTr("Reset")
                onClicked: lispReset.trigger()
            }
        }
    }
}
```

The label's `text` is a *binding*: QML updates it whenever `window.count`
changes. The two buttons trigger named actions that Lisp will supply when it
loads the window.

## 3. Connect the buttons to Lisp

Save this as `main.lisp` next to `Main.qml`:

```lisp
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
```

`run-app` loads the QML file and exposes the actions by name. An action's
`trigger()` calls its Lisp function with an `app` handle. `:on-ready` gets the
same handle once the window is loaded, so it's a good place to publish initial
state. Use it for initialization rather than triggering Lisp actions in QML's
`Component.onCompleted`, which can run before Lisp has a root window.

## 4. Run it and make it your own

From the directory containing both files:

```sh
sbcl --load main.lisp --eval '(quick-counter:main)' --quit
```

Click **Add one** and **Reset**. Each button calls Lisp, which writes the new
count back to QML; the label updates on its own. Closing the window returns
from `run-app` with the Qt exit code.

Try adding a **Subtract one** button. Give it
`onClicked: lispDecrement.trigger()` and add a `"lispDecrement"` callback that
calls `(decf count)` and then `(update-window app)`. Changes to layout and label
formatting belong in QML; rules such as preventing negative counts belong in
the Lisp callback.

## Attach SLY to a running app

On macOS, launch from a terminal so the process's main thread runs Cocoa.
SLY evaluation runs on other threads, so attach to the app process after
starting Slynk. From a Quicklisp-enabled SBCL terminal at the repository root:

```lisp
(load "examples/quick-counter/main.lisp")
(ql:quickload "slynk")

(defvar *counter-app* nil)

(let ((port (slynk:create-server :port 4005 :interface "127.0.0.1"
                                  :style :spawn :dont-close t)))
  (unwind-protect
       (quick-counter:main :on-ready (lambda (app) (setf *counter-app* app)))
    (setf *counter-app* nil)
    (slynk:stop-server port)))
```

In Emacs, use `M-x sly-connect` with `127.0.0.1` and port `4005`. Once the
window is open, try this in SLY's REPL:

```lisp
(qt6-quick:post-to-ui
 cl-user::*counter-app*
 (lambda (app)
   (setf (qt6-quick:property app "title") "Updated from SLY")))
```

`post-to-ui` queues the function and returns immediately. It rejects new
work once shutdown starts. You can also post `#'qt6-quick:quit-app` to close
the app from SLY. This workflow also works with the Linux UI worker.

## Using the helpers in your own project

- Depend on `"cl-qt6/quick"` in your `.asd` file. Resolve the QML file with
  `asdf:system-relative-pathname` so the app can start from any working directory.
- Use `(qt6-quick:property app "name")` and `setf` for scalar properties on
  the root window: strings, booleans, integers, and floating-point numbers.
  Property and action names are case-sensitive. For other Qt types or access
  to the window's `QObject`, use `qt6-quick:root-object` with the lower-level
  bindings. The engine owns this object; don't delete it.
- Use `qt6-quick:quit-app` from a Lisp callback to close programmatically.
  Keep callbacks short: they run on the Qt UI thread. Use the app handle on
  that thread, from `:on-ready` or an action callback.
- `run-app` blocks the caller until the window closes. On macOS it runs Qt
  on the process's main thread; Linux defaults to a dedicated UI worker
  because QML can misdetect the stack bounds on SBCL's initial thread.
  Run one Qt application at a time in a Lisp image. If using the lower-level
  `cl-qt6/qml` bindings directly, mask floating-point traps with
  `qt6:disable-foreign-float-traps` on the UI thread.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| `Qt6Qml.pc is unavailable` | Install the Qt QML development package or set `PKG_CONFIG_PATH` to the Qt SDK. |
| `module "QtQuick.Controls" is not installed` | Install the QML runtime module for your Qt version. A successful C++ build doesn't install QML imports. |
| `No root object was created` | Look just above the Lisp error for the Qt diagnostic with the QML file and line number. Use a `Window` or `ApplicationWindow` as the root and set `visible: true`. |
| Qt cannot open a display | Run from a graphical Linux session. For a headless smoke test, use the `offscreen` platform and the software Qt Quick backend. |

The repository includes a headless test for the bridge and window lifecycle:

```sh
QT_QUICK_BACKEND=software sbcl --non-interactive \
  --eval '(require :asdf)' \
  --eval '(asdf:load-asd (truename "cl-qt6.asd"))' \
  --eval '(asdf:test-system "cl-qt6/quick")'
```

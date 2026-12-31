# cl-qt6

Common Lisp bindings for Qt 6, built on [MIQT](https://github.com/mappu/miqt)'s
C ABI. Use CLOS objects and Lisp callbacks to build desktop applications with
Qt Widgets, or load optional bindings for modules such as Network, QML, and SVG.

For declarative desktop UIs, see the [Qt Quick and QML tutorial](docs/qt-quick.md).

## Install on Linux with SBCL

The source release includes generated bindings. To build the native libraries
you need Git, a C++17 compiler, `pkg-config`, and Qt **6.12 or newer** with the
development files for Qt Widgets. No Go, Python, or Make is needed for this path.
On Arch Linux, the native build dependencies are `git gcc pkgconf qt6-base`.

With Quicklisp installed, clone the project into its `local-projects` directory
(adjust the path if you installed Quicklisp elsewhere):

```sh
git clone https://github.com/karmakarmeghdip/cl-qt6.git ~/quicklisp/local-projects/cl-qt6
```

```lisp
(asdf:load-system "cl-qt6/build")
(cl-qt6.build:ensure-native)
(ql:quickload "cl-qt6")
```

If you use ASDF without Quicklisp, register the checkout with
`(asdf:load-asd #P"/path/to/cl-qt6/cl-qt6.asd")` and use `(asdf:load-system "cl-qt6")`
for the last step. ASDF must be able to find `cffi`, `bordeaux-threads`, and
`trivial-garbage`.

`ensure-native` checks for missing tools and Qt development modules before
fetching the exact [MIQT commit](native/miqt-revision). It compiles the native
libraries into `$XDG_CACHE_HOME/cl-qt6/` (normally `~/.cache/cl-qt6/`). If the
libraries are already cached, the command returns without invoking Git or the
compiler. Loading the bindings only needs the cached libraries, Qt runtime
libraries, and a Qt platform plugin.

```lisp
;; Build and load an optional module.
(cl-qt6.build:ensure-native :modules '(:network :svg))
(ql:quickload '("cl-qt6/network" "cl-qt6/svg"))

;; Use a local MIQT checkout at the pinned commit, with no source download.
(cl-qt6.build:ensure-native :source-directory #P"/path/to/miqt/" :jobs 2)
```

Use `:modules :all` if you need every optional binding and have its Qt
development packages installed. Use `:force t` to rebuild cached libraries after
changing your toolchain or Qt SDK. `CXX` selects the compiler, `PKG_CONFIG_PATH`
selects a Qt SDK for the build, and `CL_QT6_QT_VARIANT` lets you keep separate
caches for different SDKs. For a non-system SDK, make sure the matching Qt
libraries are also on the runtime loader's search path. Set `CL_QT6_NATIVE_DIR`
to an absolute path to use a directory of your own for the native libraries.

## Install on macOS with SBCL (experimental)

For Apple Silicon, use an SBCL build with the recent upstream
[callback allocation fixes](https://github.com/sbcl/sbcl/commit/f806d1ccb8246421655a44ddf99d5da31a6e3c38).
Older builds can run out of static code space while loading the Qt bindings.
The [macOS workflow](.github/workflows/macos.yml) shows how to build a pinned
SBCL revision with these fixes, using Homebrew's SBCL as the bootstrap compiler.
Install the Qt QML SDK with Homebrew:

```sh
brew install pkgconf qtdeclarative
export PKG_CONFIG_PATH="$(brew --prefix qtbase)/lib/pkgconfig:$(brew --prefix qtdeclarative)/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
```

Use the same Quicklisp checkout and bootstrap steps as on Linux.
For Qt Quick, build with `:modules '(:qml)` and launch the app from the
SBCL command line so Cocoa runs on the process's main thread. See
[the SLY walkthrough](docs/qt-quick.md#attach-sly-to-a-running-app) for
interactive development.

## Open a window

```lisp
(qt6:make-qapplication '("hello-qt"))
(let ((btn (qt6:qpushbutton-new3 "Hello from Lisp!")))
  (qt6:qabstractbutton-connect-clicked btn (lambda () (format t "Clicked!~%")))
  (qt6:qwidget-show btn)
  (qt6:qapplication-exec))
```

The optional systems are `cbor`, `designer`, `multimedia`, `network`, `pdf`,
`positioning`, `printsupport`, `qml`, `spatialaudio`, `sql`, `statemachine`, `svg`,
`uiplugin`, `uitools`, `webchannel`, `webengine`, and `websockets`. Each exposes
the Lisp package `qt6-<name>` (nickname `qt6.<name>`). The `cl-qt6/all` system
loads all of them after they have been built.

## Build a Qt Quick app

`cl-qt6/quick` loads a QML window and connects its controls to Common Lisp
functions. It handles the Qt UI thread and event loop for you.

```lisp
(cl-qt6.build:ensure-native :modules '(:qml))
(ql:quickload "cl-qt6/quick")
(qt6-quick:run-app #P"/path/to/Main.qml")
```

Follow the [tutorial](docs/qt-quick.md) to build a counter with QML controls,
Lisp state, and reactive property bindings.

## Develop and test

For generation work, place this checkout at `cl-qt6/` inside a MIQT checkout.
`make generate` uses Python to regenerate the Lisp sources, C++ shims, and
native build manifest. Keep `native/miqt-revision` in sync with the upstream
commit used to generate the files. `make` and `make test` use the existing
in-tree development build.

From a standalone checkout, with the Lisp dependencies visible to ASDF:

```sh
QT_QPA_PLATFORM=offscreen sbcl --script tests/bootstrap-smoke.lisp
```

This builds or finds the native libraries and exercises Widgets, a Lisp
callback, and Qt Network without a display server.

## License

[MIT](COPYING). Qt is a separate dependency and has its own licensing terms.

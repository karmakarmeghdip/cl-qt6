(defpackage #:cl-qt6.native
  (:use #:cl)
  (:export #:project-directory #:miqt-revision #:target-manifest #:cache-root
           #:native-directory #:library-name #:library-path))

(in-package #:cl-qt6.native)

(defun project-directory ()
  (asdf:system-source-directory "cl-qt6/native"))

(defun miqt-revision ()
  (let ((revision (string-trim '(#\Space #\Tab #\Newline #\Return)
                               (uiop:read-file-string
                                (merge-pathnames "native/miqt-revision" (project-directory))))))
    (unless (and (= (length revision) 40)
                 (every (lambda (c) (digit-char-p c 16)) revision))
      (error "Invalid MIQT commit in native/miqt-revision: ~S." revision))
    revision))

(defun target-manifest ()
  (with-open-file (stream (merge-pathnames "native/targets.sexp" (project-directory)))
    (let ((*read-eval* nil))
      (read stream))))

(defun cache-root ()
  (merge-pathnames "cl-qt6/" (uiop:xdg-cache-home)))

(defun native-directory ()
  (let ((override (uiop:getenvp "CL_QT6_NATIVE_DIR")))
    (when override
      (let ((directory (uiop:ensure-directory-pathname override)))
        (unless (uiop:absolute-pathname-p directory)
          (error "CL_QT6_NATIVE_DIR must be an absolute directory: ~S." override))
        (return-from native-directory directory))))
  (let ((variant (or (uiop:getenvp "CL_QT6_QT_VARIANT") "system")))
    (unless (and (alphanumericp (char variant 0))
                 (every (lambda (c) (or (alphanumericp c) (find c "._-"))) variant))
      (error "CL_QT6_QT_VARIANT must start with a letter or digit and contain only letters, digits, dots, underscores or hyphens."))
    (merge-pathnames
     (format nil "native/~A/~A/~(~A-~A~)/~A/~A/"
             (asdf:component-version (asdf:find-system "cl-qt6"))
             (miqt-revision) (uiop:operating-system) (uiop:architecture)
             (getf (target-manifest) :profile) variant)
     (cache-root))))

(defun library-name (module)
  (format nil "libmiqt_qt6~A.~A"
          (if (string= module "base") "" (concatenate 'string "_" module))
          #+darwin "dylib" #-darwin "so"))

(defun library-path (module)
  (let* ((name (library-name module))
         (cached (merge-pathnames name (native-directory)))
         (local (merge-pathnames name (merge-pathnames "lib/" (project-directory)))))
    (cond ((or (uiop:getenvp "CL_QT6_NATIVE_DIR") (uiop:file-exists-p cached))
           (namestring cached))
          ((uiop:file-exists-p local) (namestring local))
          (t name))))

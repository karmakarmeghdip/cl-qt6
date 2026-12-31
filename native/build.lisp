(defpackage #:cl-qt6.build
  (:use #:cl)
  (:import-from #:cl-qt6.native
                #:project-directory #:miqt-revision #:target-manifest #:cache-root
                #:native-directory #:library-name)
  (:export #:ensure-native))

(in-package #:cl-qt6.build)

#+(and sbcl (or linux darwin))
(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :sb-posix))

(defparameter *miqt-url* "https://github.com/mappu/miqt.git")
(defparameter *minimum-qt-version* "6.12")

(defun run-command (command &key directory)
  (multiple-value-bind (output diagnostics status)
      (uiop:run-program command :directory directory :output :string
                               :error-output :string :ignore-error-status t)
    (unless (eql status 0)
      (error "~{~A~^ ~} exited with status ~A.~%~A~A"
             command status diagnostics output))
    (string-right-trim '(#\Newline #\Return) output)))

(defun command-works-p (command)
  (eql 0 (ignore-errors
           (nth-value 2 (uiop:run-program command :ignore-error-status t)))))

(defun requested-targets (modules)
  (let ((targets (getf (target-manifest) :targets))
        (seen (make-hash-table :test #'equal))
        (ordered nil))
    (labels ((add-target (name)
               (unless (gethash name seen)
                 (let ((target (assoc name targets :test #'equal)))
                   (unless target
                     (error "Unknown cl-qt6 module ~S. Available modules: ~{~A~^, ~}."
                            name (mapcar #'first targets)))
                   (setf (gethash name seen) t)
                   (unless (string= name "base")
                     (let* ((prefix "cl-qt6/")
                            (system (asdf:find-system (concatenate 'string prefix name))))
                       (dolist (dependency (asdf:system-depends-on system))
                         (when (and (stringp dependency)
                                    (uiop:string-prefix-p prefix dependency))
                           (add-target (subseq dependency (length prefix)))))))
                   (push target ordered)))))
      (add-target "base")
      (dolist (module (if (eq modules :all) (mapcar #'first targets) modules))
        (add-target (string-downcase (string module)))))
    (nreverse ordered)))

(defun check-prerequisites (targets compiler need-git)
  (let* ((qt-packages (remove-duplicates
                       (cons "Qt6Core"
                             (loop for target in targets
                                   append (getf (rest target) :qt-packages)))
                       :test #'equal))
         (missing nil))
    (when (and need-git (not (command-works-p '("git" "--version"))))
      (push "Git is required to fetch or verify the MIQT checkout." missing))
    (unless (command-works-p (list compiler "--version"))
      (push (format nil "C++ compiler ~S is unavailable. Install GCC or Clang, or set CXX." compiler)
            missing))
    (cond
      ((not (command-works-p '("pkg-config" "--version")))
       (push (format nil "pkg-config is required to locate the Qt development modules: ~{~A~^, ~}."
                     qt-packages)
             missing))
      (t
       (dolist (package qt-packages)
         (unless (command-works-p (list "pkg-config" "--exists" package))
           (push (format nil "~A.pc is unavailable. Install its Qt development package or set PKG_CONFIG_PATH."
                         package)
                 missing)))
       (when (and (command-works-p '("pkg-config" "--exists" "Qt6Core"))
                  (not (command-works-p
                        (list "pkg-config" (format nil "--atleast-version=~A" *minimum-qt-version*)
                              "Qt6Core"))))
         (push (format nil "Found Qt ~A; this release requires Qt ~A or newer."
                       (run-command '("pkg-config" "--modversion" "Qt6Core"))
                       *minimum-qt-version*)
               missing))))
    (when missing
      (error "Cannot build cl-qt6:~{~%  - ~A~}" (nreverse missing)))))

(defun call-with-workspace (directory function)
  (ensure-directories-exist (merge-pathnames "placeholder" directory))
  (uiop:with-temporary-file (:pathname marker :directory directory :prefix ".cl-qt6-")
    (let ((work (uiop:ensure-directory-pathname
                 (format nil "~A.work" (namestring marker)))))
      (ensure-directories-exist (merge-pathnames "placeholder" work))
      (unwind-protect (funcall function work)
        (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)))))

(defun verify-source-checkout (source revision)
  (let ((actual (run-command '("git" "rev-parse" "HEAD") :directory source)))
    (unless (string-equal actual revision)
      (error "MIQT checkout ~A is at ~A; cl-qt6 requires ~A." source actual revision)))
  (unless (zerop (length (run-command '("git" "status" "--porcelain" "--untracked-files=normal"
                                        "--" "qt6" "libmiqt") :directory source)))
    (error "MIQT checkout ~A has local changes under qt6/ or libmiqt/." source))
  source)

(defun cached-source-directory (revision)
  (merge-pathnames (format nil "sources/~A/" revision) (cache-root)))

#+(and sbcl (or linux darwin))
(defun fetch-source-checkout (destination revision)
  (call-with-workspace
   (uiop:pathname-parent-directory-pathname destination)
   (lambda (workspace)
     (format t "~&Fetching MIQT ~A from ~A.~%" revision *miqt-url*)
     (run-command '("git" "init" "--quiet") :directory workspace)
     (run-command (list "git" "fetch" "--quiet" "--no-tags" "--depth=1" *miqt-url* revision)
                  :directory workspace)
     (run-command '("git" "checkout" "--quiet" "--detach" "FETCH_HEAD") :directory workspace)
     (verify-source-checkout workspace revision)
     (handler-case
         (sb-posix:rename (namestring workspace) (namestring destination))
       (sb-posix:syscall-error (condition)
         ;; Another bootstrap may have published this commit while we were fetching.
         (unless (uiop:directory-exists-p destination)
           (error condition)))))))

(defun split-pkg-config-flags (text)
  ;; pkg-config escapes whitespace in SDK paths. Keep it in the same argv entry.
  (let ((arguments nil)
        (word (make-array 0 :element-type 'character :fill-pointer 0 :adjustable t))
        (escaped nil))
    (flet ((finish-word ()
             (when (plusp (length word))
               (push (subseq word 0) arguments)
               (setf (fill-pointer word) 0))))
      (loop for character across text
            do (cond (escaped
                      (vector-push-extend character word)
                      (setf escaped nil))
                     ((char= character #\\) (setf escaped t))
                     ((find character '(#\Space #\Tab #\Newline #\Return)) (finish-word))
                     (t (vector-push-extend character word))))
      (when escaped (error "Incomplete escape in pkg-config output: ~S." text))
      (finish-word))
    (nreverse arguments)))

(defun pkg-config-flags (option packages)
  (split-pkg-config-flags (run-command (list* "pkg-config" option packages))))

(defun upstream-sources (target source)
  (destructuring-bind (module &key modules &allow-other-keys) target
    (let* ((base-p (string= module "base"))
           (directory (merge-pathnames
                       (if base-p "qt6/" (format nil "qt6/~A/" module)) source))
           (files (if modules
                      (loop for name in modules
                            collect (merge-pathnames (format nil "gen_~A.cpp" name) directory))
                      (sort (directory (merge-pathnames "gen_*.cpp" directory))
                            #'string< :key #'namestring))))
      (unless files (error "No MIQT C++ sources found in ~A." directory))
      (if base-p
          (append files (list (merge-pathnames "qt6/mainthread/mainthread.cpp" source)))
          files))))

(defun stage-shims (module workspace)
  ;; The generated shims have relative includes into the neighboring MIQT tree.
  (let ((prefix (if (string= module "base") "csrc/" (format nil "csrc/subpkgs/~A/" module))))
    (loop for file in '("cl_callbacks.cpp" "cl_wrappers.cpp")
          for relative = (concatenate 'string prefix file)
          for destination = (merge-pathnames relative (merge-pathnames "cl-qt6/" workspace))
          do (ensure-directories-exist destination)
             (uiop:copy-file (merge-pathnames relative (project-directory)) destination)
          collect destination)))

(defun compile-sources (sources flags compiler output-directory jobs)
  (let* ((objects (loop for index from 0 below (length sources)
                        collect (merge-pathnames (format nil "~D.o" index) output-directory)))
         (work (mapcar #'cons sources objects)))
    (ensure-directories-exist (first objects))
    (loop while work
          do (let ((running nil))
               (unwind-protect
                    (progn
                      (loop repeat jobs while work
                            for (source . object) = (pop work)
                            for log = (make-pathname :type "log" :defaults object)
                            for process = (uiop:launch-program
                                           (append (list compiler) flags
                                                   (list "-c" (namestring source) "-o" (namestring object)))
                                           :output log :error-output :output)
                            do (push (list process source log) running))
                      (loop while running
                            for (process source log) = (car running)
                            for status = (uiop:wait-process process)
                            do (pop running)
                               (unless (eql status 0)
                                 (error "~A failed to compile ~A (exit ~A).~%~A"
                                        compiler source status (uiop:read-file-string log)))))
                 (dolist (job running)
                   (let ((process (first job)))
                     (when (uiop:process-alive-p process)
                       (uiop:terminate-process process :urgent t))
                     (uiop:wait-process process))))))
    objects))

(defun build-target (target source workspace destination compiler jobs)
  (destructuring-bind (module &key qt-packages cxx-flags &allow-other-keys) target
    (let* ((sources (append (upstream-sources target source) (stage-shims module workspace)))
           (cflags (append cxx-flags '("-O2" "-fPIC" "-Wno-deprecated-declarations")
                           (pkg-config-flags "--cflags" qt-packages)))
           (libs (pkg-config-flags "--libs" qt-packages))
           (staged-library (merge-pathnames (library-name module) workspace)))
      (dolist (file sources)
        (unless (uiop:file-exists-p file) (error "Missing native source file ~A." file)))
      (format t "~&Building ~A (~D C++ files).~%" (library-name module) (length sources))
      (finish-output)
      (let* ((objects (compile-sources sources cflags compiler
                                       (merge-pathnames (format nil "objects/~A/" module) workspace) jobs))
             (link-flags #+darwin (list "-dynamiclib" "-install_name"
                                        (concatenate 'string "@rpath/" (library-name module)))
                         #-darwin '("-shared" "-Wl,-z,defs")))
        (run-command (append (list compiler) link-flags (list "-o" (namestring staged-library))
                             (mapcar #'namestring objects) libs)))
      (uiop:rename-file-overwriting-target staged-library destination))))

#+(and sbcl (or linux darwin))
(defun build-targets (targets source destination compiler jobs)
  (call-with-workspace
   destination
   (lambda (workspace)
     (let ((links nil))
       (unwind-protect
            (progn
              (dolist (directory '("qt6" "libmiqt"))
                (let ((link (merge-pathnames directory workspace)))
                  (sb-posix:symlink
                   (namestring (merge-pathnames (format nil "~A/" directory) source))
                   (namestring link))
                  (push link links)))
              (dolist (target targets)
                (build-target target source workspace
                              (merge-pathnames (library-name (first target)) destination)
                              compiler jobs)))
         (dolist (link links)
           (sb-posix:unlink (namestring link))))))))

#+(and sbcl (or linux darwin))
(defun ensure-native (&key modules source-directory (jobs 4) force)
  "Return paths to the base native library and any requested MODULES.
MODULES is a list of names (e.g. (:NETWORK)) or :ALL. Missing libraries
are built from pinned MIQT sources. SOURCE-DIRECTORY can point to a clean
local checkout at the required commit, avoiding the fetch. FORCE rebuilds."
  (check-type jobs (integer 1))
  (let* ((targets (requested-targets modules))
         (destination (native-directory))
         (paths (loop for target in targets
                      collect (merge-pathnames (library-name (first target)) destination)))
         (needed (loop for target in targets for path in paths
                       when (or force (not (uiop:file-exists-p path))) collect target)))
    (when needed
      (let* ((revision (miqt-revision))
             (cached-source (cached-source-directory revision))
             (source (if source-directory
                         (merge-pathnames (uiop:ensure-directory-pathname source-directory)
                                          (uiop:getcwd))
                         cached-source))
             (compiler (or (uiop:getenvp "CXX") "c++")))
        (check-prerequisites needed compiler
                             (or source-directory (not (uiop:directory-exists-p cached-source))))
        (cond (source-directory (verify-source-checkout source revision))
              ((not (uiop:directory-exists-p cached-source))
               (fetch-source-checkout cached-source revision)))
        (build-targets needed source destination compiler jobs)))
    paths))

#-(and sbcl (or linux darwin))
(defun ensure-native (&rest options)
  (declare (ignore options))
  (error "The cl-qt6 native builder currently supports SBCL on Linux and macOS."))

(in-package #:qt6-ffi)

(cffi:defcstruct miqt-string
  (len :size)
  (data :pointer))

(cffi:defcstruct miqt-array
  (len :size)
  (data :pointer))

(cffi:defcstruct miqt-map
  (len :size)
  (keys :pointer)
  (values :pointer))

(in-package #:qt6)

(defun %load-miqt-library (module)
  (let ((path (cl-qt6.native:library-path module)))
    (handler-case (cffi:load-foreign-library path)
      (cffi:load-foreign-library-error (condition)
        (error "Unable to load ~A: ~A~%~
                Install matching Qt runtime libraries, or load ASDF system ~S and run ~A."
               path condition "cl-qt6/build"
               (if (string= module "base")
                   "(cl-qt6.build:ensure-native)"
                   (format nil "(cl-qt6.build:ensure-native :modules '(:~A))" module)))))))

(%load-miqt-library "base")

;;; Base CLOS wrapper for all Qt6 C++ objects
(defclass <qt-object> ()
  ((ptr :initarg :ptr :accessor qt-ptr :initform (cffi:null-pointer))
   (base-ptrs :accessor qt-base-ptrs :initform nil)))

(defun qt-null-p (obj)
  (or (null obj)
      (and (typep obj '<qt-object>)
           (cffi:null-pointer-p (qt-ptr obj)))
      (and (cffi:pointerp obj)
           (cffi:null-pointer-p obj))))

(defgeneric qt-delete (obj)
  (:documentation "Explicitly delete the underlying C++ Qt object."))

(defmethod qt-delete ((obj null)) nil)

(defmacro with-qt-object ((var expr) &body body)
  "Bind VAR to EXPR and ensure QT-DELETE is called on unwind."
  `(let ((,var ,expr))
     (unwind-protect
          (progn ,@body)
       (when ,var (qt-delete ,var)))))

;;; Thread-safe callback handle registry & safe foreign callback guard
(defvar *callback-lock* (bt:make-lock "qt6-callback-registry"))
(defvar *callback-table* (make-hash-table :test 'eql))
(defvar *next-callback-id* 1)

(defvar *callback-error-handler* nil
  "Optional function (lambda (condition) ...) invoked if a Lisp callback errors inside Qt.
When NIL, the condition is printed to *ERROR-OUTPUT* and a safe fallback value is returned
so the foreign C++ stack is never unwound across.")

(defun invoke-lisp-callback (id default-val thunk)
  (let ((fn (lookup-callback id)))
    (if (null fn)
        default-val
        (block cb
          (handler-bind
              ((error (lambda (c)
                        (if *callback-error-handler*
                            (funcall *callback-error-handler* c)
                            (format *error-output* "~&[cl-qt6] Unhandled error in Qt callback ~d: ~a~%" id c))
                        (return-from cb default-val))))
            (funcall thunk fn))))))

(defun register-callback (fn)
  (bt:with-lock-held (*callback-lock*)
    (let ((id *next-callback-id*))
      (incf *next-callback-id*)
      (setf (gethash id *callback-table*) fn)
      id)))

(defun unregister-callback (id)
  (bt:with-lock-held (*callback-lock*)
    (remhash id *callback-table*)))

(defun lookup-callback (id)
  (bt:with-lock-held (*callback-lock*)
    (gethash id *callback-table*)))

(defvar *object-callbacks* (make-hash-table :test 'eql)
  "Maps raw QObject pointer address -> list of callback IDs for cleanup on QObject::destroyed.")

(defun track-object-callback (obj-ptr handle)
  "Associate callback HANDLE with raw pointer OBJ-PTR and schedule cleanup when destroyed."
  (when (and obj-ptr (not (cffi:null-pointer-p obj-ptr)))
    (let* ((addr (cffi:pointer-address obj-ptr))
           (need-hook nil))
      (bt:with-lock-held (*callback-lock*)
        (unless (gethash addr *object-callbacks*)
          (setf need-hook t))
        (push handle (gethash addr *object-callbacks*)))
      (when (and need-hook (fboundp 'qobject-connect-destroyed))
        (let ((destroy-handle nil))
          (setf destroy-handle
                (funcall 'qobject-connect-destroyed
                         obj-ptr
                         (lambda ()
                           (let ((ids nil))
                             (bt:with-lock-held (*callback-lock*)
                               (setf ids (gethash addr *object-callbacks*))
                               (remhash addr *object-callbacks*))
                             (dolist (cid ids)
                               (unregister-callback cid))
                             (when destroy-handle
                               (unregister-callback destroy-handle)))))))))))

;;; miqt_string marshalling helpers
(defun miqt-string-ptr->lisp (ms-ptr &key free-data)
  (let ((len (cffi:foreign-slot-value ms-ptr '(:struct qt6-ffi:miqt-string) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ms-ptr '(:struct qt6-ffi:miqt-string) 'qt6-ffi:data)))
    (unwind-protect
         (if (or (zerop len) (cffi:null-pointer-p data))
             ""
             (cffi:foreign-string-to-lisp data :count len :encoding :utf-8))
      (when (and free-data (not (cffi:null-pointer-p data)))
        (qt6-ffi:miqt-cl-free data)))))

(defun lisp->miqt-string-ptr (str ms-ptr)
  (let ((s (or str "")))
    (cffi:with-foreign-string ((tmp byte-len) s :encoding :utf-8)
      (let* ((len (max 0 (1- byte-len)))
             (buf (if (zerop len) (cffi:null-pointer) (qt6-ffi:miqt-cl-alloc len))))
        (when (plusp len)
          (dotimes (i len)
            (setf (cffi:mem-aref buf :uint8 i) (cffi:mem-aref tmp :uint8 i))))
        (setf (cffi:foreign-slot-value ms-ptr '(:struct qt6-ffi:miqt-string) 'qt6-ffi:len) len
              (cffi:foreign-slot-value ms-ptr '(:struct qt6-ffi:miqt-string) 'qt6-ffi:data) buf)))))

(defmacro with-miqt-string-input ((data-var len-var str-expr) &body body)
  (let ((s (gensym "STR"))
        (slen (gensym "SLEN")))
    `(let ((,s (or ,str-expr "")))
       (cffi:with-foreign-string ((,data-var ,slen) ,s :encoding :utf-8)
         (let ((,len-var (max 0 (1- ,slen))))
           ,@body)))))

(defmacro with-nullable-cstr ((var expr) &body body)
  (let ((v (gensym "V")))
    `(let ((,v ,expr))
       (if (null ,v)
           (let ((,var (cffi:null-pointer))) ,@body)
           (cffi:with-foreign-string (,var ,v :encoding :utf-8)
             ,@body)))))

;;; miqt_array marshalling helpers
(defun miqt-array-ptrs->list (ma-ptr elem-wrapper)
  (let ((len (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data)))
    (when (or (zerop len) (cffi:null-pointer-p data))
      (return-from miqt-array-ptrs->list nil))
    (loop for i below len
          collect (funcall elem-wrapper (cffi:mem-aref data :pointer i)))))

(defun %miqt-array-prim->list (ma-ptr ctype)
  (let ((len (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data)))
    (when (or (zerop len) (cffi:null-pointer-p data))
      (return-from %miqt-array-prim->list nil))
    (loop for i below len
          collect (cffi:mem-aref data ctype i))))

(defun miqt-array-ints->list (ma-ptr) (%miqt-array-prim->list ma-ptr :int))
(defun miqt-array-uints->list (ma-ptr) (%miqt-array-prim->list ma-ptr :uint))
(defun miqt-array-uint16s->list (ma-ptr) (%miqt-array-prim->list ma-ptr :uint16))
(defun miqt-array-doubles->list (ma-ptr) (%miqt-array-prim->list ma-ptr :double))

(defun miqt-array-strings->list (ma-ptr)
  (let ((len (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data))
        (sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string))))
    (when (or (zerop len) (cffi:null-pointer-p data))
      (return-from miqt-array-strings->list nil))
    (loop for i below len
          for elem = (cffi:inc-pointer data (* i sz))
          collect (miqt-string-ptr->lisp elem :free-data nil))))

(defun free-miqt-string-array (ma-ptr)
  (let ((len (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data))
        (sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string))))
    (unless (cffi:null-pointer-p data)
      (dotimes (i len)
        (let* ((elem (cffi:inc-pointer data (* i sz)))
               (sdata (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-string) 'qt6-ffi:data)))
          (unless (cffi:null-pointer-p sdata)
            (qt6-ffi:miqt-cl-free sdata))))
      (qt6-ffi:miqt-cl-free data))))

(defmacro with-miqt-ptr-array ((var seq-expr ptr-fn) &body body)
  (let ((items (gensym "ITEMS")) (n (gensym "N")) (buf (gensym "BUF")) (i (gensym "I")))
    `(let* ((,items (coerce ,seq-expr 'list))
            (,n (length ,items))
            (,buf (if (zerop ,n) (cffi:null-pointer) (cffi:foreign-alloc :pointer :count ,n))))
       (unwind-protect
            (progn
              (loop for ,i from 0 for item in ,items
                    do (setf (cffi:mem-aref ,buf :pointer ,i) (funcall ,ptr-fn item)))
              (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-array))
                (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len) ,n
                      (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data) ,buf)
                ,@body))
         (unless (cffi:null-pointer-p ,buf)
           (cffi:foreign-free ,buf))))))

(defmacro %with-miqt-prim-array ((var seq-expr ctype &optional coerce-fn) &body body)
  (let ((items (gensym "ITEMS")) (n (gensym "N")) (buf (gensym "BUF")) (i (gensym "I")))
    `(let* ((,items (coerce ,seq-expr 'list))
            (,n (length ,items))
            (,buf (if (zerop ,n) (cffi:null-pointer) (cffi:foreign-alloc ,ctype :count ,n))))
       (unwind-protect
            (progn
              (loop for ,i from 0 for item in ,items
                    do (setf (cffi:mem-aref ,buf ,ctype ,i)
                             ,(if coerce-fn `(funcall ,coerce-fn item) 'item)))
              (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-array))
                (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len) ,n
                      (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data) ,buf)
                ,@body))
         (unless (cffi:null-pointer-p ,buf)
           (cffi:foreign-free ,buf))))))

(defmacro with-miqt-int-array ((var seq-expr) &body body)
  `(%with-miqt-prim-array (,var ,seq-expr :int) ,@body))

(defmacro with-miqt-uint-array ((var seq-expr) &body body)
  `(%with-miqt-prim-array (,var ,seq-expr :uint) ,@body))

(defmacro with-miqt-uint16-array ((var seq-expr) &body body)
  `(%with-miqt-prim-array (,var ,seq-expr :uint16) ,@body))

(defmacro with-miqt-double-array ((var seq-expr) &body body)
  `(%with-miqt-prim-array (,var ,seq-expr :double (lambda (x) (coerce x 'double-float))) ,@body))

(defmacro with-miqt-string-array ((var seq-expr) &body body)
  (let ((items (gensym "ITEMS")) (n (gensym "N")) (sz (gensym "SZ")) (buf (gensym "BUF")) (i (gensym "I")))
    `(let* ((,items (coerce ,seq-expr 'list))
            (,n (length ,items))
            (,sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string)))
            (,buf (if (zerop ,n) (cffi:null-pointer) (qt6-ffi:miqt-cl-alloc (* ,n ,sz)))))
       (unwind-protect
            (progn
              (loop for ,i from 0 for item in ,items
                    do (lisp->miqt-string-ptr item (cffi:inc-pointer ,buf (* ,i ,sz))))
              (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-array))
                (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len) ,n
                      (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data) ,buf)
                ,@body))
         (unless (cffi:null-pointer-p ,buf)
           (dotimes (,i ,n)
             (let* ((elem (cffi:inc-pointer ,buf (* ,i ,sz)))
                    (sdata (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-string) 'qt6-ffi:data)))
               (unless (cffi:null-pointer-p sdata)
                 (qt6-ffi:miqt-cl-free sdata))))
           (qt6-ffi:miqt-cl-free ,buf))))))

;;; miqt_map and tuple marshalling helpers
;;; Descriptor KIND is one of: :int, :double, :string, or (:ptr wrap-fn ptr-fn)
(defun %read-map-slot (arr-ptr idx kind)
  (cond
    ((eq kind :int) (cffi:mem-aref arr-ptr :int idx))
    ((eq kind :double) (cffi:mem-aref arr-ptr :double idx))
    ((eq kind :string)
     (let ((sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string))))
       (miqt-string-ptr->lisp (cffi:inc-pointer arr-ptr (* idx sz)) :free-data nil)))
    ((and (consp kind) (eq (car kind) :ptr))
     (let ((wrap-fn (second kind)))
       (funcall wrap-fn (cffi:mem-aref arr-ptr :pointer idx))))
    (t (cffi:mem-aref arr-ptr :pointer idx))))

(defun %alloc-map-array (items kind)
  (let ((n (length items)))
    (when (zerop n)
      (return-from %alloc-map-array (cffi:null-pointer)))
    (cond
      ((eq kind :int)
       (let ((buf (cffi:foreign-alloc :int :count n)))
         (loop for i from 0 for x in items do (setf (cffi:mem-aref buf :int i) x))
         buf))
      ((eq kind :double)
       (let ((buf (cffi:foreign-alloc :double :count n)))
         (loop for i from 0 for x in items do (setf (cffi:mem-aref buf :double i) (coerce x 'double-float)))
         buf))
      ((eq kind :string)
       (let* ((sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string)))
              (buf (qt6-ffi:miqt-cl-alloc (* n sz))))
         (loop for i from 0 for x in items
               do (lisp->miqt-string-ptr x (cffi:inc-pointer buf (* i sz))))
         buf))
      ((and (consp kind) (eq (car kind) :ptr))
       (let ((ptr-fn (third kind))
             (buf (cffi:foreign-alloc :pointer :count n)))
         (loop for i from 0 for x in items do (setf (cffi:mem-aref buf :pointer i) (funcall ptr-fn x)))
         buf))
      (t
       (let ((buf (cffi:foreign-alloc :pointer :count n)))
         (loop for i from 0 for x in items do (setf (cffi:mem-aref buf :pointer i) x))
         buf)))))

(defun %free-map-array (buf n kind &key use-cl-free)
  (unless (cffi:null-pointer-p buf)
    (when (eq kind :string)
      (let ((sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-string))))
        (dotimes (i n)
          (let* ((elem (cffi:inc-pointer buf (* i sz)))
                 (sdata (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-string) 'qt6-ffi:data)))
            (unless (cffi:null-pointer-p sdata)
              (qt6-ffi:miqt-cl-free sdata))))))
    (if (or use-cl-free (eq kind :string))
        (qt6-ffi:miqt-cl-free buf)
        (cffi:foreign-free buf))))

(defun free-miqt-map (mm-ptr key-kind val-kind)
  (let ((len (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:len))
        (ks (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys))
        (vs (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values)))
    (%free-map-array ks len key-kind :use-cl-free t)
    (%free-map-array vs len val-kind :use-cl-free t)))

(defun miqt-map->alist (mm-ptr key-kind val-kind &key free)
  (let ((len (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:len))
        (ks (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys))
        (vs (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values)))
    (unwind-protect
         (if (or (zerop len) (cffi:null-pointer-p ks) (cffi:null-pointer-p vs))
             nil
             (loop for i below len
                   collect (cons (%read-map-slot ks i key-kind)
                                 (%read-map-slot vs i val-kind))))
      (when free (free-miqt-map mm-ptr key-kind val-kind)))))

(defun miqt-tuple->cons (mm-ptr first-kind second-kind &key free)
  (let ((ks (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys))
        (vs (cffi:foreign-slot-value mm-ptr '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values)))
    (unwind-protect
         (cons (%read-map-slot ks 0 first-kind)
               (%read-map-slot vs 0 second-kind))
      (when free
        (unless (cffi:null-pointer-p ks) (%free-map-array ks 1 first-kind :use-cl-free t))
        (unless (cffi:null-pointer-p vs) (%free-map-array vs 1 second-kind :use-cl-free t))))))

(defun miqt-array-tuples->list (ma-ptr first-kind second-kind &key free)
  (let ((len (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len))
        (data (cffi:foreign-slot-value ma-ptr '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data))
        (sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-map))))
    (unwind-protect
         (if (or (zerop len) (cffi:null-pointer-p data))
             nil
             (loop for i below len
                   for elem = (cffi:inc-pointer data (* i sz))
                   collect (miqt-tuple->cons elem first-kind second-kind :free free)))
      (when (and free (not (cffi:null-pointer-p data)))
        (qt6-ffi:miqt-cl-free data)))))

(defun %map-input->pairs (map-obj)
  (etypecase map-obj
    (null nil)
    (list map-obj)
    (hash-table
     (let ((pairs nil))
       (maphash (lambda (k v) (push (cons k v) pairs)) map-obj)
       (nreverse pairs)))))

(defmacro with-miqt-map ((var map-expr key-kind val-kind) &body body)
  (let ((pairs (gensym "PAIRS")) (n (gensym "N"))
        (kbuf (gensym "KBUF")) (vbuf (gensym "VBUF"))
        (kk (gensym "KK")) (vk (gensym "VK")))
    `(let* ((,pairs (%map-input->pairs ,map-expr))
            (,n (length ,pairs))
            (,kk ,key-kind)
            (,vk ,val-kind)
            (,kbuf (%alloc-map-array (mapcar #'car ,pairs) ,kk))
            (,vbuf (%alloc-map-array (mapcar #'cdr ,pairs) ,vk)))
       (unwind-protect
            (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-map))
              (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:len) ,n
                    (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys) ,kbuf
                    (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values) ,vbuf)
              ,@body)
         (%free-map-array ,kbuf ,n ,kk)
         (%free-map-array ,vbuf ,n ,vk)))))

(defmacro with-miqt-tuple ((var pair-expr first-kind second-kind) &body body)
  (let ((p (gensym "PAIR")) (fk (gensym "FK")) (sk (gensym "SK"))
        (kbuf (gensym "KBUF")) (vbuf (gensym "VBUF")))
    `(let* ((,p ,pair-expr)
            (,fk ,first-kind)
            (,sk ,second-kind)
            (,kbuf (%alloc-map-array (list (car ,p)) ,fk))
            (,vbuf (%alloc-map-array (list (cdr ,p)) ,sk)))
       (unwind-protect
            (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-map))
              (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:len) 1
                    (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys) ,kbuf
                    (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values) ,vbuf)
              ,@body)
         (%free-map-array ,kbuf 1 ,fk)
         (%free-map-array ,vbuf 1 ,sk)))))

(defmacro with-miqt-tuple-array ((var seq-expr first-kind second-kind) &body body)
  (let ((items (gensym "ITEMS")) (n (gensym "N")) (sz (gensym "SZ"))
        (buf (gensym "BUF")) (fk (gensym "FK")) (sk (gensym "SK"))
        (allocs (gensym "ALLOCS")) (i (gensym "I")))
    `(let* ((,items (coerce ,seq-expr 'list))
            (,n (length ,items))
            (,fk ,first-kind)
            (,sk ,second-kind)
            (,sz (cffi:foreign-type-size '(:struct qt6-ffi:miqt-map)))
            (,buf (if (zerop ,n) (cffi:null-pointer) (qt6-ffi:miqt-cl-alloc (* ,n ,sz))))
            (,allocs nil))
       (unwind-protect
            (progn
              (loop for ,i from 0 for item in ,items
                    for elem = (cffi:inc-pointer ,buf (* ,i ,sz))
                    for kb = (%alloc-map-array (list (car item)) ,fk)
                    for vb = (%alloc-map-array (list (cdr item)) ,sk)
                    do (push (cons kb vb) ,allocs)
                       (setf (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-map) 'qt6-ffi:len) 1
                             (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-map) 'qt6-ffi:keys) kb
                             (cffi:foreign-slot-value elem '(:struct qt6-ffi:miqt-map) 'qt6-ffi:values) vb))
              (cffi:with-foreign-object (,var '(:struct qt6-ffi:miqt-array))
                (setf (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:len) ,n
                      (cffi:foreign-slot-value ,var '(:struct qt6-ffi:miqt-array) 'qt6-ffi:data) ,buf)
                ,@body))
         (dolist (ab ,allocs)
           (%free-map-array (car ab) 1 ,fk)
           (%free-map-array (cdr ab) 1 ,sk))
         (unless (cffi:null-pointer-p ,buf)
           (qt6-ffi:miqt-cl-free ,buf))))))

;;; QApplication ergonomic constructor (Qt retains argc/argv pointers for app lifetime)
(defvar *qapp-argc-ptr* nil)
(defvar *qapp-argv-ptr* nil)

;;; Floating-point trap masking for foreign C/C++ libraries (Qt6, fontconfig, pango, Mesa)
(defun disable-foreign-float-traps ()
  "Mask floating-point traps on the current thread so Qt6 and its helper
pthreads (e.g. fontconfig/pango) inherit standard IEEE-754 masked MXCSR
and do not raise SIGFPE on normal C/C++ float overflows or NaNs."
  #+sbcl (sb-int:set-floating-point-modes :traps nil)
  nil)

(defun make-qapplication (&optional (args (or (uiop:raw-command-line-arguments) (list "cl-qt6"))))
  "Construct a QApplication from a list of CLI argument strings."
  (disable-foreign-float-traps)
  (let* ((argv-list (if (null args) (list "cl-qt6") args))
         (n (length argv-list))
         (argc-ptr (cffi:foreign-alloc :int :initial-element n))
         (argv-ptr (cffi:foreign-alloc :pointer :count n)))
    (loop for i from 0
          for s in argv-list
          do (setf (cffi:mem-aref argv-ptr :pointer i)
                   (cffi:foreign-string-alloc s :encoding :utf-8)))
    (setf *qapp-argc-ptr* argc-ptr
          *qapp-argv-ptr* argv-ptr)
    (qapplication-new argc-ptr argv-ptr)))

;;; Mainthread dispatch support (for SLIME/SLY / background threads)
(defvar *mainthread-cb-registered* nil)

(cffi:defcallback %mainthread-exec-cb :void ((handle :intptr))
  (unwind-protect
       (invoke-lisp-callback handle nil #'funcall)
    (unregister-callback handle)))

(defun %ensure-mainthread-cb ()
  (unless *mainthread-cb-registered*
    (qt6-ffi:miqt-set-cb-mainthread-exec-handle (cffi:callback %mainthread-exec-cb))
    (setf *mainthread-cb-registered* t)))

(defun main-thread-p ()
  (/= 0 (qt6-ffi:mainthread-is-current)))

(defun %schedule-on-main-thread (fn)
  (%ensure-mainthread-cb)
  (let ((handle (register-callback fn)))
    (qt6-ffi:mainthread-exec handle)
    handle))

(defun call-on-main-thread (fn)
  "Schedule FN to run asynchronously on the Qt main thread."
  (%schedule-on-main-thread fn)
  nil)

(defun call-on-main-thread-wait (fn)
  "Run FN on the Qt main thread and wait for its return values."
  (if (main-thread-p)
      (funcall fn)
      (let ((lock (bt:make-lock "qt6-mainthread-wait"))
            (cv (bt:make-condition-variable :name "qt6-mainthread-cv"))
            (done nil)
            (results nil)
            (err nil))
        (call-on-main-thread
         (lambda ()
           (unwind-protect
                (handler-case
                    (setf results (multiple-value-list (funcall fn)))
                  (error (e) (setf err e)))
             (bt:with-lock-held (lock)
               (setf done t)
               (bt:condition-notify cv)))))
        (bt:with-lock-held (lock)
          (loop until done do (bt:condition-wait cv lock)))
        (when err (error err))
        (values-list results))))

(in-package #:asdf-python)

;;; One ASDF component per set of Python requirements:
;;;
;;;   (defsystem "foo"
;;;     :defsystem-depends-on ("asdf-python")
;;;     :serial t
;;;     :components ((:python-requirements "python" :packages ("numpy>=2" "music21"))
;;;                  (:file "package")
;;;                  (:file "wrapper")))
;;;
;;; At LOAD-OP it makes sure the venv exists and holds the packages, so the
;;; files after it can use Python at compile time (py4cl2's defpymodule).

(defclass python-requirements (asdf:component)
  ((packages :initarg :packages :initform nil :reader python-requirements-packages
             :documentation "Requirement strings, as pip takes them: \"numpy>=2\",
\"pkg @ git+https://...\", a wheel path.")
   (files :initarg :files :initarg :file :initform nil
          :documentation "requirements.txt files (one string or a list), relative to
the component's parent directory.")
   (venv :initarg :venv :initform nil
         :documentation "Venv for this component: a name under VENV-ROOT, a path, or
:SYSTEM for <system>/.venv/. *VENV* and $ASDF_PYTHON_VENV override it.
NIL: \"default\", shared with every other system.")
   (lock :initarg :lock :initform nil
         :documentation "A lock file (pylock.toml) to install instead of :PACKAGES / :FILE, relative
to the system. It installs alone, so its default venv is one named after the
component (\"<system>--<name>\"), not the shared one.")
   (python-version :initarg :python-version :initform nil
                   :reader python-requirements-python-version
                   :documentation "Python version of the venv: \"3.14\", \"3.14t\" (free-threaded).
*PYTHON-VERSION* and $ASDF_PYTHON_VERSION override it. NIL: any.")
   (optional :initarg :optional :initform nil :reader python-requirements-optional-p
             :documentation "T: a failure warns (PYTHON-REQUIREMENTS-MISSING) and the
system loads without Python.")
   (resolved-venv :initform nil :accessor python-requirements-venv
                  :documentation "Directory the last LOAD-OP used, or NIL."))
  (:documentation "Python packages a system installs into a shared venv at ASDF load."))

;;; ASDF resolves (:python-requirements ...) through ASDF/INTERFACE, as
;;; asdf-native does for :native-library.
(setf (find-class (intern (symbol-name '#:python-requirements) '#:asdf/interface))
      (find-class 'python-requirements))

(define-condition python-requirements-missing (warning)
  ((component :initarg :component :reader python-requirements-missing-component)
   (cause :initarg :cause :reader python-requirements-missing-cause))
  (:report (lambda (c s)
             (let ((comp (python-requirements-missing-component c)))
               (format s "Optional Python requirements ~A of system ~A not available; loading without them.~%  ~A"
                       (asdf:component-name comp)
                       (asdf:component-name (asdf:component-system comp))
                       (python-requirements-missing-cause c))))))

(defun python-requirements-owner (c)
  "Record key of C: \"<system>/<component path>\"."
  (format nil "~{~A~^/~}" (asdf:component-find-path c)))

(defun python-requirements-files (c)
  "Absolute requirement file pathnames of C."
  (let ((base (asdf:component-pathname (asdf:component-parent c))))
    (mapcar (lambda (f)
              (let ((p (uiop:parse-unix-namestring f :want-relative nil)))
                (if (or (uiop:absolute-pathname-p p) (null base)) p (merge-pathnames p base))))
            (uiop:ensure-list (slot-value c 'files)))))

(defun python-requirements-lock-file (c)
  "Absolute pathname of C's lock file, or NIL."
  (let ((lock (slot-value c 'lock))
        (base (asdf:component-pathname (asdf:component-parent c))))
    (when lock
      (let ((p (uiop:parse-unix-namestring lock)))
        (if (or (uiop:absolute-pathname-p p) (null base)) p (merge-pathnames p base))))))

(defun %component-venv (c)
  "Venv directory C uses now."
  (if (or *venv* (%env "ASDF_PYTHON_VENV"))
      (venv-directory)
      (let ((v (slot-value c 'venv)))
        (venv-directory
         (cond ((eq v :system)
                (merge-pathnames ".venv/" (asdf:system-source-directory (asdf:component-system c))))
               (v)
               ;; A lock installs alone.
               ((slot-value c 'lock) (%owner-file-name (python-requirements-owner c)))
               (t nil))))))

(defun %component-python-version (c)
  "Python version C asks for now: *PYTHON-VERSION*, $ASDF_PYTHON_VERSION, its own, or NIL."
  (or (%python-version-setting) (python-requirements-python-version c)))

(defun %ensure (c)
  "→ the venv C's requirements went to (the split one, after a split)."
  (setf (python-requirements-venv c)
        (values (install-requirements (python-requirements-packages c)
                                      :files (python-requirements-files c)
                                      :lock (python-requirements-lock-file c)
                                      :venv (%component-venv c)
                                      :owner (python-requirements-owner c)
                                      :python-version (%component-python-version c)))))

(defun ensure-python-requirements (c)
  "Make sure C's venv exists and holds its requirements. → venv directory, or
NIL when C is :OPTIONAL and that failed (warning PYTHON-REQUIREMENTS-MISSING)."
  (if (python-requirements-optional-p c)
      (handler-case (%ensure c)
        (asdf-python-error (e)
          (warn 'python-requirements-missing :component c :cause e)
          nil))
      (%ensure c)))

;;; ASDF plumbing: nothing to compile and no output files. LOAD-OP's input
;;; is the component's install record, so the files after it recompile only
;;; when its requirements change. Fresh images redo LOAD-OP, which is a
;;; record comparison once installed.

(defmethod asdf:component-relative-pathname ((c python-requirements)) nil)
(defmethod asdf:input-files ((o asdf:operation) (c python-requirements)) nil)
(defun %stamp-files (c)
  (let* ((owner (python-requirements-owner c))
         (path (%record-file (requirements-venv owner (%component-venv c)) owner)))
    (and (uiop:probe-file* path) (list path))))
(defmethod asdf:input-files ((o asdf:load-op) (c python-requirements)) (%stamp-files c))
(defmethod asdf:input-files ((o asdf:load-source-op) (c python-requirements)) (%stamp-files c))
(defmethod asdf:output-files ((o asdf:operation) (c python-requirements)) (values nil t))
(defmethod asdf:perform ((o asdf:compile-op) (c python-requirements)) nil)
(defmethod asdf:perform ((o asdf:load-op) (c python-requirements)) (ensure-python-requirements c))
(defmethod asdf:perform ((o asdf:load-source-op) (c python-requirements)) (ensure-python-requirements c))

(defun system-python-requirements (system)
  "SYSTEM's :PYTHON-REQUIREMENTS components, in order, nested modules included."
  (%requirements-components (asdf:find-system system)))

(defun %requirements-components (component)
  (if (typep component 'python-requirements)
      (list component)
      (when (typep component 'asdf:parent-component)
        (loop for child in (asdf:component-children component)
              append (%requirements-components child)))))

(defun system-venv (system &optional name)
  "Venv directory of SYSTEM's :PYTHON-REQUIREMENTS component NAME (default:
the first one): where it was installed, or where it would go now. For a
wrapper: (VENV-PYTHON (SYSTEM-VENV \"foo\"))."
  (let* ((sys (asdf:find-system system))
         (c (if name
                (find name (%requirements-components sys)
                      :key #'asdf:component-name :test #'string=)
                (first (%requirements-components sys)))))
    (unless c
      (%fail "System ~A has no :python-requirements component~@[ named ~A~]." system name))
    (or (python-requirements-venv c)
        (requirements-venv (python-requirements-owner c) (%component-venv c)))))

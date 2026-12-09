(in-package #:asdf-python)

;;; A Python venv that Lisp systems share, with each system's requirements
;;; installed into it. Uses only ASDF/UIOP; it knows nothing of any wrapper
;;; (py4cl2, py4cl2-cffi, ...): they ask for VENV-PYTHON or VENV-PYTHON-INFO.

;;; Settings. Each NIL special falls back to an environment variable, then
;;; to a default, read when the venv is used: bind them around LOAD-SYSTEM.

(defvar *venv* nil
  "Venv to use: a name (a directory under VENV-ROOT) or a directory pathname.
Overrides a component's :VENV. NIL: $ASDF_PYTHON_VENV, then the component's
:VENV, then \"default\".")

(defvar *venv-root* nil
  "Directory holding named venvs. NIL: $ASDF_PYTHON_VENV_ROOT, then
$XDG_CACHE_HOME/common-lisp/asdf-python/venvs/.")

(defvar *python* nil
  "Python to create venvs from: a command, a path or, with uv, a version
request (\"3.12\"). NIL: $ASDF_PYTHON, then uv's choice or python3 / python.
An existing venv keeps its Python: DELETE-VENV to change it.")

(defvar *installer* nil
  ":UV, :PIP or :AUTO (uv when it is on PATH). NIL: $ASDF_PYTHON_INSTALLER
(uv, pip, auto), then :AUTO.")

(defvar *install-policy* nil
  ":INSTALL creates the venv and installs what is missing. :NEVER only checks,
signalling REQUIREMENTS-NOT-INSTALLED (for offline or deployed images).
NIL: $ASDF_PYTHON_INSTALL_POLICY (install, never), then :INSTALL.")

(defvar *install-args* nil
  "Extra arguments for every install command, e.g. (\"--index-url\" \"...\").
NIL: $ASDF_PYTHON_INSTALL_ARGS split on spaces.")

(defvar *verbose* t
  "T: one line on *STANDARD-OUTPUT* when a venv is created or packages install.")

(defun %env (name)
  (let ((v (uiop:getenv name)))
    (and v (plusp (length v)) v)))

(defun %note (control &rest args)
  (when *verbose*
    (format *standard-output* "~&; asdf-python: ~?~%" control args)
    (finish-output *standard-output*)))

;;; Conditions

(define-condition asdf-python-error (error) ()
  (:documentation "Base class of asdf-python's errors."))

(define-condition asdf-python-simple-error (asdf-python-error simple-error) ())

(defun %fail (control &rest args)
  (error 'asdf-python-simple-error :format-control control :format-arguments args))

(define-condition python-not-found (asdf-python-error)
  ((tried :initarg :tried :reader python-not-found-tried))
  (:report (lambda (c s)
             (format s "No Python interpreter found to create a venv. Tried: ~{~A~^, ~}. "
                     (python-not-found-tried c))
             (format s "Set ASDF_PYTHON or ASDF-PYTHON:*PYTHON*, or install uv."))))

(define-condition python-command-failed (asdf-python-error)
  ((command :initarg :command :reader python-command-failed-command)
   (exit-code :initarg :exit-code :reader python-command-failed-exit-code)
   (output :initarg :output :initform "" :reader python-command-failed-output))
  (:report (lambda (c s)
             (format s "Command failed with exit code ~A:~%  ~{~A~^ ~}~%~A"
                     (python-command-failed-exit-code c)
                     (python-command-failed-command c)
                     (python-command-failed-output c)))))

(define-condition venv-creation-failed (python-command-failed)
  ((venv :initarg :venv :reader requirements-error-venv)))

(define-condition requirements-install-failed (python-command-failed)
  ((owner :initarg :owner :reader requirements-error-owner)
   (venv :initarg :venv :reader requirements-error-venv)))

(define-condition requirements-not-installed (asdf-python-error)
  ((owner :initarg :owner :reader requirements-error-owner)
   (venv :initarg :venv :reader requirements-error-venv))
  (:report (lambda (c s)
             (format s "Python requirements of ~A are not installed in ~A, and the install policy is :NEVER."
                     (requirements-error-owner c)
                     (uiop:native-namestring (requirements-error-venv c))))))

;;; Executables

(defun %path-directories ()
  (loop for dir in (uiop:split-string (or (uiop:getenv "PATH") "")
                                      :separator (string (uiop:inter-directory-separator)))
        when (plusp (length dir))
          collect (uiop:ensure-directory-pathname (uiop:parse-native-namestring dir))))

(defun %executable-file-p (path)
  (and (uiop:probe-file* path)
       (not (uiop:directory-exists-p path))))

(defun find-executable (name)
  "Pathname of the executable NAME on PATH, or NIL. A NAME with a directory
is checked as given. Symlinks are kept, so a venv made from
/opt/homebrew/bin/python3 survives a Homebrew upgrade."
  (if (or (find #\/ name) (and (uiop:os-windows-p) (find #\\ name)))
      (let ((p (uiop:parse-native-namestring name)))
        (and (%executable-file-p p) p))
      (dolist (dir (%path-directories))
        (dolist (ext (if (uiop:os-windows-p) '(".exe" ".cmd" ".bat" "") '("")))
          (let ((p (uiop:parse-native-namestring
                    (concatenate 'string (uiop:native-namestring dir) name ext))))
            (when (%executable-file-p p)
              (return-from find-executable p)))))))

(defun %keyword (string)
  (intern (string-upcase string) '#:keyword))

(defun installer ()
  "The installer in effect: :UV or :PIP."
  (let ((i (or *installer*
               (let ((e (%env "ASDF_PYTHON_INSTALLER"))) (and e (%keyword e)))
               :auto)))
    (case i
      ((:uv :pip) i)
      (:auto (if (find-executable "uv") :uv :pip))
      (t (%fail "Unknown installer ~S: use :UV, :PIP or :AUTO." i)))))

(defun %install-policy ()
  (let ((p (or *install-policy*
               (let ((e (%env "ASDF_PYTHON_INSTALL_POLICY"))) (and e (%keyword e)))
               :install)))
    (case p
      ((:install :never) p)
      (t (%fail "Unknown install policy ~S: use :INSTALL or :NEVER." p)))))

(defun %install-args ()
  (or *install-args*
      (let ((e (%env "ASDF_PYTHON_INSTALL_ARGS")))
        (and e (remove "" (uiop:split-string e :separator " ") :test #'string=)))))

(defun %python-request ()
  (or *python* (%env "ASDF_PYTHON")))

(defun %uv ()
  (let ((p (find-executable "uv")))
    (if p (uiop:native-namestring p) "uv")))

(defun %base-python ()
  "Interpreter for `python -m venv`. Restart USE-VALUE supplies one."
  (let* ((request (%python-request))
         (candidates (if request
                         (list request (concatenate 'string "python" request))
                         (list "python3" "python"))))
    (dolist (c candidates)
      (let ((p (find-executable c)))
        (when p (return-from %base-python (uiop:native-namestring p)))))
    (restart-case (error 'python-not-found :tried candidates)
      (use-value (python)
        :report "Use a Python interpreter you supply."
        :interactive (lambda () (format *query-io* "Python: ") (list (read-line *query-io*)))
        python))))

;;; Venv layout

(defun venv-root ()
  "Directory holding named venvs."
  (uiop:ensure-directory-pathname
   (or *venv-root*
       (let ((e (%env "ASDF_PYTHON_VENV_ROOT"))) (and e (uiop:parse-native-namestring e)))
       (uiop:xdg-cache-home "common-lisp/asdf-python/venvs/"))))

(defun %absolute-directory (pathname)
  (let ((d (uiop:ensure-directory-pathname pathname)))
    (if (uiop:absolute-pathname-p d) d (merge-pathnames d (uiop:getcwd)))))

(defun venv-directory (&optional venv)
  "Directory of VENV: a pathname, a path string (it has a separator) or a
name under VENV-ROOT. NIL: *VENV*, $ASDF_PYTHON_VENV, then \"default\"."
  (let ((v (or venv *venv* (%env "ASDF_PYTHON_VENV") "default")))
    (etypecase v
      (pathname (%absolute-directory v))
      (string
       (if (or (find #\/ v) (find #\\ v))
           (%absolute-directory (uiop:parse-native-namestring v))
           (merge-pathnames (make-pathname :directory (list :relative v)) (venv-root)))))))

(defun venv-bin-directory (&optional venv)
  "bin/ (Scripts\\ on Windows) of VENV."
  (merge-pathnames (if (uiop:os-windows-p) "Scripts/" "bin/") (venv-directory venv)))

(defun venv-python (&optional venv)
  "The interpreter of VENV, existing or not."
  (merge-pathnames (if (uiop:os-windows-p) "python.exe" "python") (venv-bin-directory venv)))

(defun venv-exists-p (&optional venv)
  "True when VENV has an interpreter."
  (and (uiop:probe-file* (venv-python venv)) t))

(defun %native-directory (dir)
  (string-right-trim "/\\" (uiop:native-namestring dir)))

;;; Commands

(defun venv-create-command (dir &key (installer (installer)) clear)
  "Command list creating a venv in DIR. CLEAR replaces a broken one."
  (let ((dir (%native-directory dir))
        (request (%python-request)))
    (ecase installer
      (:uv `(,(%uv) "venv" ,@(when clear '("--clear"))
             ,@(when request (list "--python" request)) ,dir))
      (:pip `(,(%base-python) "-m" "venv" ,@(when clear '("--clear")) ,dir)))))

(defun install-command (venv specs files &key (installer (installer)) (args (%install-args)))
  "Command list installing SPECS and requirement FILES into VENV."
  (let ((python (uiop:native-namestring (venv-python venv)))
        (reqs (append (loop for f in files append (list "-r" (uiop:native-namestring f)))
                      specs)))
    (ecase installer
      (:uv `(,(%uv) "pip" "install" "--python" ,python ,@args ,@reqs))
      (:pip `(,python "-m" "pip" "install" "--disable-pip-version-check" ,@args ,@reqs)))))

(defun %run-1 (command)
  "→ output and exit code; a program that is not there gives code -1."
  (unless (find-executable (first command))
    (return-from %run-1 (values (format nil "~A: not found" (first command)) -1)))
  (multiple-value-bind (out err code)
      (uiop:run-program command :output :string :error-output :output
                                :ignore-error-status t)
    (declare (ignore err))
    (values (or out "") code)))

(defun %run (command condition &rest initargs)
  "Run COMMAND; on failure signal CONDITION with restart RETRY."
  (loop
    (multiple-value-bind (out code) (%run-1 command)
      (when (eql code 0) (return out))
      (restart-case (apply #'error condition :command command :exit-code code
                                             :output out initargs)
        (retry ()
          :report "Run the command again.")))))

;;; Venv lifecycle

(defun %directory-empty-p (dir)
  (and (null (uiop:directory-files dir)) (null (uiop:subdirectories dir))))

(defun ensure-venv (&optional venv)
  "Create VENV unless it has an interpreter. → its directory. A non-empty
directory that is not a venv is left alone (error)."
  (let ((dir (venv-directory venv)))
    (unless (venv-exists-p dir)
      (let ((clear (and (uiop:directory-exists-p dir)
                        (not (%directory-empty-p dir)))))
        (when (and clear (not (uiop:probe-file* (merge-pathnames "pyvenv.cfg" dir))))
          (%fail "~A exists and is not a venv; asdf-python will not replace it."
                 (uiop:native-namestring dir)))
        (ensure-directories-exist (uiop:pathname-parent-directory-pathname dir))
        (%note "creating venv ~A" (uiop:native-namestring dir))
        (%run (venv-create-command dir :clear clear) 'venv-creation-failed :venv dir)))
    dir))

(defun delete-venv (&optional venv)
  "Delete VENV, if it is a venv (it has pyvenv.cfg). → T when deleted."
  (let ((dir (venv-directory venv)))
    (when (uiop:probe-file* (merge-pathnames "pyvenv.cfg" dir))
      (uiop:delete-directory-tree
       dir :validate (lambda (d) (uiop:probe-file* (merge-pathnames "pyvenv.cfg" d))))
      t)))

;;; Install records: <venv>/.asdf-python/<owner>.sexp, one per owner (an
;;; ASDF component, or any string). Each install passes every owner's
;;; requirements, so the resolver sees all of them and one system can't
;;; silently break another's pins.

(defun %records-directory (dir)
  (merge-pathnames ".asdf-python/" dir))

(defun %owner-file-name (owner)
  (with-output-to-string (s)
    (loop for ch across owner
          do (cond ((char= ch #\/) (write-string "--" s))
                   ((or (alphanumericp ch) (find ch "._-")) (write-char ch s))
                   (t (write-char #\_ s))))))

(defun %record-file (dir owner)
  (merge-pathnames (make-pathname :name (%owner-file-name owner) :type "sexp")
                   (%records-directory dir)))

(defun %make-record (owner specs files)
  (list :owner owner
        :specs (copy-list specs)
        :files (mapcar #'uiop:native-namestring files)
        :file-contents (mapcar (lambda (f)
                                 (unless (uiop:probe-file* f)
                                   (%fail "Requirements file ~A not found." (uiop:native-namestring f)))
                                 (uiop:read-file-string f))
                               files)))

(defun %read-record-file (path)
  "The record at PATH, or NIL: missing, or damaged (then it installs again)."
  (handler-case
      (with-open-file (in path :if-does-not-exist nil)
        (and in (with-standard-io-syntax
                  (let ((*read-eval* nil)) (read in nil nil)))))
    ((or reader-error end-of-file) () nil)))

(defun %write-record (dir record)
  (let* ((path (%record-file dir (getf record :owner)))
         (tmp (make-pathname :type "tmp" :defaults path)))
    (ensure-directories-exist path)
    (with-open-file (out tmp :direction :output :if-exists :supersede)
      (with-standard-io-syntax (prin1 record out) (terpri out)))
    (uiop:rename-file-overwriting-target tmp path)
    path))

(defun venv-requirements (&optional venv)
  "Install records in VENV: plists (:OWNER :SPECS :FILES :FILE-CONTENTS)."
  (let ((dir (%records-directory (venv-directory venv))))
    (when (uiop:directory-exists-p dir)
      (remove nil (mapcar #'%read-record-file
                          (uiop:directory-files dir (make-pathname :name :wild :type "sexp")))))))

(defun requirements-installed-p (owner specs &key files venv)
  "True when OWNER's SPECS and FILES (contents included) were installed in VENV."
  (let ((dir (venv-directory venv)))
    (and (venv-exists-p dir)
         (equal (%make-record owner specs files)
                (%read-record-file (%record-file dir owner))))))

(defun forget-requirements (owner &optional venv)
  "Drop OWNER's record from VENV: later installs no longer pass its
requirements. Installed packages stay. → T when there was one."
  (let ((path (%record-file (venv-directory venv) owner)))
    (when (uiop:probe-file* path)
      (delete-file path)
      t)))

(defun %ensure-pip (dir)
  (let ((python (uiop:native-namestring (venv-python dir))))
    (multiple-value-bind (out code) (%run-1 (list python "-c" "import pip"))
      (declare (ignore out))
      (unless (eql code 0)
        (%run (list python "-m" "ensurepip" "--upgrade") 'venv-creation-failed :venv dir)))))

(defun install-requirements (specs &key files venv (owner "user") force)
  "Install requirement SPECS (pip strings: \"numpy>=2\", a wheel path, ...)
and requirement FILES into VENV, creating it first, unless OWNER's record
already matches. → venv directory, and T when an install ran.

Restarts: RETRY on a failed command; with policy :NEVER, CONTINUE (go on
without) and INSTALL (install anyway)."
  (let* ((dir (venv-directory venv))
         (files (mapcar #'pathname files))
         (record (%make-record owner specs files)))
    (when (and (not force)
               (venv-exists-p dir)
               (equal record (%read-record-file (%record-file dir owner))))
      (return-from install-requirements (values dir nil)))
    (when (eq (%install-policy) :never)
      (restart-case (error 'requirements-not-installed :owner owner :venv dir)
        (continue ()
          :report "Go on without installing them."
          (return-from install-requirements (values dir nil)))
        (install ()
          :report "Install them anyway.")))
    (ensure-venv dir)
    (let* ((others (remove owner (venv-requirements dir)
                           :key (lambda (r) (getf r :owner)) :test #'equal))
           (all-specs (remove-duplicates
                       (append (loop for r in others append (getf r :specs)) specs)
                       :test #'equal :from-end t))
           (all-files (remove-duplicates
                       (append (loop for r in others
                                     append (remove-if-not #'uiop:probe-file*
                                                           (mapcar #'uiop:parse-native-namestring
                                                                   (getf r :files))))
                               files)
                       :test #'equal :key #'uiop:native-namestring :from-end t))
           (installer (installer)))
      (when (or all-specs all-files)
        (%note "installing requirements of ~A into ~A" owner (uiop:native-namestring dir))
        (when (eq installer :pip) (%ensure-pip dir))
        (%run (install-command dir all-specs all-files :installer installer)
              'requirements-install-failed :owner owner :venv dir))
      (%write-record dir record)
      (values dir t))))

;;; For wrappers: running Python in the venv

(defun venv-environment (&optional venv)
  "Variables a process needs to run inside VENV: ((\"VIRTUAL_ENV\" . dir)
(\"PATH\" . bin-dir:$PATH))."
  (let ((dir (venv-directory venv)))
    (list (cons "VIRTUAL_ENV" (%native-directory dir))
          (cons "PATH" (format nil "~A~A~A"
                               (%native-directory (venv-bin-directory dir))
                               (uiop:inter-directory-separator)
                               (or (uiop:getenv "PATH") ""))))))

(defun activate-venv (&optional venv)
  "Set VENV-ENVIRONMENT in this process, for good. → venv directory."
  (loop for (name . value) in (venv-environment venv)
        do (setf (uiop:getenv name) value))
  (venv-directory venv))

(defun call-with-venv-environment (venv thunk)
  (let ((saved (mapcar (lambda (pair) (cons (car pair) (uiop:getenv (car pair))))
                       (venv-environment venv))))
    (unwind-protect (progn (activate-venv venv) (funcall thunk))
      ;; UIOP cannot unset a variable: one that was unset comes back empty.
      (loop for (name . value) in saved
            do (setf (uiop:getenv name) (or value ""))))))

(defmacro with-venv-environment ((&optional venv) &body body)
  "Run BODY with VENV-ENVIRONMENT set; child processes then see the venv."
  `(call-with-venv-environment ,venv (lambda () ,@body)))

(defparameter *info-script*
  "import sys, sysconfig
g = sysconfig.get_config_var
p = sysconfig.get_paths()
for k, v in (('version', '%d.%d.%d' % sys.version_info[:3]),
             ('executable', sys.executable), ('prefix', sys.prefix),
             ('base-prefix', sys.base_prefix), ('purelib', p['purelib']),
             ('platlib', p['platlib']), ('include', p['include']),
             ('libdir', g('LIBDIR')), ('ldlibrary', g('LDLIBRARY')),
             ('soabi', g('SOABI'))):
    print('%s\\t%s' % (k, '' if v is None else v))
")

(defun venv-python-info (&optional venv)
  "Plist about VENV's interpreter: :VERSION :EXECUTABLE :PREFIX :BASE-PREFIX
:PURELIB :PLATLIB :INCLUDE :LIBDIR :LDLIBRARY :SOABI (strings, NIL when
unknown). :LIBDIR and :LDLIBRARY locate libpython for an embedding wrapper."
  (let* ((python (uiop:native-namestring (venv-python venv)))
         (out (%run (list python "-c" *info-script*) 'python-command-failed)))
    (loop for line in (uiop:split-string (string-right-trim '(#\Newline #\Return) out)
                                         :separator '(#\Newline))
          for tab = (position #\Tab line)
          when tab
            append (let ((value (string-right-trim '(#\Return) (subseq line (1+ tab)))))
                     (list (%keyword (subseq line 0 tab))
                           (and (plusp (length value)) value))))))

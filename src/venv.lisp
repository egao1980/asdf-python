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

(defvar *python-version* nil
  "Python version a venv must have: \"3.14\", \"3.14.2\", \"3.14t\" (free-threaded).
Overrides a component's :PYTHON-VERSION. NIL: $ASDF_PYTHON_VERSION, then the
component's, then none (any Python, as *PYTHON* picks). uv creates the venv
from a uv-managed Python; pip looks for python<version> on PATH. An existing
venv on another version signals PYTHON-VERSION-MISMATCH.")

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

(defvar *on-conflict* nil
  "What a version conflict with other systems in a shared venv does. :ERROR
signals REQUIREMENTS-CONFLICT, whose restarts split, re-pin or override.
:SPLIT moves the system into its own venv (USE-SEPARATE-VENV), for builds
nobody watches. NIL: $ASDF_PYTHON_ON_CONFLICT (error, split), then :ERROR.")

(defvar *lock-wait* 600
  "Seconds to wait for another image's install into the same venv before
signalling VENV-LOCKED (restarts WAIT, BREAK-LOCK). NIL: wait for good.")

(defvar *stale-lock-age* 3600
  "Seconds after which an install lock counts as left by a crashed image and
is removed.")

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

(define-condition python-version-not-found (python-not-found)
  ((version :initarg :version :reader python-version-not-found-version))
  (:documentation "No python<version> on PATH for the pip installer.")
  (:report (lambda (c s)
             (format s "No Python ~A found to create a venv. Tried: ~{~A~^, ~}. "
                     (python-version-not-found-version c)
                     (python-not-found-tried c))
             (format s "Install it, or use uv (ASDF-PYTHON:*INSTALLER* :UV), which fetches it."))))

(define-condition python-version-mismatch (asdf-python-error)
  ((venv :initarg :venv :reader requirements-error-venv)
   (wanted :initarg :wanted :reader python-version-mismatch-wanted
           :documentation "The version asked for: \"3.14\", \"3.14t\".")
   (found :initarg :found :reader python-version-mismatch-found
          :documentation "The venv's: \"3.13.7\", \"3.14.2t\"."))
  (:documentation "An existing venv runs another Python version than the one asked for.
Restarts: RECREATE-VENV (no other system's records in it), USE-SEPARATE-VENV, CONTINUE.")
  (:report (lambda (c s)
             (format s "~A runs Python ~A, not ~A. Restarts: RECREATE-VENV (when no other system uses it), USE-SEPARATE-VENV, CONTINUE."
                     (uiop:native-namestring (requirements-error-venv c))
                     (python-version-mismatch-found c)
                     (python-version-mismatch-wanted c)))))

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

(define-condition requirements-conflict (requirements-install-failed)
  ((specs :initarg :specs :reader requirements-conflict-specs)
   (conflicting-owners :initarg :conflicting-owners :reader requirements-conflict-owners))
  (:documentation "OWNER's requirements resolve on their own but not together with
those of CONFLICTING-OWNERS, already in the same venv.")
  (:report (lambda (c s)
             (format s "Python requirements of ~A conflict with those of ~{~A~^, ~} in ~A.~%  ~A wants: ~{~A~^ ~}~%"
                     (requirements-error-owner c)
                     (requirements-conflict-owners c)
                     (uiop:native-namestring (requirements-error-venv c))
                     (requirements-error-owner c)
                     (requirements-conflict-specs c))
             (format s "Restarts: USE-SEPARATE-VENV, USE-VALUE (other specs), ADD-CONSTRAINTS, ADD-OVERRIDES (uv).~%~A"
                     (python-command-failed-output c)))))

(define-condition requirements-not-installed (asdf-python-error)
  ((owner :initarg :owner :reader requirements-error-owner)
   (venv :initarg :venv :reader requirements-error-venv))
  (:report (lambda (c s)
             (format s "Python requirements of ~A are not installed in ~A, and the install policy is :NEVER."
                     (requirements-error-owner c)
                     (uiop:native-namestring (requirements-error-venv c))))))

(define-condition venv-locked (asdf-python-error)
  ((venv :initarg :venv :reader requirements-error-venv)
   (holder :initarg :holder :reader venv-locked-holder
           :documentation "What the lock file says: (:host :lisp :time ...), or NIL."))
  (:documentation "Another image has been installing into the venv for longer
than *LOCK-WAIT*. Restarts: WAIT (another *LOCK-WAIT*), BREAK-LOCK.")
  (:report (lambda (c s)
             (format s "~A is locked by another install~@[ (~{~(~A~) ~A~^, ~})~]. Restarts: WAIT, BREAK-LOCK."
                     (uiop:native-namestring (requirements-error-venv c))
                     (venv-locked-holder c)))))

(define-condition lock-needs-own-venv (asdf-python-error)
  ((owner :initarg :owner :reader requirements-error-owner
          :documentation "The system installing now.")
   (venv :initarg :venv :reader requirements-error-venv)
   (others :initarg :others :reader lock-needs-own-venv-others
           :documentation "Systems already in the venv it clashes with."))
  (:documentation "A system installing from a lock file (pylock.toml) shares a
venv with other systems, or a system joins a venv that holds a locked one.
A lock installs exact versions alone. Restart: USE-SEPARATE-VENV.")
  (:report (lambda (c s)
             (format s "~A and ~{~A~^, ~} cannot share ~A: a system installing from a lock file needs a venv of its own. Restart: USE-SEPARATE-VENV."
                     (requirements-error-owner c)
                     (lock-needs-own-venv-others c)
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

(defun %on-conflict ()
  (let ((p (or *on-conflict*
               (let ((e (%env "ASDF_PYTHON_ON_CONFLICT"))) (and e (%keyword e)))
               :error)))
    (case p
      ((:error :split) p)
      (t (%fail "Unknown conflict policy ~S: use :ERROR or :SPLIT." p)))))

(defun %install-args ()
  (or *install-args*
      (let ((e (%env "ASDF_PYTHON_INSTALL_ARGS")))
        (and e (remove "" (uiop:split-string e :separator " ") :test #'string=)))))

(defun %python-request ()
  (or *python* (%env "ASDF_PYTHON")))

(defun %python-version-setting ()
  "*PYTHON-VERSION*, then $ASDF_PYTHON_VERSION, or NIL."
  (or *python-version* (%env "ASDF_PYTHON_VERSION")))

(defun %parse-python-version (version)
  "\"3.14.2t\" → (3 14 2) and T (free-threaded). Anything else is an error."
  (let* ((ft (and (plusp (length version))
                  (char-equal #\t (char version (1- (length version))))))
         (digits (if ft (subseq version 0 (1- (length version))) version))
         (parts (uiop:split-string digits :separator ".")))
    (unless (and (<= 1 (length parts) 3)
                 (every (lambda (p) (and (plusp (length p)) (every #'digit-char-p p))) parts))
      (%fail "Bad Python version ~S: use \"3.14\", \"3.14.2\" or \"3.14t\"." version))
    (values (mapcar #'parse-integer parts) ft)))

(defun %uv ()
  (let ((p (find-executable "uv")))
    (if p (uiop:native-namestring p) "uv")))

(defun %base-python (&optional python-version)
  "Interpreter for `python -m venv`: python<PYTHON-VERSION> when given, else
*PYTHON* or python3 / python. Restart USE-VALUE supplies one."
  (let* ((request (%python-request))
         (candidates (cond (python-version
                            (%parse-python-version python-version)
                            (list (concatenate 'string "python" python-version)))
                           (request
                            (list request (concatenate 'string "python" request)))
                           (t (list "python3" "python")))))
    (dolist (c candidates)
      (let ((p (find-executable c)))
        (when p (return-from %base-python (uiop:native-namestring p)))))
    (restart-case (if python-version
                      (error 'python-version-not-found :tried candidates :version python-version)
                      (error 'python-not-found :tried candidates))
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

(defun venv-create-command (dir &key (installer (installer)) existing python-version)
  "Command list creating a venv in DIR. EXISTING: DIR is there already (a
broken venv, or only asdf-python's records); its files are kept.
PYTHON-VERSION (\"3.14\", \"3.14t\"): uv uses a uv-managed Python of that
version (fetched when missing), unless $UV_PYTHON_PREFERENCE says otherwise;
pip runs python<version> from PATH."
  (let ((dir (%native-directory dir))
        (request (%python-request)))
    (when python-version (%parse-python-version python-version))
    (ecase installer
      (:uv `(,(%uv) "venv" ,@(when existing '("--allow-existing"))
             ,@(cond (python-version
                      ;; uv refuses --managed-python next to $UV_PYTHON_PREFERENCE:
                      ;; the user's preference stands.
                      (list* "--python" python-version
                             (unless (%env "UV_PYTHON_PREFERENCE") '("--managed-python"))))
                     (request (list "--python" request)))
             ,dir))
      (:pip `(,(%base-python python-version) "-m" "venv" ,dir)))))

(defun install-command (venv specs files &key (installer (installer)) (args (%install-args))
                                           dry-run constraints overrides)
  "Command list installing SPECS and requirement FILES into VENV. DRY-RUN only
resolves. CONSTRAINTS / OVERRIDES are files: -c (pip, uv) and --override (uv)."
  (when (and overrides (eq installer :pip))
    (%fail "pip has no overrides: use uv (ASDF-PYTHON:*INSTALLER* :UV), or constraints."))
  (let ((python (uiop:native-namestring (venv-python venv)))
        (dry (when dry-run '("--dry-run")))
        (reqs (append (loop for f in constraints append (list "-c" (uiop:native-namestring f)))
                      (loop for f in overrides append (list "--override" (uiop:native-namestring f)))
                      (loop for f in files append (list "-r" (uiop:native-namestring f)))
                      specs)))
    (ecase installer
      (:uv `(,(%uv) "pip" "install" "--python" ,python ,@dry ,@args ,@reqs))
      (:pip `(,python "-m" "pip" "install" "--disable-pip-version-check" ,@dry ,@args ,@reqs)))))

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

(defun %only-records-p (dir)
  "DIR holds nothing but asdf-python's .asdf-python/."
  (and (null (uiop:directory-files dir))
       (equal (mapcar (lambda (d) (car (last (pathname-directory d))))
                      (uiop:subdirectories dir))
              '(".asdf-python"))))

(defun ensure-venv (&optional venv python-version)
  "Create VENV unless it has an interpreter. → its directory. Files already
there are kept: asdf-python's records (pins or splits set before the first
install) and a broken venv. Any other non-empty directory is left alone (error).
PYTHON-VERSION: create it on that version; an existing venv on another one
signals PYTHON-VERSION-MISMATCH (restarts RECREATE-VENV, CONTINUE)."
  (let ((dir (venv-directory venv)))
    (cond ((not (venv-exists-p dir))
           (%create-venv dir python-version))
          (python-version
           (%check-venv-version dir python-version nil)))
    dir))

(defun %create-venv (dir python-version)
  (let ((existing (and (uiop:directory-exists-p dir)
                       (not (%directory-empty-p dir)))))
    (when (and existing
               (not (uiop:probe-file* (merge-pathnames "pyvenv.cfg" dir)))
               (not (%only-records-p dir)))
      (%fail "~A exists and is not a venv; asdf-python will not replace it."
             (uiop:native-namestring dir)))
    (ensure-directories-exist dir)
    (%note "creating venv ~A~@[ (Python ~A)~]" (uiop:native-namestring dir) python-version)
    (%run (venv-create-command dir :existing existing :python-version python-version)
          'venv-creation-failed :venv dir)))

;;; A venv's Python version is part of its identity.

(defun %venv-version-string (info)
  (format nil "~A~:[~;t~]" (getf info :version) (getf info :free-threaded)))

(defun %version-mismatch (dir wanted)
  "NIL when DIR's interpreter is version WANTED (\"3.14\" matches 3.14.x,
\"3.14t\" only a free-threaded build); else the version it has."
  (multiple-value-bind (parts ft) (%parse-python-version wanted)
    (let* ((info (venv-python-info dir))
           (found (mapcar (lambda (p) (parse-integer p :junk-allowed t))
                          (uiop:split-string (or (getf info :version) "") :separator "."))))
      (unless (and (<= (length parts) (length found))
                   (equal parts (subseq found 0 (length parts)))
                   (eq ft (getf info :free-threaded)))
        (%venv-version-string info)))))

(defun %other-owners (dir owner)
  (remove owner (mapcar (lambda (r) (getf r :owner)) (venv-requirements dir)) :test #'equal))

(defun %recreate-venv (dir python-version owner)
  "Make DIR a fresh venv on PYTHON-VERSION. asdf-python's records stay (pins,
splits, the lock), except OWNER's, whose packages go with the old venv."
  (%note "recreating venv ~A on Python ~A" (uiop:native-namestring dir) python-version)
  (dolist (f (uiop:directory-files dir)) (delete-file f))
  (dolist (d (uiop:subdirectories dir))
    (unless (equal (car (last (pathname-directory d))) ".asdf-python")
      (if (uiop:probe-file* d)
          (uiop:delete-directory-tree d :validate t)
          ;; lib64 -> lib on Linux: its target went with lib/. Remove the link.
          (delete-file (string-right-trim "/" (uiop:native-namestring d))))))
  (when owner (forget-requirements owner dir))
  (let ((cache (%info-cache-file dir)))
    (when (uiop:probe-file* cache) (delete-file cache)))
  (%create-venv dir python-version))

(defun %check-venv-version (dir python-version owner)
  "Signal PYTHON-VERSION-MISMATCH when DIR's Python is not PYTHON-VERSION.
→ NIL to go on in DIR, or the venv OWNER was split into (USE-SEPARATE-VENV)."
  (let ((found (%version-mismatch dir python-version)))
    (when found
      (restart-case (error 'python-version-mismatch :venv dir :wanted python-version :found found)
        (recreate-venv ()
          :test (lambda (c) (declare (ignore c)) (null (%other-owners dir owner)))
          :report (lambda (s) (format s "Delete ~A and create it again on Python ~A."
                                      (uiop:native-namestring dir) python-version))
          (%recreate-venv dir python-version owner)
          nil)
        (use-separate-venv (&optional target)
          :test (lambda (c) (declare (ignore c)) owner)
          :report (lambda (s) (format s "Move ~A into a venv of its own on Python ~A (kept)."
                                      owner python-version))
          :interactive (lambda ()
                         (format *query-io* "Venv name or path (empty: ~A--py~A): "
                                 (%owner-file-name owner) python-version)
                         (force-output *query-io*)
                         (let ((line (read-line *query-io*)))
                           (list (and (plusp (length line)) line))))
          (split-requirements owner :venv dir
                                    :target (or target (format nil "~A--py~A"
                                                               (%owner-file-name owner)
                                                               python-version))))
        (continue ()
          :report (lambda (s) (format s "Use ~A as it is, on Python ~A."
                                      (uiop:native-namestring dir) found))
          nil)))))

(defun %version-ok-p (dir python-version)
  "True when no PYTHON-VERSION is asked for or DIR runs it. A venv whose
Python does not run counts as not OK (the locked path then reports it)."
  (or (null python-version)
      (handler-case (not (%version-mismatch dir python-version))
        (python-command-failed () nil))))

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

(defun %make-record (owner specs files &optional lock)
  (flet ((contents (f)
           (unless (uiop:probe-file* f)
             (%fail "Requirements file ~A not found." (uiop:native-namestring f)))
           (uiop:read-file-string f)))
    (when (and lock (or specs files))
      (%fail "~A: a lock file installs alone; drop its packages and requirement files." owner))
    (append (list :owner owner
                  :specs (copy-list specs)
                  :files (mapcar #'uiop:native-namestring files)
                  :file-contents (mapcar #'contents files))
            (when lock
              (list :lock (uiop:native-namestring lock) :lock-contents (contents lock))))))

(defun %read-record-file (path)
  "The record at PATH, or NIL: missing, or damaged (then it installs again)."
  (handler-case
      (with-open-file (in path :if-does-not-exist nil)
        (and in (with-standard-io-syntax
                  (let ((*read-eval* nil)) (read in nil nil)))))
    ((or reader-error end-of-file) () nil)))

(defun %write-sexp (path form)
  "Write FORM to PATH through a temporary file."
  (let ((tmp (make-pathname :type "tmp" :defaults path)))
    (ensure-directories-exist path)
    (with-open-file (out tmp :direction :output :if-exists :supersede)
      (with-standard-io-syntax (prin1 form out) (terpri out)))
    (uiop:rename-file-overwriting-target tmp path)
    path))

(defun %write-record (dir record)
  (%write-sexp (%record-file dir (getf record :owner)) record))

(defun %record-matches-p (record stored)
  "STORED was installed from RECORD's declared requirements. :EFFECTIVE
(specs a USE-VALUE restart put in their place) is not compared."
  (and stored
       (loop for key in '(:owner :specs :files :file-contents :lock :lock-contents)
             always (equal (getf record key) (getf stored key)))))

;;; Install lock: <venv>/.asdf-python/install.lock, created with O_EXCL
;;; (OPEN :IF-EXISTS NIL), so one image at a time creates or installs
;;; into a venv. The others wait; a lock older than *STALE-LOCK-AGE* was
;;; left by a crashed image and is removed.

(defvar *held-locks* '()
  "Native namestrings of the venvs this thread holds the install lock of.")

(defun %lock-file (dir)
  (merge-pathnames "install.lock" (%records-directory dir)))

(defun %try-lock (path token)
  (ensure-directories-exist path)
  (with-open-file (s path :direction :output :if-exists nil :if-does-not-exist :create)
    (when s
      (with-standard-io-syntax
          (prin1 (list :token token :host (machine-instance)
                       :lisp (lisp-implementation-type) :time (get-universal-time))
                 s))
      t)))

(defun %lock-age (path)
  "Seconds since PATH was written, or NIL when it is gone."
  (handler-case (- (get-universal-time) (file-write-date path))
    (file-error () nil)))

(defun %remove-lock (path)
  (handler-case (delete-file path)
    (file-error () nil)))

(defun %acquire-lock (dir token)
  (let ((path (%lock-file dir))
        (start (get-universal-time))
        (noted nil))
    (loop
      (when (%try-lock path token)
        (return path))
      (let ((age (%lock-age path)))
        (cond ((null age))                ; released meanwhile: try again
              ((>= age *stale-lock-age*)
               (%note "removing a stale install lock on ~A" (uiop:native-namestring dir))
               (%remove-lock path))
              (t
               (unless noted
                 (%note "waiting for another install into ~A" (uiop:native-namestring dir))
                 (setf noted t))
               (when (and *lock-wait* (>= (- (get-universal-time) start) *lock-wait*))
                 (restart-case (error 'venv-locked :venv dir
                                                   :holder (let ((r (%read-record-file path)))
                                                             (and r (list :host (getf r :host)
                                                                          :lisp (getf r :lisp)))))
                   (wait ()
                     :report "Keep waiting."
                     (setf start (get-universal-time)))
                   (break-lock ()
                     :report "Remove the lock and take it."
                     (%remove-lock path))))
               (sleep 0.2)))))))

(defun %release-lock (path token)
  (when (equal (getf (%read-record-file path) :token) token)
    (%remove-lock path)))

(defun call-with-venv-lock (venv thunk)
  (let* ((dir (venv-directory venv))
         (key (uiop:native-namestring dir)))
    (if (member key *held-locks* :test #'string=)
        (funcall thunk)
        (let* ((token (format nil "~36R-~36R" (get-universal-time)
                              (random (expt 36 10) (make-random-state t))))
               (path (%acquire-lock dir token))
               (*held-locks* (cons key *held-locks*)))
          (unwind-protect (funcall thunk)
            (%release-lock path token))))))

(defmacro with-venv-lock ((&optional venv) &body body)
  "Run BODY holding VENV's install lock: no other image creates or installs
into it meanwhile. Nested uses for the same venv share the lock."
  `(call-with-venv-lock ,venv (lambda () ,@body)))

(defun %record-effective-specs (record)
  (getf record :effective (getf record :specs)))

(defun %record-existing-files (record)
  (remove-if-not #'uiop:probe-file*
                 (mapcar #'uiop:parse-native-namestring (getf record :files))))

;;; Splits: <venv>/.asdf-python/split/<owner>.sexp sends OWNER to another
;;; venv for good, so a conflict is settled once, not on every load.

(defun %split-file (dir owner)
  (merge-pathnames (make-pathname :directory '(:relative "split")
                                  :name (%owner-file-name owner) :type "sexp")
                   (%records-directory dir)))

(defun %split-target (dir owner)
  (let ((r (%read-record-file (%split-file dir owner))))
    (and r (uiop:ensure-directory-pathname (uiop:parse-native-namestring (getf r :venv))))))

(defun requirements-venv (owner &optional venv)
  "Venv OWNER's requirements go to: VENV, or the venv it was split into."
  (let ((dir (venv-directory venv)))
    (or (%split-target dir owner) dir)))

(defun split-requirements (owner &key venv target)
  "Send OWNER from VENV to TARGET (default: a venv named after OWNER under
VENV-ROOT) from now on. OWNER's record in VENV is dropped, so the systems
left there no longer pass its requirements. Nothing installs yet. → TARGET."
  (let ((dir (venv-directory venv))
        (target (venv-directory (or target (%owner-file-name owner)))))
    (when (equal (uiop:native-namestring dir) (uiop:native-namestring target))
      (%fail "~A cannot be split into the venv it is in (~A)." owner (uiop:native-namestring dir)))
    (forget-requirements owner dir)
    (%write-sexp (%split-file dir owner) (list :owner owner :venv (uiop:native-namestring target)))
    target))

(defun unsplit-requirements (owner &optional venv)
  "Undo SPLIT-REQUIREMENTS: OWNER installs into VENV again. → T when it was split."
  (let ((path (%split-file (venv-directory venv) owner)))
    (when (uiop:probe-file* path)
      (delete-file path)
      t)))

(defun venv-splits (&optional venv)
  "Owners split out of VENV: ((owner . venv-directory) ...)."
  (let ((dir (merge-pathnames "split/" (%records-directory (venv-directory venv)))))
    (when (uiop:directory-exists-p dir)
      (loop for path in (uiop:directory-files dir (make-pathname :name :wild :type "sexp"))
            for r = (%read-record-file path)
            when r
              collect (cons (getf r :owner)
                            (uiop:ensure-directory-pathname
                             (uiop:parse-native-namestring (getf r :venv))))))))

;;; Pins for a whole venv: constraints.txt (-c: narrows what may install)
;;; and overrides.txt (uv --override: replaces declared bounds).

(defun %pin-file (dir kind)
  (merge-pathnames (ecase kind (:constraints "constraints.txt") (:overrides "overrides.txt"))
                   (%records-directory dir)))

(defun %read-pins (path)
  (when (uiop:probe-file* path)
    (remove "" (mapcar (lambda (l) (string-trim '(#\Space #\Tab #\Return) l))
                       (uiop:read-file-lines path))
            :test #'string=)))

(defun %write-pins (path pins)
  (cond (pins
         (ensure-directories-exist path)
         (with-open-file (out path :direction :output :if-exists :supersede)
           (dolist (p pins) (write-line p out))))
        ((uiop:probe-file* path) (delete-file path)))
  pins)

(defun venv-constraints (&optional venv)
  "Constraint lines every install into VENV passes with -c."
  (%read-pins (%pin-file (venv-directory venv) :constraints)))

(defun (setf venv-constraints) (pins &optional venv)
  (%write-pins (%pin-file (venv-directory venv) :constraints) pins))

(defun add-venv-constraints (pins &optional venv)
  "Add PINS (\"numpy==1.26.4\" ...) to VENV's constraints. → all of them."
  (setf (venv-constraints venv)
        (remove-duplicates (append (venv-constraints venv) pins) :test #'string= :from-end t)))

(defun venv-overrides (&optional venv)
  "Override lines every uv install into VENV passes with --override."
  (%read-pins (%pin-file (venv-directory venv) :overrides)))

(defun (setf venv-overrides) (pins &optional venv)
  (%write-pins (%pin-file (venv-directory venv) :overrides) pins))

(defun add-venv-overrides (pins &optional venv)
  "Add PINS to VENV's overrides (uv only): they win over any declared bound. → all of them."
  (setf (venv-overrides venv)
        (remove-duplicates (append (venv-overrides venv) pins) :test #'string= :from-end t)))

(defun %pin-files (dir kind)
  (let ((path (%pin-file dir kind)))
    (and (uiop:probe-file* path) (list path))))

(defun venv-requirements (&optional venv)
  "Install records in VENV: plists (:OWNER :SPECS :FILES :FILE-CONTENTS)."
  (let ((dir (%records-directory (venv-directory venv))))
    (when (uiop:directory-exists-p dir)
      (remove nil (mapcar #'%read-record-file
                          (uiop:directory-files dir (make-pathname :name :wild :type "sexp")))))))

(defun requirements-installed-p (owner specs &key files lock venv python-version)
  "True when OWNER's SPECS and FILES (or LOCK), contents included, were
installed in VENV, or in the venv OWNER was split into, and that venv runs
PYTHON-VERSION (when given)."
  (let ((dir (requirements-venv owner venv)))
    (and (venv-exists-p dir)
         (%record-matches-p (%make-record owner specs (mapcar #'pathname files)
                                          (and lock (pathname lock)))
                            (%read-record-file (%record-file dir owner)))
         (%version-ok-p dir python-version))))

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

(defun %read-specs (prompt)
  (format *query-io* prompt)
  (force-output *query-io*)
  (let ((*read-eval* nil))
    (uiop:ensure-list (read *query-io*))))

(defun %pip-version (dir)
  "Version of pip in DIR, or NIL if it could not be determined."
  (multiple-value-bind (out code)
      (%run-1 (list (uiop:native-namestring (venv-python dir)) "-m" "pip" "--version"))
    (when (and (eql code 0) (> (length out) 4) (string= "pip " out :end2 4))
      (subseq out 4 (position #\Space out :start 4)))))

(defun %install-lock (dir owner lock)
  "Install OWNER's LOCK file (pylock.toml) into DIR, alone."
  (let ((installer (installer)))
    (when (eq installer :pip)
      (%ensure-pip dir)
      (let ((version (%pip-version dir)))
        (when (and version (uiop:version< version "26.1"))
          (%fail "pip ~A cannot install from ~A: use uv (ASDF-PYTHON:*INSTALLER* :UV) or pip 26.1+."
                 version (uiop:native-namestring lock)))))
    (%note "installing ~A of ~A into ~A" (file-namestring lock) owner (uiop:native-namestring dir))
    (let ((command (install-command dir nil (list lock) :installer installer)))
      (multiple-value-bind (out code) (%run-1 command)
        (unless (eql code 0)
          (error 'requirements-install-failed :command command :exit-code code
                                              :output out :owner owner :venv dir))))))

(defun %install (dir owner specs files lock)
  "Install OWNER's requirements into DIR: LOCK alone, else SPECS and FILES
with every other owner's (%INSTALL-JOINT). A lock never shares a venv."
  (let* ((others (remove owner (venv-requirements dir)
                         :key (lambda (r) (getf r :owner)) :test #'equal))
         (locked (remove-if-not (lambda (r) (getf r :lock)) others)))
    (flet ((owners (records) (mapcar (lambda (r) (getf r :owner)) records)))
      (cond ((and lock others)
             (error 'lock-needs-own-venv :owner owner :venv dir :others (owners others)))
            (lock (%install-lock dir owner lock))
            (locked
             (error 'lock-needs-own-venv :owner owner :venv dir :others (owners locked)))
            (t (%install-joint dir owner specs files))))))

(defun %install-joint (dir owner specs files)
  "Install OWNER's SPECS and FILES into DIR, passing every other owner's
requirements and the venv's pins. A failure signals REQUIREMENTS-CONFLICT
when OWNER's own requirements resolve alone (dry run), naming the owners it
clashes with; otherwise REQUIREMENTS-INSTALL-FAILED."
  (let* ((others (remove owner (venv-requirements dir)
                         :key (lambda (r) (getf r :owner)) :test #'equal))
         (all-specs (remove-duplicates
                     (append (loop for r in others append (%record-effective-specs r)) specs)
                     :test #'equal :from-end t))
         (all-files (remove-duplicates
                     (append (loop for r in others append (%record-existing-files r)) files)
                     :test #'equal :key #'uiop:native-namestring :from-end t))
         (installer (installer))
         (constraints (%pin-files dir :constraints))
         (overrides (and (eq installer :uv) (%pin-files dir :overrides))))
    (labels ((command (specs files &optional dry-run)
             (install-command dir specs files :installer installer :dry-run dry-run
                                              :constraints constraints :overrides overrides))
           (resolves-p (specs files)
             (eql 0 (nth-value 1 (%run-1 (command specs files t))))))
      (when (or all-specs all-files)
        (%note "installing requirements of ~A into ~A" owner (uiop:native-namestring dir))
        (when (eq installer :pip) (%ensure-pip dir))
        (let ((command (command all-specs all-files)))
          (multiple-value-bind (out code) (%run-1 command)
            (unless (eql code 0)
              (let ((culprits
                      (and others
                           (resolves-p specs files)
                           (or (loop for r in others
                                     unless (resolves-p (append (%record-effective-specs r) specs)
                                                        (append (%record-existing-files r) files))
                                       collect (getf r :owner))
                               ;; Only the whole set clashes.
                               (mapcar (lambda (r) (getf r :owner)) others)))))
                (if culprits
                    (error 'requirements-conflict :command command :exit-code code :output out
                                                  :owner owner :venv dir :specs specs
                                                  :conflicting-owners culprits)
                    (error 'requirements-install-failed :command command :exit-code code
                                                        :output out :owner owner :venv dir))))))))))

(defun install-requirements (specs &key files lock venv (owner "user") force
                                      (python-version (%python-version-setting)))
  "Install requirement SPECS (pip strings: \"numpy>=2\", a wheel path, ...)
and requirement FILES, or a LOCK file (pylock.toml) alone, into VENV (or the
venv OWNER was split into), creating it first, unless OWNER's record already
matches. → venv directory, and T when an install ran.

One image at a time creates or installs into a venv (WITH-VENV-LOCK);
waiting longer than *LOCK-WAIT* signals VENV-LOCKED.

A failed install signals REQUIREMENTS-INSTALL-FAILED, or REQUIREMENTS-CONFLICT
when OWNER's requirements resolve alone but not with the other systems in
the venv; LOCK-NEEDS-OWN-VENV when a lock would share a venv. Restarts:
  RETRY             install again
  USE-VALUE specs   install these instead (kept until the declared ones change)
  ADD-CONSTRAINTS   pin versions for the venv (-c), then install again
  ADD-OVERRIDES     uv only: force versions over declared bounds, then again
  USE-SEPARATE-VENV conflict or shared lock: move OWNER into its own venv (kept)
  CONTINUE          go on without
PYTHON-VERSION (default *PYTHON-VERSION*, $ASDF_PYTHON_VERSION): the venv's
Python; an existing venv on another version signals PYTHON-VERSION-MISMATCH,
restarts RECREATE-VENV (no other owner in it), USE-SEPARATE-VENV, CONTINUE.
*ON-CONFLICT* :SPLIT picks USE-SEPARATE-VENV itself. With policy :NEVER:
CONTINUE and INSTALL (install anyway)."
  (let ((split (%split-target (venv-directory venv) owner)))
    (when split
      (return-from install-requirements
        (install-requirements specs :files files :lock lock :venv split :owner owner :force force
                                    :python-version python-version))))
  (let* ((dir (venv-directory venv))
         (files (mapcar #'pathname files))
         (lock (and lock (pathname lock)))
         (record (%make-record owner specs files lock))
         (effective specs))
    (flet ((installed-p ()
             (and (not force)
                  (venv-exists-p dir)
                  (%record-matches-p record (%read-record-file (%record-file dir owner)))
                  (%version-ok-p dir python-version))))
      (when (installed-p)
        (return-from install-requirements (values dir nil)))
      (when (eq (%install-policy) :never)
        (restart-case (error 'requirements-not-installed :owner owner :venv dir)
          (continue ()
            :report "Go on without installing them."
            (return-from install-requirements (values dir nil)))
          (install ()
            :report "Install them anyway.")))
      (with-venv-lock (dir)
        ;; Another image may have installed the same while this one waited.
        (when (installed-p)
          (return-from install-requirements (values dir nil)))
        (if (venv-exists-p dir)
            (let ((target (and python-version (%check-venv-version dir python-version owner))))
              (when target
                (%note "~A moves to its own venv ~A" owner (uiop:native-namestring target))
                (return-from install-requirements
                  (install-requirements specs :files files :lock lock :venv target
                                              :owner owner :force force
                                              :python-version python-version))))
            (%create-venv dir python-version))
        (loop
          (restart-case
              (handler-bind (((or requirements-conflict lock-needs-own-venv)
                               (lambda (c)
                                 (when (eq (%on-conflict) :split)
                                   (let ((r (find-restart 'use-separate-venv c)))
                                     (when r (invoke-restart r nil)))))))
                (%install dir owner effective files lock)
                (%write-record dir (if (equal effective specs)
                                       record
                                       (append record (list :effective effective))))
                (return (values dir t)))
            (retry ()
              :report "Run the install again.")
            (use-value (new-specs)
              :report (lambda (s)
                        (format s "Install other requirement specs for ~A (kept until its declared ones change)."
                                owner))
              :interactive (lambda () (list (%read-specs "Requirement specs (a string or a list of strings): ")))
              (setf effective (uiop:ensure-list new-specs)))
            (add-constraints (pins)
              :report "Pin versions for the whole venv (constraints), then install again."
              :interactive (lambda () (list (%read-specs "Constraints, e.g. (\"numpy==1.26.4\"): ")))
              (add-venv-constraints (uiop:ensure-list pins) dir))
            (add-overrides (pins)
              :test (lambda (c) (declare (ignore c)) (eq (installer) :uv))
              :report "Force versions for the whole venv over declared bounds (uv overrides), then install again."
              :interactive (lambda () (list (%read-specs "Overrides, e.g. (\"numpy==2.1.0\"): ")))
              (add-venv-overrides (uiop:ensure-list pins) dir))
            (use-separate-venv (&optional target)
              :test (lambda (c) (or (null c) (typep c '(or requirements-conflict lock-needs-own-venv))))
              :report (lambda (s) (format s "Move ~A into a venv of its own (kept)." owner))
              :interactive (lambda ()
                             (format *query-io* "Venv name or path (empty: ~A): " (%owner-file-name owner))
                             (force-output *query-io*)
                             (let ((line (read-line *query-io*)))
                               (list (and (plusp (length line)) line))))
              (let ((target (split-requirements owner :venv dir :target target)))
                (%note "~A moves to its own venv ~A" owner (uiop:native-namestring target))
                (return-from install-requirements
                  (install-requirements specs :files files :lock lock :venv target
                                              :owner owner :force force
                                              :python-version python-version))))
            (continue ()
              :report "Go on without installing them."
              (return-from install-requirements (values dir nil)))))))))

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
  "import os, sys, sysconfig
g = sysconfig.get_config_var
p = sysconfig.get_paths()
ft = bool(g('Py_GIL_DISABLED'))
def libpython():
    if os.name == 'nt':
        dll = 'python%d%d%s.dll' % (sys.version_info[0], sys.version_info[1], 't' if ft else '')
        dirs, names = [sys.base_prefix, os.path.dirname(getattr(sys, '_base_executable', '') or '')], [dll]
    else:
        dirs, names = [], []
        if g('PYTHONFRAMEWORK') and g('PYTHONFRAMEWORKPREFIX'):
            dirs.append(g('PYTHONFRAMEWORKPREFIX'))
        dirs += [g('LIBDIR'), os.path.join(sys.base_prefix, 'lib')]
        names = [n for n in (g('INSTSONAME'), g('LDLIBRARY')) if n and not n.endswith('.a')]
    for d in dirs:
        for n in names:
            if d and os.path.isfile(os.path.join(d, n)):
                return os.path.abspath(os.path.join(d, n))
    return None
for k, v in (('version', '%d.%d.%d' % sys.version_info[:3]),
             ('executable', sys.executable), ('prefix', sys.prefix),
             ('base-prefix', sys.base_prefix), ('purelib', p['purelib']),
             ('platlib', p['platlib']), ('include', p['include']),
             ('libdir', g('LIBDIR')), ('ldlibrary', g('LDLIBRARY')),
             ('soabi', g('SOABI')), ('libpython', libpython()),
             ('free-threaded', '1' if ft else '')):
    print('%s\\t%s' % (k, '' if v is None else v))
")

(defun %info-cache-file (dir)
  ;; Not .sexp: VENV-REQUIREMENTS reads those as install records.
  (merge-pathnames "python.info" (%records-directory dir)))

(defun %python-stamp (dir)
  "What changes when DIR's Python does: the interpreter it resolves to, its
date, and pyvenv.cfg's date. NIL when there is no interpreter."
  (let* ((python (venv-python dir))
         (real (uiop:probe-file* python :truename t))
         (cfg (uiop:probe-file* (merge-pathnames "pyvenv.cfg" dir))))
    (when real
      (list (uiop:native-namestring real)
            (file-write-date real)
            (and cfg (file-write-date cfg))))))

(defun %read-python-info (dir)
  "Run DIR's Python once for VENV-PYTHON-INFO."
  (let* ((python (uiop:native-namestring (venv-python dir)))
         (out (%run (list python "-c" *info-script*) 'python-command-failed)))
    (loop for line in (uiop:split-string (string-right-trim '(#\Newline #\Return) out)
                                         :separator '(#\Newline))
          for tab = (position #\Tab line)
          when tab
            append (let ((key (%keyword (subseq line 0 tab)))
                         (value (string-right-trim '(#\Return) (subseq line (1+ tab)))))
                     (list key
                           (if (eq key :free-threaded)
                               (plusp (length value))
                               (and (plusp (length value)) value)))))))

(defun venv-python-info (&optional venv)
  "Plist about VENV's interpreter: :VERSION (\"3.14.2\") :EXECUTABLE :PREFIX
:BASE-PREFIX :PURELIB :PLATLIB :INCLUDE :LIBDIR :LDLIBRARY :SOABI :LIBPYTHON
(strings, NIL when unknown) and :FREE-THREADED (T or NIL). :LIBPYTHON is the
absolute path of the shared libpython for an embedding wrapper, NIL when the
build has none. Read once, cached in <venv>/.asdf-python/python.info until
the venv's Python changes."
  (let* ((dir (venv-directory venv))
         (stamp (%python-stamp dir))
         (cache (%info-cache-file dir))
         (cached (and stamp (%read-record-file cache))))
    (if (and cached (equal (getf cached :stamp) stamp))
        (getf cached :info)
        (let ((info (%read-python-info dir)))
          (when stamp
            ;; A read-only venv just goes uncached.
            (handler-case (%write-sexp cache (list :stamp stamp :info info))
              (file-error () nil)))
          info))))

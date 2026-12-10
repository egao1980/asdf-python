(in-package #:asdf-python/tests)

;;; :python-version: uv-managed interpreters (fetched by uv when missing),
;;; version as venv identity, libpython in VENV-PYTHON-INFO.

(defun uv-skip-reason ()
  (or (skip-reason :uv)
      (and (null (ap:find-executable "uv")) "no uv on this host")))

(defmacro with-version-venvs ((root) &body body)
  `(let ((reason (uv-skip-reason)))
     (if reason
         (skip reason)
         (with-test-venvs (,root :uv)
           (let ((ap:*python-version* nil))
             (with-env ("ASDF_PYTHON_VERSION" "")
               ,@body))))))

(defun version-prefix-p (prefix info)
  (let ((v (getf info :version)))
    (and v (eql 0 (search (concatenate 'string prefix ".") v)))))

(defparameter *info-keys*
  '(:version :executable :prefix :base-prefix :purelib :platlib :include
    :libdir :ldlibrary :soabi :libpython :free-threaded))

(deftest-parametrize venv-on-version
    ((version free-threaded) ("3.13" nil) ("3.14" nil) ("3.14t" t))
  (with-version-venvs (root)
    (let* ((dir (ap:install-requirements '("asdfpy-alpha") :venv version :owner "a"
                                                           :python-version version))
           (info (ap:venv-python-info dir)))
      (ok (venv-imports-p dir "asdfpy_alpha") "installed")
      (ok (every (lambda (k) (member k info)) *info-keys*) "every key present")
      (ok (version-prefix-p (string-right-trim "t" version) info)
          (format nil "Python ~A (~A)" version (getf info :version)))
      (ok (eq (getf info :free-threaded) free-threaded) "free-threaded flag")
      (ok (and (getf info :libpython) (uiop:probe-file* (getf info :libpython)))
          (format nil "libpython on disk: ~A" (getf info :libpython)))
      (ok (uiop:probe-file* (ap::%info-cache-file dir)) "info cached in the venv")
      (ok (equal (ap:venv-python-info dir) info) "cached read gives the same")
      (ap::%write-sexp (ap::%info-cache-file dir) (list :stamp '("elsewhere" 0 0) :info '(:version "0.0.0")))
      (ok (equal (ap:venv-python-info dir) info) "a cache for another interpreter is read again")
      (ok (ap:requirements-installed-p "a" '("asdfpy-alpha") :venv version
                                                             :python-version version))
      (ok (null (nth-value 1 (ap:install-requirements '("asdfpy-alpha") :venv version :owner "a"
                                                                         :python-version version)))
          "same version: no second install"))))

(defun make-313 (&optional (owners '("a")))
  "Venv \"v\" on 3.13 holding asdfpy-alpha for each of OWNERS."
  (dolist (o owners)
    (ap:install-requirements '("asdfpy-alpha") :venv "v" :owner o :python-version "3.13"))
  (ap:venv-directory "v"))

(defun install-314 (restart &optional (owner "a"))
  "Ask for 3.14 in venv \"v\"; invoke RESTART on the mismatch. → venv, restarts offered."
  (let ((offered nil))
    (values (handler-bind ((ap:python-version-mismatch
                             (lambda (c)
                               (setf offered (mapcar #'restart-name (compute-restarts c)))
                               (invoke-restart restart))))
              (ap:install-requirements '("asdfpy-alpha") :venv "v" :owner owner
                                                         :python-version "3.14"))
            offered)))

(deftest version-mismatch
  (with-version-venvs (root)
    (let* ((dir (make-313))
           (c (handler-case (ap:install-requirements '("asdfpy-alpha") :venv "v" :owner "a"
                                                                       :python-version "3.14")
                (ap:python-version-mismatch (c) c))))
      (ok (typep c 'ap:python-version-mismatch))
      (when c
        (ok (dir= (ap::requirements-error-venv c) dir))
        (ok (equal (ap:python-version-mismatch-wanted c) "3.14"))
        (ok (eql 0 (search "3.13." (ap:python-version-mismatch-found c)))))
      (ok (not (ap:requirements-installed-p "a" '("asdfpy-alpha") :venv "v" :python-version "3.14"))
          "not installed for 3.14")
      (ok (ap:requirements-installed-p "a" '("asdfpy-alpha") :venv "v")
          "no version asked: as before")
      (ok (signals (ap:ensure-venv "v" "3.14t") 'ap:python-version-mismatch)
          "3.14t is not 3.14 nor 3.13"))))

(deftest mismatch-recreate
  (with-version-venvs (root)
    (let ((dir (make-313)))
      (ap:add-venv-constraints '("asdfpy-core<3") "v")
      (multiple-value-bind (new offered) (install-314 'ap:recreate-venv)
        (ok (member 'ap:recreate-venv offered) "offered: only a's records in it")
        (ok (member 'ap:use-separate-venv offered))
        (ok (member 'continue offered))
        (ok (dir= new dir) "same directory")
        (ok (version-prefix-p "3.14" (ap:venv-python-info dir)) "now 3.14")
        (ok (venv-imports-p dir "asdfpy_alpha") "a installed again")
        (ok (equal (ap:venv-constraints dir) '("asdfpy-core<3")) "pins kept")))))

(deftest mismatch-recreate-not-offered
  (with-version-venvs (root)
    (make-313 '("a" "b"))
    (multiple-value-bind (new offered) (install-314 'continue)
      (declare (ignore new))
      (ok (not (member 'ap:recreate-venv offered)) "b's records in it: no recreate")
      (ok (member 'ap:use-separate-venv offered)))
    (let ((offered nil))
      (handler-bind ((ap:python-version-mismatch
                       (lambda (c)
                         (setf offered (mapcar #'restart-name (compute-restarts c)))
                         (continue c))))
        (ap:ensure-venv "v" "3.14"))
      (ok (not (member 'ap:use-separate-venv offered)) "ensure-venv has no owner to split"))))

(deftest mismatch-separate
  (with-version-venvs (root)
    (let* ((dir (make-313))
           (new (install-314 'ap:use-separate-venv)))
      (ok (not (dir= new dir)) "a venv of its own")
      (ok (dir= new (ap:venv-directory "a--py3.14")))
      (ok (version-prefix-p "3.14" (ap:venv-python-info new)))
      (ok (venv-imports-p new "asdfpy_alpha"))
      (ok (version-prefix-p "3.13" (ap:venv-python-info dir)) "the old venv stays on 3.13")
      (ok (dir= (ap:requirements-venv "a" dir) new) "split kept")
      (ok (null (nth-value 1 (ap:install-requirements '("asdfpy-alpha") :venv "v" :owner "a"
                                                                         :python-version "3.14")))
          "next load: nothing to do"))))

(deftest mismatch-continue
  (with-version-venvs (root)
    (let ((dir (make-313)))
      (ok (dir= (install-314 'continue) dir))
      (ok (version-prefix-p "3.13" (ap:venv-python-info dir)) "left on 3.13")
      (ok (signals (ap:install-requirements '("asdfpy-alpha") :venv "v" :owner "a"
                                                              :python-version "3.14")
                   'ap:python-version-mismatch)
          "CONTINUE is for this load only"))))

(deftest pip-version-not-found
  (with-fresh-directory (root "pipver")
    (let ((ap:*venv-root* root) (ap:*installer* :pip) (ap:*verbose* nil))
      (let ((c (handler-case (ap:ensure-venv "x" "3.99") (ap:python-not-found (c) c))))
        (ok (typep c 'ap:python-version-not-found))
        (when c
          (ok (equal (ap:python-version-not-found-version c) "3.99"))
          (ok (equal (ap:python-not-found-tried c) '("python3.99")))))
      (ok (equal (handler-bind ((ap:python-version-not-found
                                  (lambda (c) (declare (ignore c)) (use-value "/x/python3.99"))))
                   (ap:venv-create-command (merge-pathnames "y/" root) :python-version "3.99"))
                 (list "/x/python3.99" "-m" "venv" (ap::%native-directory (merge-pathnames "y/" root))))
          "USE-VALUE supplies one"))))

(deftest version-settings
  (with-env ("UV_PYTHON_PREFERENCE" "")
    (ok (equal (ap:venv-create-command #p"/tmp/v/" :installer :uv :python-version "3.14t")
               (list (ap::%uv) "venv" "--python" "3.14t" "--managed-python" (ap::%native-directory #p"/tmp/v/")))
        "uv: a uv-managed interpreter"))
  (with-env ("UV_PYTHON_PREFERENCE" "only-managed")
    (ok (equal (ap:venv-create-command #p"/tmp/v/" :installer :uv :python-version "3.14t")
               (list (ap::%uv) "venv" "--python" "3.14t" (ap::%native-directory #p"/tmp/v/")))
        "$UV_PYTHON_PREFERENCE set: no --managed-python (uv refuses both, #11)"))
  (dolist (bad '("3.x" "" "py3" "3.14.1.2" "3.14tt"))
    (ok (signals (ap::%parse-python-version bad) 'ap:asdf-python-error) bad))
  (ok (equal (multiple-value-list (ap::%parse-python-version "3.14t")) '((3 14) t)))
  (let ((c (req "versioned" "asdf-python-fixture/local")))
    (let ((ap:*python-version* nil))
      (with-env ("ASDF_PYTHON_VERSION" "")
        (ok (equal (ap::%component-python-version c) "3.14t") "component's own")
        (ok (null (ap::%component-python-version (req "named" "asdf-python-fixture/local")))
            "none: today's behaviour"))
      (with-env ("ASDF_PYTHON_VERSION" "3.13")
        (ok (equal (ap::%component-python-version c) "3.13") "env over the component")
        (let ((ap:*python-version* "3.15"))
          (ok (equal (ap::%component-python-version c) "3.15") "special over env"))))))

(deftest retry-is-asdf-retry
  (ok (eq 'ap::retry 'asdf:retry) "handlers name the restart as asdf:retry (#10)"))

(in-package #:asdf-python/tests)

;;; Real venvs, offline: wheels built locally, installed with --no-index.
;;; Skipped when the host has no Python (or no uv, for the uv leg).

(defun host-python ()
  (let ((p (or (ap:find-executable "python3") (ap:find-executable "python"))))
    (and p (uiop:native-namestring p))))

(defparameter *wheels*
  '(("asdfpy-alpha" "0.1")
    ("asdfpy-beta" "0.1")
    ;; A real conflict: old needs core<2, new needs core>=2.
    ("asdfpy-core" "1.0")
    ("asdfpy-core" "2.0")
    ("asdfpy-old" "1.0" "asdfpy-core<2")
    ("asdfpy-new" "1.0" "asdfpy-core>=2"))
  "(name version . requires) for each wheel the tests install.")

(defun make-wheelhouse (dir)
  (let ((script (uiop:native-namestring (merge-pathnames "make_wheel.py" *fixture-dir*))))
    (loop for (name version . requires) in *wheels*
          do (uiop:run-program (list* (host-python) script (uiop:native-namestring dir)
                                      name version requires)
                               :output nil :error-output :output))
    dir))

(defun venv-imports-p (venv &rest modules)
  (zerop (nth-value 2 (uiop:run-program
                       (list (uiop:native-namestring (ap:venv-python venv)) "-c"
                             (format nil "import ~{~A~^, ~}" modules))
                       :ignore-error-status t :output nil :error-output nil))))

(defmacro with-test-venvs ((root installer) &body body)
  (let ((wheels (gensym)))
    `(with-fresh-directory (,root "venvs")
       (with-fresh-directory (,wheels "wheels")
         (make-wheelhouse ,wheels)
         (let ((ap:*venv-root* ,root)
               (ap:*venv* nil)
               (ap:*installer* ,installer)
               (ap:*install-policy* :install)
               (ap:*install-args* (list "--no-index" "--find-links"
                                        (uiop:native-namestring ,wheels)))
               (ap:*verbose* nil))
           (with-env ("ASDF_PYTHON_VENV" "")
             ,@body))))))

(defun host-python-makes-venvs-p ()
  "Debian/Ubuntu split ensurepip into python3-venv: without it `python -m venv` fails."
  (zerop (nth-value 2 (uiop:run-program (list (host-python) "-c" "import ensurepip")
                                        :ignore-error-status t :output nil :error-output nil))))

(defun skip-reason (installer)
  (cond ((null (host-python)) "no Python on this host")
        ((and (eq installer :pip) (not (host-python-makes-venvs-p)))
         "host Python has no ensurepip (python3-venv)")
        ((and (eq installer :uv) (null (ap:find-executable "uv"))) "no uv on this host")))

(deftest-parametrize shared-venv
    ((installer) (:pip) (:uv))
  (let ((reason (skip-reason installer)))
    (if reason
        (skip reason)
        (with-test-venvs (root installer)
          (let ((dir (ap:ensure-python-requirements (req "base"))))
            (ok (ap:venv-exists-p dir) "venv created")
            (ok (dir= dir (merge-pathnames "default/" root)) "the shared default venv")
            (ok (venv-imports-p dir "asdfpy_alpha") "alpha installed")
            (ok (eq (nth-value 1 (ap:install-requirements '("asdfpy-alpha") :venv dir
                                                          :owner "asdf-python-fixture/base"))
                    nil)
                "already installed: no second install")
            (ap:ensure-python-requirements (req "more"))
            (ok (venv-imports-p dir "asdfpy_alpha" "asdfpy_beta") "a second system shares it")
            (ok (= 2 (length (ap:venv-requirements dir))) "one record per owner")
            (let ((info (ap:venv-python-info dir)))
              (ok (getf info :version))
              (ok (getf info :purelib))
              (ok (search (ap::%native-directory dir) (getf info :prefix)) "prefix is the venv"))
            (ok (signals (ap:install-requirements '("asdfpy-missing") :venv dir :owner "x")
                         'ap:requirements-install-failed))
            (ok (= 2 (length (ap:venv-requirements dir))) "a failed install records nothing")
            (ok (ap:delete-venv dir))
            (ok (not (ap:venv-exists-p dir))))))))

(deftest load-system
  (let ((reason (skip-reason (if (ap:find-executable "uv") :uv :pip))))
    (if reason
        (skip reason)
        (with-test-venvs (root nil)
          (let ((warned nil))
            (handler-bind ((ap:python-requirements-missing
                             (lambda (w) (setf warned t) (muffle-warning w))))
              (asdf:load-system (fixture-system)))
            (ok warned ":optional failure warns")
            (ok (null (ap:python-requirements-venv (req "maybe"))))
            (let ((dir (ap:system-venv "asdf-python-fixture")))
              (ok (dir= dir (merge-pathnames "default/" root)))
              (ok (venv-imports-p dir "asdfpy_alpha" "asdfpy_beta"))))))))

(deftest venv-environment-for-children
  (let ((reason (skip-reason (if (ap:find-executable "uv") :uv :pip))))
    (if reason
        (skip reason)
        (with-test-venvs (root nil)
          (let ((dir (ap:ensure-venv "env")))
            (ap:with-venv-environment (dir)
              (ok (string= (uiop:getenv "VIRTUAL_ENV") (ap::%native-directory dir)))
              (ok (search (ap::%native-directory dir)
                          (uiop:run-program '("python" "-c" "import sys; print(sys.prefix)")
                                            :output :string))
                  "plain `python` on PATH is the venv's")))))))

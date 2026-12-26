(in-package #:asdf-python/tests)

;;; Install lock (no Python needed) and pylock.toml installs.

(defun write-lock (dir)
  "Pretend another image holds DIR's install lock."
  (let ((path (ap::%lock-file dir)))
    (ensure-directories-exist path)
    (with-open-file (s path :direction :output :if-exists :supersede)
      (with-standard-io-syntax
        (prin1 (list :token "someone-else" :host "elsewhere" :lisp "SBCL" :time 0) s)))
    path))

(deftest venv-lock
  (with-fresh-directory (dir "lock")
    (let ((ap:*verbose* nil))
      (ok (eq (ap:with-venv-lock (dir) :ran) :ran))
      (ok (not (uiop:probe-file* (ap::%lock-file dir))) "released after the body")
      (ok (eq (ap:with-venv-lock (dir) (ap:with-venv-lock (dir) :nested)) :nested)
          "nested use of one venv shares the lock")
      (let ((path (write-lock dir)))
        (let ((ap:*lock-wait* 0) (ap:*stale-lock-age* 3600))
          (let ((c (handler-case (ap:with-venv-lock (dir) :ran) (ap:venv-locked (c) c))))
            (ok (typep c 'ap:venv-locked) "held elsewhere past *lock-wait*")
            (ok (equal (getf (ap:venv-locked-holder c) :host) "elsewhere") "says who holds it"))
          (ok (eq (handler-bind ((ap:venv-locked
                                   (lambda (c) (declare (ignore c)) (invoke-restart 'ap:break-lock))))
                    (ap:with-venv-lock (dir) :ran))
                  :ran)
              "BREAK-LOCK takes it"))
        (write-lock dir)
        (let ((ap:*stale-lock-age* 0))
          (ok (eq (ap:with-venv-lock (dir) :ran) :ran) "a stale lock is removed"))
        (write-lock dir)
        (ap::%release-lock path "my-token")
        (ok (uiop:probe-file* path) "release leaves another image's lock alone")
        (delete-file path)))))

#+sb-thread
(deftest venv-lock-waits
  (with-fresh-directory (dir "wait")
    (let* ((ap:*verbose* nil)
           (taken nil)
           (holder (sb-thread:make-thread
                    (lambda ()
                      (let ((ap:*verbose* nil))
                        (ap:with-venv-lock (dir)
                          (setf taken t)
                          (sleep 1))))))
           (start (get-internal-real-time)))
      (loop until taken do (sleep 0.05))
      (let ((ap:*lock-wait* 30))
        (ok (eq (ap:with-venv-lock (dir) :mine) :mine) "gets the lock once released"))
      (ok (> (- (get-internal-real-time) start) (* 0.5 internal-time-units-per-second))
          "waited for the holder")
      (sb-thread:join-thread holder))))

(deftest lock-records
  (with-fresh-directory (dir "lockrec")
    (let ((lock (merge-pathnames "pylock.toml" dir)))
      (with-open-file (s lock :direction :output) (write-line "lock-version = \"1.0\"" s))
      (ok (signals (ap::%make-record "o" '("six") nil lock) 'ap:asdf-python-error)
          "a lock does not mix with packages")
      (ok (getf (ap::%make-record "o" nil nil lock) :lock-contents)))))

(deftest lock-component-venv
  (let ((ap:*venv-root* #p"/tmp/root/") (ap:*venv* nil))
    (with-env ("ASDF_PYTHON_VENV" "")
      (let ((c (req "pinned" "asdf-python-fixture/local")))
        (ok (dir= (ap::%component-venv c) #p"/tmp/root/asdf-python-fixture--local--pinned/")
            "a locked component defaults to a venv of its own")
        (ok (dir= (ap:python-requirements-lock-file c) (merge-pathnames "pylock.toml" *fixture-dir*)))))))

(defun make-pylock (dir wheels requirement)
  "pylock.toml for REQUIREMENT from WHEELS, made with uv. → its pathname."
  (let ((in (merge-pathnames "req.in" dir))
        (out (merge-pathnames "pylock.toml" dir)))
    (with-open-file (s in :direction :output :if-exists :supersede) (write-line requirement s))
    (uiop:run-program (list (uiop:native-namestring (ap:find-executable "uv")) "pip" "compile"
                            (uiop:native-namestring in) "--no-index" "--find-links"
                            (uiop:native-namestring wheels) "-o" (uiop:native-namestring out) "-q")
                      :output nil :error-output :output)
    out))

(deftest-parametrize pylock-install
    ((installer) (:pip) (:uv))
  (let ((reason (or (skip-reason installer)
                    (and (null (ap:find-executable "uv")) "no uv to write pylock.toml"))))
    (if reason
        (skip reason)
        (with-test-venvs (root installer)
          (let* ((wheels (third ap:*install-args*))
                 (lock (make-pylock root (uiop:parse-native-namestring wheels) "asdfpy-old"))
                 (dir (ap:ensure-venv "locked"))
                 (pip-version (when (eq installer :pip)
                                (uiop:run-program
                                 (list (uiop:native-namestring (ap:venv-python dir))
                                       "-c" "import pip; print(pip.__version__)")
                                 :output :line))))
            (ok (search "lock-version =" (uiop:read-file-string lock)) "uv wrote a pylock file")
            (if (and pip-version (uiop:version< pip-version "26.1"))
                (ok (handler-case
                        (progn (ap:install-requirements nil :lock lock :venv "locked" :owner "l") nil)
                      (ap:asdf-python-error (e)
                        (search "pip 26.1" (princ-to-string e))))
                    (format nil "pip ~A needs a clear upgrade message" pip-version))
                (progn
                  (ok (nth-value 1 (ap:install-requirements nil :lock lock :venv "locked" :owner "l")))
                  (ok (venv-imports-p dir "asdfpy_old"))
                  (ok (null (nth-value 1 (ap:install-requirements nil :lock lock :venv "locked"
                                                                       :owner "l")))
                      "installed: no second install")
                  (ok (signals (ap:install-requirements '("asdfpy-alpha") :venv "locked" :owner "a")
                               'ap:lock-needs-own-venv)
                      "a system cannot join a locked venv")
                  (let ((a (handler-bind ((ap:lock-needs-own-venv
                                            (lambda (c) (declare (ignore c))
                                              (invoke-restart 'ap:use-separate-venv))))
                             (ap:install-requirements '("asdfpy-alpha") :venv "locked" :owner "a"))))
                    (ok (not (dir= a dir)) "USE-SEPARATE-VENV moves it out")
                    (ok (venv-imports-p a "asdfpy_alpha")))
                  (ap:install-requirements '("asdfpy-beta") :owner "b")
                  (ok (signals (ap:install-requirements nil :lock lock :owner "l2")
                               'ap:lock-needs-own-venv)
                      "a lock cannot join a shared venv"))))))))

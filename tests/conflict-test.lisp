(in-package #:asdf-python/tests)

;;; Version conflicts in a shared venv, offline. System "a" installs
;;; asdfpy-old (core<2); system "b" wants asdfpy-new (core>=2).

(defun core-version (venv)
  (string-trim '(#\Newline #\Return #\Space)
               (uiop:run-program
                (list (uiop:native-namestring (ap:venv-python venv)) "-c"
                      "import importlib.metadata as m; print(m.version('asdfpy-core'))")
                :output :string)))

(defmacro with-conflict ((root shared installer) &body body)
  "A venv where \"a\" holds asdfpy-old, so \"b\" asking for asdfpy-new conflicts."
  `(let ((reason (skip-reason ,installer)))
     (if reason
         (skip reason)
         (with-test-venvs (,root ,installer)
           (let ((,shared (ap:install-requirements '("asdfpy-old") :owner "a")))
             (declare (ignorable ,shared))
             ,@body)))))

(defun install-b (&rest handlers)
  "Install b's asdfpy-new; HANDLERS is a function called with each conflict."
  (handler-bind ((ap:requirements-conflict
                   (lambda (c) (dolist (h handlers) (funcall h c)))))
    (ap:install-requirements '("asdfpy-new") :owner "b")))

(deftest-parametrize conflict-detected
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (let ((c (handler-case (install-b) (ap:requirements-conflict (c) c))))
      (ok (typep c 'ap:requirements-conflict))
      (when c
        (ok (equal (ap:requirements-conflict-owners c) '("a")) "names the system it clashes with")
        (ok (equal (ap:requirements-conflict-specs c) '("asdfpy-new")))
        (ok (typep c 'ap:requirements-install-failed) "still an install failure")))
    (ok (string= (core-version shared) "1.0") "a's packages are untouched")
    (let ((c (handler-case (ap:install-requirements '("asdfpy-missing") :owner "m")
               (ap:requirements-install-failed (c) c))))
      (ok (and c (not (typep c 'ap:requirements-conflict)))
          "a package that cannot install alone is no conflict"))))

(deftest-parametrize split-venv
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (let ((b (install-b (lambda (c) (declare (ignore c)) (invoke-restart 'ap:use-separate-venv)))))
      (ok (not (dir= b shared)) "b got its own venv")
      (ok (dir= b (ap:venv-directory "b")) "named after b, under the venv root")
      (ok (string= (core-version b) "2.0"))
      (ok (string= (core-version shared) "1.0"))
      (ok (equal (mapcar #'car (ap:venv-splits shared)) '("b")))
      (ok (dir= (ap:requirements-venv "b") b))
      (ok (equal (multiple-value-list (ap:install-requirements '("asdfpy-new") :owner "b"))
                 (list b nil))
          "the split is kept: the next load installs nothing")
      (ok (ap:unsplit-requirements "b" shared))
      (ok (null (ap:venv-splits shared))))))

(deftest-parametrize on-conflict-split
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (let ((b (let ((ap:*on-conflict* :split)) (install-b))))
      (ok (not (dir= b shared)) "*on-conflict* :split splits by itself")
      (ok (string= (core-version b) "2.0")))))

(deftest-parametrize replace-specs
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (multiple-value-bind (dir installed)
        (install-b (lambda (c) (declare (ignore c)) (use-value '("asdfpy-alpha"))))
      (ok (dir= dir shared))
      (ok installed)
      (ok (venv-imports-p dir "asdfpy_alpha")))
    (ok (null (nth-value 1 (install-b)))
        "the replacement is kept while b's declared specs stay the same")
    (ok (nth-value 1 (ap:install-requirements '("asdfpy-alpha") :owner "z"))
        "a third system installs: others pass b's replacement, not its declared specs")))

(deftest-parametrize add-overrides
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (let ((offered nil))
      (install-b (lambda (c)
                   (setf offered (and (find-restart 'ap:add-overrides c) t))
                   (if offered
                       (invoke-restart 'ap:add-overrides '("asdfpy-core==2.0"))
                       (continue c))))
      (case installer
        (:uv
         (ok offered "uv offers overrides")
         (ok (equal (ap:venv-overrides shared) '("asdfpy-core==2.0")))
         (ok (string= (core-version shared) "2.0") "the override wins over a's core<2")
         (ok (venv-imports-p shared "asdfpy_old" "asdfpy_new")))
        (:pip
         (ok (not offered) "pip has no overrides"))))))

(deftest-parametrize add-constraints
    ((installer) (:pip) (:uv))
  (with-conflict (root shared installer)
    (let ((calls 0))
      (install-b (lambda (c)
                   (if (= (incf calls) 1)
                       (invoke-restart 'ap:add-constraints '("asdfpy-core==2.0"))
                       (continue c))))
      (ok (= calls 2) "a pin cannot settle a real conflict: it signals again")
      (ok (equal (ap:venv-constraints shared) '("asdfpy-core==2.0"))))
    (setf (ap:venv-constraints shared) nil)
    (ap:add-venv-constraints '("asdfpy-core==1.0") "pins")
    (ap:install-requirements '("asdfpy-core") :venv "pins" :owner "c")
    (ok (string= (core-version (ap:venv-directory "pins")) "1.0")
        "constraints hold back the newest version")))

(in-package #:asdf-python/tests)

;;; No Python needed: paths, settings, commands, records.

(defun dir= (a b)
  (string= (uiop:native-namestring a) (uiop:native-namestring b)))

(deftest venv-directory-resolution
  (let ((ap:*venv-root* #p"/tmp/root/")
        (ap:*venv* nil))
    (with-env ("ASDF_PYTHON_VENV" "")
      (ok (dir= (ap:venv-directory) #p"/tmp/root/default/") "default name under the root")
      (ok (dir= (ap:venv-directory "music") #p"/tmp/root/music/") "a name")
      (ok (dir= (ap:venv-directory "/opt/venvs/x") #p"/opt/venvs/x/") "a path string")
      (ok (dir= (ap:venv-directory #p"/opt/venvs/y/") #p"/opt/venvs/y/") "a pathname")
      (let ((ap:*venv* "shared"))
        (ok (dir= (ap:venv-directory) #p"/tmp/root/shared/") "*venv*"))
      (with-env ("ASDF_PYTHON_VENV" "/srv/venv")
        (ok (dir= (ap:venv-directory) #p"/srv/venv/") "$ASDF_PYTHON_VENV")))
    (let ((python (ap:venv-python "/v")))
      (ok (equal (pathname-name python) "python"))
      (ok (equal (pathname-type python) (if (uiop:os-windows-p) "exe" nil))
          (format nil "type of ~S" python))
      (ok (equal (car (last (pathname-directory python))) (if (uiop:os-windows-p) "Scripts" "bin"))
          (format nil "directory of ~S ~S" python (pathname-directory python)))))
  (let ((ap:*venv-root* nil))
    (with-env ("ASDF_PYTHON_VENV_ROOT" "/tmp/envroot")
      (ok (dir= (ap:venv-root) #p"/tmp/envroot/") "$ASDF_PYTHON_VENV_ROOT"))
    (with-env ("ASDF_PYTHON_VENV_ROOT" "")
      (ok (search "asdf-python" (uiop:native-namestring (ap:venv-root)))
          "XDG cache default"))))

(deftest settings
  (let ((ap:*installer* :pip)) (ok (eq (ap:installer) :pip)))
  (let ((ap:*installer* :uv)) (ok (eq (ap:installer) :uv)))
  (let ((ap:*installer* nil))
    (with-env ("ASDF_PYTHON_INSTALLER" "pip") (ok (eq (ap:installer) :pip) "env")))
  (let ((ap:*installer* :conda))
    (ok (signals (ap:installer) 'ap:asdf-python-error)))
  (let ((ap:*install-args* nil))
    (with-env ("ASDF_PYTHON_INSTALL_ARGS" "--no-index  --find-links /w")
      (ok (equal (ap::%install-args) '("--no-index" "--find-links" "/w")))))
  (let ((ap:*install-policy* :sometimes))
    (ok (signals (ap::%install-policy) 'ap:asdf-python-error))))

(deftest find-executable
  (unless (uiop:os-windows-p) (ok (ap:find-executable "sh")))
  (ok (null (ap:find-executable "asdf-python-no-such-command-xyz")))
  (ok (null (ap:find-executable "/no/such/dir/python"))))

(deftest commands
  (let ((ap:*python* "3.12"))
    (let ((cmd (ap:venv-create-command #p"/v/" :installer :uv)))
      (ok (equal (subseq cmd 1) (list "venv" "--python" "3.12" (ap::%native-directory #p"/v/"))) "uv venv")))
  (let ((cmd (ap:install-command #p"/v/" '("numpy>=2") '(#p"/r/req.txt")
                                 :installer :uv :args '("--no-index"))))
    (ok (equal (subseq cmd 1)
               (list "pip" "install" "--python" (uiop:native-namestring (ap:venv-python #p"/v/"))
                     "--no-index" "-r" (uiop:native-namestring #p"/r/req.txt") "numpy>=2"))))
  (let ((cmd (ap:install-command #p"/v/" '("six") nil :installer :pip :args nil)))
    (ok (equal cmd (list (uiop:native-namestring (ap:venv-python #p"/v/"))
                         "-m" "pip" "install" "--disable-pip-version-check" "six")))))

(deftest pin-commands
  (let ((c (uiop:native-namestring #p"/p/constraints.txt"))
        (o (uiop:native-namestring #p"/p/overrides.txt")))
    (let ((cmd (ap:install-command #p"/v/" '("x") nil :installer :uv :args nil :dry-run t
                                                      :constraints '(#p"/p/constraints.txt")
                                                      :overrides '(#p"/p/overrides.txt"))))
      (ok (equal (subseq cmd 5) (list "--dry-run" "-c" c "--override" o "x"))
          "uv: --dry-run, -c, --override"))
    (let ((cmd (ap:install-command #p"/v/" '("x") nil :installer :pip :args nil :dry-run t
                                                      :constraints '(#p"/p/constraints.txt"))))
      (ok (equal (subseq cmd 5) (list "--dry-run" "-c" c "x")) "pip: --dry-run, -c"))
    (ok (signals (ap:install-command #p"/v/" '("x") nil :installer :pip
                                                        :overrides '(#p"/p/overrides.txt"))
          'ap:asdf-python-error)
        "pip has no overrides")))

(deftest venv-pins-and-splits
  (with-fresh-directory (root "pins")
    (let ((ap:*venv-root* root) (ap:*venv* nil) (shared (merge-pathnames "shared/" root)))
      (with-env ("ASDF_PYTHON_VENV" "")
        (ok (equal (ap:add-venv-constraints '("a==1" "b<2") shared) '("a==1" "b<2")))
        (ok (equal (ap:add-venv-constraints '("b<2" "c") shared) '("a==1" "b<2" "c")) "no duplicates")
        (setf (ap:venv-constraints shared) nil)
        (ok (null (ap:venv-constraints shared)) "setf nil clears")
        (ok (equal (ap:add-venv-overrides '("x==2") shared) '("x==2")))
        (fake-venv shared)
        (ap::%write-record shared (ap::%make-record "sys/py" '("x") nil))
        (let ((target (ap:split-requirements "sys/py" :venv shared)))
          (ok (dir= target (merge-pathnames "sys--py/" root)) "default target named after the owner")
          (ok (dir= (ap:requirements-venv "sys/py" shared) target))
          (ok (null (ap:venv-requirements shared)) "the record leaves the shared venv")
          (ok (signals (ap:split-requirements "sys/py" :venv shared :target shared)
                'ap:asdf-python-error)
              "not into itself")
          (ok (ap:unsplit-requirements "sys/py" shared))
          (ok (dir= (ap:requirements-venv "sys/py" shared) shared)))))))

(deftest owner-file-names
  (ok (string= (ap::%owner-file-name "foo/python") "foo--python"))
  (ok (string= (ap::%owner-file-name "a b:c") "a_b_c")))

(deftest component
  (let ((base (req "base")) (more (req "more")))
    (ok (typep base 'ap:python-requirements) ":python-requirements resolves through ASDF")
    (ok (equal (ap:python-requirements-packages base) '("asdfpy-alpha")))
    (ok (string= (ap:python-requirements-owner base) "asdf-python-fixture/base"))
    (ok (dir= (first (ap:python-requirements-files more))
              (merge-pathnames "requirements.txt" *fixture-dir*))
        ":file is relative to the system")
    (ok (ap:python-requirements-optional-p (req "maybe")))
    (ok (null (asdf:input-files (asdf:make-operation 'asdf:compile-op) base)))))

(deftest component-venv
  (let ((ap:*venv-root* #p"/tmp/root/") (ap:*venv* nil))
    (with-env ("ASDF_PYTHON_VENV" "")
      (ok (dir= (ap::%component-venv (req "base")) #p"/tmp/root/default/") "shared default")
      (ok (dir= (ap::%component-venv (req "local" "asdf-python-fixture/local"))
                (merge-pathnames ".venv/" *fixture-dir*))
          ":venv :system")
      (ok (dir= (ap::%component-venv (req "named" "asdf-python-fixture/local"))
                #p"/tmp/root/music/")
          ":venv name")
      (let ((ap:*venv* "everything"))
        (ok (dir= (ap::%component-venv (req "named" "asdf-python-fixture/local"))
                  #p"/tmp/root/everything/")
            "*venv* overrides the component")
        (ok (dir= (ap:system-venv "asdf-python-fixture") #p"/tmp/root/everything/")
            "system-venv before any load")))))

(defun fake-venv (dir)
  "A directory that passes VENV-EXISTS-P."
  (let ((python (ap:venv-python dir)))
    (ensure-directories-exist python)
    (with-open-file (s python :direction :output :if-exists :supersede) (declare (ignore s)))
    dir))

(deftest records
  (with-fresh-directory (dir "records")
    (fake-venv dir)
    (ok (not (ap:requirements-installed-p "o" '("six") :venv dir)))
    (ap::%write-record dir (ap::%make-record "o" '("six") nil))
    (ok (ap:requirements-installed-p "o" '("six") :venv dir))
    (ok (not (ap:requirements-installed-p "o" '("six>=2") :venv dir)) "changed specs")
    (ok (equal (mapcar (lambda (r) (getf r :owner)) (ap:venv-requirements dir)) '("o")))
    (ok (eq (nth-value 1 (ap:install-requirements '("six") :venv dir :owner "o")) nil)
        "a matching record installs nothing")
    (ok (ap:forget-requirements "o" dir))
    (ok (null (ap:venv-requirements dir)))))

(deftest never-policy
  (with-fresh-directory (dir "never")
    (fake-venv dir)
    (let ((ap:*install-policy* :never))
      (ok (signals (ap:install-requirements '("six") :venv dir :owner "o")
                   'ap:requirements-not-installed))
      (ok (equal (multiple-value-list
                  (handler-bind ((ap:requirements-not-installed #'continue))
                    (ap:install-requirements '("six") :venv dir :owner "o")))
                 (list (ap:venv-directory dir) nil))
          "CONTINUE goes on without installing"))))

(deftest refuses-non-venv
  (with-fresh-directory (dir "notvenv")
    (with-open-file (s (merge-pathnames "precious.txt" dir) :direction :output)
      (write-line "keep" s))
    (ok (signals (ap:ensure-venv dir) 'ap:asdf-python-error))
    (ok (uiop:probe-file* (merge-pathnames "precious.txt" dir)) "left alone")
    (ok (null (ap:delete-venv dir)) "delete-venv refuses it too")))

(deftest venv-environment
  (let ((env (ap:venv-environment #p"/v/")))
    (ok (string= (cdr (assoc "VIRTUAL_ENV" env :test #'string=))
                 (ap::%native-directory #p"/v/")))
    (ok (eql 0 (search (ap::%native-directory (ap:venv-bin-directory #p"/v/"))
                       (cdr (assoc "PATH" env :test #'string=)))))))

(deftest system-python-requirements
  (fixture-system "asdf-python-fixture/local")
  (let ((cs (ap:system-python-requirements "asdf-python-fixture/local")))
    (ok (equal (mapcar #'asdf:component-name cs) '("local" "named" "pinned" "versioned")))))

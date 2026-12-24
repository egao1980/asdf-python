(defsystem "asdf-python"
  :version "0.4.2"
  :description "ASDF component that installs a system's Python requirements into a venv shared across systems (uv or pip), for CPython wrappers"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ()
  :pathname "src"
  :serial t
  :components ((:file "package")
               (:file "venv")
               (:file "component"))
  :in-order-to ((test-op (test-op "asdf-python/tests"))))

(defsystem "asdf-python/tests"
  :depends-on ("asdf-python" (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "layout-test")
               (:file "venv-test")
               (:file "conflict-test")
               (:file "lock-test")
               (:file "version-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "Tests failed: ~A" (component-name c)))))

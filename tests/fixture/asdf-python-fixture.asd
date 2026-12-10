;;; Loaded by the tests only (ASDF:LOAD-ASD), not part of the source registry.
(defsystem "asdf-python-fixture"
  :defsystem-depends-on ("asdf-python")
  :serial t
  :components ((:python-requirements "base" :packages ("asdfpy-alpha"))
               (:python-requirements "more" :file "requirements.txt")
               (:python-requirements "maybe" :packages ("asdfpy-missing") :optional t)))

;;; Resolution only; never loaded (it would make tests/fixture/.venv).
(defsystem "asdf-python-fixture/local"
  :defsystem-depends-on ("asdf-python")
  :components ((:python-requirements "local" :venv :system)
               (:python-requirements "named" :venv "music")
               (:python-requirements "pinned" :lock "pylock.toml")
               (:python-requirements "versioned" :python-version "3.14t")))

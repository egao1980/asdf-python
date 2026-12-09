# asdf-python

An ASDF component that installs a system's Python packages into a venv at
ASDF load. By default every system shares one venv. It is a low-level
helper for CPython wrappers (py4cl2, py4cl2-cffi, others): they only need to
know which interpreter to run.

It depends on ASDF and UIOP only.

```lisp
(defsystem "music-analysis"
  :defsystem-depends-on ("asdf-python")
  :depends-on ("py4cl2")
  :serial t
  :components ((:python-requirements "python" :packages ("music21>=9" "numpy"))
               (:file "package")
               (:file "analysis")))   ; may call Python at compile time
```

`(asdf:load-system "music-analysis")` creates the venv if it is missing,
installs what is not there yet, then compiles the files after the component.
Later loads only compare a small record file and skip the installer.

## Component options

| Option | Meaning |
| --- | --- |
| `:packages ("numpy>=2" ...)` | Requirement strings, as pip takes them (a version range, `pkg @ git+https://…`, a wheel path). |
| `:file "requirements.txt"` / `:files (...)` | Requirement files, relative to the system. Their contents count: edit one and it installs again. |
| `:venv "name"` / `:venv "/abs/path"` / `:venv :system` | Use a different venv: a name under the venv root, a path, or `<system>/.venv/`. Default: `"default"`, the shared one. |
| `:optional t` | If Python is missing or the install fails, warn (`python-requirements-missing`) and load without it. |

## Settings at load time

Bind the specials around `load-system`, or set the environment variables
before starting Lisp. If neither is set, the default in the last column
applies.

| Special | Environment | Default |
| --- | --- | --- |
| `*venv*` (name or path; overrides a component's `:venv`) | `ASDF_PYTHON_VENV` | component `:venv`, then `"default"` |
| `*venv-root*` | `ASDF_PYTHON_VENV_ROOT` | `$XDG_CACHE_HOME/common-lisp/asdf-python/venvs/` |
| `*python*` (command, path, or a uv version like `"3.12"`) | `ASDF_PYTHON` | uv's choice, or `python3` / `python` |
| `*installer*` (`:uv`, `:pip`, `:auto`) | `ASDF_PYTHON_INSTALLER` | `:auto`: uv when it is on `PATH` |
| `*install-policy*` (`:install`, `:never`) | `ASDF_PYTHON_INSTALL_POLICY` | `:install` |
| `*install-args*` (list) | `ASDF_PYTHON_INSTALL_ARGS` (space separated) | none |
| `*verbose*` | | `t`: one line when it creates or installs |

```lisp
(let ((asdf-python:*venv* "/srv/app/.venv")          ; deploy: one venv for all
      (asdf-python:*install-args* '("--index-url" "https://pypi.internal/simple")))
  (asdf:load-system "music-analysis"))
```

`:never` only checks. Use it for offline or deployed images: if something is
missing it signals `requirements-not-installed`, with the restarts
`continue` (load anyway) and `install`.

An existing venv keeps the Python it was made with. To change it, delete the
venv with `(asdf-python:delete-venv)`.

## Sharing one venv

Each component leaves a record in `<venv>/.asdf-python/`. When one system
installs, the requirements of every system recorded in that venv are passed
along with its own. The resolver sees all of them together, so a new system
can't quietly downgrade another system's pins: a real conflict fails the
install. When that happens, give the system its own `:venv`.

A failed install writes no record. `forget-requirements` removes a record;
the packages stay installed.

## For wrapper libraries

```lisp
(asdf-python:system-venv "music-analysis")          ; → #P".../venvs/default/"
(asdf-python:venv-python (asdf-python:system-venv "music-analysis"))
;; py4cl2:
(setf py4cl2:*python-command*
      (namestring (asdf-python:venv-python (asdf-python:system-venv "music-analysis"))))

(asdf-python:venv-python-info)
;; → (:version "3.13.7" :executable … :prefix … :base-prefix … :purelib … :platlib …
;;    :include … :libdir … :ldlibrary "libpython3.13.dylib" :soabi …)
```

`:libdir`, `:ldlibrary` and `:include` are what an embedding (CFFI) wrapper
needs to find libpython. `:purelib` is the site-packages directory to put
on `sys.path`.

For child processes, `venv-environment` returns `VIRTUAL_ENV` and `PATH`.
`with-venv-environment` sets them for a dynamic extent, and `activate-venv`
sets them for good.

Without a component, the same works from plain code:
`(asdf-python:install-requirements '("six") :owner "my-tool")`, plus
`ensure-venv`, `delete-venv` and `requirements-installed-p`.

## Errors

Conditions follow CLHS 9: `asdf-python-error` is the base class, with
`python-not-found` (restart `use-value`), `venv-creation-failed` and
`requirements-install-failed` (both `python-command-failed`, restart `retry`,
and they carry the command and its output), and `requirements-not-installed`.
asdf-python never replaces a non-empty directory that is not a venv.

## Not yet

- Locking for concurrent installs into one venv with pip. uv locks the
  environment itself.
- Lock files (`uv.lock`, `pylock.toml`).

## Tests

`cl-repo test`. The venv tests build two small wheels locally and install
them with `--no-index`, so they need no network. They run once with pip and
once with uv. A leg is skipped when its tool is not on the host.

# asdf-python

An ASDF component that installs a system's Python packages into a venv at
ASDF load. By default all systems share one venv. It is a low-level helper
for CPython wrappers (py4cl2, py4cl2-cffi, and others): they ask it for the
interpreter path. Depends on ASDF/UIOP only.

```lisp
(defsystem "music-analysis"
  :defsystem-depends-on ("asdf-python")
  :depends-on ("py4cl2")
  :serial t
  :components ((:python-requirements "python" :packages ("music21>=9" "numpy"))
               (:file "package")
               (:file "analysis")))   ; may call Python at compile time
```

`(asdf:load-system "music-analysis")` creates the venv if it is missing and
installs what is not there yet. The files after the component then compile.
Later loads compare a record file and skip the installer.

## Component options

- `:packages ("numpy>=2" …)`: requirement strings, as pip takes them (`pkg @ git+https://…`, a wheel path).
- `:file "requirements.txt"` / `:files (…)`: relative to the system. A changed file installs again.
- `:venv "name"` (under the venv root), `"/abs/path"`, or `:system` (`<system>/.venv/`). Default: `"default"`, shared.
- `:lock "pylock.toml"`: install this lock file instead of `:packages` / `:file` (see [Lock files](#lock-files)).
- `:optional t`: no Python or a failed install → warning `python-requirements-missing`; the system loads without it.

## Settings

Read at load: bind the special around `load-system`, or set the variable before Lisp starts.

| Special | Environment | Default |
| --- | --- | --- |
| `*venv*` (name or path, overrides `:venv`) | `ASDF_PYTHON_VENV` | component `:venv`, then `"default"` |
| `*venv-root*` | `ASDF_PYTHON_VENV_ROOT` | `$XDG_CACHE_HOME/common-lisp/asdf-python/venvs/` |
| `*python*` (command, path, uv version `"3.12"`) | `ASDF_PYTHON` | uv's choice, or `python3` / `python` |
| `*installer*` `:uv` / `:pip` / `:auto` | `ASDF_PYTHON_INSTALLER` | `:auto` (uv when on `PATH`) |
| `*install-policy*` `:install` / `:never` | `ASDF_PYTHON_INSTALL_POLICY` | `:install` |
| `*install-args*` | `ASDF_PYTHON_INSTALL_ARGS` (space separated) | none |
| `*on-conflict*` `:error` / `:split` | `ASDF_PYTHON_ON_CONFLICT` | `:error` |
| `*lock-wait*` (seconds, `nil`: for good) | | `600` |
| `*stale-lock-age*` (seconds) | | `3600` |
| `*verbose*` | | `t`: one line per create / install |

```lisp
(let ((asdf-python:*venv* "/srv/app/.venv")
      (asdf-python:*install-args* '("--index-url" "https://pypi.internal/simple")))
  (asdf:load-system "music-analysis"))
```

An existing venv keeps its Python. To change it, run `delete-venv` and load again.

## Sharing one venv

Each component writes a record to `<venv>/.asdf-python/`. An install also
passes the requirements of every other recorded system, so the resolver sees
them together. A new system then can't quietly downgrade another's pins: a
real conflict fails the install, and the fix is a separate `:venv`. A failed
install records nothing. `forget-requirements` removes a record and leaves
the packages installed.

## Several images at once

Only one image at a time creates or installs into a venv. The lock is
`<venv>/.asdf-python/install.lock`, created atomically. Other images wait
for it, then check the record again, so a second image doesn't install the
same thing twice. After `*lock-wait*` seconds of waiting, they get
`venv-locked`, with restarts `wait` and `break-lock`. A lock older than
`*stale-lock-age*` was left by a crashed image and is removed.
`with-venv-lock` takes the same lock for your own changes to a venv.

## Lock files

```lisp
(:python-requirements "python" :lock "pylock.toml")   ; PEP 751, e.g. from uv pip compile -o pylock.toml
```

A lock file lists exact versions and installs alone; uv refuses extra
requirements next to it. So a locked component gets a venv of its own by
default, named after it (`<system>--<component>`). Sharing a venv with a
locked system, in either direction, signals `lock-needs-own-venv`, with the
restart `use-separate-venv`. uv installs lock files; pip needs version 26 or
later, and an older pip gives a clear error.

## Conflicts

When an install fails, asdf-python dry-runs the system's own requirements
alone. If they resolve alone but not with the others, it signals
`requirements-conflict`, naming the systems it clashes with
(`requirements-conflict-owners`). Otherwise it is a plain
`requirements-install-failed`, for example a missing package. Restarts:

| Restart | Does | Kept |
| --- | --- | --- |
| `use-separate-venv` (conflict only) | Moves the system into a venv of its own (default: named after it, under the venv root) | yes: `split-requirements`, undo with `unsplit-requirements` |
| `use-value specs` | Installs these specs for the system in place of its own | until its declared specs change |
| `add-constraints pins` | Pins versions for the whole venv (`-c`), then installs again | `venv-constraints` (setf-able) |
| `add-overrides pins` (uv only) | Forces versions over every declared bound (`--override`), then installs again | `venv-overrides` (setf-able) |
| `retry`, `continue` | Installs again / loads without | |

```lisp
;; nobody watching: split on conflict
(let ((asdf-python:*on-conflict* :split)) (asdf:load-system "music-analysis"))

;; or decide per conflict
(handler-bind ((asdf-python:requirements-conflict
                 (lambda (c)
                   (if (member "legacy-tool/python" (asdf-python:requirements-conflict-owners c)
                               :test #'string=)
                       (invoke-restart 'asdf-python:use-separate-venv)
                       (invoke-restart 'asdf-python:add-overrides '("numpy==2.1.0"))))))
  (asdf:load-system "music-analysis"))
```

A constraint only narrows the versions allowed, so it can't settle two
incompatible bounds. An override can, because it replaces them, at the risk
of running a package against a version it didn't declare.

## For wrappers

```lisp
(asdf-python:venv-python (asdf-python:system-venv "music-analysis"))
;; py4cl2
(setf py4cl2:*python-command*
      (namestring (asdf-python:venv-python (asdf-python:system-venv "music-analysis"))))
(asdf-python:venv-python-info)
;; → (:version "3.13.7" :executable … :prefix … :base-prefix … :purelib … :platlib …
;;    :include … :libdir … :ldlibrary "libpython3.13.dylib" :soabi …)
```

An embedding (CFFI) wrapper finds libpython with `:libdir`, `:ldlibrary`
and `:include`, and puts `:purelib` on `sys.path`. For child processes:
`venv-environment` (`VIRTUAL_ENV`, `PATH`), `with-venv-environment` and
`activate-venv`.

## When it fails

| Condition | Restarts |
| --- | --- |
| `python-not-found` | `use-value` (an interpreter) |
| `venv-creation-failed` (`python-command-failed`: command, exit code, output) | `retry` |
| `requirements-install-failed`, `requirements-conflict` | see [Conflicts](#conflicts) |
| `requirements-not-installed` (policy `:never`) | `continue` (load without), `install` |
| `venv-locked` (another image installing) | `wait`, `break-lock` |
| `lock-needs-own-venv` | `use-separate-venv` |

All of them are `asdf-python-error`. A non-empty directory that is not a
venv is never replaced. `delete-venv` only deletes a directory that has
`pyvenv.cfg`.

## API

- `ensure-venv`, `delete-venv`, `install-requirements`, `requirements-installed-p`, `forget-requirements`, `venv-requirements`
- `venv-directory`, `venv-root`, `venv-bin-directory`, `venv-python`, `venv-exists-p`, `venv-python-info`
- `venv-environment`, `with-venv-environment`, `activate-venv`, `with-venv-lock`
- `system-venv`, `system-python-requirements`, `ensure-python-requirements`, `python-requirements-venv`
- `requirements-venv`, `split-requirements`, `unsplit-requirements`, `venv-splits`
- `venv-constraints`, `add-venv-constraints`, `venv-overrides`, `add-venv-overrides`
- `installer`, `find-executable`, `venv-create-command`, `install-command`

## Tests

`cl-repo test`. The tests build two small wheels and install them with
`--no-index` (no network), once with pip and once with uv, including a real conflict (`core<2` against `core>=2`). When a tool is
missing on the host, its leg is skipped.

OCI: `ghcr.io/egao1980/cl-systems/asdf-python:0.3.1`

## License

MIT

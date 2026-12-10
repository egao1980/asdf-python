# Ledger

## A1: Python version for a venv (0.4.0, 2026-12-10)

Plan: cl-workspace `docs/PYTHON-INTEROP-PLAN-2026-12-10.md`, phase A1.

Done:
- `:python-version` option, `*python-version*`, `ASDF_PYTHON_VERSION` (special > env > component > none).
- uv: `uv venv --python <v> --managed-python`; pip: `python<v>` on PATH, else `python-version-not-found`.
- `python-version-mismatch` (venv, wanted, found); restarts `recreate-venv` (no other owner), `use-separate-venv`, `continue`. Checked under the install lock.
- `venv-python-info`: `:libpython`, `:free-threaded`, `:version`; cached in `.asdf-python/python.info`, keyed on the interpreter's truename + dates.

Evidence:
- macOS arm64, SBCL, uv 0.13.6: `cl-repo test` green, 246 checks, no skips (3.13.18, 3.14.10, 3.14.10t; libpython3.14t.dylib found).

## A1 close-out (2026-12-10)

- CI run 48447300740: ubuntu failed in `mismatch-recreate`: `lib64 -> lib` left a dangling symlink that `recreate-venv` could not delete. Fixed (remove the link).
- CI run 48448358092: ubuntu, macOS, Windows green. PR #8 merged.
- 0.4.0 published (run 48449033614).

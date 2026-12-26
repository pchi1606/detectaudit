#!/usr/bin/env bash
# Rerun every evidence log for this bundle, each with start/end UTC
# timestamps, the exact command, its exit code, and the source tree
# hash it ran against. Local only: builds into dist/ beside this
# script, installs only into temp venvs/libraries, sends nothing.
# This script is source-tree evidence tooling, not part of the shipped
# R or Python package (scripts/ is in .Rbuildignore and is not in the
# Python sdist). Its helper files live beside it in the evidence
# bundle and are not shipped either; the preflight below names every
# missing helper or tool and exits before running or deleting
# anything, so a partial bundle can never look like a full rerun.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -n "${DETECTAUDIT_PKG:-}" ]; then
  PKG="$DETECTAUDIT_PKG"
elif [ -f "$HERE/../DESCRIPTION" ] && [ -f "$HERE/../pyproject.toml" ]; then
  PKG="$(cd "$HERE/.." && pwd)"
elif [ -f "$HERE/../../DESCRIPTION" ] && [ -f "$HERE/../../pyproject.toml" ]; then
  PKG="$(cd "$HERE/../.." && pwd)"
else
  echo "run_verify: cannot find package root (DESCRIPTION + pyproject.toml) from $HERE; set DETECTAUDIT_PKG" >&2
  exit 2
fi
# Preflight: every evidence helper and tool this script calls must be
# present before anything runs. Missing helpers are named, not
# skipped, and no log or dist file is touched on this path.
MISSING=""
for helper in python310_evidence.py hygiene_check.py parity_check.py \
    benchmark/run_benchmark_regression.py run_testthat.R; do
  [ -f "$HERE/$helper" ] || MISSING="$MISSING $helper"
done
for tool in python3 R Rscript; do
  command -v "$tool" >/dev/null 2>&1 || MISSING="$MISSING tool:$tool"
done
if [ -n "$MISSING" ]; then
  echo "run_verify: missing evidence helper(s)/tool(s) beside $HERE:$MISSING" >&2
  echo "run_verify: helpers are evidence-bundle files, not shipped with the package; restore the full bundle and rerun. Nothing was run or deleted." >&2
  exit 2
fi
LOGS="$HERE/logs"; DIST="$HERE/dist"
mkdir -p "$LOGS" "$DIST"
rm -f "$DIST"/*
SOURCE_SHA256="$(cd "$PKG" && { ls README.md NEWS.md DESCRIPTION NAMESPACE \
  LICENSE LICENSE.md CITATION.cff pyproject.toml MANIFEST.in \
  RELEASE-CANDIDATE.md NAME-CHECK.md .Rbuildignore .gitignore; \
  find R man src tests examples inst scripts -type f \
  ! -path '*__pycache__*' ! -name '*.pyc' ! -path '*.egg-info/*'; } | sort | \
  xargs sha256sum | sha256sum | cut -d' ' -f1)"
echo "package: $PKG"
echo "source_sha256: $SOURCE_SHA256"
FAIL=0
run_log() {
  local name="$1"; shift
  local log="$LOGS/$name"
  {
    echo "started_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "command: $*"
    echo "cwd: $PWD"
    echo "source_sha256: $SOURCE_SHA256"
    echo "--- output ---"
  } > "$log"
  "$@" >> "$log" 2>&1
  local rc=$?
  {
    echo "--- end output ---"
    echo "exit_code: $rc"
    echo "finished_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  } >> "$log"
  echo "$name exit $rc"
  [ "$rc" -ne 0 ] && FAIL=1
  return 0
}

cd "$PKG"
run_log environment.txt bash -c \
  'date -u +%Y-%m-%dT%H:%M:%SZ; python3 --version; Rscript --version; uname -a; locale -a'
run_log python-tests.log env PYTHONPATH=src \
  python3 -m unittest discover -s tests -v
run_log python310-evidence.log python3 "$HERE/python310_evidence.py"
run_log hygiene-sweep.log python3 "$HERE/hygiene_check.py"
run_log parity.log python3 "$HERE/parity_check.py"
run_log benchmark-regression.log \
  python3 "$HERE/benchmark/run_benchmark_regression.py"

# Python build in a fresh venv (not a shared environment): install
# only the declared build backend plus build, then build sdist+wheel
# with no isolation so the venv contents are exactly what is logged.
run_log python-build.log bash -c "
  set -e
  VENV=\$(mktemp -d)/venv
  python3 -m venv \"\$VENV\"
  \"\$VENV/bin/python\" -m pip install --quiet 'setuptools>=77' build
  \"\$VENV/bin/python\" -m pip list
  \"\$VENV/bin/python\" -m build --no-isolation --outdir '$DIST' '$PKG'
  ls -l '$DIST'
  sha256sum '$DIST'/*
"
# Clean-venv install of the built wheel and CLI run on the example.
run_log clean-venv-cli.log bash -c "
  set -e
  VENV=\$(mktemp -d)/venv; OUT=\$(mktemp -d)/out
  python3 -m venv \"\$VENV\"
  \"\$VENV/bin/python\" -m pip install --quiet '$DIST'/detectaudit-0.1.0-*.whl
  \"\$VENV/bin/python\" -m pip list
  \"\$VENV/bin/detectaudit\" '$PKG/examples/pilot2_scores.csv' --out \"\$OUT\"
  wc -l \"\$OUT\"/*.csv
  ls -l \"\$OUT\"
"
run_log r-build.log bash -c "
  set -e
  cd '$DIST' && R CMD build '$PKG' && ls -l && sha256sum ./*
"
# testthat against the installed tarball in a temp library, with counts.
run_log testthat.log bash -c "
  set -e
  LIB=\$(mktemp -d)/rlib; mkdir -p \"\$LIB\"
  R CMD INSTALL -l \"\$LIB\" '$DIST/detectaudit_0.1.0.tar.gz'
  cd '$PKG/tests'
  R_LIBS=\"\$LIB\" Rscript '$HERE/run_testthat.R'
"
# R CMD check with en_US.UTF-8 compiled into a temp LOCPATH, so the
# check locale warning from a missing system locale does not mask
# real warnings; the log records exactly what the check reports.
run_log r-cmd-check.log bash -c "
  set -e
  LOC=\$(mktemp -d)/locales; mkdir -p \"\$LOC\"
  localedef -i en_US -f UTF-8 \"\$LOC/en_US.UTF-8\" 2>/dev/null || true
  WORK=\$(mktemp -d); cd \"\$WORK\"
  rc=0
  LOCPATH=\"\$LOC\" R CMD check --as-cran --no-manual \
    '$DIST/detectaudit_0.1.0.tar.gz' || rc=\$?
  cat detectaudit.Rcheck/00check.log
  status=\$(grep '^Status:' detectaudit.Rcheck/00check.log || true)
  echo \"\$status (R CMD check exit \$rc)\"
  # Fail on ERROR or WARNING, a missing Status line, or a
  # nonzero check exit. A NOTE alone (for example examples
  # elapsed time) is the only allowed non-OK status.
  if [ \$rc -ne 0 ] || [ -z \"\$status\" ] || \
     echo \"\$status\" | grep -Eq 'ERROR|WARNING'; then
    echo \"run_verify: R CMD check failed: \$status\" >&2
    exit 1
  fi
"
echo "run_verify overall fail=$FAIL source_sha256=$SOURCE_SHA256"
exit $FAIL

#!/usr/bin/env bash
#
# Check the build matrix that .github/workflows/build-deb-v5.yml computes from
# the stage tree: every stage/<stage>/<distro>/<codename>/ folder becomes a
# Debian build job, so without a filter the Fedora folders became
# ext-debian.sh jobs in a ci-fedora container that doesn't exist. The
# "Calculate Matrix" step is extracted from the workflow and run on this tree
# with the inputs filled in.
#
# Requires: bash, jq, awk, sed
#
# Usage: tests/deb-build-matrix.sh [path/to/voulage]

set -euo pipefail

REPO="$(realpath "${1:-$(dirname "$0")/..}")"
WORKFLOW="$REPO/.github/workflows/build-deb-v5.yml"

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# the run: block of the step with id calc-matrix, unindented
awk '
  /id: calc-matrix/ { found = 1; next }
  found && !inrun && /run: \|/ { inrun = 1; next }
  inrun {
    if ($0 !~ /^[[:space:]]*$/ && match($0, /^ */) && RLENGTH <= 8) exit
    sub(/^          /, ""); print
  }
' "$WORKFLOW" > "$WORK/calc-matrix.sh"
if ! grep -q 'find stage/' "$WORK/calc-matrix.sh"; then
  echo "could not extract the Calculate Matrix step from $WORKFLOW" >&2
  exit 2
fi

# matrix <stage> <distro> <codename> <arch>: run the step, print its outputs
# shellcheck disable=SC2016 # ${{ }} is GitHub's syntax, not the shell's
matrix() {
  sed -e "s/\${{ inputs.stage }}/$1/g" -e "s/\${{ inputs.distro }}/$2/g" \
    -e "s/\${{ inputs.codename }}/$3/g" -e "s/\${{ inputs.arch }}/$4/g" \
    "$WORK/calc-matrix.sh" > "$WORK/run.sh"
  if grep -q '\${{' "$WORK/run.sh"; then
    echo "unexpected expression left in the step: $(grep -o '\${{[^}]*}}' "$WORK/run.sh" | sort -u | tr '\n' ' ')" >&2
    exit 2
  fi
  : > "$WORK/output"
  (cd "$REPO" && GITHUB_OUTPUT="$WORK/output" bash "$WORK/run.sh" >/dev/null)
  cat "$WORK/output"
}

output() { sed -n "s/^$1=//p" <<<"$2"; }

for stage in unstable testing all; do
  out="$(matrix "$stage" "" "" "")"
  distros="$(output distros "$out")"
  codenames="$(output codenames "$out")"
  if jq -e 'index("fedora")' <<<"$distros" >/dev/null; then
    fail "stage $stage: the Debian matrix has distro fedora: $distros"
  fi
  if ! jq -e 'index("ubuntu") and index("debian")' <<<"$distros" >/dev/null; then
    fail "stage $stage: the Debian matrix lost debian or ubuntu: $distros"
  fi
  for codename in $(find "$REPO"/stage/*/fedora -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | sort -u); do
    if jq -e --arg c "$codename" 'index($c)' <<<"$codenames" >/dev/null; then
      fail "stage $stage: the Debian matrix has Fedora codename $codename: $codenames"
    fi
  done
done

# asking for fedora explicitly gives an empty Debian matrix
out="$(matrix unstable fedora "" "")"
if [ "$(output distros "$out")" != "[]" ]; then
  fail "distro fedora: the Debian matrix has distros $(output distros "$out")"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: Debian build matrix"

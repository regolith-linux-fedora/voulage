#!/usr/bin/env bash
#
# Check the values .github/scripts/local-build.sh hands to an extension: SUITE
# is the --stage given on the command line (it used to be read before the
# arguments were parsed, so it was always empty), and ARCH is --arch, or the
# build host's architecture without it (it used to be amd64 everywhere).
#
# The extension is a stub that records what it sees, so no package is built.
#
# Requires: bash, coreutils
#
# Usage: tests/local-build-args.sh [path/to/voulage]

set -euo pipefail

REPO="$(realpath "${1:-$(dirname "$0")/..}")"

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# local-build.sh builds in <git-repo-path>/pkgbuild and pkgpublish: use a copy
mkdir -p "$WORK/voulage/.github/scripts"
cp "$REPO/.github/scripts/local-build.sh" "$REPO/.github/scripts/ext-git.sh" "$WORK/voulage/.github/scripts/"

cat > "$WORK/ext-stub.sh" <<'EOF'
setup() { echo "SEEN stage=$STAGE suite=$SUITE arch=$ARCH local=$LOCAL_BUILD publish=$PKG_PUBLISH_PATH"; }
checkout() { :; }
update_changelog() { :; }
dist_valid() { return 1; }
EOF

host_arch() {
  if command -v dpkg >/dev/null; then
    dpkg --print-architecture
  else
    case "$(uname -m)" in
      x86_64) echo amd64 ;;
      aarch64) echo arm64 ;;
      *) uname -m ;;
    esac
  fi
}

# run_local_build <args...>: print the SEEN line, or the output on failure
run_local_build() {
  rm -rf "$WORK/voulage/pkgbuild" "$WORK/voulage/pkgpublish"
  bash "$WORK/voulage/.github/scripts/local-build.sh" --extension "$WORK/ext-stub.sh" \
    --git-repo-path "$WORK/voulage" --package-name demo --package-url file:///nowhere --package-ref main \
    --distro fedora --codename 44 "$@" 2>&1
}

out="$(run_local_build --stage unstable)" || fail "local-build.sh --stage unstable failed: $out"
expected="SEEN stage=unstable suite=unstable arch=$(host_arch) local=true publish=$WORK/voulage/pkgpublish"
if ! grep -qxF "$expected" <<<"$out"; then
  fail "without --arch: expected '$expected', got: $out"
fi

out="$(run_local_build --stage testing --arch arm64)" || fail "local-build.sh --arch arm64 failed: $out"
expected="SEEN stage=testing suite=testing arch=arm64 local=true publish=$WORK/voulage/pkgpublish"
if ! grep -qxF "$expected" <<<"$out"; then
  fail "with --arch arm64: expected '$expected', got: $out"
fi

# the publish folder made up front is the one the extension publishes into
if [ ! -d "$WORK/voulage/pkgpublish/fedora/44/testing" ]; then
  fail "pkgpublish/fedora/44/testing was not created"
fi

if out="$(run_local_build)"; then
  fail "local-build.sh succeeded without --stage"
elif ! grep -q -- '--stage is missing' <<<"$out"; then
  fail "the error without --stage doesn't name --stage: $out"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: local-build.sh arguments"

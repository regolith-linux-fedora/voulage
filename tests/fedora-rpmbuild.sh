#!/usr/bin/env bash
#
# Check the local binary build of .github/scripts/ext-rpm.sh with
# RPM_LOCAL_BUILDER=rpmbuild, the builder for unprivileged containers where
# mock can't run: it builds the source RPM on the host, refuses a host that is
# not the target release or arch, and fails clearly on missing BuildRequires.
# With the default mock builder, a mock failure says what to do instead.
#
# Requires: bash, git, rpm-build, rpmdevtools (spectool), tar, gzip (run it in
# a fedora:<release> container; mock itself is not needed).
#
# Usage: tests/fedora-rpmbuild.sh [path/to/voulage]

set -euo pipefail

REPO="$(realpath "${1:-$(dirname "$0")/..}")"

# keep the user's git configuration out of the fixtures
export GIT_CONFIG_NOSYSTEM=1
export HOME
HOME="$(mktemp -d)"

failures=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

# shellcheck source=SCRIPTDIR/../.github/scripts/ext-rpm.sh
source "$REPO/.github/scripts/ext-rpm.sh"
set +eu

PKG_BUILD_PATH="$(mktemp -d)"
PKG_PUBLISH_PATH="$PKG_BUILD_PATH/publish"
PACKAGE_NAME="hello-rpmbuild"
SRC="$PKG_BUILD_PATH/$PACKAGE_NAME"
trap 'rm -rf "$PKG_BUILD_PATH" "$HOME"' EXIT

HOST_RELEASE="$(rpm --eval '%{?fedora}')"
# shellcheck disable=SC1091
if [ "$( . /etc/os-release && echo "${REDHAT_SUPPORT_PRODUCT_VERSION:-}")" == "rawhide" ]; then
  HOST_RELEASE=rawhide
fi
case "$(rpm --eval '%{_arch}')" in
  x86_64)  HOST_ARCH=amd64; OTHER_ARCH=arm64 ;;
  aarch64) HOST_ARCH=arm64; OTHER_ARCH=amd64 ;;
  *) echo "unsupported arch $(rpm --eval '%{_arch}')" >&2; exit 2 ;;
esac

# shellcheck disable=SC2034 # read by ext-rpm.sh
{
  DISTRO=fedora
  STAGE=testing
  SUITE=testing
  LOCAL_BUILD=true
  RPM_LOCAL_MOCK=yes
}

# make_package <extra preamble line>: a noarch package repo with one commit
make_package() {
  rm -rf "$SRC"
  mkdir -p "$SRC"
  echo hello > "$SRC/hello.txt"
  cat > "$SRC/$PACKAGE_NAME.spec" <<EOF
Name:           $PACKAGE_NAME
Version:        1.0
Release:        1%{?dist}
Summary:        test
License:        MIT
BuildArch:      noarch
Source0:        %{name}-%{version}.tar.gz
$1

%description
test

%prep
%autosetup

%install
install -Dm644 hello.txt %{buildroot}%{_datadir}/$PACKAGE_NAME/hello.txt

%files
%{_datadir}/$PACKAGE_NAME/hello.txt
EOF
  git -C "$SRC" init -q
  git -C "$SRC" add .
  git -C "$SRC" -c user.name=test -c user.email=test@example.com commit -q -m init
}

# build <codename> <arch>: the build steps main.sh runs, in this shell (the
# functions set RPM_SPEC and RPM_SRPM); the output goes to $LOG
LOG="$PKG_BUILD_PATH/build.log"
build() {
  CODENAME="$1"
  ARCH="$2"
  rm -rf "$PKG_PUBLISH_PATH"
  {
    dist_valid && stage_source && build_src_package && build_bin_package
  } > "$LOG" 2>&1
}

published() {
  find "$PKG_PUBLISH_PATH" -name '*.rpm' ! -name '*.src.rpm' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' '
}

RPM_LOCAL_BUILDER=rpmbuild

# the host is the target: the binary RPM is built and copied out
make_package ''
if ! build "$HOST_RELEASE" "$HOST_ARCH"; then
  fail "rpmbuild build on a matching host failed: $(tail -n 20 "$LOG")"
elif [ "$(published)" != "$PACKAGE_NAME-1.0-1$(rpm --eval '%{?dist}').noarch.rpm " ]; then
  fail "rpmbuild build published: $(published)"
fi

# another release, or another arch: refused, nothing built
if [ "$HOST_RELEASE" == "rawhide" ]; then other_release=44; else other_release=$((HOST_RELEASE + 1)); fi
for target in "$other_release $HOST_ARCH" "$HOST_RELEASE $OTHER_ARCH"; do
  # shellcheck disable=SC2086 # two words on purpose
  if build $target; then
    fail "rpmbuild built fedora $target on a $(host_chroot) host"
  elif ! grep -q "refusing to build .* with rpmbuild on a $(host_chroot) host" "$LOG"; then
    fail "unexpected error for fedora $target: $(tail -n 5 "$LOG")"
  elif [ -n "$(published)" ]; then
    fail "binary RPMs were published for fedora $target: $(published)"
  fi
done

# a BuildRequires the host doesn't have: fails and says so
make_package 'BuildRequires:  not-a-real-capability-xyz'
if build "$HOST_RELEASE" "$HOST_ARCH"; then
  fail "rpmbuild succeeded without its BuildRequires"
elif ! grep -q "not-a-real-capability-xyz" "$LOG" || ! grep -q "rpmbuild could not build $PACKAGE_NAME" "$LOG"; then
  fail "unexpected error for a missing BuildRequires: $(tail -n 8 "$LOG")"
fi

# an unknown builder is an error
RPM_LOCAL_BUILDER=podman
make_package ''
if build "$HOST_RELEASE" "$HOST_ARCH" || ! grep -q 'RPM_LOCAL_BUILDER must be "mock" or "rpmbuild"' "$LOG"; then
  fail "RPM_LOCAL_BUILDER=podman was not refused: $(tail -n 5 "$LOG")"
fi

# mock (here a stand-in that fails like mock in an unprivileged container)
# says what to do instead
RPM_LOCAL_BUILDER=mock
mkdir -p "$PKG_BUILD_PATH/bin"
printf '#!/bin/sh\necho "mount: Operation not permitted" >&2\nexit 32\n' > "$PKG_BUILD_PATH/bin/mock"
chmod +x "$PKG_BUILD_PATH/bin/mock"
if PATH="$PKG_BUILD_PATH/bin:$PATH" build "$HOST_RELEASE" "$HOST_ARCH"; then
  fail "a failing mock did not fail the build"
elif ! grep -q "RPM_LOCAL_BUILDER=rpmbuild" "$LOG"; then
  fail "the mock failure doesn't point to RPM_LOCAL_BUILDER=rpmbuild: $(tail -n 5 "$LOG")"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: rpmbuild builder"

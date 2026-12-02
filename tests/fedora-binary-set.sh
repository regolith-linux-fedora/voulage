#!/usr/bin/env bash
#
# Check that .github/scripts/ext-rpm.sh refuses an incomplete set of binary
# packages. rpmbuild silently skips a %package that has no %files section and
# still exits 0, even when a package it does build requires the skipped one:
# such a source package is refused before anything is built or submitted to
# COPR. A package without %files that nothing requires (a main package when
# only subpackages ship) is fine. After a local build, every package the spec
# builds has to be among the results before any is copied out.
#
# Requires: bash, git, rpm-build, rpmdevtools (spectool), tar, gzip (run it in
# a fedora:<release> container; mock itself is not needed).
#
# Usage: tests/fedora-binary-set.sh [path/to/voulage]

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
PACKAGE_NAME="demo"
SRC="$PKG_BUILD_PATH/$PACKAGE_NAME"
trap 'rm -rf "$PKG_BUILD_PATH" "$HOME"' EXIT

# shellcheck disable=SC2034 # read by ext-rpm.sh
{
  DISTRO=fedora
  CODENAME="$(rpm --eval '%{?fedora}')"
  case "$(rpm --eval '%{_arch}')" in
    aarch64) ARCH=arm64 ;;
    *)       ARCH=amd64 ;;
  esac
  STAGE=testing
  SUITE=testing
  LOCAL_BUILD=true
  RPM_LOCAL_MOCK=yes
}

# make_package <%files of demo-common> [<Requires of demo-tool>]: demo,
# demo-common and demo-tool, which requires demo-common. Without a %files
# section for demo-common, rpmbuild builds demo and demo-tool only.
make_package() {
  local requires='%{name}-common = %{version}-%{release}'
  if [ -n "${2:-}" ]; then
    requires="$2"
  fi
  rm -rf "$SRC"
  mkdir -p "$SRC"
  echo a > "$SRC/a"
  cat > "$SRC/$PACKAGE_NAME.spec" <<EOF
Name:           $PACKAGE_NAME
Version:        1.0
Release:        1%{?dist}
Summary:        test
License:        MIT
BuildArch:      noarch
Source0:        %{name}-%{version}.tar.gz

%description
test

%package common
Summary:        common files
%description common
common files

%package tool
Summary:        tool
Requires:       $requires
%description tool
tool

%prep
%autosetup

%install
install -Dm644 a %{buildroot}%{_datadir}/demo/a

%files
%{_datadir}/demo/a

%files tool

$1
EOF
  git -C "$SRC" init -q
  git -C "$SRC" add .
  git -C "$SRC" -c user.name=test -c user.email=test@example.com commit -q -m init
}

# build: the build steps main.sh runs, in this shell; the output goes to $LOG
LOG="$PKG_BUILD_PATH/build.log"
build() {
  rm -rf "$PKG_PUBLISH_PATH"
  {
    dist_valid && stage_source && build_src_package && build_bin_package
  } > "$LOG" 2>&1
}

published() {
  find "$PKG_PUBLISH_PATH" -name '*.rpm' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' '
}

dist="$(rpm --eval '%{?dist}')"
RPM_LOCAL_BUILDER=rpmbuild

# demo-common has no %files: refused before the source RPM is built, so it is
# neither built locally nor submitted to COPR
make_package ''
if build; then
  fail "a spec whose demo-common has no %files was built: $(published)"
elif ! grep -q "have no %files section, but packages it builds require them: demo-common\. Not building demo" "$LOG"; then
  fail "unexpected error for demo-common without %files: $(tail -n 5 "$LOG")"
elif [ -n "$(published)" ]; then
  fail "files were published for an incomplete set: $(published)"
fi

# the same with a rich dependency
make_package '' '(demo-common or demo-other)'
if build; then
  fail "a spec whose demo-tool requires (demo-common or demo-other) was built: $(published)"
elif ! grep -q "require them: demo-common\." "$LOG"; then
  fail "unexpected error for a rich dependency on demo-common: $(tail -n 5 "$LOG")"
fi

# nothing requires demo-common: it is only reported, the rest is built
make_package '' 'coreutils'
if ! build; then
  fail "a spec whose demo-common nobody requires was refused: $(tail -n 10 "$LOG")"
elif ! grep -q "declares packages without a %files section, which are not built: demo-common" "$LOG"; then
  fail "demo-common without %files was not reported: $(grep -i note "$LOG")"
elif [ "$(published)" != "demo-1.0-1$dist.noarch.rpm demo-1.0-1$dist.src.rpm demo-tool-1.0-1$dist.noarch.rpm " ]; then
  fail "the set without demo-common published: $(published)"
fi

# the noarch-config template ships only its subpackages: accepted
if ! out="$(RPM_SPEC="$REPO/docs/fedora/templates/noarch-config.spec" check_declared_packages 2>&1)"; then
  fail "the noarch-config template was refused: $out"
fi

# the same before COPR: nothing is submitted
make_package ''
out="$( { dist_valid && stage_source && build_src_package && LOCAL_BUILD=false COPR_PUBLISH=yes COPR_DRY_RUN=yes publish; } 2>&1)" || true
if grep -q "COPR dry run" <<<"$out"; then
  fail "an incomplete set was submitted to COPR: $out"
fi

# an empty %files section builds an empty demo-common: the set is complete
make_package '%files common'
if ! build; then
  fail "the complete set was refused: $(tail -n 10 "$LOG")"
elif [ "$(published)" != "demo-1.0-1$dist.noarch.rpm demo-1.0-1$dist.src.rpm demo-common-1.0-1$dist.noarch.rpm demo-tool-1.0-1$dist.noarch.rpm " ]; then
  fail "the complete set published: $(published)"
fi

# a build that comes back without one of the packages (here a mock stand-in
# that drops demo-tool) is not copied out
RPM_LOCAL_BUILDER=mock
mkdir -p "$PKG_BUILD_PATH/bin"
cat > "$PKG_BUILD_PATH/bin/mock" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do
  case "$1" in
    --resultdir) results="$2"; shift 2 ;;
    --rebuild) srpm="$2"; shift 2 ;;
    *) shift ;;
  esac
done
top="$(mktemp -d)"
rpmbuild --rebuild "$srpm" --define "_topdir $top" >/dev/null 2>&1 || exit 1
find "$top/RPMS" -name '*.rpm' ! -name 'demo-tool-*' -exec cp {} "$results/" \;
rm -rf "$top"
EOF
chmod +x "$PKG_BUILD_PATH/bin/mock"
make_package '%files common'
if PATH="$PKG_BUILD_PATH/bin:$PATH" build; then
  fail "a build without demo-tool was published: $(published)"
elif ! grep -q "the build of demo is missing binary packages: demo-tool" "$LOG"; then
  fail "unexpected error for a build without demo-tool: $(tail -n 5 "$LOG")"
elif [ -n "$(find "$PKG_PUBLISH_PATH" -name '*.noarch.rpm' 2>/dev/null)" ]; then
  fail "binary RPMs of the incomplete build were copied out: $(published)"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: binary package set"

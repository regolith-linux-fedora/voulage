#!/usr/bin/env bash
#
# Check that publish() in .github/scripts/ext-rpm.sh names and looks up the
# version-release of the source RPM it submits, not the one in the spec of the
# tree. A repo with .copr/Makefile sets the snapshot release in a copy of the
# spec, so for an untagged commit the tree still says "Release: 1": comparing
# that with COPR made a new commit look already built as soon as COPR had a
# build of the plain release, and it was never submitted.
#
# COPR is not contacted: curl is replaced by a function that answers the build
# list query, and publishing is a dry run.
#
# Requires: bash, git, make, rpm-build, jq, tar, gzip (run it in ci-fedora or a
# Fedora container).
#
# Usage: tests/fedora-publish-nvr.sh [path/to/voulage]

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
PACKAGE_NAME="copr-hello"
SRC="$PKG_BUILD_PATH/$PACKAGE_NAME"
trap 'rm -rf "$PKG_BUILD_PATH" "$HOME"' EXIT

# shellcheck disable=SC2034 # read by ext-rpm.sh
{
  DISTRO=fedora
  CODENAME="$(rpm --eval '%{?fedora}')"
  ARCH=amd64
  STAGE=unstable
  SUITE=unstable
  LOCAL_BUILD=false
  COPR_PUBLISH=yes
  COPR_DRY_RUN=yes
}

# The answer of the COPR build list API: one succeeded build of version
# COPR_HAS (as COPR reports it, with a dist tag) for this chroot.
COPR_HAS=""
curl() {
  jq -n --arg v "$COPR_HAS" --arg c "$(rpm_chroot)" \
    '{items: [{state: "succeeded", chroots: [$c], source_package: {version: $v}}]}'
}

# A repo laid out like the generated forks: fedora/<name>.spec and a
# .copr/Makefile that appends the snapshot marker to a copy of the spec.
mkdir -p "$SRC/fedora" "$SRC/.copr"
echo hello > "$SRC/hello.txt"
cat > "$SRC/fedora/$PACKAGE_NAME.spec" <<EOF
Name:           $PACKAGE_NAME
Version:        1.2
Release:        1%{?dist}
Summary:        test
License:        MIT
BuildArch:      noarch
Source0:        %{name}-%{version}.tar.gz

%description
test

%prep
%autosetup

%install
install -Dm644 hello.txt %{buildroot}%{_datadir}/$PACKAGE_NAME/hello.txt

%files
%{_datadir}/$PACKAGE_NAME/hello.txt
EOF
cat > "$SRC/.copr/Makefile" <<'EOF'
spec ?= fedora/copr-hello.spec
outdir ?= $(CURDIR)/_srpm
.PHONY: srpm
srpm:
	mkdir -p $(outdir)
	set -e; name=$$(rpmspec -q --srpm --qf '%{name}' $(spec)); ver=$$(rpmspec -q --srpm --qf '%{version}' $(spec)); \
	rel=$$(sed -n 's/^Release:[[:space:]]*\([^%]*\).*/\1/p' $(spec)); \
	if ! git describe --exact-match --tags --match 'fedora/v*' >/dev/null 2>&1; then \
	  rel=$$rel.$$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d.%H%M%S)git$$(git rev-parse --short=7 HEAD); fi; \
	sed "s/^Release:.*/Release:        $$rel%{?dist}/" $(spec) > $(outdir)/$$name.spec; \
	tar --exclude=.git --exclude=./_srpm --transform "s|^\.|$$name-$$ver|" -czf $(outdir)/$$name-$$ver.tar.gz .; \
	rpmbuild -bs --define "_sourcedir $(outdir)" --define "_srcrpmdir $(outdir)" $(outdir)/$$name.spec
EOF
git -C "$SRC" init -q
git -C "$SRC" add .
GIT_COMMITTER_DATE="2026-11-23T11:00:00Z" GIT_AUTHOR_DATE="2026-11-23T11:00:00Z" \
  git -C "$SRC" -c user.name=test -c user.email=test@example.com commit -q -m init
snapshot="1.2-1.20261123.110000git$(git -C "$SRC" rev-parse --short=7 HEAD)"

RPM_SPEC="$(find_spec)"
stage_source >/dev/null 2>&1
# not in a subshell: build_src_package sets RPM_SRPM
if ! build_src_package > "$PKG_BUILD_PATH/srpm.log" 2>&1; then
  fail "build_src_package failed: $(cat "$PKG_BUILD_PATH/srpm.log")"
fi

# COPR has a build of the plain release (an earlier tagged commit): the
# snapshot is new and has to be submitted
COPR_HAS="1.2-1.fc$CODENAME"
out="$(publish 2>&1)"
if ! grep -q "^COPR dry run: .*copr-cli build" <<<"$out"; then
  fail "the snapshot was not submitted while COPR only has 1.2-1: $out"
fi
if ! grep -q "^CHLOG:Published $PACKAGE_NAME-$snapshot in " <<<"$out"; then
  fail "CHLOG does not name the submitted $PACKAGE_NAME-$snapshot: $(grep CHLOG <<<"$out")"
fi

# COPR already built this snapshot: nothing to submit
COPR_HAS="$snapshot.fc$CODENAME"
out="$(publish 2>&1)"
if grep -q "^COPR dry run" <<<"$out" || ! grep -q "$PACKAGE_NAME-$snapshot already built" <<<"$out"; then
  fail "the snapshot COPR already built was submitted again: $out"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: published version-release"

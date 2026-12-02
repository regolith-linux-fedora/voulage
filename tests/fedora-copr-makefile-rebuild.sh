#!/usr/bin/env bash
#
# Check that build_src_package() in .github/scripts/ext-rpm.sh starts a
# .copr/Makefile build from an empty work dir. stage_source(), which empties it
# for the other packages, is skipped for these repos, and local-build.sh keeps
# its build dir between runs: building a new commit left the previous source
# RPM beside the new one, and "find | head -n1" could pick either of them.
#
# Requires: bash, git, make, rpm-build, tar, gzip (run it in ci-fedora or a
# Fedora container).
#
# Usage: tests/fedora-copr-makefile-rebuild.sh [path/to/voulage]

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
WORK="$PKG_BUILD_PATH/.rpm/$PACKAGE_NAME"
trap 'rm -rf "$PKG_BUILD_PATH" "$HOME"' EXIT

# shellcheck disable=SC2034 # read by ext-rpm.sh
{
  DISTRO=fedora
  CODENAME="$(rpm --eval '%{?fedora}')"
  SUITE=unstable
}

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
# the generated forks' recipe: a snapshot release for untagged commits
cat > "$SRC/.copr/Makefile" <<'EOF'
spec ?= fedora/copr-hello.spec
outdir ?= $(CURDIR)/_srpm
.PHONY: srpm
srpm:
	mkdir -p $(outdir)
	set -e; name=$$(rpmspec -q --srpm --qf '%{name}' $(spec)); ver=$$(rpmspec -q --srpm --qf '%{version}' $(spec)); \
	rel=$$(sed -n 's/^Release:[[:space:]]*\([^%]*\).*/\1/p' $(spec)); \
	rel=$$rel.$$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d.%H%M%S)git$$(git rev-parse --short=7 HEAD); \
	sed "s/^Release:.*/Release:        $$rel%{?dist}/" $(spec) > $(outdir)/$$name.spec; \
	tar --exclude=.git --exclude=./_srpm --transform "s|^\.|$$name-$$ver|" -czf $(outdir)/$$name-$$ver.tar.gz .; \
	rpmbuild -bs --define "_sourcedir $(outdir)" --define "_srcrpmdir $(outdir)" $(outdir)/$$name.spec
EOF
git -C "$SRC" init -q
git -C "$SRC" add .

# build <date>: commit at <date>, then build the source RPM the way main.sh does
build() {
  GIT_COMMITTER_DATE="$1" GIT_AUTHOR_DATE="$1" \
    git -C "$SRC" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m "$1"
  RPM_SPEC="$(find_spec)"
  stage_source >/dev/null 2>&1
  # not in a subshell: build_src_package sets RPM_SRPM
  if ! build_src_package > "$PKG_BUILD_PATH/srpm.log" 2>&1; then
    fail "build_src_package failed: $(cat "$PKG_BUILD_PATH/srpm.log")"
  fi
}

# an earlier run left its results behind
build 2026-11-23T11:00:00Z
mkdir -p "$WORK/results"
touch "$WORK/results/$PACKAGE_NAME-1.2-1.old.noarch.rpm"

build 2026-11-24T12:00:00Z
new="$PACKAGE_NAME-1.2-1.20261124.120000git$(git -C "$SRC" rev-parse --short=7 HEAD)"

srpms="$(find "$WORK/SRPMS" -name '*.src.rpm' -printf '%f\n' | sort | tr '\n' ' ')"
if [ "$srpms" != "$new.fc$CODENAME.src.rpm " ]; then
  fail "SRPMS after the second build has: $srpms"
fi
if [ "$(basename "$RPM_SRPM")" != "$new.fc$CODENAME.src.rpm" ]; then
  fail "RPM_SRPM is $(basename "$RPM_SRPM"), not the new build"
fi
if [ -n "$(find "$WORK/results" -name '*.rpm')" ]; then
  fail "the earlier binary RPMs are still in results/: $(find "$WORK/results" -name '*.rpm')"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: .copr/Makefile rebuilds"

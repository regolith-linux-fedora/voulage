#!/usr/bin/env bash
#
# Check that .github/scripts/tag-stage.sh (the Promote Stage workflow) leaves
# the Fedora models alone. It walks every stage/<stage>/<distro>/<codename>/,
# and its tag mapping is made for the Debian and Ubuntu refs. Promoting testing
# deleted and pushed again the fedora/v* tag of a package only the Fedora
# models have (e.g. regolith-system-fedora) in its fork, and a package in both
# had its Fedora ref looked up in the clone made for Debian, from the upstream
# repo.
#
# The package repos are local bare repos; the forks log every push they get.
#
# Requires: bash, git, jq
#
# Usage: tests/tag-stage-fedora.sh [path/to/voulage]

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

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK" "$HOME"' EXIT

# bare_repo <name> <tag>: a bare repo with one commit, tagged <tag>
bare_repo() {
  local src="$WORK/src/$1"
  mkdir -p "$src"
  git -C "$src" init -q
  git -C "$src" -c user.name=test -c user.email=test@example.com commit -q --allow-empty -m init
  git -C "$src" tag "$2"
  git clone -q --bare "$src" "$WORK/remotes/$1.git"
}

bare_repo pkg-a v1.0-beta1
bare_repo pkg-b v2.0-beta1
bare_repo fork-pkg-a fedora/v1.0-1
bare_repo fork-pkg-f fedora/v3.0-1
for fork in fork-pkg-a fork-pkg-f; do
  printf '#!/bin/sh\ncat >> "%s"\n' "$WORK/fork-pushes" > "$WORK/remotes/$fork.git/hooks/post-receive"
  chmod +x "$WORK/remotes/$fork.git/hooks/post-receive"
done

# model <file> <json packages>
model() {
  mkdir -p "$(dirname "$1")"
  jq -n --argjson p "$2" '{packages: $p}' > "$1"
}
R="file://$WORK/remotes"
T="$WORK/voulage"
mkdir -p "$T/.github/scripts"
cp "$REPO/.github/scripts/tag-stage.sh" "$T/.github/scripts/"
model "$T/stage/testing/package-model.json" "{\"pkg-a\": {\"source\": \"$R/pkg-a.git\", \"ref\": \"v1.0-beta1\"}}"
model "$T/stage/testing/debian/bookworm/package-model.json" '{}'
model "$T/stage/testing/fedora/package-model.json" "{\"pkg-a\": {\"source\": \"$R/fork-pkg-a.git\", \"ref\": \"fedora/v1.0-1\"},
  \"pkg-f\": {\"source\": \"$R/fork-pkg-f.git\", \"ref\": \"fedora/v3.0-1\"}}"
model "$T/stage/testing/fedora/44/package-model.json" '{}'
model "$T/stage/testing/ubuntu/noble/package-model.json" "{\"pkg-b\": {\"source\": \"$R/pkg-b.git\", \"ref\": \"v2.0-beta1\"}}"

if ! out="$(cd "$WORK" && bash "$T/.github/scripts/tag-stage.sh" "$T" testing r9_9 2>&1)"; then
  fail "tag-stage.sh failed: $(tail -n 5 <<<"$out")"
fi

# the Debian and Ubuntu packages are promoted: beta suffix dropped
if ! git -C "$WORK/remotes/pkg-a.git" rev-parse -q --verify refs/tags/v1.0 >/dev/null; then
  fail "pkg-a (debian/bookworm) was not tagged v1.0"
fi
if ! git -C "$WORK/remotes/pkg-b.git" rev-parse -q --verify refs/tags/v2.0 >/dev/null; then
  fail "pkg-b (ubuntu/noble) was not tagged v2.0"
fi

# the Fedora forks are not touched, and the skip is said
if [ -s "$WORK/fork-pushes" ]; then
  fail "refs were pushed to the Fedora forks: $(cat "$WORK/fork-pushes")"
fi
if grep -q -- "--- pkg-[af] $R/fork-pkg-[af].git" <<<"$out"; then
  fail "tag-stage.sh handled the Fedora packages: $(grep -- "--- pkg-[af] $R/fork" <<<"$out")"
fi
if ! grep -q "Skipping testing/fedora" <<<"$out"; then
  fail "tag-stage.sh doesn't say it skips testing/fedora"
fi

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "OK: stage promotion leaves Fedora alone"

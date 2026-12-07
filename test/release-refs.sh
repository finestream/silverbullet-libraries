#!/bin/sh
# Tests scripts/release-refs.sh against a throw-away repository and remote:
#   - a release tags <lib>-vX.Y.Z and moves <lib>-edge, and leaves <lib>-latest unchanged;
#   - promote moves <lib>-latest to the given version and nothing else;
#   - promote refuses an unreleased version or an unknown library and changes nothing.
set -eu

script=$(cd "$(dirname "$0")/.." && pwd)/scripts/release-refs.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fails=0

git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$work/repo" 2>/dev/null
cd "$work/repo"
git config user.name test
git config user.email test@example.invalid
mkdir releases

expect() { # description, actual, expected
  if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $2, expected $3"; fails=$((fails + 1)); fi
}
refs() { git ls-remote --tags origin | grep -v '\^{}$' | awk '{ print $2 "=" $1 }' | sort | tr '\n' ' '; }
at() { # tag -> the VERSION of its library at that tag
  lib=${1%-*}
  for f in releases/*.VERSION; do
    p=$(basename "$f" .VERSION)
    [ "$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')" = "$lib" ] || continue
    git fetch -q -f origin "refs/tags/$1:refs/tags/$1" 2>/dev/null || { echo none; return; }
    git show "$1:releases/$p.VERSION"
  done
}
publish() { # page, version
  echo "$1 $2" > "releases/$1.md"
  echo "$2" > "releases/$1.VERSION"
  git add releases
  git commit -q -m "$1 $2"
}
run() { "$script" "$@" >/dev/null 2>&1; }

publish Foo 0.1.0
publish BarBaz 1.0.0
git push -q origin HEAD:main
run release
run promote foo 0.1.0
run promote barbaz v1.0.0
expect "first release: foo-v0.1.0" "$(at foo-v0.1.0)" 0.1.0
expect "first release: foo-edge" "$(at foo-edge)" 0.1.0
expect "first release: barbaz-v1.0.0" "$(at barbaz-v1.0.0)" 1.0.0
expect "promote: foo-latest" "$(at foo-latest)" 0.1.0
expect "promote: barbaz-latest" "$(at barbaz-latest)" 1.0.0

# A commit that releases nothing moves nothing.
echo change > README.md && git add README.md && git commit -q -m readme && git push -q origin HEAD:main
before=$(refs)
run release
expect "no release: nothing moves" "$(refs)" "$before"

# A release tags the version and moves edge; latest stays.
publish Foo 0.2.0
echo later > README.md && git commit -q -am later
git push -q origin HEAD:main
run release
expect "release: foo-v0.2.0" "$(at foo-v0.2.0)" 0.2.0
expect "release: foo-edge moved" "$(at foo-edge)" 0.2.0
expect "release: foo-edge on the release commit" "$(git rev-parse 'foo-edge^{commit}')" "$(git log -1 --format=%H -- releases/Foo.VERSION)"
expect "release: foo-latest unchanged" "$(at foo-latest)" 0.1.0
expect "release: barbaz-edge unchanged" "$(at barbaz-edge)" 1.0.0
expect "release: barbaz-latest unchanged" "$(at barbaz-latest)" 1.0.0
expect "release: foo-v0.1.0 unchanged" "$(at foo-v0.1.0)" 0.1.0

# Refusals change nothing.
before=$(refs)
if run promote foo 9.9.9; then expect "unreleased version refused" accepted refused; else expect "unreleased version refused" refused refused; fi
if run promote nope 0.1.0; then expect "unknown library refused" accepted refused; else expect "unknown library refused" refused refused; fi
if run promote foo latest; then expect "malformed version refused" accepted refused; else expect "malformed version refused" refused refused; fi
expect "refusals change nothing" "$(refs)" "$before"

# Promotion moves <lib>-latest and nothing else.
old=$(git ls-remote origin refs/tags/foo-latest | awk '{ print $1 }')
run promote foo 0.2.0
new=$(git rev-parse 'foo-v0.2.0^{commit}')
expect "promote: foo-latest is 0.2.0" "$(at foo-latest)" 0.2.0
expect "promote: nothing else moved" "$(refs)" "$(echo "$before" | sed "s|refs/tags/foo-latest=$old|refs/tags/foo-latest=$new|")"

# Back to an older version.
run promote foo 0.1.0
expect "promote back: foo-latest is 0.1.0" "$(at foo-latest)" 0.1.0
expect "promote back: foo-edge stays at 0.2.0" "$(at foo-edge)" 0.2.0

[ "$fails" -eq 0 ] || { echo "$fails failed"; exit 1; }
echo "all passed"

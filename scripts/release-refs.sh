#!/bin/sh
# The release labels of the libraries, as git tags on the commit that holds a
# library's release files (releases/<Page>.md, releases/<Page>.VERSION and the
# files of <lib>_FILES), per library <lib> (the page name in lower case):
#
#   <lib>-vX.Y.Z  the version; set once, never moved
#   <lib>-edge    the newest release; moved by `release`
#   <lib>-latest  moved only by `promote <lib> <version>`
#
# A library's release commit for a version is the newest commit of HEAD's
# history that changed releases/<Page>.VERSION to that version.
#
# Usage (in a clone with the full history and tags; pushes to $REMOTE, default origin):
#   scripts/release-refs.sh release                    tag each library's current release and move its edge
#   scripts/release-refs.sh promote <lib> <version>    move <lib>-latest to that release, nothing else
set -eu

REMOTE=${REMOTE:-origin}

die() { echo "$*" >&2; exit 1; }

# The commit of HEAD's history where releases/<page>.VERSION became <version>.
release_commit() {
  for c in $(git log --format=%H HEAD -- "releases/$1.VERSION"); do
    if [ "$(git show "$c:releases/$1.VERSION" 2>/dev/null)" = "$2" ]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

remote_tag() { # tag -> commit on the remote, or empty
  git ls-remote --tags "$REMOTE" "refs/tags/$1^{}" "refs/tags/$1" |
    awk -v t="refs/tags/$1" '$2 == t "^{}" { p = $1 } $2 == t { l = $1 } END { print (p != "" ? p : l) }'
}

release() {
  pushes=""
  for f in releases/*.VERSION; do
    [ -e "$f" ] || continue
    page=$(basename "$f" .VERSION)
    lib=$(printf '%s' "$page" | tr '[:upper:]' '[:lower:]')
    version=$(cat "$f")
    c=$(release_commit "$page" "$version") || die "$page: no commit sets $f to $version"
    tagged=$(remote_tag "$lib-v$version")
    if [ -z "$tagged" ]; then
      git tag -f -a "$lib-v$version" -m "$page release $version" "$c" >/dev/null
      pushes="$pushes refs/tags/$lib-v$version"
      echo "$lib-v$version: new, at $c"
    elif [ "$tagged" != "$c" ]; then
      echo "::warning::$lib-v$version is at $tagged, not at the release commit $c; left as it is"
    fi
    if [ "$(remote_tag "$lib-edge")" != "$c" ]; then
      git tag -f "$lib-edge" "$c" >/dev/null
      pushes="$pushes +refs/tags/$lib-edge"
      echo "$lib-edge: -> $c ($version)"
    fi
  done
  if [ -n "$pushes" ]; then
    # shellcheck disable=SC2086
    git push "$REMOTE" $pushes
  else
    echo "nothing to release"
  fi
}

promote() {
  [ $# -eq 2 ] || die "usage: $0 promote <lib> <version>"
  lib=$1
  version=${2#v}
  printf '%s\n' "$lib" | grep -Eq '^[a-z0-9]+$' || die "not a library: $1"
  printf '%s\n' "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$' || die "not a version: $2"
  page=""
  for f in releases/*.VERSION; do
    p=$(basename "$f" .VERSION)
    [ "$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')" = "$lib" ] && page=$p
  done
  [ -n "$page" ] || die "no library $lib in releases/"
  c=$(release_commit "$page" "$version") || die "$page $version was never released"
  before=$(remote_tag "$lib-latest")
  git tag -f "$lib-latest" "$c" >/dev/null
  git push "$REMOTE" "+refs/tags/$lib-latest"
  echo "$lib-latest: ${before:-none} -> $c ($version)"
}

cmd=${1:-}
[ $# -gt 0 ] && shift
case $cmd in
  release) release ;;
  promote) promote "$@" ;;
  *) die "usage: $0 release | promote <lib> <version>" ;;
esac

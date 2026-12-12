#!/usr/bin/env bash
# Clone the two trace-format repositories at the revisions codetracer pins,
# next to this checkout, for `build-verify-tools.sh`, and nimcrypto for
# `run-tool-tests.sh`:
#
#   <parent-dir>/codetracer-trace-format-nim   (the Nim reader, ct-print)
#   <parent-dir>/codetracer-trace-format       (the Rust readers)
#   <parent-dir>/nimcrypto                     (test_meta_v6_to_v7's sha256)
#
# Usage:
#   provision-readers.sh <codetracer-ref> <parent-dir>
#
# The revisions are the ones codetracer's committed repro.lock names at
# <codetracer-ref>: the readers codetracer opens these recordings with. The
# lock names no nimcrypto; it is the commit codetracer's `libs/nimcrypto`
# submodule pins there, the copy tools/meta-v6-to-v7/README.md builds with.
# The repositories are public, so no token is needed. Writes
# `<parent-dir>/reader-pins.txt`.

set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <codetracer-ref> <parent-dir>" >&2
  exit 2
fi
CODETRACER_REF="$1"
mkdir -p "$2"
PARENT="$(cd "$2" && pwd)"
ORG_URL="https://github.com/metacraft-labs"

if printf '%s' "$CODETRACER_REF" | grep -Eq '^[0-9a-f]{40}$'; then
  CODETRACER_SHA="$CODETRACER_REF"
else
  CODETRACER_SHA="$(git ls-remote "$ORG_URL/codetracer" "refs/heads/$CODETRACER_REF" "refs/tags/$CODETRACER_REF" | head -1 | cut -f1)"
fi
if [ -z "$CODETRACER_SHA" ]; then
  echo "error: codetracer has no branch or tag named '$CODETRACER_REF'" >&2
  exit 1
fi
LOCK="$(mktemp)"
TREE="$(mktemp -d)"
trap 'rm -rf "$LOCK" "$TREE"' EXIT
curl -fsSL -o "$LOCK" "https://raw.githubusercontent.com/metacraft-labs/codetracer/$CODETRACER_SHA/repro.lock"

# checkout <dir> <url> <sha>: <dir> as a shallow checkout of <url> at <sha>.
checkout() {
  if [ ! -d "$1/.git" ]; then
    rm -rf "$1"
    git init -q "$1"
    git -C "$1" remote add origin "$2"
  fi
  git -C "$1" fetch -q --depth 1 origin "$3"
  git -C "$1" checkout -q --force --detach FETCH_HEAD
  git -C "$1" clean -q -ffdx
}

PINS="$PARENT/reader-pins.txt"
echo "codetracer=$CODETRACER_SHA" >"$PINS"
for repo in codetracer-trace-format-nim codetracer-trace-format; do
  # The sibling pin is the inline table naming the repo that carries a
  # `revision`. Lock schema v2 spells it `{ name = "<repo>", path = ...,
  # revision = ... }`; v3, which codetracer's lock uses since 2026-10-21,
  # spells it `{ name = "<repo>", coord_kind = "vcs", ..., revision = ... }`.
  # Matching on the revision rather than on the second key reads both; the
  # `packages` entry of the same name carries no revision and is skipped.
  sha="$(grep -o "{ name = \"$repo\", [^}]*revision = \"[0-9a-f]\{40\}\"[^}]*}" "$LOCK" |
    grep -o 'revision = "[0-9a-f]*"' | head -1 | cut -d'"' -f2 || true)"
  if [ -z "$sha" ]; then
    echo "error: codetracer@$CODETRACER_SHA repro.lock pins no $repo revision" >&2
    exit 1
  fi
  checkout "$PARENT/$repo" "$ORG_URL/$repo" "$sha"
  echo "  $repo @ $sha"
  echo "$repo=$sha" >>"$PINS"
done

# nimcrypto: the submodule's commit and URL, read from codetracer's tree at
# the same commit, fetched without file contents.
git init -q "$TREE"
git -C "$TREE" remote add origin "$ORG_URL/codetracer"
git -C "$TREE" fetch -q --depth 1 --filter=blob:none origin "$CODETRACER_SHA"
sha="$(git -C "$TREE" ls-tree FETCH_HEAD libs/nimcrypto | awk '$2 == "commit" { print $3 }')"
url="$(git -C "$TREE" config --blob FETCH_HEAD:.gitmodules --get submodule.libs/nimcrypto.url || true)"
if [ -z "$sha" ] || [ -z "$url" ]; then
  echo "error: codetracer@$CODETRACER_SHA pins no libs/nimcrypto submodule" >&2
  exit 1
fi
checkout "$PARENT/nimcrypto" "$url" "$sha"
echo "  nimcrypto @ $sha"
echo "nimcrypto=$sha" >>"$PINS"
echo "Pins written to $PINS"

#!/usr/bin/env bash
# Mutation-test helper: make a disposable COPY of the repo to apply a mutant to.
#
#   dir=$(test/manual/lib/mutate.sh <tag>)          # -> /tmp/claude-1000/mut-<tag>
#   sed -i 's/.../.../' "$dir/src/bridge/rooms.ts"   # apply the mutant
#   REPO_ROOT="$dir" test/manual/r01-api.sh          # must FAIL
#
# node_modules (root and site/) are symlinked, not copied. site/dist is copied
# when present so the landing page renders in the copy too.
set -eu
tag="${1:?usage: mutate.sh <tag>}"
src="$(cd "$(dirname "$0")/../../.." && pwd)"
dst="/tmp/claude-1000/mut-$tag"
rm -rf "$dst"
mkdir -p "$dst"
rsync -a --exclude=/node_modules --exclude=/site/node_modules --exclude=/.git --exclude=/data --exclude=/dist "$src/" "$dst/"
ln -s "$src/node_modules" "$dst/node_modules"
[ -d "$src/site/node_modules" ] && ln -s "$src/site/node_modules" "$dst/site/node_modules"
printf '%s\n' "$dst"

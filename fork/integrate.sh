#!/bin/bash
# Rebuilds main: the newest upstream release tag, with each branch in
# fork/topics merged into it, in order. rerere replays conflict
# resolutions it has seen before.
#
#   fork/integrate.sh [tag]     start over from the tag (default: newest v*)
#   fork/integrate.sh --continue    after resolving a conflict and committing
set -euo pipefail

# Run from a copy: this file is on main, which gets reset.
if [ -z "${INTEGRATE_COPY:-}" ]; then
    copy=$(mktemp)
    cp "$0" "$copy"
    INTEGRATE_COPY=1 exec bash "$copy" "$@"
fi

cd "$(git rev-parse --show-toplevel)"
git config rerere.enabled true
git config rerere.autoUpdate true

if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "Commit or stash your changes first." >&2
    exit 1
fi

topics=$(git show fork-tools:fork/topics | grep -v '^#' | grep -v '^$')

if [ "${1:-}" = "--continue" ]; then
    [ "$(git branch --show-current)" = main ] || { echo "Not on main." >&2; exit 1; }
else
    base=${1:-$(git for-each-ref --sort=-creatordate --count=1 --format='%(refname:short)' 'refs/tags/v*')}
    for topic in $topics; do
        git merge-base --is-ancestor "$base" "$topic" ||
            echo "Note: $topic doesn't have $base yet." >&2
    done
    echo "Rebuilding main from $base"
    git switch -q -C main "$base"
fi

for topic in $topics; do
    if git merge-base --is-ancestor "$topic" HEAD; then continue; fi
    echo "Merging $topic"
    if ! git merge -q --no-ff --no-edit -m "Merge $topic" "$topic"; then
        if [ -z "$(git diff --name-only --diff-filter=U)" ]; then
            # rerere resolved every conflict.
            git commit -q --no-edit
        else
            echo >&2
            echo "Resolve the conflicts above, git commit, then run fork/integrate.sh --continue" >&2
            exit 1
        fi
    fi
done
echo "main is rebuilt. Push it with: git push --force-with-lease origin main:main"

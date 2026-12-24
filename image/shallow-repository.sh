#!/bin/bash
# shallow-repository.sh REPOSITORY... -- keep only the checked-out commit
#
# Neovim plugins are Git checkouts, and most of their size is history. Updates
# still work: Git downloads what is new since this commit. Works offline.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL="$work/config" GIT_NO_LAZY_FETCH=1
git config --global safe.directory '*'
for repository in "$@"; do
    data="$repository/.git"
    [[ -d "$data" ]] || continue
    commit=$(git -C "$repository" rev-parse HEAD)
    head=$(git -C "$repository" symbolic-ref -q HEAD || true)
    # blink.cmp finds its prebuilt library by the tag of its version.
    tags=$(git -C "$repository" tag --points-at HEAD)
    default=$(git -C "$repository" symbolic-ref -q refs/remotes/origin/HEAD || true)
    rm -rf "$work/new.git"
    git init -q --bare "$work/new.git"
    git -C "$work/new.git" fetch -q --depth=1 "file://$(realpath "$repository")" HEAD
    rm -rf "$data"/{objects,refs,logs,packed-refs,shallow,ORIG_HEAD,FETCH_HEAD}
    mkdir -p "$data/refs"
    cp -r "$work/new.git/objects" "$work/new.git/shallow" "$data/"
    if [[ -n "$head" ]]; then git -C "$repository" update-ref "$head" "$commit"; fi
    if [[ -n "$default" ]]; then
        git -C "$repository" update-ref "$default" "$commit"
        git -C "$repository" update-ref "refs/heads/${default##*/}" "$commit"
        git -C "$repository" symbolic-ref refs/remotes/origin/HEAD "$default"
    fi
    for tag in $tags; do git -C "$repository" update-ref "refs/tags/$tag" "$commit"; done
    [[ "$(git -C "$repository" rev-parse HEAD)" == "$commit" ]]
    git -C "$repository" fsck --connectivity-only >/dev/null 2>&1
done

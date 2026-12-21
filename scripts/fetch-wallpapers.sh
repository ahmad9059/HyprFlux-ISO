#!/bin/bash
# Cache the wallpapers repository as a single-commit bare git repo for the ISO.
# The installer clones this local repository into the target home without
# needing GitHub at install time. Existing valid caches are reused.
set -euo pipefail

dest="${1:?destination wallpapers.git path required}"
url="${2:-https://github.com/ahmad9059/wallpapers-bank}"

if [[ -d "$dest" && -d "$dest/objects" ]] \
    && git -c safe.directory='*' --git-dir="$dest" rev-parse --verify HEAD >/dev/null 2>&1 \
    && [[ -n "$(git -c safe.directory='*' --git-dir="$dest" ls-tree -r --name-only HEAD | head -1)" ]]; then
    echo "==> Reusing cached wallpapers repository: $dest"
    exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/hyprflux-wallpapers.XXXXXXXX")
cleanup() { rm -rf -- "$work"; }
trap cleanup EXIT

echo "==> Caching wallpapers repository from $url..."
git clone --depth=1 --no-tags "$url" "$work/tree"
rm -rf "$work/tree/.git"
git -C "$work/tree" init -q
git -C "$work/tree" add -A .
git -C "$work/tree" -c user.name=HyprFlux -c user.email=cache@localhost \
    commit -qm "Cached wallpapers"
mkdir -p "$(dirname "$dest")"
rm -rf "$dest"
git clone --bare --no-hardlinks "$work/tree" "$dest"
echo "==> Cached wallpapers repository: $dest ($(du -sh "$dest" | cut -f1))"

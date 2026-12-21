#!/bin/bash
# Build AUR-only binary packages needed by the offline ISO cache.
# Run as a normal user with base-devel/makepkg available. Existing package
# archives are reused; failures keep any previously cached archives.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
dest="${1:-${ROOT}/airootfs/opt/hyprflux/aur-packages}"
mkdir -p "$dest"

if [[ $EUID -eq 0 ]]; then
    echo 'Skipping AUR source builds as root (makepkg refuses root); reusing existing cache.' >&2
    exit 0
fi
if ! command -v makepkg >/dev/null 2>&1; then
    echo 'makepkg unavailable; reusing existing AUR package cache.' >&2
    exit 0
fi

packages=(
    64gram-desktop-bin
    localsend-bin
    openai-codex-bin
    opencode-bin
    ttf-victor-mono
    tuxedo-bin
    yay-bin
)

for pkg in "${packages[@]}"; do
    if compgen -G "${dest}/${pkg}-*.pkg.tar.zst" >/dev/null; then
        continue
    fi
    echo "==> Building AUR package ${pkg} ..."
    work=$(mktemp -d "${TMPDIR:-/tmp}/hyprflux-aur.XXXXXXXX")
    if git clone --depth=1 "https://aur.archlinux.org/${pkg}.git" "$work/src" >/dev/null 2>&1 \
        && (cd "$work/src" && makepkg -f --noconfirm --nodeps --nocheck >/dev/null 2>&1); then
        for archive in "$work/src"/*.pkg.tar.zst; do
            [[ -f "$archive" ]] || continue
            [[ "${archive##*/}" == *-debug-* ]] && continue
            cp -v -- "$archive" "${dest}/"
        done
    else
        echo "WARNING: could not build ${pkg}; it will be missing from the offline cache." >&2
    fi
    rm -rf -- "$work"
done

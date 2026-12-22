#!/bin/bash
# Isolated Arch build tools: does not upgrade/install packages on the host.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cache_source=""
case "${1:-}" in
    '') cache_source=/var/cache/pacman/pkg ;;
    --with-package-cache) cache_source=/var/cache/pacman/pkg; shift ;;
    *) echo 'Usage: bash scripts/build-container.sh' >&2; exit 2 ;;
esac
[[ $# == 0 ]] || { echo 'Unexpected build arguments.' >&2; exit 2; }
command -v docker >/dev/null || { echo 'Docker is required.' >&2; exit 1; }
# Build AUR-only binary packages into the shared offline cache (best effort on
# hosts with base-devel; existing cached archives are reused without network).
bash "$ROOT/scripts/fetch-aur-packages.sh" "$ROOT/airootfs/opt/hyprflux/aur-packages" || true
# Use stdin so multi-gigabyte work/out directories are never sent as context.
# Reuse the existing builder image by default so repeated builds do not
# redownload the Arch tool layer on unstable networks. Set
# HYPRFLUX_REBUILD_BUILDER=1 to refresh it from Dockerfile.builder.
if [[ "${HYPRFLUX_REBUILD_BUILDER:-0}" == 1 ]] \
    || ! docker image inspect hyprflux-iso-builder >/dev/null 2>&1; then
    docker build --pull -t hyprflux-iso-builder - < "$ROOT/tests/Dockerfile.builder"
fi
# Reuse cached offline Neovim plugin data, or harvest it in the builder image.
bash "$ROOT/scripts/fetch-nvim-plugins.sh"
docker run --rm --privileged \
    -e "HYPRFLUX_PACKAGE_CACHE=$cache_source" \
    -e "HYPRFLUX_CACHE_LIMIT_MIB=${HYPRFLUX_CACHE_LIMIT_MIB:-6144}" \
    -e "HYPRFLUX_PREFETCH_PACKAGES=${HYPRFLUX_PREFETCH_PACKAGES:-1}" \
    -e "HYPRFLUX_COMPRESSION=${HYPRFLUX_COMPRESSION:-zstd}" \
    -v "$ROOT:/project" \
    -v hyprflux-pacman-cache:/var/cache/pacman/pkg \
    hyprflux-iso-builder bash -c \
    'python -m unittest discover -s tests -v && bash build.sh' </dev/null

#!/bin/bash
# Isolated Arch build tools: does not upgrade/install packages on the host.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cache_source=""
case "${1:-}" in
    '') ;;
    --with-package-cache) cache_source=/var/cache/pacman/pkg; shift ;;
    *) echo 'Usage: bash scripts/build-container.sh [--with-package-cache]' >&2; exit 2 ;;
esac
[[ $# == 0 ]] || { echo 'Unexpected build arguments.' >&2; exit 2; }
command -v docker >/dev/null || { echo 'Docker is required.' >&2; exit 1; }
# Use stdin so multi-gigabyte work/out directories are never sent as context.
# Reuse the existing builder image by default so repeated builds do not
# redownload the Arch tool layer on unstable networks. Set
# HYPRFLUX_REBUILD_BUILDER=1 to refresh it from Dockerfile.builder.
if [[ "${HYPRFLUX_REBUILD_BUILDER:-0}" == 1 ]] \
    || ! docker image inspect hyprflux-iso-builder >/dev/null 2>&1; then
    docker build --pull -t hyprflux-iso-builder - < "$ROOT/tests/Dockerfile.builder"
fi
docker run --rm --privileged \
    -e "HYPRFLUX_PACKAGE_CACHE=$cache_source" \
    -e "HYPRFLUX_CACHE_LIMIT_MIB=${HYPRFLUX_CACHE_LIMIT_MIB:-4096}" \
    -e "HYPRFLUX_PREFETCH_PACKAGES=${HYPRFLUX_PREFETCH_PACKAGES:-1}" \
    -e "HYPRFLUX_COMPRESSION=${HYPRFLUX_COMPRESSION:-xz}" \
    -v "$ROOT:/project" \
    -v hyprflux-pacman-cache:/var/cache/pacman/pkg \
    hyprflux-iso-builder bash -c \
    'python -m unittest discover -s tests -v && bash build.sh' </dev/null

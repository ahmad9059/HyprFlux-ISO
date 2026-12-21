#!/bin/bash
# Fetch/verify the offline Neovim plugin data tree.
# Reuses the cached asset; otherwise runs fetch-nvim-plugins.py with host nvim
# or inside the isolated builder image when Docker is available.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="${ROOT}/scripts/fetch-nvim-plugins.py"
DEST="${ROOT}/airootfs/opt/hyprflux/assets/nvim-data"

if python3 "$SCRIPT" --root "$ROOT" --destination "$DEST" 2>/dev/null; then
    exit 0
fi

if command -v docker >/dev/null 2>&1 \
    && docker image inspect hyprflux-iso-builder >/dev/null 2>&1; then
    echo '==> Fetching Neovim plugin data in isolated builder container...'
    docker run --rm \
        -v "$ROOT:/project" \
        -v hyprflux-pacman-cache:/var/cache/pacman/pkg \
        hyprflux-iso-builder bash -c '
            set -euo pipefail
            pacman -Sy --needed --noconfirm --disable-download-timeout >/dev/null 2>&1 || true
            if ! command -v nvim >/dev/null 2>&1; then
                pacman -S --needed --noconfirm --disable-download-timeout neovim >/dev/null
            fi
            python3 /project/scripts/fetch-nvim-plugins.py \
                --root /project \
                --destination /project/airootfs/opt/hyprflux/assets/nvim-data
        '
    exit 0
fi

python3 "$SCRIPT" --root "$ROOT" --destination "$DEST"

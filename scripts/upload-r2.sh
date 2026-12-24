#!/usr/bin/env bash
# Upload a tested ISO and its checksum to the Cloudflare R2 bucket behind
# https://dl.hyprflux.dev. Needs rclone and an R2 key for the bucket, stored as
# the remote "r2" in ~/.config/hyprflux/r2-rclone.conf (never in this repo).
#
# Usage: scripts/upload-r2.sh v2.0.0 path/to/hyprflux-<date>-x86_64.iso
set -euo pipefail

version=${1:?version, for example v2.0.0}
iso=${2:?path to the ISO}
config=${HYPRFLUX_R2_CONFIG:-$HOME/.config/hyprflux/r2-rclone.conf}
target="r2:hyprflux-iso/$version"

[[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid version: $version" >&2; exit 1; }
[[ -r $config ]] || { echo "Missing R2 key file: $config" >&2; exit 1; }

echo "Checking $iso"
(cd "$(dirname "$iso")" && sha256sum -c "$(basename "$iso").sha256")

# Published files never change, so browsers and Cloudflare may keep them.
for file in "$iso" "$iso.sha256"; do
    rclone --config "$config" copyto "$file" "$target/$(basename "$file")" \
        --immutable --s3-chunk-size 32M --s3-upload-concurrency 4 \
        --retries 5 --low-level-retries 50 \
        --header-upload "Cache-Control: public, max-age=31536000, immutable" \
        --stats 5m --stats-one-line --stats-log-level NOTICE
done

rclone --config "$config" check "$(dirname "$iso")" "$target" --one-way \
    --include "$(basename "$iso")" --include "$(basename "$iso").sha256"
echo "Uploaded: https://dl.hyprflux.dev/$version/$(basename "$iso")"

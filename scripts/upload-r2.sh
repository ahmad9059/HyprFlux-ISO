#!/usr/bin/env bash
# Publish a tested ISO on Cloudflare R2, behind https://dl.hyprflux.dev, and make
# it the one that https://www.hyprflux.dev/download/latest points to.
#
# The bucket holds two ISOs at most: the new one and the one it replaces. Older
# ones are deleted before the upload; the current one is never touched.
# latest.json changes last, after the public copy has matched its checksum.
#
# The R2 key is read from the rclone remote "r2" in
# ~/.config/hyprflux/r2-rclone.conf, or from RCLONE_CONFIG_R2_* variables.
#
# Usage: scripts/upload-r2.sh v2.0.0 path/to/hyprflux-<date>-x86_64.iso
set -euo pipefail

version=${1:?version, for example v2.0.0}
iso=${2:?path to the ISO}
config=${HYPRFLUX_R2_CONFIG:-$HOME/.config/hyprflux/r2-rclone.conf}
bucket=${HYPRFLUX_R2_BUCKET:-r2:hyprflux-iso}
public=${HYPRFLUX_PUBLIC_URL:-https://dl.hyprflux.dev}
# 10 GB are free for the whole Cloudflare account; other buckets need a little.
limit=${HYPRFLUX_R2_LIMIT_BYTES:-9800000000}

fail() { echo "ERROR: $*" >&2; exit 1; }

name=$(basename "$iso")
[[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Invalid version: $version"
[[ $name =~ ^hyprflux-[0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?-x86_64\.iso$ ]] || fail "Unexpected file name: $name"
[[ -f $iso && -f $iso.sha256 ]] || fail "The ISO or its .sha256 file is missing: $iso"
if [[ -r $config ]]; then
    export RCLONE_CONFIG=$config
elif [[ $bucket == r2:* && -z ${RCLONE_CONFIG_R2_ACCESS_KEY_ID:-} ]]; then
    fail "Missing R2 key file: $config"
fi

echo "==> Checking $name"
(cd "$(dirname "$iso")" && sha256sum -c "$name.sha256")
sha256=$(cut -d' ' -f1 "$iso.sha256")
size=$(stat -c %s "$iso")
path="$version/$name"

current=$(rclone cat "$bucket/latest.json" | jq -er .path) \
    || fail "Could not read latest.json, so the current ISO is unknown. Nothing was changed."
[[ $path != "$current" ]] || fail "$path is already the published ISO."

# Everything is checked before anything is deleted.
objects=$(rclone lsjson -R --files-only "$bucket")
current_size=$(jq -er --arg path "$current" '.[] | select(.Path == $path) | .Size' <<< "$objects") \
    || fail "The current ISO ($current) is not in the bucket. Nothing was changed."
(( current_size + size <= limit )) \
    || fail "Two ISOs need $((current_size + size)) bytes, more than the limit of $limit. Nothing was changed."

mapfile -t old < <(jq -r --arg path "$current" \
    '.[].Path | select(test("^v[^/]+/hyprflux-[^/]+\\.iso(\\.sha256)?$")) | select(. != $path and . != $path + ".sha256")' <<< "$objects")
for object in "${old[@]}"; do
    echo "==> Deleting old $object"
    rclone deletefile "$bucket/$object"
done

# Published files never change, so browsers and Cloudflare may keep them.
for file in "$iso" "$iso.sha256"; do
    echo "==> Uploading $(basename "$file")"
    rclone copyto "$file" "$bucket/$version/$(basename "$file")" \
        --s3-chunk-size 32M --s3-upload-concurrency 4 \
        --retries 5 --low-level-retries 50 \
        --header-upload "Cache-Control: public, max-age=31536000, immutable" \
        --stats 5m --stats-one-line --stats-log-level NOTICE
done

echo "==> Downloading the public copy to check it"
published=$(curl -fsSL --retry 5 --retry-all-errors "$public/$path" | sha256sum | cut -d' ' -f1) \
    || fail "The public copy could not be downloaded. latest.json still points to $current."
[[ $published == "$sha256" ]] \
    || fail "The public copy does not match its checksum. latest.json still points to $current."

echo "==> Making $path the latest ISO"
jq -n --arg version "$version" --arg file "$name" --arg path "$path" --arg sha256 "$sha256" \
    --argjson size "$size" --arg previous "$current" \
    '{version: $version, file: $file, path: $path, size: $size, sha256: $sha256, previous: $previous}' \
    | rclone rcat "$bucket/latest.json" --header-upload "Cache-Control: public, max-age=60"
echo "Published: $public/$path"

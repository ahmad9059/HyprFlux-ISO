#!/bin/bash
# ============================================================================
# unpack-system.sh IMAGE LIVE TARGET -- write the prepared system to the disk
# ============================================================================
#   IMAGE   folder made by image/pack-root.py while the ISO was built
#   LIVE    squashfs of the live system, which has many files in common
#   TARGET  mounted root of the new system
#
# Prints "copying (N%)" lines for the progress bar.
# ============================================================================
set -euo pipefail
IMAGE=$1 LIVE=$2 TARGET=$3
STARTED_WITH=$(df --output=used "$TARGET" | tail -n 1)
TOTAL=$(cat "$IMAGE/size")

unpack() { tar --extract --directory "$TARGET" --numeric-owner --xattrs --xattrs-include='*' "$@"; }

unpack --file "$IMAGE/directories.tar"
jobs=()
for archive in "$IMAGE"/system-*.tar.zst; do
    unpack --zstd --file "$archive" &
    jobs+=($!)
done
unsquashfs -quiet -no-progress -no-wildcards -force -dest "$TARGET" -extract-file "$IMAGE/live-files" "$LIVE" &
jobs+=($!)

while running=$(jobs -pr) && [[ -n "$running" ]]; do
    used=$(df --output=used "$TARGET" | tail -n 1)
    percent=$(( (used - STARTED_WITH) * 100 / TOTAL ))
    echo "copying ($(( percent > 99 ? 99 : percent < 0 ? 0 : percent ))%)"
    sleep 0.5
done
status=0
for job in "${jobs[@]}"; do wait "$job" || status=1; done
(( status == 0 )) || { echo 'ERROR: some files could not be copied'; exit 1; }

# This firmware was archived without its compression (see image/pack-root.py).
# The kernel accepts any level; a low one takes about a second.
(cd "$TARGET" && xargs --arg-file="$IMAGE/firmware-files" --delimiter='\n' --no-run-if-empty \
    --max-args=20 --max-procs="$(nproc)" zstd -5 --rm --quiet --)

# Adding files changed the times of their folders.
unpack --file "$IMAGE/directories.tar"
mkdir -p "$TARGET/boot"
cp -r "$IMAGE/boot/." "$TARGET/boot/"
[[ -x "$TARGET/usr/bin/bash" ]]

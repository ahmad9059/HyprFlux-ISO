#!/usr/bin/env bash
# Bring the GitHub release of an ISO version in line with the ISO that
# scripts/upload-r2.sh published: file name, size and checksum in the notes, and the
# .sha256 files of the two ISOs that can be downloaded.
#
# Usage: scripts/update-release.sh previous-latest.json latest.json iso.sha256
set -euo pipefail

before=${1:?previous latest.json}
after=${2:?new latest.json}
checksum=${3:?.sha256 file of the new ISO}
gigabytes() { jq -er '.size / 1e8 | round / 10 | tostring + " GB"' "$1"; }
repo=${GITHUB_REPOSITORY:-ahmad9059/HyprFlux-ISO}

version=$(jq -er .version "$after")
new_file=$(jq -er .file "$after")
old_file=$(jq -er .file "$before")
[[ $(basename "$checksum") == "$new_file.sha256" ]] || { echo "Wrong checksum file: $checksum" >&2; exit 1; }

gh release upload "$version" "$checksum" --repo "$repo" --clobber
notes=$(gh release view "$version" --repo "$repo" --json body --jq .body)
notes=${notes//"$old_file"/"$new_file"}
notes=${notes//"$(jq -er .sha256 "$before")"/"$(jq -er .sha256 "$after")"}
notes=${notes//"($(gigabytes "$before"))"/"($(gigabytes "$after"))"}
gh release edit "$version" --repo "$repo" --notes-file - <<< "$notes"

gh release view "$version" --repo "$repo" --json assets --jq '.assets[].name' \
    | while read -r asset; do
        [[ $asset == *.iso.sha256 ]] || continue
        [[ $asset == "$new_file.sha256" || $asset == "$old_file.sha256" ]] && continue
        gh release delete-asset "$version" "$asset" --repo "$repo" --yes
    done

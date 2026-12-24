#!/usr/bin/env bash
# Print the version for the file name of the next ISO: the date in UTC, plus a
# number when the published ISO is from the same day (2026.12.25, 2026.12.25.2,
# ...). Published files never change, so every build needs its own name.
set -euo pipefail

today=${HYPRFLUX_TODAY:-$(date -u +%Y.%m.%d)}
latest=${HYPRFLUX_PUBLIC_URL:-https://dl.hyprflux.dev}/latest.json
file=$(curl -fsSL --retry 5 --retry-all-errors "$latest" | jq -er .file)
if [[ $file =~ ^hyprflux-"$today"(\.([0-9]+))?-x86_64\.iso$ ]]; then
    echo "$today.$(( ${BASH_REMATCH[2]:-1} + 1 ))"
else
    echo "$today"
fi

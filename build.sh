#!/bin/bash
# build.sh -- Build the HyprFlux ISO
#
# Usage:
#   bash scripts/build-container.sh   # preferred: isolated builder + cache
#   HYPRFLUX_PACKAGE_CACHE=/var/cache/pacman/pkg sudo -E bash build.sh
#
# Requirements:
#   - archiso, pacman repo-add, python3 and a populated package cache
#   - AUR-only binary packages fetched into airootfs/opt/hyprflux/aur-packages
#   - Must be run as root
#   - Run from the repo root (where profiledef.sh lives)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_DIR="${SCRIPT_DIR}/work"
OUT_DIR="${SCRIPT_DIR}/out/build-$(date -u +%Y%m%dT%H%M%SZ)-$$"
PROFILE_DIR="$SCRIPT_DIR"
STAGED_PROFILE=""
export HYPRFLUX_COMPRESSION="${HYPRFLUX_COMPRESSION:-zstd}"
[[ "$HYPRFLUX_COMPRESSION" == xz || "$HYPRFLUX_COMPRESSION" == zstd ]] \
    || { echo 'HYPRFLUX_COMPRESSION must be xz or zstd.' >&2; exit 2; }
cleanup_profile() {
    if [[ -n "$STAGED_PROFILE" ]]; then
        rm -rf -- "$STAGED_PROFILE"
    fi
}
trap cleanup_profile EXIT

# --------------------------------------------------------------------------
# Preflight checks
# --------------------------------------------------------------------------

# Must run as root
if [[ $EUID -ne 0 ]]; then
    echo "Error: This script must be run as root (mkarchiso requires it)."
    echo "Usage: HYPRFLUX_PACKAGE_CACHE=/var/cache/pacman/pkg sudo -E bash build.sh"
    exit 1
fi

# Every release ISO must embed a complete offline package repository. Prefer
# scripts/build-container.sh, which supplies the isolated builder cache.
if [[ -z "${HYPRFLUX_PACKAGE_CACHE:-}" ]]; then
    echo 'Error: HYPRFLUX_PACKAGE_CACHE must point at the build package cache.' >&2
    echo 'Every HyprFlux ISO must embed the offline package repository.' >&2
    echo 'Use bash scripts/build-container.sh, or set HYPRFLUX_PACKAGE_CACHE explicitly.' >&2
    exit 1
fi
[[ -d "${HYPRFLUX_PACKAGE_CACHE}" ]] \
    || { echo "Error: package cache directory does not exist: ${HYPRFLUX_PACKAGE_CACHE}" >&2; exit 1; }
export HYPRFLUX_PACKAGE_CACHE

# Serialise builds before either one can clean the shared work tree.
exec 9>"${SCRIPT_DIR}/.hyprflux-build.lock"
flock -n 9 || { echo 'Error: Another ISO build is running.' >&2; exit 1; }

# Check archiso is installed
if ! command -v mkarchiso &>/dev/null; then
    echo "Error: archiso is not installed."
    read -rp "Install it now? [y/N]: " ans
    if [[ "${ans,,}" == "y" ]]; then
        pacman -S --noconfirm archiso
    else
        exit 1
    fi
fi

# Verify we're in the right directory (profiledef.sh must exist)
if [[ ! -f "${SCRIPT_DIR}/profiledef.sh" ]]; then
    echo "Error: profiledef.sh not found in ${SCRIPT_DIR}"
    echo "Are you running this from the repo root?"
    exit 1
fi

# Fail before expensive/destructive build preparation if signing was requested
# but the release key is unavailable. Keys are never staged into the profile.
bash "${SCRIPT_DIR}/scripts/sign-iso.sh" --check

# --------------------------------------------------------------------------
# Clean previous build artifacts
# --------------------------------------------------------------------------
# Safety: an interrupted build leaves mount binds inside work/x86_64/airootfs.
# rm -rf'ing a mounted tree can silently delete the BOUND host data, so abort
# with instructions instead (see the Arch Wiki archiso warning).
if findmnt -rn -o TARGET | awk -v root="$WORK_DIR" \
    '$0 == root || index($0, root "/") == 1 {found=1} END {exit !found}'; then
    echo "Error: Previous build is still mounted (interrupted build?)."
    echo "Unmount it first:"
    echo "    findmnt ${WORK_DIR}/x86_64/airootfs"
    echo "    umount -R ${WORK_DIR}/x86_64/airootfs"
    exit 1
fi

if [[ "${HYPRFLUX_CACHE_WALLPAPERS:-1}" == 1 ]]; then
    if ! bash "${SCRIPT_DIR}/scripts/fetch-wallpapers.sh" \
        "${SCRIPT_DIR}/airootfs/opt/hyprflux/wallpapers.git" \
        "${HYPRFLUX_WALLPAPER_REPO:-https://github.com/ahmad9059/wallpapers-bank}"; then
        echo '==> WARNING: Could not cache wallpapers; installer will clone them online.' >&2
    fi
    if ! python3 "${SCRIPT_DIR}/scripts/fetch-hyprflux-assets.py" \
        --root "${SCRIPT_DIR}" \
        --destination "${SCRIPT_DIR}/airootfs/opt/hyprflux/assets"; then
        echo '==> ERROR: required offline desktop assets could not be cached.' >&2
        exit 1
    fi
fi

# Every ISO must contain the complete offline asset set. Fail closed instead of
# producing an ISO that silently falls back to network clones during install.
asset_root="${SCRIPT_DIR}/airootfs/opt/hyprflux/assets"
pinned_ref=$(sed -n 's/^HYPRFLUX_REF="\([0-9a-f]\{40\}\)"$/\1/p' "${SCRIPT_DIR}/image/build-root.sh" | head -1)
[[ -n "$pinned_ref" ]] || { echo 'Error: could not read pinned HYPRFLUX_REF from the image builder.' >&2; exit 1; }
[[ -d "${SCRIPT_DIR}/airootfs/opt/hyprflux/wallpapers.git/objects" ]] \
    || { echo 'Error: cached wallpapers repository is missing.' >&2; exit 1; }
[[ -d "${asset_root}/hyprflux-src/.git" ]] \
    || { echo 'Error: cached HyprFlux source is missing.' >&2; exit 1; }
[[ "$(git -c "safe.directory=${asset_root}/hyprflux-src" -C "${asset_root}/hyprflux-src" rev-parse HEAD 2>/dev/null || true)" == "$pinned_ref" ]] \
    || { echo "Error: cached HyprFlux source does not match pinned revision ${pinned_ref}." >&2; exit 1; }
for asset in \
    "${asset_root}/chaotic-key.asc" \
    "${asset_root}/chaotic-keyrings/chaotic.gpg" \
    "${asset_root}/chaotic-keyrings/chaotic-trusted" \
    "${asset_root}/oh-my-zsh" \
    "${asset_root}/git/nvim.git/objects" \
    "${asset_root}/git/tmuxifier.git/objects" \
    "${asset_root}/git/tpm.git/objects" \
    "${asset_root}/git/dracula-tmux.git/objects" \
    "${asset_root}/git/vim-tmux-navigator.git/objects" \
    "${asset_root}/git/tmux-resurrect.git/objects" \
    "${asset_root}/git/AgentsTmux.git/objects" \
    "${asset_root}/nvim-data/lazy/lazy.nvim" \
    "${asset_root}/nvim-data/lazy/blink.cmp/target/release/libblink_cmp_fuzzy.so" \
    "${asset_root}/nvim-data/base46/defaults" \
    "${asset_root}/nvim-data/.hyprflux-complete"; do
    [[ -e "$asset" ]] || { echo "Error: required cached asset missing: ${asset}" >&2; exit 1; }
done
nvim_config_head=$(git -c "safe.directory=${asset_root}/git/nvim.git" \
    --git-dir "${asset_root}/git/nvim.git" rev-parse HEAD 2>/dev/null || true)
nvim_data_head=$(cat "${asset_root}/nvim-data/.hyprflux-source-revision" 2>/dev/null || true)
[[ -n "$nvim_config_head" && "$nvim_data_head" == "$nvim_config_head" ]] \
    || { echo 'Error: cached Neovim plugin data does not match the cached Neovim config revision.' >&2; exit 1; }
compgen -G "${asset_root}/icons/*" >/dev/null \
    || { echo 'Error: cached webapp icons are missing.' >&2; exit 1; }

echo "==> Cleaning previous build artifacts..."
rm -rf "${WORK_DIR}"
mkdir -p "${OUT_DIR}"

# Work on a temporary profile. No binary packages are added to the source tree
# and every prior candidate ISO is preserved.
command -v python3 >/dev/null || { echo 'Python 3 is required for package-cache staging.' >&2; exit 1; }
STAGED_PROFILE=$(mktemp -d "${TMPDIR:-/tmp}/hyprflux-profile.XXXXXXXX")
for entry in profiledef.sh pacman.conf packages.x86_64 efiboot grub syslinux; do
    cp -a -- "${SCRIPT_DIR}/${entry}" "${STAGED_PROFILE}/"
done
# airootfs/opt holds build caches; what they contain ends up installed in the image.
mkdir "${STAGED_PROFILE}/airootfs"
tar -C "${SCRIPT_DIR}/airootfs" --exclude=./opt --exclude=__pycache__ -c . | tar -C "${STAGED_PROFILE}/airootfs" -x
# Lets pacman-init.service trust Chaotic-AUR as well; the installed system
# receives a copy of the live keyring.
install -Dm644 -t "${STAGED_PROFILE}/airootfs/usr/share/pacman/keyrings" "${asset_root}"/chaotic-keyrings/chaotic*
cache_list_ready=false
if [[ "${HYPRFLUX_PREFETCH_PACKAGES:-1}" == 1 ]]; then
    echo '==> Prefetching live, base, HyprFlux, and Chaotic-AUR packages into cache...'
    python3 "${SCRIPT_DIR}/scripts/prefetch-packages.py" \
        --cache "$HYPRFLUX_PACKAGE_CACHE" \
        --config "${SCRIPT_DIR}/pacman.conf" \
        --root "${SCRIPT_DIR}" \
        --repository-list "${STAGED_PROFILE}/repository-packages.txt"
    cache_list_ready=true
fi
mkdir -p "${STAGED_PROFILE}/cache-db/local" "${STAGED_PROFILE}/cache-db/sync"
if [[ "$cache_list_ready" != true ]]; then
    # Sync metadata into an EMPTY isolated database. Do not partially
    # upgrade or change the native build host's installed/sync databases.
    echo '==> Refreshing isolated cache metadata (host package database unchanged)...'
    timeout --kill-after=5s 180 pacman --config "${SCRIPT_DIR}/pacman.conf" \
        --dbpath "${STAGED_PROFILE}/cache-db" --logfile "${STAGED_PROFILE}/cache-db/pacman.log" \
        -Sy --noconfirm
    pacman --config "${SCRIPT_DIR}/pacman.conf" --dbpath "${STAGED_PROFILE}/cache-db" -Sl \
        > "${STAGED_PROFILE}/repository-packages.txt"
fi
python3 "${SCRIPT_DIR}/image/package-cache.py" stage \
    "$HYPRFLUX_PACKAGE_CACHE" "${STAGED_PROFILE}/repository" \
    --limit-mib "${HYPRFLUX_CACHE_LIMIT_MIB:-6144}" \
    --repository-list "${STAGED_PROFILE}/repository-packages.txt"

# Include locally built AUR packages (cached at source build time) and generate
# the pacman repository database the image is installed from.
repo_dir="${STAGED_PROFILE}/repository"
aur_dir="${SCRIPT_DIR}/airootfs/opt/hyprflux/aur-packages"
shopt -s nullglob
aur_archives=("${aur_dir}"/*.pkg.tar.zst)
shopt -u nullglob
if (( ${#aur_archives[@]} == 0 )); then
    echo "Error: AUR-only packages are missing from ${aur_dir}." >&2
    echo 'Run scripts/fetch-aur-packages.sh on a host with base-devel first.' >&2
    exit 1
fi
cp -a -- "${aur_archives[@]}" "${repo_dir}/"
command -v repo-add >/dev/null 2>&1 \
    || { echo 'Error: repo-add is required to build the offline package repository.' >&2; exit 1; }
rm -f "${repo_dir}"/hyprflux-offline.db* "${repo_dir}"/hyprflux-offline.files*
echo '==> Generating offline pacman repository metadata...'
repo-add --nocolor --include-sigs "${repo_dir}/hyprflux-offline.db.tar.gz" \
    "${repo_dir}"/*.pkg.tar.zst > "${STAGED_PROFILE}/repo-add.log" 2>&1 \
    || { tail -25 "${STAGED_PROFILE}/repo-add.log" >&2; exit 1; }
required_packages=(
    localsend-bin openai-codex-bin opencode-bin
    ttf-victor-mono tuxedo-bin yay-bin chaotic-keyring chaotic-mirrorlist
    waybar-git wlogout awww google-chrome libayatana-appindicator libayatana-indicator
)
missing_packages=()
for package in "${required_packages[@]}"; do
    compgen -G "${repo_dir}/${package}-*.pkg.tar.zst" >/dev/null \
        || missing_packages+=("$package")
done
if (( ${#missing_packages[@]} )); then
    echo "Error: offline package cache is missing required packages: ${missing_packages[*]}" >&2
    exit 1
fi
cp "${repo_dir}/manifest.json" "${OUT_DIR}/package-cache-manifest.json"

if [[ "$HYPRFLUX_COMPRESSION" == zstd ]]; then
    sed -i 's/^COMPRESSION=.*/COMPRESSION="zstd"/; s/^COMPRESSION_OPTIONS=.*/COMPRESSION_OPTIONS=(-T0 -19)/' \
        "${STAGED_PROFILE}/airootfs/etc/mkinitcpio.conf.d/archiso.conf"
fi
PROFILE_DIR="$STAGED_PROFILE"

# --------------------------------------------------------------------------
# Install the complete system once
# --------------------------------------------------------------------------
echo "==> Installing HyprFlux into the system image..."
mkdir -p "$WORK_DIR"
bash "${SCRIPT_DIR}/image/build-root.sh" "${WORK_DIR}/image" "$repo_dir" \
    "${SCRIPT_DIR}/airootfs/opt/hyprflux" > "${OUT_DIR}/image-build.log" 2>&1 \
    || { tail -40 "${OUT_DIR}/image-build.log" >&2; exit 1; }
rm -rf "$repo_dir"
# mkarchiso would reset every owner and permission in a profile, so the image
# joins the finished live system right before that is compressed. Only then is it
# known which files the two have in common.
mkdir "${STAGED_PROFILE}/bin"
cat > "${STAGED_PROFILE}/bin/mksquashfs" <<EOF
#!/bin/bash
set -e
if [[ "\$1" == */airootfs && ! -e "\$1/opt/hyprflux" ]]; then
    python3 "${SCRIPT_DIR}/image/pack-root.py" "\$1" "${WORK_DIR}/image"
    mkdir -p "\$1/opt"
    mv "${WORK_DIR}/image" "\$1/opt/hyprflux"
    set -- "\$@" -action 'uncompressed@name(*.zst)'
fi
exec $(command -v mksquashfs) "\$@"
EOF
chmod +x "${STAGED_PROFILE}/bin/mksquashfs"
export PATH="${STAGED_PROFILE}/bin:${PATH}"

# --------------------------------------------------------------------------
# Build ISO
# --------------------------------------------------------------------------
echo "==> Building HyprFlux ISO..."
echo "    This will take 5-15 minutes depending on CPU and disk I/O."
echo ""

mkarchiso -v -w "${WORK_DIR}" -o "${OUT_DIR}" "${PROFILE_DIR}"

# --------------------------------------------------------------------------
# Report results
# --------------------------------------------------------------------------
ISO_FILE=$(find "${OUT_DIR}" -maxdepth 1 -name '*.iso' -print -quit 2>/dev/null)

if [[ -n "$ISO_FILE" ]]; then
    ISO_SIZE=$(du -h "$ISO_FILE" | cut -f1)
    echo ""
    echo "============================================"
    echo "  Build Complete"
    echo "============================================"
    echo "  ISO:  ${ISO_FILE}"
    echo "  Size: ${ISO_SIZE}"

    # Generate SHA256
    (cd "$OUT_DIR" && sha256sum "$(basename "$ISO_FILE")" > "$(basename "$ISO_FILE").sha256")
    bash "${SCRIPT_DIR}/scripts/sign-iso.sh" "$ISO_FILE"
    echo "  SHA256: $(cut -d' ' -f1 "${ISO_FILE}.sha256")"
    echo "============================================"
    echo ""

    # Offer to clean work directory (saves ~5-10GB disk space)
    clean_ans=n
    if [[ -t 0 ]]; then
        read -rp "Clean work directory to free disk space? [Y/n]: " clean_ans || clean_ans=n
    fi
    if [[ "${clean_ans,,}" != "n" ]]; then
        saved_size=$(du -sh "${WORK_DIR}" 2>/dev/null | cut -f1 || echo "several GB")
        echo "==> Cleaning work directory..."
        rm -rf "${WORK_DIR}"
        echo "    Done. Freed ${saved_size} of disk space."
    fi
else
    echo ""
    echo "Error: No ISO file found in ${OUT_DIR}/"
    echo "Check the build output above for errors."
    exit 1
fi

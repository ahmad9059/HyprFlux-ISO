#!/bin/bash
# ============================================================================
# build-root.sh -- install the complete HyprFlux system into a directory
# ============================================================================
# Runs once while the ISO is built (as root, inside the builder container).
# The installer then only unpacks the result and applies what differs between
# computers, instead of installing ~950 packages on every machine.
#
#   build-root.sh OUTPUT REPOSITORY ASSETS
#
#   OUTPUT      new directory; receives root/ and the files the installer uses
#   REPOSITORY  local pacman repository with hyprflux-offline.db
#   ASSETS      directory holding wallpapers.git and assets/
#
# Nothing in OUTPUT/root may identify a machine or hold a secret: no machine
# ID, pacman keyring, SSH keys, passwords, bootloader or initramfs.
# ============================================================================
set -Eeuo pipefail

HYPRFLUX_REF="344436913b1678670bce930dfd3e65921a7b1911"
# The account that owns the prepared home directory. The installer replaces the
# name, so it must not occur anywhere else in the system.
IMAGE_USER=hyprfluximageuser

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ $# == 3 && $EUID == 0 ]] || { echo 'Usage (as root): build-root.sh OUTPUT REPOSITORY ASSETS' >&2; exit 2; }
[[ ! -e "$1" ]] || { echo "Output already exists: $1" >&2; exit 2; }
mkdir -p "$1/root"
OUTPUT=$(realpath "$1") REPOSITORY=$(realpath "$2") ASSETS=$(realpath "$3")
ROOT="$OUTPUT/root"
[[ -s "$REPOSITORY/hyprflux-offline.db" ]] || { echo "No package repository in $REPOSITORY" >&2; exit 2; }

fail() { echo "ERROR: $*" >&2; exit 1; }
cleanup() { umount "$ROOT/var/cache/pacman/pkg" 2>/dev/null || true; umount "$ROOT" 2>/dev/null || true; rm -rf "$WORK"; }
WORK=$(mktemp -d)
trap cleanup EXIT
trap 'echo "ERROR: build-root.sh failed at line $LINENO" >&2' ERR

BASE_PACKAGES=(
    base linux linux-firmware
    mkinitcpio sof-firmware alsa-ucm-conf wireless-regdb
    grub efibootmgr
    networkmanager
    sudo vim nano git zsh
    base-devel
    amd-ucode intel-ucode
    libnewt pciutils
    curl wget
)
# Graphics drivers for the cards the installer can find. Mesa and the firmware are
# in the system already; these are the parts that only one vendor needs. The
# prebuilt NVIDIA module belongs to the kernel in the same package repository.
# The DKMS variant would compile it during the installation.
DRIVERS=(nvidia nouveau amd intel)
nvidia_DRIVER=(nvidia-open nvidia-utils nvidia-settings libva-nvidia-driver)
nouveau_DRIVER=(vulkan-nouveau)
amd_DRIVER=(vulkan-radeon)
intel_DRIVER=(vulkan-intel intel-media-driver)

offline_pacman_conf() {
    cat <<CONF
[options]
Architecture = auto
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
HookDir = $2

[hyprflux-offline]
Server = file://$1
SigLevel = Optional DatabaseOptional
CONF
}

echo '==> Installing the base system'
# arch-chroot expects its target to be a mount point.
mount --bind "$ROOT" "$ROOT"
# The initramfs depends on the computer, so only the installer builds one.
mkdir -p "$WORK/hooks" "$ROOT/etc/pacman.d/hooks" "$ROOT/var/cache/pacman/pkg"
ln -s /dev/null "$WORK/hooks/90-mkinitcpio-install.hook"
ln -s /dev/null "$ROOT/etc/pacman.d/hooks/90-mkinitcpio-install.hook"
printf 'KEYMAP=us\n' > "$ROOT/etc/vconsole.conf"
pacman-key --init >/dev/null 2>&1
pacman-key --populate archlinux >/dev/null 2>&1
pacman-key --populate-from "$ASSETS/assets/chaotic-keyrings" --populate chaotic >/dev/null 2>&1
mount --bind -o ro "$REPOSITORY" "$ROOT/var/cache/pacman/pkg"
offline_pacman_conf "$REPOSITORY" "$WORK/hooks" > "$WORK/pacman.conf"
pacstrap -C "$WORK/pacman.conf" -M "$ROOT" "${BASE_PACKAGES[@]}"
cp "$ROOT/etc/pacman.conf" "$WORK/pacman.conf.online"
offline_pacman_conf /var/cache/pacman/pkg /etc/pacman.d/hooks > "$ROOT/etc/pacman.conf"

echo '==> Configuring the base system'
ln -sf /usr/share/zoneinfo/UTC "$ROOT/etc/localtime"
sed -i 's/^#en_US.UTF-8 /en_US.UTF-8 /' "$ROOT/etc/locale.gen"
arch-chroot "$ROOT" locale-gen
printf 'LANG=en_US.UTF-8\n' > "$ROOT/etc/locale.conf"
printf 'hyprflux\n' > "$ROOT/etc/hostname"
printf '127.0.0.1   localhost\n::1         localhost\n127.0.1.1   hyprflux.localdomain hyprflux\n' > "$ROOT/etc/hosts"
# /etc/os-release is what fastfetch, lsb_release and the GRUB menu report.
rm -f "$ROOT/etc/os-release"  # A link to the package-owned file
cat > "$ROOT/etc/os-release" <<'CONF'
NAME="HyprFlux"
PRETTY_NAME="HyprFlux Linux"
ID=hyprflux
ID_LIKE=arch
BUILD_ID=rolling
ANSI_COLOR="38;2;169;86;255"
HOME_URL="https://github.com/ahmad9059/HyprFlux"
DOCUMENTATION_URL="https://github.com/ahmad9059/HyprFlux"
SUPPORT_URL="https://github.com/ahmad9059/HyprFlux/issues"
BUG_REPORT_URL="https://github.com/ahmad9059/HyprFlux/issues"
LOGO=hyprflux-logo
CONF
cat > "$ROOT/etc/lsb-release" <<'CONF'
LSB_VERSION=1.4
DISTRIB_ID=HyprFlux
DISTRIB_RELEASE=rolling
DISTRIB_DESCRIPTION="HyprFlux Linux"
CONF
printf 'HyprFlux Linux \\r (\\l)\\n\\n' > "$ROOT/etc/issue"
sed -i 's/^GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="HyprFlux"/' "$ROOT/etc/default/grub"
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' "$ROOT/etc/sudoers"
arch-chroot "$ROOT" systemctl enable NetworkManager
arch-chroot "$ROOT" useradd -m -G wheel -s /bin/bash "$IMAGE_USER"

echo '==> Installing the desktop'
IMAGE_HOME="$ROOT/home/$IMAGE_USER"
[[ "$(git -c safe.directory='*' -C "$ASSETS/assets/hyprflux-src" rev-parse HEAD)" == "$HYPRFLUX_REF" ]] \
    || fail "The cached HyprFlux source is not $HYPRFLUX_REF"
cp -a "$ASSETS/assets/hyprflux-src" "$IMAGE_HOME/HyprFlux"
rm -rf "$IMAGE_HOME/HyprFlux/logs"
arch-chroot "$ROOT" chown -R "$IMAGE_USER:$IMAGE_USER" "/home/$IMAGE_USER"
# Copies: the desktop scripts change the owner of these and delete them.
mkdir -p "$ROOT/opt/hyprflux"
cp -a "$ASSETS/wallpapers.git" "$ASSETS/assets" "$ROOT/opt/hyprflux/"
rm -rf "$ROOT/opt/hyprflux/assets/hyprflux-src"
install -m755 "$HERE/hyprflux-chroot-wrapper.sh" "$ROOT/root/hyprflux-chroot-wrapper.sh"
install -m644 "$HERE/run-stage.py" "$ROOT/root/hyprflux-run-stage.py"
INSTALL_LOGS="$ROOT/var/log/hyprflux-installer"
mkdir -p "$INSTALL_LOGS/install-logs"
arch-chroot "$ROOT" /bin/bash /root/hyprflux-chroot-wrapper.sh "$IMAGE_USER" 2>&1 \
    | tee "$INSTALL_LOGS/install-logs/iso-wrapper.log"
rm -f "$ROOT/root/hyprflux-chroot-wrapper.sh"
# A release either has everything or is not built.
[[ ! -s "$INSTALL_LOGS/missing-applications.txt" ]] \
    || fail "Applications are missing: $(tr '\n' ' ' < "$INSTALL_LOGS/missing-applications.txt")"
[[ -z "$(tr -d '[:space:]' < "$INSTALL_LOGS/failed-components.txt")" ]] \
    || fail "Components failed: $(tr '\n' ' ' < "$INSTALL_LOGS/failed-components.txt")"

echo '==> Saving the hardware setup for the installer'
mkdir -p "$OUTPUT/hardware/modules"
cp -r "$IMAGE_HOME/HyprFlux/lib" "$OUTPUT/hardware/"
cp "$IMAGE_HOME/HyprFlux/modules/16-hardware-detect.sh" "$OUTPUT/hardware/modules/"

echo '==> Collecting the graphics drivers'
# Not part of the image: the installer adds those the computer needs, together
# with the dependencies listed here. The image checksum covers the packages.
mkdir "$OUTPUT/drivers"
for driver in "${DRIVERS[@]}"; do
    declare -n packages="${driver}_DRIVER"
    arch-chroot "$ROOT" pacman -Sp --needed --print-format %f "${packages[@]}" > "$OUTPUT/drivers/$driver"
    [[ -s "$OUTPUT/drivers/$driver" ]] || fail "No packages found for the $driver driver."
    while IFS= read -r package; do
        cp -n "$REPOSITORY/$package" "$OUTPUT/drivers/"
    done < "$OUTPUT/drivers/$driver"
done

echo '==> Removing build leftovers and everything machine-specific'
umount "$ROOT/var/cache/pacman/pkg"
rm -f "$ROOT/etc/pacman.d/hooks/90-mkinitcpio-install.hook"
# Online repositories, including the prebuilt AUR packages, for later updates.
sed -e 's/^#Color/Color/' -e 's/^#VerbosePkgLists/VerbosePkgLists/' \
    -e 's/^#\?ParallelDownloads.*/ParallelDownloads = 5/' \
    -e '/^#\[multilib\]/,/^#Include/s/^#//' "$WORK/pacman.conf.online" > "$ROOT/etc/pacman.conf"
[[ -f "$ROOT/etc/pacman.d/chaotic-mirrorlist" ]] || fail 'The Chaotic-AUR mirror list is missing.'
printf '\n[chaotic-aur]\nInclude = /etc/pacman.d/chaotic-mirrorlist\n' >> "$ROOT/etc/pacman.conf"
printf 'HYPRFLUX_REF=%s\n' "$HYPRFLUX_REF" > "$ROOT/etc/hyprflux-install-release"
cp -r "$IMAGE_HOME/HyprFlux/logs/." "$INSTALL_LOGS/install-logs/"
chown -R 0:0 "$INSTALL_LOGS/install-logs"
chmod -R go-rwx "$INSTALL_LOGS/install-logs"
rm -rf "$IMAGE_HOME/HyprFlux" "$IMAGE_HOME/dotfiles_backup" "$IMAGE_HOME/Projects" \
    "$IMAGE_HOME/.bash_history" "$ROOT/opt/hyprflux" "$ROOT/etc/pacman.d/gnupg" \
    "$ROOT/var/lib/systemd/random-seed" "$ROOT/var/lib/systemd/credential.secret" \
    "$ROOT"/etc/ssh/ssh_host_* "$ROOT/root/.bash_history" "$ROOT/root/.gnupg" \
    "$ROOT/var/lib/lastlog/lastlog2.db" \
    "$ROOT"/var/lib/pacman/sync/* "$ROOT"/etc/{passwd,shadow,group,gshadow,subuid,subgid}-
bash "$HERE/shallow-repository.sh" "$IMAGE_HOME"/.local/share/nvim/lazy/*
arch-chroot "$ROOT" chown -R "$IMAGE_USER:$IMAGE_USER" "/home/$IMAGE_USER/.local/share/nvim"
find "$ROOT/tmp" "$ROOT/var/tmp" "$ROOT/run" -mindepth 1 -delete
: > "$ROOT/etc/machine-id"
chmod 444 "$ROOT/etc/machine-id"
[[ -z "$(ls "$ROOT/boot" | grep -v -- '-ucode.img$')" ]] || rm -rf "$ROOT"/boot/{grub,vmlinuz-linux,initramfs-linux*}

echo '==> Preparing the home directory for its future owner'
arch-chroot "$ROOT" id -nG "$IMAGE_USER" | tr ' ' '\n' | grep -vx "$IMAGE_USER" | paste -sd, > "$OUTPUT/user-groups"
[[ "$(stat -c %u:%g "$IMAGE_HOME")" == 1000:1000 ]] || fail 'The home directory does not belong to 1000:1000.'
arch-chroot "$ROOT" userdel "$IMAGE_USER"
rm -f "$ROOT"/etc/{passwd,shadow,group,gshadow,subuid,subgid}-
mv "$IMAGE_HOME" "$ROOT/home/user"
# Text files and links that contain the old home directory, relative to root/.
(
    cd "$ROOT"
    { grep -rIl --null "$IMAGE_USER" home etc root usr/local var/lib 2>/dev/null || true; } | tr '\0' '\n' | sort > "$OUTPUT/user-files"
    find home etc root usr/local var/lib -type l -lname "*$IMAGE_USER*" | sort > "$OUTPUT/user-links"
    # Binary files cannot be edited, and names are never rewritten.
    if grep -rl "$IMAGE_USER" home etc root usr/local var/lib 2>/dev/null | sort | comm -23 - "$OUTPUT/user-files" | grep .; then
        fail 'These binary files contain the temporary user name.'
    fi
    if find . -xdev -name "*$IMAGE_USER*" | grep .; then fail 'These paths contain the temporary user name.'; fi
)
printf '%s\n' "$IMAGE_USER" > "$OUTPUT/user-name"

# squashfs stores whole seconds. Font caches compare folder times exactly, so
# drop the fractions first; otherwise every program rescans all fonts.
find "$ROOT/usr/share/fonts" -type d -printf '%T@ %p\0' \
    | while IFS=' ' read -r -d '' time path; do touch -d "@${time%.*}" "$path"; done
arch-chroot "$ROOT" fc-cache -rs

echo "==> Finished: $(du -shx "$ROOT" | cut -f1), $(ls "$ROOT/var/lib/pacman/local" | wc -l) packages"

#!/bin/bash
# ============================================================================
# configure-target.sh -- everything that differs between computers
# ============================================================================
# Runs once inside the installed system (arch-chroot), after it was unpacked.
# Reads "user password" and "root password" lines for chpasswd from stdin.
#
#   SETUP          directory with the files the ISO build prepared
#   TARGET_USER    name of the new account
#   BOOT_MODE      uefi or bios
#   TARGET_DISK    disk for the BIOS bootloader
#   DRIVERS        any of nvidia, nouveau, amd and intel; may be empty
# ============================================================================
set -Eeuo pipefail
trap 'echo "ERROR: ${BASH_SOURCE[0]##*/} failed at line $LINENO"' ERR
: "${SETUP:?}" "${TARGET_USER:?}" "${BOOT_MODE:?}" "${DRIVERS?}"
TARGET_HOME="/home/$TARGET_USER"

create_user() {
    local image_user file target
    echo "==> Creating the account $TARGET_USER"
    image_user=$(cat "$SETUP/user-name")
    [[ ! -e "$TARGET_HOME" ]] || { echo "ERROR: $TARGET_HOME already exists"; return 1; }
    mv /home/user "$TARGET_HOME"
    useradd -M -U -u 1000 -G "$(cat "$SETUP/user-groups")" -s /usr/bin/zsh "$TARGET_USER"
    chpasswd
    # The desktop was set up for a placeholder name. TARGET_USER is limited to
    # [a-z0-9_-] by the installer, so it is safe inside the expression.
    cd /
    while IFS= read -r file; do
        sed -i "s/$image_user/$TARGET_USER/g" "${file/#home\/user\//home/$TARGET_USER/}"
    done < "$SETUP/user-files"
    while IFS= read -r file; do
        file="${file/#home\/user\//home/$TARGET_USER/}"
        target=$(readlink "$file")
        ln -sfn -- "${target//$image_user/$TARGET_USER}" "$file"
        chown -h --reference="$(dirname "$file")" "$file"
    done < "$SETUP/user-links"
}

configure_hardware() {
    echo '==> Detecting graphics and sensors'
    # The module logs to ~/HyprFlux unless told otherwise.
    runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" TERM=xterm-256color \
        HYPRFLUX_LOGS_DIR=/tmp/hyprflux-logs REPO_DIR="$SETUP/hardware" \
        bash -ec 'cd "$REPO_DIR"; source lib/common.sh; source modules/16-hardware-detect.sh' </dev/null \
        || echo '[WARN] Hardware detection failed; keeping the defaults.'
    # A chroot has no desktop session. Do not keep its guessed 1080p mode or the
    # live system's DRM card numbers, which can change with the driver.
    cat > "$TARGET_HOME/.config/hypr/monitors.lua" <<'MONITORS_EOF'
-- Use the connected display's native mode, not the installer's display.
hl.monitor({ output = "", mode = "preferred", position = "auto", scale = 1 })
MONITORS_EOF
    printf 'monitor=,preferred,auto,1\n' > "$TARGET_HOME/.config/hypr/monitors.conf"
    local gpu_env="$TARGET_HOME/.config/hypr/UserConfigs/env-variables.lua"
    sed -i '/hl\.env("AQ_DRM_DEVICES",/d' "$gpu_env"
    if [[ " $DRIVERS " == *" nouveau "* ]]; then
        # The module detects the vendor, not the driver. Its NVIDIA GBM/VAAPI
        # overrides are invalid with Nouveau.
        sed -i '/>>> GPU_CONFIG_START >>>/,/>>> GPU_CONFIG_END <<</{ />>> GPU_CONFIG/!d; }' "$gpu_env"
    fi
    chown -R "$TARGET_USER:$TARGET_USER" "$TARGET_HOME/.config/hypr"
}

install_drivers() {
    [[ -n "$DRIVERS" ]] || return 0
    local kernel
    local -a packages
    echo "==> Installing the graphics drivers: $DRIVERS"
    # Each driver has a list of its packages; they share some dependencies.
    # shellcheck disable=SC2086
    mapfile -t packages < <(cd "$SETUP/drivers" && sort -u -- $DRIVERS)
    (( ${#packages[@]} > 0 ))
    # The initramfs is built once, after this.
    mkdir -p /etc/pacman.d/hooks
    ln -s /dev/null /etc/pacman.d/hooks/90-mkinitcpio-install.hook
    pacman -U --noconfirm --needed "${packages[@]/#/$SETUP/drivers/}"
    rm -f /etc/pacman.d/hooks/90-mkinitcpio-install.hook
    [[ " $DRIVERS " == *" nvidia "* ]] || return 0
    mkdir -p /etc/mkinitcpio.conf.d /etc/modprobe.d
    echo 'MODULES+=(nvidia nvidia_modeset nvidia_uvm nvidia_drm)' > /etc/mkinitcpio.conf.d/90-hyprflux-nvidia.conf
    echo 'options nvidia_drm modeset=1 fbdev=1' > /etc/modprobe.d/hyprflux-nvidia.conf
    for kernel in /usr/lib/modules/*/pkgbase; do
        kernel=${kernel%/pkgbase}
        modinfo -k "${kernel##*/}" nvidia >/dev/null
    done
}

# A silent failure here gives a system that does not boot.
install_bootloader() {
    echo '==> Installing the GRUB bootloader'
    if [[ "$BOOT_MODE" == bios ]]; then
        grub-install --target=i386-pc "$TARGET_DISK" || grub-install --target=i386-pc "$TARGET_DISK"
        return
    fi
    local -a grub=(grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB)
    # Firmware that refuses the boot entry still finds the fallback loader. It
    # also starts the disk after a firmware reset or in another computer.
    "${grub[@]}" || "${grub[@]}" --no-nvram
    "${grub[@]}" --removable --no-nvram
    [[ -s /boot/EFI/GRUB/grubx64.efi && -s /boot/EFI/BOOT/BOOTX64.EFI ]]
}

hwclock --systohc 2>/dev/null || true  # Some virtual machines have no clock
create_user
configure_hardware
install_drivers
# Independent of each other, and the two slowest steps: run them together.
install_bootloader &
bootloader=$!
bash "$SETUP/configure-initramfs.sh"
wait "$bootloader"
echo '==> Creating the boot menu'
grub-mkconfig -o /boot/grub/grub.cfg
grub-script-check /boot/grub/grub.cfg
echo '==> Finished'

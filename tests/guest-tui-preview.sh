#!/bin/bash
# Show the real installer UI on tty1 of a disposable live VM. The host presses
# keys and takes screenshots. Nothing is partitioned or installed.
set -euo pipefail
[[ $(systemd-detect-virt) == qemu || $(systemd-detect-virt) == kvm ]]
chvt 1
setsid bash -c '
    exec </dev/tty1 >/dev/tty1 2>&1
    export TERM=linux
    if [[ "${HYPRFLUX_TEST_EMBEDDED:-0}" == 1 ]]; then
        source /root/hyprflux-install.sh
    else
        source /run/hyprflux-source/airootfs/root/hyprflux-install.sh
    fi
    INSTALL_LOG_DIR=/run/hyprflux-ui-preview
    # Everything that could write to a disk is out of reach in this script.
    partition_disk() { exit 90; }
    initialize_installer
    INSTALL_HAS_NVIDIA=yes
    lspci() { echo "01:00.0 VGA compatible controller: NVIDIA Corporation AD107 [GeForce RTX 4060]"; }
    echo HYPRFLUX_TUI_PREVIEW_READY > /dev/ttyS0
    run_wizard
    INSTALL_START_SECONDS=$((SECONDS - 107))
    start_progress "Installing HyprFlux" 41 92
    {
        echo "==> Phase 0: Setting up chroot environment..."
        echo "Package (8)  New Version"
        printf "installing %s...\n" aquamarine hyprutils hyprlang hyprcursor hyprgraphics hyprland
    } >> "$PROGRESS_LOG"
    sleep 6
    stop_progress
    tui_screen "HyprFlux is installed" "Installed in 4m 25s. Remove the USB drive, then reboot."
    tui_button "Reboot"
    start_progress "Building boot image" 92 97
    printf "%s\n" "==> Starting build" "==> ERROR: preview of a failed stage" >> "$PROGRESS_LOG"
    stop_progress
    die "The boot image could not be built (exit 1)."
'

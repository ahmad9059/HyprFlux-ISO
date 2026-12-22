#!/bin/bash
# ============================================================================
# hyprflux-install.sh -- HyprFlux Arch Linux Installer
# ============================================================================
# Main entry point for the HyprFlux installation.
#
# Installation Pipeline:
#   1. Questions, one per screen, then a review (run_wizard)
#   2. Disk: automatic (partition_disk) or manual (step_disk_manual)
#   3. Unpack the complete system that was prepared when the ISO was built
#   4. Set up what differs between computers: account, drivers, bootloader
#   5. Boot checks, cleanup and reboot
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ============================================================================
# Source Libraries
# ============================================================================
source "${SCRIPT_DIR}/lib/tui.sh"
source "${SCRIPT_DIR}/lib/common.sh"

# ============================================================================
# Configuration Variables (collected during installation)
# ============================================================================
INSTALL_TIMEZONE=""
INSTALL_USERNAME=""
INSTALL_PASSWORD=""
INSTALL_DISK=""
INSTALL_BOOT_MODE=""
INSTALL_DRIVERS=""
USE_SWAP=false
SWAP_SIZE=0
INSTALL_START_SECONDS=""
INSTALL_LAYOUT=automatic
INSTALL_DISK_GIB=0
INSTALL_DISK_LABEL=""

# Partition variables (set during disk setup)
EFI_PART=""
BIOS_PART=""
SWAP_PART=""
ROOT_PART=""

# ============================================================================
# Initialize TUI
# ============================================================================
initialize_installer() {
[[ $EUID -eq 0 ]] || { printf 'Run the installer as root.\n' >&2; exit 1; }
exec 8>/run/hyprflux-installer.lock
flock -n 8 || { printf 'Installer already running on another console.\n' >&2; exit 1; }

# Boot jobs may still be running. Stop systemd from printing their status over
# the screen (same as systemd.show_status=0).
kill -s RTMIN+21 1 2>/dev/null || true
tui_start
local problem
problem=$(check_platform 2>&1) || die "$problem"

# ============================================================================
# Error Trap
# ============================================================================
trap 'stop_progress 2>/dev/null || true; die "An unexpected error occurred on line $LINENO"' ERR

# Clean stale mounts from a previous (failed) install attempt so a re-run
# of the installer does not fail with "already mounted".
if mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
    log_warn "Stale mount detected at $MOUNT_POINT — unmounting..."
    umount -R "$MOUNT_POINT" 2>/dev/null || die "Could not unmount stale target at $MOUNT_POINT."
fi
if mountpoint -q "${MOUNT_POINT}/boot" 2>/dev/null; then
    umount "${MOUNT_POINT}/boot" 2>/dev/null || die "Could not unmount stale target boot partition."
fi
if findmnt -R "$MOUNT_POINT" &>/dev/null; then
    die "Target still has active mounts after cleanup; refusing to partition disks."
fi

INSTALL_BOOT_MODE=$(detect_boot_mode)
INSTALL_DRIVERS=$(detect_drivers)
_NVIDIA_CARD=no
if [[ "$INSTALL_DRIVERS" == nvidia* ]]; then _NVIDIA_CARD=yes; fi
log_info "Boot mode: ${INSTALL_BOOT_MODE^^}"
log_info "Graphics drivers: ${INSTALL_DRIVERS:-none needed}"
# Only read after the base install. In the background (without the lock), so that
# a slow USB drive does not delay the first question.
{
    python3 "${SCRIPT_DIR}/lib/hardware-report.py" 2>/dev/null > /var/log/hyprflux-hardware.json \
        || log_warn "Hardware inventory unavailable; continuing with normal driver detection."
} 8>&- &
}

# ============================================================================
# Questions
# ============================================================================
# Each step returns 0 to go on, TUI_BACK for the previous step, TUI_CANCEL to
# quit, or STEP_SKIP when it has nothing to ask. No step writes to a disk.
# ============================================================================
readonly STEP_SKIP=3

step_welcome() {
    local status=0
    tui_screen "Install HyprFlux" "Arch Linux with the Hyprland desktop."
    TUI_ESC_LABEL=quit tui_confirm "Start" "Quit" || status=$?
    (( status == 0 )) || return "$TUI_CANCEL"
}

# Look up the location while the welcome screen is open. With an answer the
# timezone is not asked, only listed in the review; without one it is asked.
# KDE runs this service for installers; it is also the default in Calamares.
TIMEZONE_GUESS=/run/hyprflux-timezone
_LOOKUP_PID=""
guess_timezone() {
    local reply="" _try
    for _try in {1..10}; do
        # The network may still be connecting. Any reply ends the attempts.
        if reply=$(curl -s --max-time 5 https://geoip.kde.org/v1/calamares 2>/dev/null); then break; fi
        sleep 2
    done
    # {"time_zone":"Europe/Rome"}, where the slash may be escaped.
    if [[ "${reply//\\/}" =~ \"time_zone\":\ *\"([A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*)\" \
        && -f "/usr/share/zoneinfo/${BASH_REMATCH[1]}" ]]; then
        printf '%s' "${BASH_REMATCH[1]}" > "$TIMEZONE_GUESS"
    fi
}

# Give a running lookup and the network clock up to 5 seconds, so that a quick
# Enter on the welcome screen does not bring up questions that answer themselves.
# Returns at once without a network connection.
wait_for_lookup() {
    local _try
    for _try in {1..25}; do
        [[ -n "$(ip route show default; ip -6 route show default)" ]] || return 0
        if [[ -s "$TIMEZONE_GUESS" ]]; then
            if clock_is_synchronized; then return 0; fi
        elif ! kill -0 "$_LOOKUP_PID" 2>/dev/null; then
            return 0
        fi
        sleep .2
    done
}

step_timezone() {
    local selection
    tui_screen "Timezone"
    selection=$(timedatectl list-timezones | tui_search "${INSTALL_TIMEZONE:-UTC}") || return $?
    [[ -f "/usr/share/zoneinfo/$selection" ]] || selection=UTC
    INSTALL_TIMEZONE="$selection"
}

clock_is_synchronized() {
    [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]]
}

# A wrong clock breaks HTTPS and package signatures, so without network time
# the user confirms it before anything is written.
confirm_install_clock() {
    clock_is_synchronized && return "$STEP_SKIP"
    local status value zone="${INSTALL_TIMEZONE:-UTC}"
    while true; do
        tui_screen "Is this time correct?" "$(TZ="$zone" date '+%A %d %B %Y, %H:%M')"
        status=0
        tui_confirm "Yes" "No, change it" || status=$?
        (( status == 1 )) || return "$status"
        tui_screen "Date and time" "Format: YYYY-MM-DD HH:MM"
        value=$(tui_input "" "$(TZ="$zone" date '+%Y-%m-%d %H:%M')") || { status=$?; (( status == TUI_CANCEL )) && return "$status"; continue; }
        if [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}$ ]] \
            && TZ="$zone" date -s "$value" &>/dev/null; then
            hwclock --systohc 2>/dev/null || true
        else
            tui_error "Not a valid date and time."
        fi
    done
}

step_username() {
    local value="$INSTALL_USERNAME"
    while true; do
        tui_screen "Username"
        value=$(tui_input "" "$value") || return $?
        if validate_username "$value"; then INSTALL_USERNAME="$value"; return 0; fi
        if [[ "$value" =~ ^[a-z][a-z0-9_-]{0,31}$ ]]; then
            tui_error "This name is reserved."
        else
            tui_error "Use lowercase letters, numbers, _ and -. Start with a letter."
        fi
    done
}

step_password() {
    local first second status
    while true; do
        tui_screen "Password" "For ${INSTALL_USERNAME} and root."
        first=$(tui_password) || return $?
        if ! validate_password "$first"; then
            tui_error "The password cannot be empty or contain a colon."
            continue
        fi
        tui_screen "Repeat password"
        status=0
        second=$(tui_password) || status=$?
        (( status != TUI_CANCEL )) || return "$status"
        (( status == 0 )) || continue
        if [[ "$first" == "$second" ]]; then INSTALL_PASSWORD="$first"; return 0; fi
        tui_error "The passwords do not match."
    done
}

# Never asked: the right driver is found by itself. The review offers the choice
# for the rare NVIDIA card that works better with Nouveau.
step_graphics() {
    local choice nvidia="NVIDIA    recommended" nouveau="Nouveau   if NVIDIA fails" selected=""
    if [[ "$INSTALL_DRIVERS" == nouveau* ]]; then selected="$nouveau"; fi
    tui_screen "Graphics driver"
    choice=$(tui_menu "$selected" "$nvidia" "$nouveau") || return $?
    if [[ "$choice" == "$nvidia" ]]; then
        INSTALL_DRIVERS="${INSTALL_DRIVERS/#nouveau/nvidia}"
    else
        INSTALL_DRIVERS="${INSTALL_DRIVERS/#nvidia/nouveau}"
    fi
}
_NVIDIA_CARD=no

# Root filesystem with some room to work, plus the 1 GiB EFI partition.
readonly MINIMUM_ROOT_GIB=24
required_disk_gib() { echo $((MINIMUM_ROOT_GIB + 1)); }

readonly MANUAL_LABEL="Partition manually"

step_disk() {
    local rows dev size model selected selection bytes gib required tried="$INSTALL_DISK"
    required=$(required_disk_gib)
    while true; do
        rows=() selected=""
        # Never offer the device the live ISO is running from.
        while read -r dev size model; do
            [[ -n "$dev" ]] && disk_is_installable "$dev" || continue
            rows+=("$(printf '%-14s %8s   %s' "$dev" "$size" "${model:-Disk}")")
            if [[ "$dev" == "$tried" ]]; then selected="${rows[-1]}"; fi
        done < <(lsblk -d -p -n -o NAME,SIZE,MODEL 2>/dev/null \
            | grep -Ev '^/dev/(loop|sr|fd|ram|zram|[^ ]*(boot|rpmb)[0-9]*)')
        if [[ "$INSTALL_LAYOUT" == manual && -z "$tried" ]]; then selected="$MANUAL_LABEL"; fi

        if (( ${#rows[@]} > 0 )); then
            tui_screen "Where should HyprFlux be installed?"
            rows+=("")
        else
            tui_screen "No free disk found" "Disks that are in use are not listed."
        fi
        selection=$(tui_menu "$selected" "${rows[@]}" "$MANUAL_LABEL") || return $?

        if [[ "$selection" == "$MANUAL_LABEL" ]]; then
            INSTALL_LAYOUT=manual INSTALL_DISK="" USE_SWAP=false SWAP_SIZE=0
            return 0
        fi
        dev=${selection%% *} tried=${selection%% *}
        if ! disk_is_installable "$dev"; then
            tui_error "${dev} is in use or read-only."
            continue
        fi
        if ! bytes=$(blockdev --getsize64 "$dev" 2>/dev/null); then
            tui_error "Could not read the size of ${dev}."
            continue
        fi
        gib=$((bytes / 1024 / 1024 / 1024))
        if (( gib < required )); then
            tui_error "${dev} has ${gib} GiB. HyprFlux needs at least ${required} GiB."
            continue
        fi
        INSTALL_LAYOUT=automatic INSTALL_DISK="$dev"
        INSTALL_DISK_GIB=$gib INSTALL_DISK_LABEL="$(tr -s ' ' <<< "${selection#"$dev"}")"
        INSTALL_DISK_LABEL="${INSTALL_DISK_LABEL# }"
        # A smaller disk may no longer fit the swap chosen earlier.
        if (( SWAP_SIZE > gib - required )); then USE_SWAP=false SWAP_SIZE=0; fi
        return 0
    done
}

step_swap() {
    [[ "$INSTALL_LAYOUT" == automatic ]] || return "$STEP_SKIP"
    local maximum=$(( INSTALL_DISK_GIB - $(required_disk_gib) )) size selection selected status
    if (( maximum <= 0 )); then
        USE_SWAP=false SWAP_SIZE=0
        return "$STEP_SKIP"
    fi
    while true; do
        local -a rows=("No swap")
        for size in 2 4 8 16 32; do
            if (( size <= maximum )); then rows+=("${size} GB"); fi
        done
        rows+=("Other size")
        if [[ "$USE_SWAP" == true ]]; then selected="${SWAP_SIZE} GB"
        elif [[ "$_SWAP_ANSWERED" == yes ]]; then selected="No swap"
        else selected="4 GB"; fi
        tui_screen "Swap" "Recommended below 16 GB of memory."
        selection=$(tui_menu "$selected" "${rows[@]}") || return $?
        case "$selection" in
            "No swap") USE_SWAP=false SWAP_SIZE=0 _SWAP_ANSWERED=yes; return 0 ;;
            "Other size")
                tui_screen "Swap size in GB" "Up to ${maximum}."
                selection=$(tui_input) || { status=$?; (( status == TUI_CANCEL )) && return "$status"; continue; } ;;
        esac
        size=${selection% GB}
        if ! [[ "$size" =~ ^[1-9][0-9]{0,3}$ ]] || (( size > maximum )); then
            tui_error "Enter a number from 1 to ${maximum}."
            continue
        fi
        USE_SWAP=true SWAP_SIZE="$size" _SWAP_ANSWERED=yes
        return 0
    done
}
_SWAP_ANSWERED=no

# Last stop before the disk is touched: every answer can be opened and changed.
step_review() {
    local choice disk swap step status selected="Install" step_label="$TUI_STEP"
    while true; do
        if [[ "$INSTALL_LAYOUT" == manual ]]; then
            disk="Manual" swap=""
        else
            disk="${INSTALL_DISK}   ${INSTALL_DISK_LABEL}" swap="None"
            if [[ "$USE_SWAP" == true ]]; then swap="${SWAP_SIZE} GB"; fi
        fi
        local -a rows=(
            "Timezone   ${INSTALL_TIMEZONE}"
            "Username   ${INSTALL_USERNAME}"
            "Password   ••••••••"
        )
        if [[ "$_NVIDIA_CARD" == yes ]]; then
            if [[ "$INSTALL_DRIVERS" == nvidia* ]]; then rows+=("Graphics   NVIDIA"); else rows+=("Graphics   Nouveau"); fi
        fi
        rows+=("Disk       ${disk}")
        if [[ -n "$swap" ]]; then rows+=("Swap       ${swap}"); fi

        tui_screen "Ready to install"
        choice=$(tui_menu "$selected" "${rows[@]}" "" "Install") || return $?
        case "$choice" in
            Timezone*) step=step_timezone ;;
            Username*) step=step_username ;;
            Password*) step=step_password ;;
            Graphics*) step=step_graphics ;;
            Disk*) step=step_disk ;;
            Swap*) step=step_swap ;;
            Install)
                [[ "$INSTALL_LAYOUT" == automatic ]] || return 0
                step=confirm_erase ;;
        esac
        status=0
        TUI_STEP=""
        "$step" || status=$?
        TUI_STEP="$step_label"
        (( status != TUI_CANCEL )) || return "$status"
        if [[ "$step" == confirm_erase ]] && (( status == 0 )); then return 0; fi
    done
}

confirm_erase() {
    tui_screen "Erase ${INSTALL_DISK}?" "${INSTALL_DISK_LABEL}" "Everything on this disk will be lost."
    tui_confirm "Yes, erase" "No, go back" no
}

# Fills the caller's list of steps with the questions this computer needs.
plan_steps() {
    if [[ -z "$INSTALL_TIMEZONE" ]]; then
        if [[ -n "$_LOOKUP_PID" ]]; then tui_busy "One moment" wait_for_lookup; fi
        INSTALL_TIMEZONE=$(cat "$TIMEZONE_GUESS" 2>/dev/null || true)
        if [[ -n "$INSTALL_TIMEZONE" ]]; then _TIMEZONE_FOUND=yes; fi
    fi
    steps=(step_welcome)
    if [[ "$_TIMEZONE_FOUND" == no ]]; then steps+=(step_timezone); fi
    if ! clock_is_synchronized; then steps+=(confirm_install_clock); fi
    steps+=(step_username step_password)
    steps+=(step_disk step_swap step_review)
}
_TIMEZONE_FOUND=no

run_wizard() {
    local -a steps=(step_welcome)
    local position=0 direction=1 status
    while (( position < ${#steps[@]} )); do
        TUI_STEP=""
        if (( position > 0 )); then TUI_STEP="${position}/$((${#steps[@]} - 1))"; fi
        status=0
        "${steps[$position]}" || status=$?
        case "$status" in
            0) direction=1; if (( position == 0 )); then plan_steps; fi ;;
            "$TUI_BACK") direction=-1 ;;
            "$STEP_SKIP") ;;
            *) cancel_installation ;;
        esac
        position=$((position + direction))
        (( position >= 0 )) || position=0
    done
    TUI_STEP=""
}

# ============================================================================
# Disk Setup
# ============================================================================
partition_disk() {
    # The answers may be minutes old. Check the disk again right before erasing.
    local disk_bytes swap_gib=0
    disk_is_installable "$INSTALL_DISK" \
        || die "${INSTALL_DISK} is mounted, read-only, or contains live media."
    disk_bytes=$(blockdev --getsize64 "$INSTALL_DISK" 2>/dev/null) \
        || die "Could not read the size of ${INSTALL_DISK}."
    if [[ "$USE_SWAP" == true ]]; then swap_gib=$((10#$SWAP_SIZE)); fi
    (( disk_bytes >= (MINIMUM_ROOT_GIB + swap_gib + 1) * 1024 * 1024 * 1024 )) \
        || die "${INSTALL_DISK} is too small for this installation."

    local part_prefix
    part_prefix=$(get_part_prefix "$INSTALL_DISK")

    start_progress "Preparing disk" 0 1

    set +e
    (
        set -e
        printf '==> Wiping disk %s\n' "$INSTALL_DISK"
        sgdisk -Z "$INSTALL_DISK" 2>&1
        wipefs -a "$INSTALL_DISK" 2>&1

        # One call: every sgdisk run waits a second for the kernel.
        local next_part=2
        local -a layout=(-o)
        if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
            layout+=(-n 1:0:+1024M -t 1:ef00 -c "1:EFI")
        else
            layout+=(-n 1:0:+1M -t 1:ef02 -c "1:BIOS Boot")
        fi
        if [[ "$USE_SWAP" == true ]]; then
            layout+=(-n "2:0:+${SWAP_SIZE}G" -t 2:8200 -c "2:Swap")
            next_part=3
        fi
        layout+=(-n "${next_part}:0:0" -t "${next_part}:8300" -c "${next_part}:Root")
        printf '==> Creating partitions (%s)\n' "$INSTALL_BOOT_MODE"
        sgdisk "${layout[@]}" "$INSTALL_DISK"

        printf '==> Notifying kernel of partition changes\n'
        partprobe "$INSTALL_DISK" 2>&1 || true
        udevadm settle 2>/dev/null || true
    ) >> "$PROGRESS_LOG" 2>&1
    local part_status=$?
    set -e

    stop_progress

    if [[ $part_status -ne 0 ]]; then
        die "Disk partitioning failed on ${INSTALL_DISK}."
    fi

    # Set partition variables after partitioning
    if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
        EFI_PART="${part_prefix}1"
        if [[ "$USE_SWAP" == true ]]; then
            SWAP_PART="${part_prefix}2"
            ROOT_PART="${part_prefix}3"
        else
            ROOT_PART="${part_prefix}2"
        fi
    else
        BIOS_PART="${part_prefix}1"
        if [[ "$USE_SWAP" == true ]]; then
            SWAP_PART="${part_prefix}2"
            ROOT_PART="${part_prefix}3"
        else
            ROOT_PART="${part_prefix}2"
        fi
    fi

    # Wait for the kernel to expose the new partition nodes (partprobe is
    # async on USB/SATA; mkfs on a missing node would die confusingly).
    local _pdev
    for _pdev in "${EFI_PART}" "${SWAP_PART}" "${ROOT_PART}"; do
        [[ -z "$_pdev" ]] && continue
        local _w=0
        while [[ ! -b "$_pdev" ]]; do
            _w=$((_w + 1))
            (( _w > 150 )) && break
            sleep .2
        done
        if [[ ! -b "$_pdev" ]]; then
            die "Partition ${_pdev} never appeared after partitioning."
        fi
    done
    unset _pdev _w

    # Format partitions with progress
    start_progress "Preparing disk" 1 2

    set +e
    (
        set -e
        if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
            printf '==> Formatting EFI partition: %s\n' "$EFI_PART"
            mkfs.vfat -F 32 "$EFI_PART" 2>&1
        fi

        if [[ "$USE_SWAP" == true ]]; then
            printf '==> Setting up swap: %s\n' "$SWAP_PART"
            mkswap "$SWAP_PART" 2>&1
        fi

        printf '==> Formatting root partition: %s\n' "$ROOT_PART"
        mkfs.ext4 -F "$ROOT_PART" 2>&1
    ) >> "$PROGRESS_LOG" 2>&1
    local fmt_status=$?
    set -e

    stop_progress

    if [[ $fmt_status -ne 0 ]]; then
        die "Partition formatting failed."
    fi

    # Mount partitions with progress
    start_progress "Preparing disk" 2 3

    set +e
    (
        set -e
        printf '==> Mounting root at %s\n' "$MOUNT_POINT"
        mkdir -p "$MOUNT_POINT"
        mount -t ext4 "$ROOT_PART" "$MOUNT_POINT"

        if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
            printf '==> Mounting EFI at %s/boot\n' "$MOUNT_POINT"
            mkdir -p "${MOUNT_POINT}/boot"
            mount -t vfat "$EFI_PART" "${MOUNT_POINT}/boot"
        fi

        if [[ "$USE_SWAP" == true ]]; then
            printf '==> Activating swap: %s\n' "$SWAP_PART"
            swapon "$SWAP_PART"
        fi

        printf '==> All partitions mounted successfully\n'
    ) >> "$PROGRESS_LOG" 2>&1
    local mnt_status=$?
    set -e

    stop_progress

    if [[ $mnt_status -ne 0 ]]; then
        die "Failed to mount partitions."
    fi
    log_ok "Disk setup complete. Partitions mounted at $MOUNT_POINT"
}

step_disk_manual() {
    local -a guide=(
        "Create and mount these, then type exit:"
        ""
        "  root   ext4, $(required_disk_gib) GiB or more    ${MOUNT_POINT}"
    )
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        guide+=("  EFI    FAT32, 512 MiB or more  ${MOUNT_POINT}/boot")
    else
        guide+=("  BIOS boot   1 MiB, type ef02, GPT disks only")
    fi
    guide+=("  swap   optional                swapon")
    tui_screen "Partition manually" "${guide[@]}"
    tui_button "Open shell" || cancel_installation
    mkdir -p "$MOUNT_POINT"
    # Keep the guide on screen above the prompt.
    tui_draw
    printf '%s' "${ANSI_SHOW_CURSOR}"
    bash || true
    printf '%s' "${ANSI_HIDE_CURSOR}"

    if ! mountpoint -q "$MOUNT_POINT"; then
        die "$MOUNT_POINT is not mounted! Cannot continue."
    fi

    if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
        if ! mountpoint -q "${MOUNT_POINT}/boot"; then
            die "${MOUNT_POINT}/boot is not mounted! EFI partition required for UEFI."
        fi
    fi

    local available_bytes
    available_bytes=$(df -B1 --output=avail "$MOUNT_POINT" | tail -1)
    (( available_bytes >= (MINIMUM_ROOT_GIB - 2) * 1024 * 1024 * 1024 )) \
        || die "The root partition needs at least $((MINIMUM_ROOT_GIB - 2)) GiB of free space."

    ROOT_PART=$(findmnt -n -o SOURCE --mountpoint "$MOUNT_POINT")
    [[ "$(findmnt -nro FSTYPE --mountpoint "$MOUNT_POINT")" == ext4 ]] \
        || die "Manual installation currently supports ext4 root only; encryption/RAID require extra boot configuration."
    [[ "$(lsblk -dnro TYPE "$ROOT_PART")" == part ]] \
        || die "Root must be a plain disk partition; encrypted, LVM and RAID roots are not supported."
    INSTALL_DISK=$(parent_disk "$ROOT_PART") || die "Unsupported root storage stack; use a plain partition on one physical disk."
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        EFI_PART=$(findmnt -nro SOURCE --mountpoint "${MOUNT_POINT}/boot")
        [[ "$(lsblk -dnro TYPE "$EFI_PART")" == part ]] \
            || die "The EFI filesystem must be on a plain disk partition."
        parent_disk "$EFI_PART" >/dev/null || die "Unsupported EFI storage stack."
        [[ "$(findmnt -nro FSTYPE --mountpoint "${MOUNT_POINT}/boot")" == vfat ]] \
            || die "The EFI partition must use FAT32 (vfat)."
    elif [[ "$(lsblk -dnro PTTYPE "$INSTALL_DISK")" == gpt ]]; then
        lsblk -nr -o PARTTYPE "$INSTALL_DISK" | grep -qi '21686148-6449-6e6f-744e-656564454649' \
            || die "GPT BIOS installation requires a BIOS boot partition (ef02)."
    fi

    log_ok "Partitions verified."
}

# ============================================================================
# Unpack the system
# ============================================================================
# SETUP_DIR is part of the compressed live system. image/pack-root.py describes
# what it contains.
# ============================================================================
SETUP_DIR=/opt/hyprflux
IMAGE_CHECK=/run/hyprflux-image-check
_IMAGE_CHECK_PID=""

# Also correct when the image was copied to RAM or came over the network.
live_image() {
    losetup --noheadings --output BACK-FILE "$(findmnt -nro SOURCE --mountpoint /run/archiso/airootfs)"
}

# Compare the image with its checksum. Reading it also fills the disk cache, so
# this starts while the questions are answered: a USB drive is then no longer
# the limit once the installation begins.
start_image_check() {
    [[ -z "$_IMAGE_CHECK_PID" ]] || return 0
    local image
    image=$(live_image)
    rm -f "$IMAGE_CHECK"
    if [[ ! -r "${image%.sfs}.sha512" ]]; then
        # Not kept by "Copy to RAM".
        echo unchecked > "$IMAGE_CHECK"
        return 0
    fi
    {
        cd "${image%/*}"
        if nice ionice -c 3 sha512sum --status --check airootfs.sha512; then echo good; else echo damaged; fi > "$IMAGE_CHECK"
    } 8>&- &
    _IMAGE_CHECK_PID=$!
}

# With little memory the early part of the image would be dropped from the cache
# again before it is needed, and a slow USB drive read twice.
image_fits_in_memory() {
    local size available
    size=$(stat -c %s "$(live_image)")
    available=$(awk '$1 == "MemAvailable:" { print $2 * 1024 }' /proc/meminfo)
    (( available > size + 1024 * 1024 * 1024 ))
}

unpack_system() {
    local image
    image=$(live_image)
    start_progress "Installing HyprFlux" 3 65
    start_image_check
    # The installation is waiting now: give the check its normal priority back.
    if [[ -n "$_IMAGE_CHECK_PID" ]]; then
        pgrep -P "$_IMAGE_CHECK_PID" | xargs -r ionice -c 2 -p 2>/dev/null || true
        pgrep -P "$_IMAGE_CHECK_PID" | xargs -r renice -n 0 -p &>/dev/null || true
    fi
    if ! bash "${SCRIPT_DIR}/lib/unpack-system.sh" "$SETUP_DIR" "$image" "$MOUNT_POINT" >> "$PROGRESS_LOG" 2>&1; then
        die "HyprFlux could not be copied to the disk." \
            "The USB drive or the disk may be damaged. Check the ISO and write the drive again."
    fi
    stop_progress
}

# ============================================================================
# Configure the system
# ============================================================================
configure_system() {
    local setup="${MOUNT_POINT}/root/hyprflux-setup" status=0
    start_progress "Setting up this computer" 65 94
    {
        printf '==> Writing fstab, timezone and machine ID\n'
        genfstab -U "$MOUNT_POINT" > "${MOUNT_POINT}/etc/fstab" &&
        ln -sf "/usr/share/zoneinfo/${INSTALL_TIMEZONE}" "${MOUNT_POINT}/etc/localtime" &&
        systemd-machine-id-setup --root="$MOUNT_POINT" &&
        # Every installation has its own package signing key. The live system
        # created one at boot.
        printf '==> Copying the package keyring\n' &&
        systemctl start pacman-init.service &&
        rm -rf "${MOUNT_POINT}/etc/pacman.d/gnupg" &&
        cp -a --no-preserve=xattr /etc/pacman.d/gnupg "${MOUNT_POINT}/etc/pacman.d/" &&
        find "${MOUNT_POINT}/etc/pacman.d/gnupg" -name 'S.*' -delete &&

        mkdir -p "$setup/drivers" &&
        cp -r "$SETUP_DIR"/{hardware,user-*} "${SCRIPT_DIR}"/lib/configure-{target,initramfs}.sh "$setup/" &&
        # The account's own setup runs from here.
        chmod 711 "${MOUNT_POINT}/root" "$setup" &&
        mount --bind "$SETUP_DIR/drivers" "$setup/drivers" &&
        printf 'root:%s\n%s:%s\n' "$INSTALL_PASSWORD" "$INSTALL_USERNAME" "$INSTALL_PASSWORD" \
            | arch-chroot "$MOUNT_POINT" env SETUP=/root/hyprflux-setup TARGET_USER="$INSTALL_USERNAME" \
                BOOT_MODE="$INSTALL_BOOT_MODE" TARGET_DISK="$INSTALL_DISK" \
                DRIVERS="$INSTALL_DRIVERS" bash /root/hyprflux-setup/configure-target.sh
    } >> "$PROGRESS_LOG" 2>&1 || status=$?
    umount "$setup/drivers" 2>/dev/null || true
    (( status == 0 )) || die "The system could not be set up (exit ${status})."
    rm -rf "$setup"
    chmod 750 "${MOUNT_POINT}/root"
    stop_progress
}

# ============================================================================
# Check the installation
# ============================================================================
# The causes of a system that does not start: a damaged image, a root device the
# kernel cannot find, or an incomplete initramfs. Never offer to reboot then.
# ============================================================================
verify_installation() {
    local extracted driver systemctl root_uuid grub_root esp_uuid
    start_progress "Checking the installation" 94 98

    extracted=$(mktemp -d /tmp/hyprflux-initrd.XXXXXX)
    (cd "$extracted" && lsinitcpio -x "${MOUNT_POINT}/boot/initramfs-linux.img") >> "$PROGRESS_LOG" 2>&1 \
        || die "The boot image cannot be read."
    # The kernel has some of these built in; they are not in the boot image then.
    for driver in virtio_blk nvme ahci; do
        [[ -n "$(find "$extracted" -name "$driver.ko*" -print -quit)" ]] \
            || grep -q "/$driver\.ko" "${MOUNT_POINT}"/usr/lib/modules/*/modules.builtin \
            || die "The boot image has no $driver disk driver."
    done
    # initrd-cleanup.service needs the real program.
    systemctl=$(find "$extracted" -path '*/usr/bin/systemctl' -print -quit)
    [[ -n "$systemctl" ]] && cmp -s "$systemctl" "${MOUNT_POINT}/usr/bin/systemctl" \
        || die "The boot image has a damaged systemctl."
    rm -rf "$extracted"

    root_uuid=$(blkid -s UUID -o value "$ROOT_PART" 2>/dev/null) || true
    [[ -n "$root_uuid" ]] || die "Root filesystem UUID is missing."
    awk -v source="UUID=$root_uuid" '$1 == source && $2 == "/" {found=1} END {exit !found}' \
        "${MOUNT_POINT}/etc/fstab" || die "fstab does not reference the installed root UUID."
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        esp_uuid=$(blkid -s UUID -o value "$EFI_PART")
        awk -v source="UUID=$esp_uuid" '$1 == source && $2 == "/boot" {found=1} END {exit !found}' \
            "${MOUNT_POINT}/etc/fstab" || die "fstab does not reference the EFI partition UUID."
    fi
    grub_root=$(grep -m1 -oE 'root=UUID=[a-fA-F0-9-]+' "${MOUNT_POINT}/boot/grub/grub.cfg" | cut -d= -f3) || true
    [[ "$grub_root" == "$root_uuid" ]] || die "The boot menu does not reference the installed root UUID."

    if [[ -n "$_IMAGE_CHECK_PID" ]]; then wait "$_IMAGE_CHECK_PID" || true; fi
    case "$(cat "$IMAGE_CHECK" 2>/dev/null)" in
        good) log_ok "The installation image matches its checksum." ;;
        unchecked) log_warn "No checksum available for the installation image." ;;
        *) die "The installation image is damaged." \
            "Check the SHA256 of the ISO and write the USB drive again." ;;
    esac
    log_ok "The installed system can be started."
    stop_progress
}

# ============================================================================
# Cleanup and reboot
# ============================================================================
step_cleanup_reboot() {
    start_progress "Finishing" 99 100
    mkdir -p "${MOUNT_POINT}/var/log/hyprflux-installer/live"
    cp -a "${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}/." \
        "${MOUNT_POINT}/var/log/hyprflux-installer/live/"
    chmod 700 "${MOUNT_POINT}/var/log/hyprflux-installer/live"
    if [[ -s /var/log/hyprflux-hardware.json ]]; then
        mkdir -p "${MOUNT_POINT}/var/log/hyprflux"
        cp /var/log/hyprflux-hardware.json "${MOUNT_POINT}/var/log/hyprflux/live-hardware.json"
    fi
    # Until here nothing is guaranteed to be on the disk, so it counts as
    # installation time.
    sync

    local total_elapsed=$(( SECONDS - ${INSTALL_START_SECONDS:-$SECONDS} ))
    (( total_elapsed < 0 )) && total_elapsed=0
    local elapsed_text
    elapsed_text=$(format_duration "$total_elapsed")
    printf '%s\n' "$elapsed_text" > "${MOUNT_POINT}/var/log/hyprflux-installer/install-time.txt" 2>/dev/null || true

    stop_progress
    tui_screen "HyprFlux is installed" "Installed in ${elapsed_text}. Remove the USB drive, then reboot."
    # Only a fresh Enter reboots: the button drops keys typed before it appeared.
    stty sane < /dev/tty 2>/dev/null || true
    tui_button "Reboot" || die "Could not read the reboot confirmation from /dev/tty."

    sync
    if findmnt -R "$MOUNT_POINT" &>/dev/null; then
        tui_busy "Rebooting" umount -R "$MOUNT_POINT" \
            || die "Could not unmount the installed system; refusing a forced reboot."
    fi
    if findmnt -R "$MOUNT_POINT" &>/dev/null; then
        die "Installed-system mounts remain active; refusing a forced reboot."
    fi
    swapoff -a 2>/dev/null || die "Could not disable swap; refusing a forced reboot."
    if [[ -n "$(swapon --show=NAME --noheadings 2>/dev/null)" ]]; then
        die "Swap remains active; refusing a forced reboot."
    fi
    sync

    # The live ISO's generated shutdown ramfs can fail in initrd-cleanup and
    # loop in emergency mode after installation. Mount and swap cleanup above
    # is mandatory, so it is now safe to bypass userspace shutdown.
    systemctl reboot --force --force || reboot -f
}

# ============================================================================
# Main Installation Flow
# ============================================================================
main() {
    initialize_installer
    systemctl --no-block start NetworkManager 2>/dev/null || true
    if image_fits_in_memory; then start_image_check; fi
    guess_timezone 8>&- &  # Without the installer lock
    _LOOKUP_PID=$!
    run_wizard             # Every question; nothing is written to a disk yet
    if [[ "$INSTALL_LAYOUT" == manual ]]; then
        step_disk_manual
        INSTALL_START_SECONDS=$SECONDS
    else
        INSTALL_START_SECONDS=$SECONDS
        partition_disk
    fi
    unpack_system
    configure_system
    verify_installation
    step_cleanup_reboot
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

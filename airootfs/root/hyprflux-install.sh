#!/bin/bash
# ============================================================================
# hyprflux-install.sh -- HyprFlux Arch Linux Installer
# ============================================================================
# Main entry point for the HyprFlux installation.
#
# Installation Pipeline:
#   1. Questions, one per screen, then a review (run_wizard)
#   2. Disk: automatic (partition_disk) or manual (step_disk_manual)
#   3. Base system: pacstrap, then locale, users and bootloader
#   4. HyprFlux desktop inside the chroot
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
INSTALL_LOCALE="en_US.UTF-8"
INSTALL_KEYMAP="us"
INSTALL_XKB_LAYOUT="us"
INSTALL_XKB_VARIANT=""
INSTALL_HOSTNAME="hyprflux"
INSTALL_USERNAME=""
INSTALL_PASSWORD=""
INSTALL_DISK=""
INSTALL_BOOT_MODE=""
INSTALL_HAS_NVIDIA="no"
INSTALL_NVIDIA_DRIVER="nouveau"
INSTALL_PROFILE="full"
HYPRFLUX_REF="eb86b2f8829445b6f3fb1fa5124da1db57c12d56"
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
INSTALL_HAS_NVIDIA=$(detect_nvidia)
log_info "Boot mode: ${INSTALL_BOOT_MODE^^}"
log_info "NVIDIA GPU: ${INSTALL_HAS_NVIDIA}"
# Only read after the base install. In the background (without the lock), so that
# a slow USB drive does not delay the first question.
{
    python3 "${SCRIPT_DIR}/lib/hardware-report.py" 2>/dev/null > /var/log/hyprflux-hardware.json \
        || log_warn "Hardware inventory unavailable; continuing with normal driver detection."
} 8>&- &
}

# ============================================================================
# Network Check
# ============================================================================
# The bundled offline package cache avoids needing the internet during
# installation; online mode remains as a fallback when no cache is present.
# ============================================================================
check_network() {
    if offline_package_cache_available; then
        log_ok "Offline ISO package cache detected — no internet connection required."
        systemctl --no-block start NetworkManager 2>/dev/null || true
        return 0
    fi
    systemctl start NetworkManager
    timedatectl set-ntp true || true
    while true; do
        if tui_busy "Checking the network" check_internet; then
            log_ok "Internet connection OK."
            return 0
        fi
        local action
        tui_screen "No internet connection"
        action=$(TUI_ESC_LABEL=quit; tui_menu "" "Set up network" "Try again" "Open shell" "Quit") \
            || cancel_installation
        case "$action" in
            "Set up"*) nmtui || true ;;
            "Open"*) clear; bash || true ;;
            "Quit") cancel_installation ;;
        esac
    done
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

step_graphics() {
    [[ "$INSTALL_HAS_NVIDIA" == yes ]] || return "$STEP_SKIP"
    local choice open="NVIDIA    GTX 16, RTX and newer" nouveau="Nouveau   older cards" gpu selected=""
    gpu=$(lspci 2>/dev/null | grep -Ei 'VGA|3D|Display' | grep -i nvidia | head -n 1 | sed 's/^[^:]*:[^:]*: //' || true)
    if [[ "$_GRAPHICS_CHOSEN" == nouveau ]]; then selected="$nouveau"; fi
    tui_screen "Graphics driver" "$gpu"
    choice=$(tui_menu "$selected" \
        "$open" "$nouveau") || return $?
    if [[ "$choice" == "$open" ]]; then INSTALL_NVIDIA_DRIVER=open; else INSTALL_NVIDIA_DRIVER=nouveau; fi
    _GRAPHICS_CHOSEN="$INSTALL_NVIDIA_DRIVER"
}
_GRAPHICS_CHOSEN=""

# Root footprint of the selected profile plus the 1 GiB EFI partition.
required_disk_gib() {
    if [[ "$INSTALL_PROFILE" == full ]]; then echo 33; else echo 26; fi
}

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
        if [[ "$INSTALL_HAS_NVIDIA" == yes ]]; then
            if [[ "$INSTALL_NVIDIA_DRIVER" == open ]]; then rows+=("Graphics   NVIDIA"); else rows+=("Graphics   Nouveau"); fi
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
    if [[ "$INSTALL_HAS_NVIDIA" == yes ]]; then steps+=(step_graphics); fi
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
    local minimum_root_gib=$(( $(required_disk_gib) - 1 )) disk_bytes swap_gib=0
    disk_is_installable "$INSTALL_DISK" \
        || die "${INSTALL_DISK} is mounted, read-only, or contains live media."
    disk_bytes=$(blockdev --getsize64 "$INSTALL_DISK" 2>/dev/null) \
        || die "Could not read the size of ${INSTALL_DISK}."
    if [[ "$USE_SWAP" == true ]]; then swap_gib=$((10#$SWAP_SIZE)); fi
    (( disk_bytes >= (minimum_root_gib + swap_gib + 1) * 1024 * 1024 * 1024 )) \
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

        if [[ "$INSTALL_BOOT_MODE" == "uefi" ]]; then
            printf '==> Creating GPT partition table (UEFI)\n'
            sgdisk -o "$INSTALL_DISK"
            printf '==> Creating EFI partition (1024MB)\n'
            sgdisk -n 1:0:+1024M -t 1:ef00 -c 1:"EFI" "$INSTALL_DISK"

            local next_part=2
            if [[ "$USE_SWAP" == true ]]; then
                printf '==> Creating Swap partition (%sGB)\n' "$SWAP_SIZE"
                sgdisk -n 2:0:+${SWAP_SIZE}G -t 2:8200 -c 2:"Swap" "$INSTALL_DISK"
                next_part=3
            fi
            printf '==> Creating Root partition (remaining space)\n'
            sgdisk -n ${next_part}:0:0 -t ${next_part}:8300 -c ${next_part}:"Root" "$INSTALL_DISK"
        else
            printf '==> Creating GPT partition table (BIOS)\n'
            sgdisk -o "$INSTALL_DISK"
            printf '==> Creating BIOS boot partition (1MB)\n'
            sgdisk -n 1:0:+1M -t 1:ef02 -c 1:"BIOS Boot" "$INSTALL_DISK"

            local next_part=2
            if [[ "$USE_SWAP" == true ]]; then
                printf '==> Creating Swap partition (%sGB)\n' "$SWAP_SIZE"
                sgdisk -n 2:0:+${SWAP_SIZE}G -t 2:8200 -c 2:"Swap" "$INSTALL_DISK"
                next_part=3
            fi
            printf '==> Creating Root partition (remaining space)\n'
            sgdisk -n ${next_part}:0:0 -t ${next_part}:8300 -c ${next_part}:"Root" "$INSTALL_DISK"
        fi

        printf '==> Notifying kernel of partition changes\n'
        partprobe "$INSTALL_DISK" 2>&1 || true
        udevadm settle 2>/dev/null || true
        sleep 2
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
            (( _w > 30 )) && break
            sleep 1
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
            mount "$EFI_PART" "${MOUNT_POINT}/boot"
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
        "  root   ext4, 33 GiB or more    ${MOUNT_POINT}"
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

    local available_bytes minimum_root_gib=25
    [[ "${INSTALL_PROFILE:-desktop}" == full ]] && minimum_root_gib=32
    available_bytes=$(df -B1 --output=avail "$MOUNT_POINT" | tail -1)
    (( available_bytes >= minimum_root_gib * 1024 * 1024 * 1024 )) || die "Root needs at least ${minimum_root_gib} GiB available for this profile."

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
# Step 8: Install Base System (pacstrap)
# ============================================================================
configure_live_offline_pacman() {
    cat > /etc/pacman.conf <<'PACMAN_EOF'
[options]
Architecture = auto
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
ParallelDownloads = 5
Color
CheckSpace
VerbosePkgLists

[hyprflux-offline]
Server = file:///opt/hyprflux/package-cache
SigLevel = Optional DatabaseOptional
PACMAN_EOF
}

write_target_offline_pacman_conf() {
    local target_conf="$1"
    cat > "$target_conf" <<'PACMAN_EOF'
[options]
Architecture = auto
SigLevel = Required DatabaseOptional
LocalFileSigLevel = Optional
ParallelDownloads = 5
Color
CheckSpace
VerbosePkgLists

[hyprflux-offline]
Server = file:///var/cache/pacman/pkg
SigLevel = Optional DatabaseOptional
PACMAN_EOF
}

prepare_installation() {
    INSTALL_PREFLIGHT_READY=false
    MIRRORS_REFRESHED=false
    local offline_cache=false
    if offline_package_cache_available; then
        offline_cache=true
    fi
    local preflight_attempt=0
    while true; do
        preflight_attempt=$((preflight_attempt + 1))
        start_progress "Preparing packages" 3 4
        local ready=false
        if [[ "$offline_cache" == true ]]; then
            configure_live_offline_pacman >> "$PROGRESS_LOG" 2>&1
            MIRRORS_REFRESHED=true
            if timeout --kill-after=5s 125 systemctl start pacman-init.service >> "$PROGRESS_LOG" 2>&1 \
                && timeout --kill-after=5s 180 pacman -Sy --needed --noconfirm archlinux-keyring >> "$PROGRESS_LOG" 2>&1; then
                ready=true
            fi
        elif configure_parallel_downloads /etc/pacman.conf >> "$PROGRESS_LOG" 2>&1 \
            && { refresh_mirrors >> "$PROGRESS_LOG" 2>&1; MIRRORS_REFRESHED=true; } \
            && timeout --kill-after=5s 125 systemctl start pacman-init.service >> "$PROGRESS_LOG" 2>&1 \
            && timeout --kill-after=5s 180 pacman -Sy --needed --noconfirm archlinux-keyring >> "$PROGRESS_LOG" 2>&1; then
            ready=true
        fi
        stop_progress
        if [[ "$ready" == true ]]; then
            INSTALL_PREFLIGHT_READY=true
            return 0
        fi
        if (( preflight_attempt < 2 )); then
            log_warn "Signing-key preflight failed; retrying automatically."
            sleep 2
            continue
        fi
        log_warn "Signing-key preflight failed or timed out before base installation."
        local choice
        tui_screen "Package keys could not be prepared" "Logs: ${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}"
        choice=$(TUI_ESC_LABEL=quit; tui_menu "" "Try again" "Check the clock" "Open shell" "Quit") \
            || cancel_installation
        preflight_attempt=0
        case "$choice" in
            "Check"*) confirm_install_clock || true ;;
            "Open"*) clear; bash || true ;;
            "Quit") cancel_installation ;;
        esac
    done
}

step_base_install() {
    [[ "${INSTALL_PREFLIGHT_READY:-false}" == true ]] || die "Package signing-key preflight must pass before base installation."
    local metrics_started=$SECONDS metrics_received
    metrics_received=$(network_received_bytes)
    # Prepare mirror list and vconsole before starting progress
    mkdir -p "${MOUNT_POINT}/etc/pacman.d"
    printf 'KEYMAP=%s\n' "${INSTALL_KEYMAP}" > "${MOUNT_POINT}/etc/vconsole.conf"

    local base_pkgs=(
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

    # --- Phase 1: Optimize mirrors ---
    start_progress "Preparing packages" 4 5

    if [[ "${MIRRORS_REFRESHED:-false}" == true ]]; then
        printf '==> Reusing mirrors prepared by preflight.\n' >> "$PROGRESS_LOG" 2>&1
    else
        refresh_mirrors >> "$PROGRESS_LOG" 2>&1
        MIRRORS_REFRESHED=true
    fi

    # Guard: a zero-byte/empty mirrorlist would make every pacstrap retry
    # fail with a confusing error. Fall back to the ISO's default mirrors.
    cp /etc/pacman.d/mirrorlist "${MOUNT_POINT}/etc/pacman.d/mirrorlist"

    stop_progress

    # --- Phase 2: pacstrap with retries ---

    # Seed the target cache, not the RAM-backed live overlay. This cache remains
    # available to pacstrap and all later upstream HyprFlux pacman transactions.
    start_progress "Copying packages" 5 17
    local offline_cache=false
    if offline_package_cache_available; then
        offline_cache=true
    fi
    if ! python3 "${SCRIPT_DIR}/lib/package-cache.py" seed \
        /opt/hyprflux/package-cache "${MOUNT_POINT}/var/cache/pacman/pkg" \
        --report "${MOUNT_POINT}/var/log/hyprflux-installer/package-cache-seed.json" \
        >> "$PROGRESS_LOG" 2>&1; then
        log_warn "Optional ISO package cache unavailable; packages will download normally."
    fi
    if [[ "$offline_cache" == true ]]; then
        local target_cache="${MOUNT_POINT}/var/cache/pacman/pkg"
        mkdir -p "$target_cache"
        cp -a /opt/hyprflux/package-cache/hyprflux-offline.db* \
            /opt/hyprflux/package-cache/hyprflux-offline.files* "$target_cache/" 2>/dev/null || true
        local _cached_pkg _cached_name
        for _cached_pkg in /opt/hyprflux/package-cache/*.pkg.tar.zst; do
            [[ -f "$_cached_pkg" ]] || continue
            _cached_name=${_cached_pkg##*/}
            if [[ ! -e "$target_cache/$_cached_name" ]]; then
                cp --reflink=auto -- "$_cached_pkg" "$target_cache/$_cached_name" \
                    >> "$PROGRESS_LOG" 2>&1 || true
            fi
        done
        unset _cached_pkg _cached_name
        if [[ -d /opt/hyprflux/assets/chaotic-keyrings ]]; then
            pacman-key --populate-from /opt/hyprflux/assets/chaotic-keyrings --populate chaotic \
                >> "$PROGRESS_LOG" 2>&1 || log_warn "Could not populate Chaotic-AUR keyring."
        fi
    fi
    stop_progress
    local max_retries=3
    local retry_count=0
    local pacstrap_success=false

    while [[ $retry_count -lt $max_retries ]]; do
        retry_count=$((retry_count + 1))

        if [[ $retry_count -gt 1 && "$offline_cache" != true ]]; then
            # Refresh mirrors between retries
            start_progress "Refreshing mirrors" 17
            refresh_mirrors >> "$PROGRESS_LOG" 2>&1
            cp /etc/pacman.d/mirrorlist "${MOUNT_POINT}/etc/pacman.d/mirrorlist"
            stop_progress
        fi

        start_progress "Installing base system" 17 28

        set +e
        if [[ "$offline_cache" == true ]]; then
            pacstrap "$MOUNT_POINT" "${base_pkgs[@]}" >> "$PROGRESS_LOG" 2>&1
        else
            pacstrap -K "$MOUNT_POINT" "${base_pkgs[@]}" >> "$PROGRESS_LOG" 2>&1
        fi
        local pacstrap_status=$?
        set -e

        stop_progress

        if [[ $pacstrap_status -eq 0 ]]; then
            pacstrap_success=true
            break
        fi

        if [[ $retry_count -lt $max_retries ]]; then
            log_warn "pacstrap failed (attempt ${retry_count}/${max_retries})."
            sleep 5
        fi
    done

    if [[ "$pacstrap_success" != true ]]; then
        if [[ "$offline_cache" == true ]]; then
            die "The base system could not be installed from the ISO." \
                "The ISO may be damaged. Check its SHA256 and write the USB drive again."
        fi
        die "The base system could not be installed." "Check the internet connection and try again."
    fi

    # --- Phase 3: Generate fstab ---
    # Overwrite (not append): a stale fstab from a failed earlier run would
    # otherwise produce duplicate mount entries.
    rm -f "${MOUNT_POINT}/etc/fstab"
    genfstab -U "$MOUNT_POINT" > "${MOUNT_POINT}/etc/fstab" || die "Could not generate fstab."
    if [[ ! -s "${MOUNT_POINT}/etc/fstab" ]]; then
        die "fstab generation produced an empty file — cannot continue."
    fi
    log_ok "Base system installed successfully."
    if [[ "$offline_cache" == true ]]; then
        cp -a "${MOUNT_POINT}/etc/pacman.conf" "${MOUNT_POINT}/etc/pacman.conf.hyprflux-online"
        write_target_offline_pacman_conf "${MOUNT_POINT}/etc/pacman.conf"
    fi
    record_install_metrics base "$metrics_started" "$metrics_received" || log_warn "Could not save base-install timing metrics."
    if [[ -s /var/log/hyprflux-hardware.json ]]; then
        mkdir -p "${MOUNT_POINT}/var/log/hyprflux"
        cp /var/log/hyprflux-hardware.json "${MOUNT_POINT}/var/log/hyprflux/live-hardware.json"
    fi
}

# ============================================================================
# Step 9: Configure Base System (arch-chroot)
# ============================================================================
step_configure_system() {
    start_progress "Configuring system" 28 33

    set +e
    (
        set -e
        # Timezone
        printf '==> Configuring timezone: %s\n' "${INSTALL_TIMEZONE}"
        arch-chroot "$MOUNT_POINT" ln -sf "/usr/share/zoneinfo/${INSTALL_TIMEZONE}" /etc/localtime
        # hwclock can fail in VMs/containers without an RTC device — non-fatal.
        arch-chroot "$MOUNT_POINT" hwclock --systohc 2>/dev/null || true
        # CRITICAL: force the chroot clock from the live env. pacman PGP
        # signature windows (chaotic-aur, mirrors) fail instantly on a wrong
        # clock, and a broken hwclock leaves the target in the past.
        arch-chroot "$MOUNT_POINT" date -s "@$(date +%s)" 2>/dev/null || true

        # -------------------------------------------------------------------
        # Locale configuration
        # -------------------------------------------------------------------
        # Design:
        #   LANG     = en_US.UTF-8   (system UI, logs, tools — always English)
        #   LC_TIME  = <user locale>  (date/time in user's regional format)
        #
        # The target's /etc/locale.gen is the full glibc file (~500 entries,
        # installed by pacstrap).  Entries have two forms:
        #   #en_US.UTF-8 UTF-8      (locale name includes .UTF-8)
        #   #ur_PK UTF-8            (locale name is bare, charset follows)
        #
        # The TUI uses en_US.UTF-8 without a locale-selection prompt. Users can
        # configure other locales after installation in /etc/locale.gen/conf.
        # -------------------------------------------------------------------
        printf '==> Configuring locale: %s\n' "${INSTALL_LOCALE}"

        local target_gen="${MOUNT_POINT}/etc/locale.gen"

        # Uncomment a locale entry in the target's locale.gen.
        # $1 = locale name exactly as it appears in column 1 of locale.gen
        enable_locale() {
            local name="$1"
            local bare="${name%.UTF-8}"   # strip .UTF-8 if present

            # Try the name as given (e.g. "en_US.UTF-8")
            if grep -q "^#${name} " "$target_gen"; then
                sed -i "s/^#${name} /${name} /" "$target_gen"
                return 0
            fi

            # Try bare form (e.g. "ur_PK")
            if grep -q "^#${bare} " "$target_gen"; then
                sed -i "s/^#${bare} /${bare} /" "$target_gen"
                return 0
            fi

            # Already enabled — nothing to do
            if grep -q "^${name} \|^${bare} " "$target_gen"; then
                return 0
            fi

            # Not present at all — append it
            printf '%s UTF-8\n' "${name}" >> "$target_gen"
        }

        # Always enable en_US.UTF-8
        enable_locale "en_US.UTF-8"

        # Enable user's locale (no-op when same as en_US.UTF-8)
        if [[ "${INSTALL_LOCALE}" != "en_US.UTF-8" ]]; then
            enable_locale "${INSTALL_LOCALE}"
        fi

        # Generate enabled locales
        arch-chroot "$MOUNT_POINT" locale-gen

        # Resolve the canonical locale name that glibc generated.
        # If user picked "ur_PK" (bare), the actual usable name is "ur_PK"
        # not "ur_PK.UTF-8".  Verify with locale -a inside chroot.
        local resolved_locale="${INSTALL_LOCALE}"
        if [[ "${INSTALL_LOCALE}" != "en_US.UTF-8" ]]; then
            local bare="${INSTALL_LOCALE%.UTF-8}"
            # Check what locale -a actually reports for this locale
            local found
            found=$(arch-chroot "$MOUNT_POINT" locale -a 2>/dev/null \
                    | grep -i "^${bare}" | head -1) || true
            if [[ -n "$found" ]]; then
                resolved_locale="$found"
            fi
        fi

        # Write /etc/locale.conf
        {
            printf 'LANG=en_US.UTF-8\n'
            if [[ "${resolved_locale}" != "en_US.UTF-8" ]]; then
                printf 'LC_TIME=%s\n' "${resolved_locale}"
            fi
        } > "${MOUNT_POINT}/etc/locale.conf"
        
        printf '==> locale.conf written:\n'
        cat "${MOUNT_POINT}/etc/locale.conf"

        # Keyboard
        printf '==> Configuring keyboard: %s\n' "${INSTALL_KEYMAP}"
        printf 'KEYMAP=%s\n' "${INSTALL_KEYMAP}" > "${MOUNT_POINT}/etc/vconsole.conf"

        # Hostname
        printf '==> Configuring hostname: %s\n' "${INSTALL_HOSTNAME}"
        printf '%s\n' "${INSTALL_HOSTNAME}" > "${MOUNT_POINT}/etc/hostname"
        printf '127.0.0.1   localhost\n::1         localhost\n127.0.1.1   %s.localdomain %s\n' \
            "${INSTALL_HOSTNAME}" "${INSTALL_HOSTNAME}" > "${MOUNT_POINT}/etc/hosts"

        # -------------------------------------------------------------------
        # HyprFlux distribution branding
        # -------------------------------------------------------------------
        # /etc/os-release is the single source of truth for the distro name
        # shown by fastfetch/neofetch/lsb_release/motd and every tool that
        # reports "Arch Linux". ID=hyprflux follows the EndeavourOS/CachyOS
        # precedent (the live tooling already handles arbitrary IDs; the
        # fastfetch configs in the dots ship a custom HyprFlux logo).
        printf '==> Applying HyprFlux distribution branding\n'
        write_os_release "$MOUNT_POINT"
        cat > "${MOUNT_POINT}/etc/lsb-release" << 'LSB_RELEASE_EOF'
LSB_VERSION=1.4
DISTRIB_ID=HyprFlux
DISTRIB_RELEASE=rolling
DISTRIB_DESCRIPTION="HyprFlux Linux"
LSB_RELEASE_EOF
        # Login banner (tty consoles)
        printf 'HyprFlux Linux \\r (\\l)\\n\\n' > "${MOUNT_POINT}/etc/issue"
        # GRUB boot menu title (grub-mkconfig is regenerated by module 08)
        arch-chroot "$MOUNT_POINT" sed -i \
            's/^GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="HyprFlux"/' /etc/default/grub 2>/dev/null || true

        # -------------------------------------------------------------------
        # Root password + disk modules
        # -------------------------------------------------------------------
        # The config subshell runs with set +e — a silent chpasswd failure
        # leaves pacstrap's LOCKED root shadow (root:! ...) and the user is
        # locked out of the emergency console. Verify and hard-fail.
        printf '==> Setting root password\n'
        if ! printf '%s:%s\n' "root" "${INSTALL_PASSWORD}" | arch-chroot "$MOUNT_POINT" chpasswd; then
            printf 'ERROR: root chpasswd failed — cannot continue.\n'
            exit 1
        fi
        arch-chroot "$MOUNT_POINT" passwd -u root 2>/dev/null || true

        # CRITICAL for VM installs: mkinitcpio's `autodetect` hook can miss
        # virtio/NVMe/SATA disk modules when the initramfs is rebuilt in the
        # chroot, leaving the kernel unable to find the root device at boot
        # ("Failed to start Cleaning Up and Shutting Down Daemons" +
        # emergency mode). Explicitly include the common disk stacks.
        printf '==> Ensuring disk modules in mkinitcpio\n'
        cp "${SCRIPT_DIR}/lib/configure-initramfs.sh" "${MOUNT_POINT}/root/configure-initramfs.sh"
        # Rebuild NOW with the explicit modules (module 09 rebuilds later too —
        # this guarantees the bootable initramfs exists even if Phase B skips it).
        arch-chroot "$MOUNT_POINT" bash /root/configure-initramfs.sh

        # User creation
        printf '==> Creating user: %s\n' "${INSTALL_USERNAME}"
        arch-chroot "$MOUNT_POINT" useradd -m -G wheel -s /bin/bash "${INSTALL_USERNAME}"
        if ! printf '%s:%s\n' "${INSTALL_USERNAME}" "${INSTALL_PASSWORD}" | arch-chroot "$MOUNT_POINT" chpasswd; then
            printf 'ERROR: user chpasswd failed — cannot continue.\n'
            exit 1
        fi

        # Sudo
        printf '==> Configuring sudo\n'
        arch-chroot "$MOUNT_POINT" sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

        # Pacman enhancements
        printf '==> Configuring pacman\n'
        arch-chroot "$MOUNT_POINT" sed -i 's/^#Color/Color/' /etc/pacman.conf
        configure_parallel_downloads "${MOUNT_POINT}/etc/pacman.conf"
        arch-chroot "$MOUNT_POINT" sed -i 's/^#VerbosePkgLists/VerbosePkgLists/' /etc/pacman.conf
        arch-chroot "$MOUNT_POINT" sed -i '/\[multilib\]/,/Include/{s/^#//}' /etc/pacman.conf

        # GRUB -- most failure-prone step, log carefully.
        # A silent failure here ships a non-bootable system, so this is the
        # only step in Step 9 that FAILS the install (after one retry + a
        # --removable fallback which works on systems without NVRAM support).
        printf '==> Installing GRUB bootloader\n'
        local grub_ok=false
        if [[ "${INSTALL_BOOT_MODE}" == "uefi" ]]; then
            # Install the vendor loader independently of firmware variable writes.
            if arch-chroot "$MOUNT_POINT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --no-nvram 2>&1; then
                grub_ok=true
                arch-chroot "$MOUNT_POINT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB 2>&1 \
                    || printf 'WARNING: NVRAM registration unavailable; using fallback loader.\n'
            else
                printf 'WARNING: first grub-install attempt failed — retrying...\n'
                if arch-chroot "$MOUNT_POINT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB 2>&1; then
                    grub_ok=true
                elif arch-chroot "$MOUNT_POINT" grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable 2>&1; then
                    printf 'NOTE: installed GRUB in removable-mode (no NVRAM entry) — still bootable.\n'
                    grub_ok=true
                fi
            fi

            # Also install the standardized fallback loader. This makes the
            # disk bootable when firmware NVRAM is reset (new QEMU OVMF vars,
            # motherboard reset, or moving the disk to another machine).
            if [[ "$grub_ok" == true ]]; then
                if arch-chroot "$MOUNT_POINT" grub-install --target=x86_64-efi \
                    --efi-directory=/boot --bootloader-id=GRUB --removable --no-nvram 2>&1; then
                    printf 'NOTE: installed UEFI fallback loader at EFI/BOOT/BOOTX64.EFI.\n'
                else
                    printf 'ERROR: GRUB NVRAM install succeeded but fallback loader installation failed.\n'
                    grub_ok=false
                fi
            fi
            if [[ "$grub_ok" == true ]] && \
                { [[ ! -s "${MOUNT_POINT}/boot/EFI/GRUB/grubx64.efi" ]] || \
                  [[ ! -s "${MOUNT_POINT}/boot/EFI/BOOT/BOOTX64.EFI" ]]; }; then
                printf 'ERROR: one or more UEFI GRUB loader files are missing or empty.\n'
                grub_ok=false
            fi
        else
            if arch-chroot "$MOUNT_POINT" grub-install --target=i386-pc "${INSTALL_DISK}" 2>&1; then
                grub_ok=true
            else
                printf 'WARNING: first grub-install attempt failed — retrying...\n'
                arch-chroot "$MOUNT_POINT" grub-install --target=i386-pc "${INSTALL_DISK}" 2>&1 \
                    && grub_ok=true
            fi
        fi

        if [[ "$grub_ok" != true ]]; then
            printf 'ERROR: grub-install failed on every attempt — target would not boot.\n'
            exit 1
        fi

        if ! arch-chroot "$MOUNT_POINT" grub-mkconfig -o /boot/grub/grub.cfg 2>&1; then
            printf 'ERROR: grub-mkconfig failed — target would not boot.\n'
            exit 1
        fi

        # Services
        printf '==> Enabling NetworkManager\n'
        arch-chroot "$MOUNT_POINT" systemctl enable NetworkManager

        printf '==> System configuration complete\n'
    ) >> "$PROGRESS_LOG" 2>&1
    local config_status=$?
    set -e

    stop_progress

    if [[ $config_status -ne 0 ]]; then
        die "System configuration failed. Check the log for details."
    fi
    log_ok "System configured successfully."
}

# ============================================================================
# Step 10: HyprFlux integration (runs INSIDE chroot during installation)
# ============================================================================
# Clones the HyprFlux repo (base-installer/ + base-dots/ are merged subdirs)
# into the target system, then runs the chroot wrapper (Phase A: base-installer
# scripts, Phase B: dotfiles modules, Phase C: services, Phase D: first-boot
# fixup). Everything except dbus-dependent settings is configured NOW; the
# Phase D autostart entry applies gsettings/nwg-look/pipewire-user on first
# login to the desktop.
# ============================================================================
step_install_hyprflux() {
    local metrics_started=$SECONDS metrics_received
    metrics_received=$(network_received_bytes)
    local user_home="${MOUNT_POINT}/home/${INSTALL_USERNAME}"
    local wrapper_log="${user_home}/HyprFlux/logs/iso-wrapper.log"

    # DNS for chroot (needed for git clone + package downloads inside chroot).
    # The live env always has a resolv.conf; if it is missing, skip — the
    # chroot install would fail later and surface a clear error then.
    if [[ -f /etc/resolv.conf ]]; then
        cp --remove-destination /etc/resolv.conf "${MOUNT_POINT}/etc/resolv.conf" 2>/dev/null || true
    fi

    # Clone the merged HyprFlux repository (base-installer + base-dots inside)
    start_progress "Installing HyprFlux" 33 34

    set +e
    (
        set -e
        local _clone_ok=false
        local _cached_source="/opt/hyprflux/assets/hyprflux-src"
        if [[ ! -e "${user_home}/HyprFlux" && -d "${_cached_source}/.git" ]]; then
            cp -a "${_cached_source}" "${user_home}/HyprFlux" 2>&1
            arch-chroot "$MOUNT_POINT" chown -R \
                "${INSTALL_USERNAME}:${INSTALL_USERNAME}" "/home/${INSTALL_USERNAME}/HyprFlux"
            local _cached_head _cached_origin
            _cached_head=$(git -c "safe.directory=${user_home}/HyprFlux" \
                -C "${user_home}/HyprFlux" rev-parse HEAD 2>/dev/null || true)
            _cached_origin=$(git -c "safe.directory=${user_home}/HyprFlux" \
                -C "${user_home}/HyprFlux" remote get-url origin 2>/dev/null || true)
            if [[ "$_cached_head" == "$HYPRFLUX_REF" \
                && "$_cached_origin" == "https://github.com/ahmad9059/HyprFlux.git" ]]; then
                _clone_ok=true
                printf '==> Using cached pinned HyprFlux source from ISO (%s)\n' "$HYPRFLUX_REF"
                # Drop any untracked install logs from the cached tree's copy.
                rm -rf "${user_home}/HyprFlux/logs"
            else
                printf 'WARN: cached HyprFlux source mismatch (head=%s origin=%s); removing\n' \
                    "$_cached_head" "$_cached_origin"
                rm -rf "${user_home}/HyprFlux"
            fi
        fi
        if [[ "$_clone_ok" != true ]]; then
            if checkout_matches_release "${user_home}/HyprFlux" "$HYPRFLUX_REF"; then
                _clone_ok=true
                printf '==> Reusing clean pinned HyprFlux checkout %s\n' "$HYPRFLUX_REF"
            elif [[ -e "${user_home}/HyprFlux" ]]; then
                local previous_repo
                previous_repo=$(mktemp -d "${user_home}/HyprFlux.backup.XXXXXX")
                mv "${user_home}/HyprFlux" "$previous_repo/HyprFlux" || exit 1
                printf '==> Preserved existing checkout at %s/HyprFlux\n' "$previous_repo"
            fi
        fi

        local _clone_attempt=0
        while [[ "$_clone_ok" != true ]] && (( _clone_attempt < 3 )); do
            _clone_attempt=$((_clone_attempt + 1))
            printf '==> Fetching pinned HyprFlux revision %s (attempt %d/3)...\n' "$HYPRFLUX_REF" "$_clone_attempt"
            mkdir -p "${user_home}/HyprFlux"
            if git -C "${user_home}/HyprFlux" init -q 2>&1 \
                && git -C "${user_home}/HyprFlux" remote add origin https://github.com/ahmad9059/HyprFlux.git 2>&1 \
                && timeout 300 git -C "${user_home}/HyprFlux" fetch --depth=1 origin "$HYPRFLUX_REF" 2>&1 \
                && git -C "${user_home}/HyprFlux" checkout -q --detach FETCH_HEAD 2>&1 \
                && [[ "$(git -C "${user_home}/HyprFlux" rev-parse HEAD)" == "$HYPRFLUX_REF" ]]; then
                _clone_ok=true
                break
            fi
            [[ -d "${user_home}/HyprFlux" ]] && rm -rf "${user_home}/HyprFlux"
            sleep 5
        done

        if [[ "$_clone_ok" != true ]]; then
            printf 'ERROR: Failed to clone HyprFlux after 3 attempts\n'
            exit 1
        fi
        printf '==> HyprFlux revision %s checked out successfully\n' "$HYPRFLUX_REF"
    ) >> "$PROGRESS_LOG" 2>&1
    local clone_status=$?
    set -e

    stop_progress

    if [[ $clone_status -ne 0 ]]; then
        die "Failed to clone HyprFlux repository. Check internet connection."
    fi

    printf 'HYPRFLUX_REF=%s\n' "$HYPRFLUX_REF" > "${MOUNT_POINT}/etc/hyprflux-install-release"

    run_with_progress "Installing HyprFlux" 34 34 arch-chroot "$MOUNT_POINT" chown -R \
        "${INSTALL_USERNAME}:${INSTALL_USERNAME}" "/home/${INSTALL_USERNAME}"
    start_progress "Installing HyprFlux" 34 40

    # Copy the chroot wrapper into the target and run it. It orchestrates:
    #   Phase A: base-installer install scripts (packages, yay, AUR, zsh...)
    #   Phase B: HyprFlux dotfiles modules 01-16
    #   Phase C: enable sddm/bluetooth/NetworkManager + graphical.target
    #   Phase D: first-boot autostart fixup (gsettings/nwg-look/pipewire)
    #
    # NOTE: the wrapper goes to /root, NOT /tmp — arch-chroot mounts a fresh
    # tmpfs over the target's /tmp (arch-install-scripts chroot_add_mount
    # "tmp $1/tmp"), so anything copied to ${MOUNT_POINT}/tmp is invisible
    # inside the chroot (bash exits 127 "No such file or directory").
    mkdir -p "${user_home}/HyprFlux/logs"
    cp "${SCRIPT_DIR}/lib/hyprflux-chroot-wrapper.sh" \
        "${MOUNT_POINT}/root/hyprflux-chroot-wrapper.sh"
    chmod 755 "${MOUNT_POINT}/root/hyprflux-chroot-wrapper.sh"
    cp "${SCRIPT_DIR}/lib/run-stage.py" "${MOUNT_POINT}/root/hyprflux-run-stage.py"

    # Expose the ISO's cached wallpaper/assets repositories to the chroot
    # modules; they clone/install locally without network access.
    local -a assets=()
    local asset index target
    if [[ -d /opt/hyprflux/wallpapers.git/objects ]]; then assets+=(wallpapers.git); fi
    for asset in /opt/hyprflux/assets/*; do
        # The HyprFlux source is already in the new home directory.
        if [[ -e "$asset" && "$asset" != */hyprflux-src ]]; then assets+=("assets/${asset##*/}"); fi
    done
    for index in "${!assets[@]}"; do
        asset=${assets[$index]}
        target="${MOUNT_POINT}/opt/hyprflux/${asset}"
        printf 'copying (%d%%) %s\n' "$((index * 100 / ${#assets[@]}))" "${asset##*/}" >> "$PROGRESS_LOG"
        rm -rf "$target"
        mkdir -p "${target%/*}"
        cp -a "/opt/hyprflux/${asset}" "$target"
    done

    stop_progress
    start_progress "Installing HyprFlux" 40 93

    if [[ -s "$wrapper_log" ]]; then
        local previous_log
        previous_log=$(mktemp "${wrapper_log}.previous.XXXXXX")
        cp -p "$wrapper_log" "$previous_log"
    fi

    set +e
    (
        arch-chroot "$MOUNT_POINT" /bin/bash /root/hyprflux-chroot-wrapper.sh \
            "${INSTALL_USERNAME}" "${INSTALL_HAS_NVIDIA}" "${INSTALL_NVIDIA_DRIVER}" \
            "${INSTALL_XKB_LAYOUT}" "${INSTALL_XKB_VARIANT}" "${INSTALL_PROFILE}"
    ) 2>&1 | tee "${wrapper_log}" >> "$PROGRESS_LOG" 2>&1
    local wrapper_status=${PIPESTATUS[0]}
    set -e

    stop_progress

    rm -f "${MOUNT_POINT}/root/hyprflux-chroot-wrapper.sh"
    arch-chroot "$MOUNT_POINT" chown "${INSTALL_USERNAME}:${INSTALL_USERNAME}" \
        "/home/${INSTALL_USERNAME}/HyprFlux/logs/iso-wrapper.log"

    if [[ $wrapper_status -ne 0 ]]; then
        local -a failure_detail=()
        mapfile -t failure_detail < <(grep -aE '^\[ERROR\]|^\[WARN\]|^error:' "$wrapper_log" 2>/dev/null | tail -5)
        die "HyprFlux could not be installed (exit ${wrapper_status})." "${failure_detail[@]}" "" "Full log: ${wrapper_log}"
    fi

    if [[ -f "${MOUNT_POINT}/etc/pacman.conf.hyprflux-online" ]]; then
        mv -f "${MOUNT_POINT}/etc/pacman.conf.hyprflux-online" "${MOUNT_POINT}/etc/pacman.conf"
        sed -i 's/^#Color/Color/' "${MOUNT_POINT}/etc/pacman.conf"
        sed -i 's/^#VerbosePkgLists/VerbosePkgLists/' "${MOUNT_POINT}/etc/pacman.conf"
        sed -i '/\[multilib\]/,/Include/{s/^#//}' "${MOUNT_POINT}/etc/pacman.conf"
        configure_parallel_downloads "${MOUNT_POINT}/etc/pacman.conf" || true
        # Offline installs keep Chaotic-AUR configured for future updates so
        # binary AUR packages (waybar-git, wlogout, ...) are not rebuilt from
        # source. The keyring/mirrorlist packages were installed in chroot.
        if [[ -f "${MOUNT_POINT}/etc/pacman.d/chaotic-mirrorlist" ]] \
            && ! grep -Eq '^[[:space:]]*\[chaotic-aur\]' "${MOUNT_POINT}/etc/pacman.conf"; then
            printf '\n[chaotic-aur]\nInclude = /etc/pacman.d/chaotic-mirrorlist\n' \
                >> "${MOUNT_POINT}/etc/pacman.conf"
            log_ok "Restored online pacman repository configuration (including Chaotic-AUR)."
        else
            log_ok "Restored online pacman repository configuration."
        fi
    fi

    # Rebuild only after the wrapper has finished so this image is authoritative
    # regardless of intermediate package/module rebuilds. Run inside the same
    # centered progress screen so mkinitcpio/GRUB output never breaks the layout.
    local initramfs_log initramfs_status=0
    start_progress "Building boot image" 93 97
    initramfs_log="$PROGRESS_LOG"
    {
        arch-chroot "$MOUNT_POINT" bash /root/configure-initramfs.sh &&
        rm -f "${MOUNT_POINT}/root/configure-initramfs.sh" &&
        arch-chroot "$MOUNT_POINT" grub-mkconfig -o /boot/grub/grub.cfg &&
        arch-chroot "$MOUNT_POINT" grub-script-check /boot/grub/grub.cfg
    } >> "$initramfs_log" 2>&1 || initramfs_status=$?
    stop_progress
    if (( initramfs_status != 0 )); then
        local -a initramfs_detail=()
        mapfile -t initramfs_detail < <(tail -n 8 "$initramfs_log" 2>/dev/null)
        die "The boot image could not be built (exit ${initramfs_status})." "${initramfs_detail[@]}" "" "Full log: ${initramfs_log}"
    fi
    start_progress "Checking the installation" 97 98

    _initrd_listing=$(lsinitcpio "${MOUNT_POINT}/boot/initramfs-linux.img" 2>/dev/null) \
        || die "Could not inspect the rebuilt initramfs."
    if grep -Eq 'virtio_blk|nvme|ahci' <<< "$_initrd_listing"; then
        log_ok "Initramfs rebuilt with disk modules present."
    else
        die "Initramfs rebuild verification failed: disk modules are missing."
    fi

    # Verify the exact binary used by initrd-cleanup.service. A shell script
    # here recreates the observed emergency-mode loop; do not permit reboot.
    _initrd_verify_dir=$(mktemp -d /tmp/hyprflux-initrd.XXXXXX)
    if ! (cd "$_initrd_verify_dir" && \
        lsinitcpio -x "${MOUNT_POINT}/boot/initramfs-linux.img" >/dev/null 2>&1); then
        rm -rf "$_initrd_verify_dir"
        die "Could not extract initramfs for systemctl verification."
    fi
    _initrd_systemctl=$(find "$_initrd_verify_dir" -path '*/usr/bin/systemctl' -print -quit)
    if [[ -z "$_initrd_systemctl" ]] || \
        ! file -L "$_initrd_systemctl" 2>/dev/null | grep -q 'ELF' || \
        ! cmp -s "$_initrd_systemctl" "${MOUNT_POINT}/usr/bin/systemctl"; then
        rm -rf "$_initrd_verify_dir"
        die "Initramfs systemctl is missing, corrupt, or differs from the installed binary; refusing to reboot."
    fi
    rm -rf "$_initrd_verify_dir"
    unset _initrd_verify_dir _initrd_systemctl
    log_ok "Initramfs systemctl verified as the real ELF binary."

    # Bootability verification BEFORE the user reboots — the #1 cause of the
    # post-install emergency mode is a root device the kernel can't find.
    # Check all three links in the chain: grub.cfg root= UUID, the real
    # partition UUID, and the disk modules inside the initramfs.
    _boot_ok=true

    _root_uuid=$(blkid -s UUID -o value "$ROOT_PART" 2>/dev/null)
    [[ -n "$_root_uuid" ]] || die "Root filesystem UUID is missing."
    awk -v source="UUID=$_root_uuid" '$1 == source && $2 == "/" {found=1} END {exit !found}' \
        "${MOUNT_POINT}/etc/fstab" || die "fstab does not reference the installed root UUID."
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        local esp_uuid
        esp_uuid=$(blkid -s UUID -o value "$EFI_PART")
        awk -v source="UUID=$esp_uuid" '$1 == source && $2 == "/boot" {found=1} END {exit !found}' \
            "${MOUNT_POINT}/etc/fstab" || die "fstab does not reference the EFI partition UUID."
    fi
    _grub_root=$(grep -m1 -oE 'root=UUID=[a-fA-F0-9-]+' \
        "${MOUNT_POINT}/boot/grub/grub.cfg" 2>/dev/null | cut -d= -f3 || true)

    if [[ -n "$_grub_root" ]] && [[ "$_grub_root" == "$_root_uuid" ]]; then
        log_ok "GRUB root=UUID matches the root partition ($_root_uuid)."
    else
        _boot_ok=false
        log_warn "GRUB root=UUID ($_grub_root) does NOT match root partition ($_root_uuid)."
        log_warn "Fix in chroot: grub-mkconfig -o /boot/grub/grub.cfg"
    fi

    if grep -Eq 'virtio_blk|nvme|ahci|sd_mod' <<< "$_initrd_listing"; then
        log_ok "Initramfs contains disk modules."
    else
        _boot_ok=false
        log_warn "Initramfs MISSING disk modules (virtio/nvme/ahci) — root device may not appear at boot."
        log_warn "Fix in chroot: MODULES=(virtio_blk virtio_pci virtio_scsi nvme ahci) in mkinitcpio.conf + mkinitcpio -P"
    fi

    if [[ "$_boot_ok" == true ]]; then
        log_ok "Bootability verified — safe to reboot."
    else
        die "Bootability verification failed; refusing to reboot an unverified installation."
    fi
    unset _boot_ok _root_uuid _grub_root _initrd_listing

    # Leave a boot-debug cheat-sheet in the installed system: if the first
    # boot still lands in emergency mode, these commands (run from the live
    # ISO, which auto-mounts to /mnt/archinstall) reveal the broken link.
    cat > "${MOUNT_POINT}/root/boot-debug.txt" << 'DEBUG_EOF'
If the installed system drops to emergency mode, boot the live ISO and run:

  arch-chroot /mnt/archinstall /bin/bash -c "
    grep -oE 'root=UUID=[a-f0-9-]+' /boot/grub/grub.cfg | head -2
    blkid | grep -E 'ext4|swap'
    cat /etc/fstab
    grep '^MODULES' /etc/mkinitcpio.conf
    lsinitcpio /boot/initramfs-linux.img | grep -oE 'virtio_blk|nvme|ahci' | sort -u
    passwd -S root
  "

Common causes:
- grub.cfg root=UUID != real UUID  -> chroot: grub-mkconfig -o /boot/grub/grub.cfg
- initramfs missing disk modules   -> MODULES=(virtio_blk virtio_pci virtio_scsi nvme ahci) + mkinitcpio -P
- root locked                      -> chroot: passwd root
DEBUG_EOF
    record_install_metrics desktop "$metrics_started" "$metrics_received" || log_warn "Could not save desktop-install timing metrics."
    stop_progress
}

# ============================================================================
# Step 11: Cleanup & Reboot
# ============================================================================
step_cleanup_reboot() {
    start_progress "Finishing" 99 100
    local profile_home="${MOUNT_POINT}/home/${INSTALL_USERNAME}"
    local archived_logs="${MOUNT_POINT}/var/log/hyprflux-installer/install-logs"
    mkdir -p "${MOUNT_POINT}/var/log/hyprflux-installer/live"
    cp -a "${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}/." \
        "${MOUNT_POINT}/var/log/hyprflux-installer/live/"
    chmod 700 "${MOUNT_POINT}/var/log/hyprflux-installer/live"
    # Preserve the full upstream installer trail root-only, then remove the
    # temporary HyprFlux source checkout and install-only home folders.
    if [[ -d "${profile_home}/HyprFlux/logs" ]]; then
        rm -rf "$archived_logs"
        mkdir -p "$archived_logs"
        cp -a "${profile_home}/HyprFlux/logs/." "$archived_logs/"
        chown -R root:root "$archived_logs"
        chmod -R go-rwx "$archived_logs"
    fi
    rm -rf "${profile_home}/HyprFlux" "${profile_home}/dotfiles_backup" "${profile_home}/Projects"
    if [[ -f "${MOUNT_POINT}/etc/xdg/user-dirs.defaults" ]]; then
        sed -i '/^PROJECTS=/d' "${MOUNT_POINT}/etc/xdg/user-dirs.defaults"
    fi
    if [[ -f "${profile_home}/.config/user-dirs.dirs" ]]; then
        sed -i '/^XDG_PROJECTS_DIR=/d' "${profile_home}/.config/user-dirs.dirs"
    fi
    sync

    local total_elapsed=$(( SECONDS - ${INSTALL_START_SECONDS:-$SECONDS} ))
    (( total_elapsed < 0 )) && total_elapsed=0
    local elapsed_text
    elapsed_text=$(format_duration "$total_elapsed")
    printf '%s\n' "$elapsed_text" > "${MOUNT_POINT}/var/log/hyprflux-installer/install-time.txt" 2>/dev/null || true

    stop_progress
    local missing="/var/log/hyprflux-installer/missing-applications.txt"
    if [[ -s "${MOUNT_POINT}${missing}" ]]; then
        tui_error "$(wc -l < "${MOUNT_POINT}${missing}") optional apps are missing. See ${missing}"
    fi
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
    check_network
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
    prepare_installation   # Bounded signing-key check before pacstrap
    step_base_install
    step_configure_system
    step_install_hyprflux
    step_cleanup_reboot
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi

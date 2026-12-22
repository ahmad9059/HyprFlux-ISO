#!/bin/bash
# ============================================================================
# lib/common.sh -- Shared installer utilities
# ============================================================================
# Provides validation, detection, and error handling used throughout the
# installer. Requires tui.sh to be sourced first (for log_* functions).
# ============================================================================

# Guard against double-sourcing
[[ -n "${_COMMON_SH_LOADED:-}" ]] && return 0
_COMMON_SH_LOADED=1

# ============================================================================
# Constants
# ============================================================================
MOUNT_POINT="/mnt/archinstall"

# Installer variables -- defaults only if not already set by the main script.
# The main installer (hyprflux-install.sh) declares these with proper defaults.
: "${INSTALL_TIMEZONE:=}"
: "${INSTALL_USERNAME:=}"
: "${INSTALL_PASSWORD:=}"
: "${INSTALL_DISK:=}"
: "${INSTALL_BOOT_MODE:=}"
: "${INSTALL_DRIVERS:=}"

# ============================================================================
# Error Handling
# ============================================================================

# Fatal error -- show the reason and the end of the failing log, then open a
# shell for debugging.
die() {
    local failed_log="${PROGRESS_LOG:-${LAST_STAGE_LOG:-}}" line
    local -a details=("$@")
    log_error "$@"
    stop_progress 2>/dev/null || true
    if [[ -s "$failed_log" && "$*" != *"Full log"* ]]; then
        details+=("")
        while IFS= read -r line; do details+=("$line"); done \
            < <(tail -n 8 "$failed_log" | sed -E 's/\x1b[[(][0-9;?]*[A-Za-z]//g' | tr -d '\000-\010\013-\037\177')
    fi
    INSTALL_PASSWORD=""
    TUI_STEP=""
    tui_screen "${RED}Installation failed" "${details[@]}" "" \
        "Logs   ${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}" \
        "Retry  bash ~/hyprflux-install.sh"
    tui_draw
    printf '\n%s' "${ANSI_SHOW_CURSOR}"

    # Drop to a subshell (not exec) so EXIT traps can still fire
    bash || true
    exit 1
}

# ============================================================================
# Validation
# ============================================================================

# Username: starts with lowercase letter, lowercase + digits + underscore/hyphen, max 32.
# "root" and any existing system account are rejected — useradd would fail
# or hijack an existing account (nobody, dbus, uuidd, ...).
validate_username() {
    local name="$1"
    [[ "$name" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || return 1
    [[ "$name" == "root" ]] && return 1
    id "$name" &>/dev/null && return 1
    return 0
}

# Password: at least 1 character (we don't enforce complexity -- user's choice).
# Colons are rejected: chpasswd uses 'user:password' framing, so a ':' in the
# password would silently truncate it and the login would never work.
validate_password() {
    local pass="$1"
    [[ -n "$pass" && "$pass" != *:* && "$pass" != *$'\n'* && "$pass" != *$'\r'* ]]
}

cancel_installation() {
    INSTALL_PASSWORD=""
    log_warn "Installation cancelled."
    TUI_STEP=""
    tui_screen "Installation cancelled" "Start again: bash ~/hyprflux-install.sh"
    tui_draw
    exit 0
}

# Format an elapsed duration in seconds for installer status screens.
format_duration() {
    local total="${1:-0}" hours minutes seconds
    [[ "$total" =~ ^[0-9]+$ ]] || total=0
    hours=$(( total / 3600 ))
    minutes=$(( (total % 3600) / 60 ))
    seconds=$(( total % 60 ))
    if (( hours > 0 )); then
        printf '%dh %02dm %02ds' "$hours" "$minutes" "$seconds"
    elif (( minutes > 0 )); then
        printf '%dm %02ds' "$minutes" "$seconds"
    else
        printf '%ds' "$seconds"
    fi
}

# ============================================================================
# Boot Mode Detection
# ============================================================================

detect_boot_mode() {
    if [[ -d /sys/firmware/efi ]]; then
        echo "uefi"
    else
        echo "bios"
    fi
}

check_platform() {
    [[ "$(uname -m)" == x86_64 ]] || { echo 'Only x86_64 CPUs are supported.' >&2; return 1; }
    if [[ -r /sys/firmware/efi/fw_platform_size ]] && [[ $(</sys/firmware/efi/fw_platform_size) != 64 ]]; then
        echo '32-bit UEFI is unsupported; use 64-bit UEFI or legacy BIOS.' >&2
        return 1
    fi
    local variable enabled
    for variable in /sys/firmware/efi/efivars/SecureBoot-*; do
        [[ -r "$variable" ]] || continue
        enabled=$(od -An -t u1 -j 4 -N 1 "$variable") || return 1
        if [[ "${enabled//[[:space:]]/}" == 1 ]]; then
            echo 'Disable Secure Boot before installing the unsigned target bootloader.' >&2
            return 1
        fi
    done
    return 0
}

# ============================================================================
# Hardware Detection
# ============================================================================

# Graphics drivers this computer needs, in the names the ISO build uses: any of
# "nvidia" (or "nouveau"), "amd" and "intel". Laptops often need two.
detect_drivers() {
    local pci="${1:-/sys/bus/pci/devices}" card id nvidia="" amd="" intel=""
    for card in "$pci"/*; do
        [[ "$(cat "$card/class" 2>/dev/null)" == 0x03* ]] || continue
        case "$(cat "$card/vendor")" in
            0x10de)
                # NVIDIA's driver starts at Turing (GTX 16, RTX 20), whose
                # device numbers start at 1e00. One older card needs Nouveau
                # for all of them.
                id=$(cat "$card/device")
                if (( id < 0x1e00 )); then nvidia=nouveau; else nvidia="${nvidia:-nvidia}"; fi ;;
            0x1002) amd=amd ;;
            0x8086) intel=intel ;;
        esac
    done
    echo $nvidia $amd $intel
}

# ============================================================================
# Disk Helpers
# ============================================================================

# Get partition prefix (nvme/mmcblk use "p" separator, sd* don't)
# Example: /dev/nvme0n1 -> /dev/nvme0n1p
#          /dev/sda     -> /dev/sda
get_part_prefix() {
    local disk="$1"
    if [[ "$disk" =~ [0-9]$ ]]; then
        echo "${disk}p"
    else
        echo "${disk}"
    fi
}

# Never infer disk parents by trimming digits: that corrupts nvme/mmc names
# and cannot represent device-mapper stacks. Reject mounted, read-only and
# live-media disks before destructive operations.
disk_is_installable() {
    local disk="$1" source ancestor mountpoint mounts topology node kind ancestors
    [[ -b "$disk" ]] || return 1
    [[ "$(lsblk -dnro TYPE "$disk")" == disk ]] || return 1
    [[ "$(lsblk -dnro RO "$disk")" == 0 ]] || return 1
    mounts=$(lsblk -nr -o MOUNTPOINTS "$disk") || return 1
    [[ -z "${mounts//[[:space:]]/}" ]] || return 1
    topology=$(lsblk -nrpo NAME,TYPE "$disk") || return 1
    [[ -n "$topology" ]] || return 1
    while read -r node kind; do
        # Unmounted crypt/LVM/RAID holders are not an unused physical disk.
        [[ -n "$node" && ( "$kind" == disk || "$kind" == part ) ]] || return 1
    done <<< "$topology"
    for mountpoint in /run/archiso/bootmnt /run/archiso/img_dev; do
        if ! source=$(findmnt -nro SOURCE --mountpoint "$mountpoint" 2>/dev/null); then
            # A mounted live filesystem that cannot be inspected is unsafe.
            mountpoint -q "$mountpoint" && return 1
            continue
        fi
        ancestors=$(lsblk -snrpo NAME "${source%%\[*}" 2>/dev/null) || return 1
        [[ -n "$ancestors" ]] || return 1
        while IFS= read -r ancestor; do
            [[ "$ancestor" != "$disk" ]] || return 1
        done <<< "$ancestors"
    done
    return 0
}

parent_disk() {
    local source="${1%%\[*}" disks topology
    topology=$(lsblk -snrpo NAME,TYPE "$source") || return 1
    disks=$(awk '
        $2 != "disk" && $2 != "part" { invalid=1 }
        $2 == "disk" { print $1 }
        END { if (invalid) exit 1 }
    ' <<< "$topology") || return 1
    [[ -n "$disks" && "$disks" != *$'\n'* ]] || return 1
    printf '%s\n' "$disks"
}

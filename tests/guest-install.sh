#!/bin/bash
# TEST VM ONLY. This file is never copied into the production live filesystem.
set -euo pipefail
[[ "${1:-}" == "" || "${1:-}" == --resume ]] || exit 96
diagnose_test_network() {
    local target="$1" host
    echo HYPRFLUX_NETWORK_CONTEXT_BEGIN
    date -u
    echo 'Live resolver:'
    cat /etc/resolv.conf
    echo 'Target resolver:'
    cat "$target/etc/resolv.conf" || true
    for host in geo.mirror.pkgbuild.com mirrors.mit.edu mirror.rackspace.com; do
        echo "Live DNS: $host"
        timeout 6 getent ahostsv4 "$host" || echo 'Live DNS lookup failed'
        echo "Chroot DNS: $host"
        if [[ -x "$target/usr/bin/getent" ]]; then
            timeout 6 arch-chroot "$target" getent ahostsv4 "$host" || echo 'Chroot DNS lookup failed'
        else
            echo 'Chroot DNS probe skipped: base system not installed yet'
        fi
    done
    echo 'Live HTTPS:'
    curl --fail --silent --show-error --location --connect-timeout 5 --max-time 12 \
        -o /dev/null -w 'HTTP=%{http_code} DNS=%{time_namelookup} total=%{time_total}\n' \
        https://geo.mirror.pkgbuild.com/core/os/x86_64/core.db || true
    echo 'Chroot HTTPS:'
    if [[ -x "$target/usr/bin/curl" ]]; then
        timeout 15 arch-chroot "$target" curl --fail --silent --show-error --location \
        --connect-timeout 5 --max-time 12 -o /dev/null \
        -w 'HTTP=%{http_code} DNS=%{time_namelookup} total=%{time_total}\n' \
        https://geo.mirror.pkgbuild.com/core/os/x86_64/core.db || true
    else
        echo 'Chroot HTTPS probe skipped: base system not installed yet'
    fi
    echo HYPRFLUX_NETWORK_CONTEXT_END
}
test_exit() {
    local rc=$?
    if (( rc != 0 )); then
        if [[ -n "${_TEST_VM_CONFIRMED:-}" ]]; then
            # The host stops QEMU as soon as it sees the failure marker. Flush
            # guest lock-file removals and filesystem metadata BEFORE that.
            sync || true
            local target="${MOUNT_POINT:-/mnt/archinstall}"
            if mountpoint -q "$target"; then
                diagnose_test_network "$target" || true
                mkdir -p "$target/var/log/hyprflux-installer/failed-live" \
                    && cp -a "${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}/." \
                        "$target/var/log/hyprflux-installer/failed-live/" || true
                umount -R "$target" || echo 'WARNING: failed to unmount test target during error cleanup'
            fi
            if [[ -n "${SWAP_PART:-}" ]]; then swapoff "$SWAP_PART" || true; fi
            sync || true
        fi
        echo "HYPRFLUX_TEST_FAILED preflight-or-install-exit=$rc"
    fi
}
trap test_exit EXIT
[[ $(systemd-detect-virt) == qemu || $(systemd-detect-virt) == kvm ]] || exit 90
grep -q 'hyprflux.test=1' /proc/cmdline || exit 93
disk=$(sed -n 's/.*hyprflux.testdisk=\([^ ]*\).*/\1/p' /proc/cmdline)
[[ "$disk" == vda || "$disk" == sda || "$disk" == nvme0n1 ]] || exit 91
disk="/dev/$disk"
[[ -b "$disk" && $(lsblk -dnro SIZE "$disk") == 40G ]] || exit 92
[[ $(lsblk -dnro TYPE | grep -c '^disk$') == 1 ]] || exit 94
test_swap=$(sed -n 's/.*hyprflux.testswap=\([^ ]*\).*/\1/p' /proc/cmdline)
[[ "$test_swap" =~ ^[0-8]$ ]] || exit 95
test_profile=$(sed -n 's/.*hyprflux.profile=\([^ ]*\).*/\1/p' /proc/cmdline)
[[ "$test_profile" == desktop || "$test_profile" == full ]] || exit 97
_TEST_VM_CONFIRMED=1

if [[ "${HYPRFLUX_TEST_EMBEDDED:-0}" == 1 ]]; then
    echo '==> Testing the ISO embedded installer at /root/hyprflux-install.sh'
    source /root/hyprflux-install.sh
else
    cp -a /run/hyprflux-source/airootfs/root /root/hyprflux-test
    source /root/hyprflux-test/hyprflux-install.sh
fi
# tui.sh installs its own EXIT trap; restore the test cleanup after sourcing it.
trap test_exit EXIT
trap 'echo "ERROR: installation command failed at line $LINENO"; exit 1' ERR
show_banner() { :; }
set_status() { echo "==> $*"; }
tui_wait() { :; }
start_progress() {
    INSTALL_LOG_DIR=/var/log/hyprflux-installer
    mkdir -p "$INSTALL_LOG_DIR"
    PROGRESS_LOG="$INSTALL_LOG_DIR/automated-install.log"
    if [[ -z "${_TEST_LOG_TAIL_PID:-}" ]]; then
        touch "$PROGRESS_LOG"
        tail --pid=$$ -n 0 -F "$PROGRESS_LOG" &
        _TEST_LOG_TAIL_PID=$!
    fi
    printf '==> %s\n' "$*"
}
stop_progress() { :; }
die() { echo "ERROR: $*"; tail -80 "$PROGRESS_LOG"; exit 1; }
cancel_installation() { echo 'ERROR: automated installation cancelled'; exit 1; }
tui_menu() {
    if [[ "$1" == 'Choose an application profile:' ]]; then
        if [[ "$test_profile" == desktop ]]; then
            printf '%s\n' 'Desktop (recommended; smaller and faster)'
        else
            printf '%s\n' 'Full application bundle'
        fi
    else
        echo "$disk (40G) QEMU test disk"
    fi
}
tui_input() { if [[ "$1" == 'Swap size'* ]]; then echo "$test_swap"; else echo yes; fi; }
tui_yesno() { (( test_swap > 0 )); }
tui_spinner() { shift; "$@"; }
tui_success_box() { echo "$*"; }
tui_warning_box() { echo "$*"; }
tui_error() { echo "ERROR: $*"; }

copy_test_package_cache() {
    local source="$1" destination="$2" package copied=0
    mkdir -p "$destination"
    for package in "$source"/*.pkg.tar.zst "$source"/*.pkg.tar.xz \
        "$source"/*.pkg.tar.zst.sig "$source"/*.pkg.tar.xz.sig; do
        [[ -f "$package" && ! -L "$package" ]] || continue
        [[ ! -e "$destination/${package##*/}" && ! -L "$destination/${package##*/}" ]] || continue
        cp --reflink=auto -- "$package" "$destination/" || return 1
        copied=$((copied + 1))
    done
    printf '==> Seeded %s cached package/signature files; pacman will validate them normally.\n' "$copied"
}

seed_test_package_cache() {
    [[ "${HYPRFLUX_TEST_PACKAGE_CACHE:-0}" == 1 ]] || return 0
    mkdir -p /run/hyprflux-pkgcache
    mount -t 9p -o trans=virtio,version=9p2000.L,ro hyprflux-pkgcache /run/hyprflux-pkgcache
    copy_test_package_cache /run/hyprflux-pkgcache "$MOUNT_POINT/var/cache/pacman/pkg"
}

prepare_manual_layout_fixture() {
    # Only called after the VM-only, single 40 GiB disk guards above pass.
    # A separate fixture, not step_disk_auto, exercises pre-existing mounts.
    local prefix root_partition boot_partition attempt
    prefix=$(get_part_prefix "$disk") || return 1
    root_partition="${prefix}2"
    boot_partition="${prefix}1"
    sgdisk -o "$disk" || return 1
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        sgdisk -n 1:0:+512M -t 1:ef00 -c 1:EFI "$disk" || return 1
    else
        sgdisk -n 1:0:+2M -t 1:ef02 -c 1:BIOS "$disk" || return 1
    fi
    sgdisk -n 2:0:0 -t 2:8300 -c 2:Root "$disk" || return 1
    partprobe "$disk" || return 1
    udevadm settle || return 1
    for ((attempt=0; attempt<30; attempt++)); do
        [[ -b "$root_partition" && -b "$boot_partition" ]] && break
        sleep 1
    done
    [[ -b "$root_partition" && -b "$boot_partition" ]] || return 1
    mkfs.ext4 -F "$root_partition" || return 1
    mkdir -p "$MOUNT_POINT" || return 1
    mount -t ext4 "$root_partition" "$MOUNT_POINT" || return 1
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        mkfs.fat -F32 "$boot_partition" || return 1
        mkdir -p "$MOUNT_POINT/boot" || return 1
        mount -t vfat "$boot_partition" "$MOUNT_POINT/boot" || return 1
    fi
}

run_test_manual_layout() {
    echo '==> Testing manual GPT layout validation (automated shell fixture, not human TUI acceptance).'
    read() { :; }
    bash() { prepare_manual_layout_fixture; }
    step_disk_manual
    unset -f read bash
}

INSTALL_TIMEZONE=UTC
[[ "$INSTALL_LOCALE" == en_US.UTF-8 ]] || die 'Installer default locale is not en_US.UTF-8'
INSTALL_KEYMAP=us
INSTALL_HOSTNAME=hyprflux-test
INSTALL_USERNAME=fluxcheck
# Public, disposable VM-only credentials. Never used in a production image.
INSTALL_PASSWORD=hyprflux-test-only
INSTALL_BOOT_MODE=$(detect_boot_mode)
INSTALL_HAS_NVIDIA=no
[[ "$INSTALL_PROFILE" == full ]] || die 'Full application bundle must be the default'
if grep -qw 'hyprflux.offline=1' /proc/cmdline; then
    offline_package_cache_available || die 'Offline install fixture requires the ISO offline package cache'
else
    check_internet || die 'VM network unavailable'
fi
# The disposable VM uses the host RTC. Simulate only the user's acknowledgement;
# run real bounded keyring preflight. Blocked-NTP interaction is a separate test.
confirm_install_clock() { echo '==> Test fixture acknowledges host-supplied VM clock.'; }
INSTALL_START_SECONDS=$SECONDS
if [[ "${1:-}" == --resume ]]; then
    prepare_installation
    # Only recover this harness's known, already-configured test installation.
    # Never rerun partitioning, mkfs, pacstrap, useradd or password setup.
    ROOT_PART=$(lsblk -nrpo NAME,PARTLABEL "$disk" | awk '$2 == "Root" {print $1}')
    EFI_PART=$(lsblk -nrpo NAME,PARTLABEL "$disk" | awk '$2 == "EFI" {print $1}')
    SWAP_PART=$(lsblk -nrpo NAME,PARTLABEL "$disk" | awk '$2 == "Swap" {print $1}')
    [[ -b "$ROOT_PART" && $(blkid -s TYPE -o value "$ROOT_PART") == ext4 ]]
    mkdir -p "$MOUNT_POINT"
    mount -t ext4 "$ROOT_PART" "$MOUNT_POINT"
    grep -Fxq "HYPRFLUX_REF=$HYPRFLUX_REF" "$MOUNT_POINT/etc/hyprflux-install-release"
    arch-chroot "$MOUNT_POINT" id fluxcheck
    if [[ "$INSTALL_BOOT_MODE" == uefi ]]; then
        [[ -b "$EFI_PART" ]]
        mount -t vfat "$EFI_PART" "$MOUNT_POINT/boot"
    fi
    if [[ -n "$SWAP_PART" ]]; then swapon "$SWAP_PART"; fi
    diagnose_test_network "$MOUNT_POINT"
    INSTALL_DISK="$disk"
    cp "$SCRIPT_DIR/lib/configure-initramfs.sh" "$MOUNT_POINT/root/configure-initramfs.sh"
    echo '==> Resuming desktop integration; existing partitions and packages preserved.'
else
    if [[ "${HYPRFLUX_TEST_MANUAL_LAYOUT:-0}" == 1 ]]; then
        run_test_manual_layout
    else
        step_disk_auto
    fi
    prepare_installation
    seed_test_package_cache
    step_base_install
    step_configure_system
    grep -Fxq 'LANG=en_US.UTF-8' "$MOUNT_POINT/etc/locale.conf"
    grep -Eq '^en_US[.]UTF-8[[:space:]]+UTF-8[[:space:]]*$' "$MOUNT_POINT/etc/locale.gen"
    echo HYPRFLUX_DEFAULT_LOCALE_PASS
fi
if [[ "${1:-}" == --resume ]]; then seed_test_package_cache; fi
step_install_hyprflux

[[ $(cat "$MOUNT_POINT/etc/hyprflux-install-profile") == "$INSTALL_PROFILE" ]]
echo "HYPRFLUX_INSTALLED_PROFILE=$INSTALL_PROFILE"
if [[ -s "$MOUNT_POINT/var/log/hyprflux-installer/missing-applications.txt" ]]; then
    echo HYPRFLUX_OPTIONAL_MISSING_BEGIN
    cat "$MOUNT_POINT/var/log/hyprflux-installer/missing-applications.txt"
    echo HYPRFLUX_OPTIONAL_MISSING_END
else
    echo HYPRFLUX_OPTIONAL_MISSING_NONE
fi

# Full-profile package acceptance (test-only, not the production warning policy).
if [[ "$INSTALL_PROFILE" == full ]]; then
    # Release acceptance is stricter than the production optional-app warning:
    # verify both the bulk-fallback set and the advertised extended bundle.
    arch-chroot "$MOUNT_POINT" pacman -Q \
        inxi swww unzip google-chrome cava loupe gnome-system-monitor mousepad mpv-mpris nvtop \
        pacman-contrib qalculate-gtk yt-dlp qt6-5compat npm rclone lazygit github-cli \
        alacritty tldr obs-studio vlc luacheck luarocks obsidian tuned ttf-noto-nerd kdenlive \
        mpvpaper waybar-git visual-studio-code-bin 64gram-desktop-bin vesktop foliate \
        localsend-bin tuxedo-bin claude-code opencode-bin openai-codex-bin freedownloadmanager \
        papirus-icon-theme | tee "$MOUNT_POINT/var/log/hyprflux-installer/full-package-audit.txt"
    echo HYPRFLUX_FULL_PACKAGE_AUDIT_PASS
fi

# Test-only autologin lets us check a real SDDM -> Hyprland session after reboot.
if grep -qw 'hyprflux.virtualaudio=1' /proc/cmdline; then
    touch "$MOUNT_POINT/etc/hyprflux-test-virtual-audio"
fi
mkdir -p "$MOUNT_POINT/etc/sddm.conf.d"
if grep -qw 'hyprflux.passwordlogin=1' /proc/cmdline; then
    touch "$MOUNT_POINT/etc/hyprflux-test-password-login"
else
cat > "$MOUNT_POINT/etc/sddm.conf.d/99-test-autologin.conf" <<'EOF'
[Autologin]
User=fluxcheck
Session=hyprland.desktop
EOF
fi
cp /run/hyprflux-source/tests/guest-verify.sh "$MOUNT_POINT/root/guest-verify.sh"
cp /run/hyprflux-source/tests/guest-desktop-checks.sh "$MOUNT_POINT/root/guest-desktop-checks.sh"
cat > "$MOUNT_POINT/etc/systemd/system/hyprflux-test-verify.service" <<'EOF'
[Unit]
After=display-manager.service
[Service]
Type=oneshot
ExecStart=/bin/bash /root/guest-verify.sh
StandardOutput=tty
StandardError=tty
TTYPath=/dev/ttyS0
[Install]
WantedBy=graphical.target
EOF
arch-chroot "$MOUNT_POINT" systemctl enable hyprflux-test-verify.service
# Exercise production cleanup. Suppress only its confirmation keystroke; the
# actual reboot is executed, with QEMU's -no-reboot stopping the test VM.
read() { return 0; }
systemctl() {
    if [[ "$1" == reboot ]]; then echo HYPRFLUX_TEST_INSTALL_PASS; sleep 1; fi
    command systemctl "$@"
}
step_cleanup_reboot

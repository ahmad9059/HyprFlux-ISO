#!/bin/bash
# ============================================================================
# hyprflux-chroot-wrapper.sh
# ============================================================================
# Runs inside the image chroot while the ISO is built (see build-root.sh).
# Installs the HyprFlux desktop for the account named in $1 from the local
# package repository, without network access.
#
# base-installer and base-dots are subdirectories of the HyprFlux repo. This
# script replaces the interactive base-installer flow and runs its scripts one
# by one, with shims for what a chroot cannot do.
#
# Everything here must be the same on every computer. Hardware-specific setup
# belongs in airootfs/root/lib/configure-hardware.sh.
# ============================================================================
set -uo pipefail
# NOTE: We intentionally do NOT use set -e here.
# Phase A/B scripts may fail (network, AUR, etc.) and we must always
# reach Phase C to enable sddm, even if earlier phases have errors.

TARGET_USER="$1"
TARGET_HOME="/home/${TARGET_USER}"
[[ $EUID -eq 0 && "$TARGET_USER" =~ ^[a-z][a-z0-9_-]{0,31}$ && "$TARGET_USER" != root ]] || exit 1
id "$TARGET_USER" >/dev/null || exit 1
FAILED_COMPONENTS=()
STAGE_RUNNER="$(dirname -- "${BASH_SOURCE[0]}")/hyprflux-run-stage.py"

run_stage() {
    local seconds="$1"
    shift
    python3 "$STAGE_RUNNER" --timeout "$seconds" --kill-after 30 -- "$@"
}

record_missing_applications() {
    local report="$1"
    shift
    if (( $# )); then
        mkdir -p "$(dirname "$report")"
        printf '%s\n' "$@" > "$report"
    else
        rm -f -- "$report"
    fi
}

# Always revoke temporary privileges, including on errors and interrupts.
cleanup_wrapper() {
    # scripts/zsh.sh owns an additional temporary grant. Its EXIT cleanup may
    # be interrupted by stage-tree termination, so the outer owner revokes it too.
    rm -f /etc/sudoers.d/hyprflux-temp /etc/sudoers.d/99-hyprflux-temp
    rm -f /usr/local/bin/chsh /usr/local/bin/gsettings /usr/local/bin/nwg-look
    rm -f /usr/local/bin/mkinitcpio /usr/local/bin/grub-mkconfig /usr/local/bin/grub-install
    rm -f /tmp/hyprflux-module-env.sh
    rm -rf /tmp/hyprflux-dotfiles-backup
    if [[ -n "${STAGE_RUNNER:-}" ]]; then rm -f -- "$STAGE_RUNNER"; fi
}
trap cleanup_wrapper EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

desktop_commands_present() {
    pacman -Q waybar-git wlogout >/dev/null 2>&1 \
        && command -v waybar >/dev/null && command -v wlogout >/dev/null
}

install_waybar_session_service() {
    local home="$1"
    mkdir -p "$home/.config/systemd/user" "$home/.local/bin"
    cat > "$home/.config/systemd/user/hyprflux-waybar.service" <<'WAYBAR_SERVICE_EOF'
[Unit]
Description=HyprFlux Waybar
PartOf=graphical-session.target
StartLimitIntervalSec=30
StartLimitBurst=5

[Service]
Type=simple
ExecStart=/usr/bin/waybar
Restart=on-failure
RestartSec=2
TimeoutStopSec=5
StandardOutput=journal
StandardError=journal
WAYBAR_SERVICE_EOF
    cat > "$home/.local/bin/hyprflux-start-waybar.sh" <<'WAYBAR_START_EOF'
#!/bin/bash
set -euo pipefail
mkdir -p "$HOME/.local/state/hyprflux"
exec >>"$HOME/.local/state/hyprflux/session-start.log" 2>&1
: "${WAYLAND_DISPLAY:?Wayland session required}"
: "${HYPRLAND_INSTANCE_SIGNATURE:?Hyprland session required}"
export XDG_CURRENT_DESKTOP="${XDG_CURRENT_DESKTOP:-Hyprland}"
# Import synchronously: independent Lua exec calls do not establish ordering.
dbus-update-activation-environment --systemd WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP
systemctl --user import-environment WAYLAND_DISPLAY HYPRLAND_INSTANCE_SIGNATURE XDG_CURRENT_DESKTOP
# Finish first-login GTK exports before the bar loads its theme. An XDG
# autostart duplicate may already own the lock, so wait for that copy as well.
timeout --kill-after=2s 60 bash "$HOME/.local/bin/hyprflux-first-boot.sh" \
    || echo '[WARN] First-login setup needs attention; see first-boot.log.'
flock -w 30 "$HOME/.local/state/hyprflux/first-boot.lock" true \
    || echo '[WARN] First-login setup is still running.'
systemctl --user daemon-reload
# An installed unit may never have been loaded on a fresh user manager.
systemctl --user reset-failed hyprflux-waybar.service 2>/dev/null || true
systemctl --user restart hyprflux-waybar.service
WAYBAR_START_EOF
    chmod 755 "$home/.local/bin/hyprflux-start-waybar.sh"
    local startup="$home/.config/hypr/UserConfigs/startup-apps.lua"
    if [[ -f "$startup" ]]; then
        sed -i 's/hl\.exec_cmd("waybar")/-- Waybar is managed by the HyprFlux session launcher./' "$startup"
    fi
}

validate_waybar() {
    local directory="$1"
    python - "$directory" <<'WAYBAR_VALIDATE_EOF'
from pathlib import Path
import sys
import json5

directory = Path(sys.argv[1])
for name in ("config", "Modules", "ModulesWorkspaces", "ModulesCustom", "ModulesGroups", "UserModules"):
    path = directory / name
    try:
        with path.open(encoding="utf-8") as stream:
            json5.load(stream)
    except (OSError, ValueError) as error:
        raise SystemExit(f"[ERROR] Invalid Waybar configuration {path}: {error}")
    print(f"[OK] Waybar JSONC parsed: {path}")
WAYBAR_VALIDATE_EOF
}

validate_dbus_policies() {
    python3 - "${1:-/}" <<'DBUS_VALIDATE_EOF'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

root = Path(sys.argv[1])
for directory in ('usr/share/dbus-1/system.d', 'etc/dbus-1/system.d'):
    for policy in (root / directory).glob('*.conf'):
        try:
            ET.parse(policy)
        except (OSError, ET.ParseError) as error:
            raise SystemExit(f'[ERROR] Invalid system D-Bus policy {policy}: {error}')
print('[OK] System D-Bus policies are well-formed.')
DBUS_VALIDATE_EOF
}

echo "============================================"
echo "  HyprFlux Chroot Wrapper"
echo "============================================"
echo "  User:   ${TARGET_USER}"
echo "============================================"
echo ""

# ============================================================================
# PHASE 0: Install shims and prepare environment
# ============================================================================

echo "==> Phase 0: Setting up chroot environment..."

if ! file -L /usr/bin/systemctl 2>/dev/null | grep -q 'ELF'; then
    echo "    [ERROR] /usr/bin/systemctl is not the real ELF binary; aborting before initramfs generation." >&2
    exit 1
fi

# Never replace /usr/bin/systemctl. mkinitcpio's systemd hook copies that
# executable into the initramfs; copying a shell shim there breaks
# initrd-cleanup.service because systemctl.real is not included in the image.
# Real systemctl detects chroot/offline operation and safely skips runtime work.

# --- chsh shim ---
# Shell is already set via usermod; chsh would hang in chroot due to PAM
cat > /usr/local/bin/chsh << 'CHSH_SHIM'
#!/bin/bash
echo "[shim] chsh stubbed (shell set via usermod)" >&2
exit 0
CHSH_SHIM
chmod +x /usr/local/bin/chsh

# --- gsettings shim ---
# No dbus in chroot; gsettings calls deferred to first-boot
cat > /usr/local/bin/gsettings << 'GSETTINGS_SHIM'
#!/bin/bash
echo "[shim] gsettings stubbed (no dbus in chroot)" >&2
exit 0
GSETTINGS_SHIM
chmod +x /usr/local/bin/gsettings

# --- nwg-look shim ---
# No display in chroot
cat > /usr/local/bin/nwg-look << 'NWGLOOK_SHIM'
#!/bin/bash
echo "[shim] nwg-look stubbed (no display in chroot)" >&2
exit 0
NWGLOOK_SHIM
chmod +x /usr/local/bin/nwg-look

# --- boot shims ---
# The bootloader and the initramfs depend on the computer: the installer makes
# both. Probing disks here would also inspect the build host.
for command in mkinitcpio grub-mkconfig grub-install; do
    printf '#!/bin/bash\necho "[shim] %s is run by the installer" >&2\n' "$command" > "/usr/local/bin/$command"
    chmod +x "/usr/local/bin/$command"
done

# --- Temporary FULL passwordless sudo (removed at cleanup) ---
echo "${TARGET_USER} ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/hyprflux-temp
chmod 440 /etc/sudoers.d/hyprflux-temp

# pacman can execute package hooks as root. Never grant it permanent NOPASSWD.
rm -f /etc/sudoers.d/hyprflux-pacman
visudo -cf /etc/sudoers.d/hyprflux-temp || exit 1

pacman -Sy --noconfirm || exit 1
# Later updates use prebuilt AUR packages from this repository.
pacman -S --needed --noconfirm chaotic-keyring chaotic-mirrorlist || exit 1
pacman -S --needed --noconfirm hyprland hypridle hyprlock sddm mesa \
    kitty foot rofi swaync networkmanager pipewire pipewire-audio pipewire-pulse pipewire-alsa pipewire-jack wireplumber sof-firmware \
    xdg-desktop-portal-hyprland xdg-desktop-portal-gtk polkit hyprpolkitagent \
    xorg-xwayland zsh \
    firefox chromium google-chrome thunar tumbler thunar-archive-plugin thunar-volman file-roller \
    network-manager-applet power-profiles-daemon wireless-regdb bluez bluez-utils blueman \
    wl-clipboard cliphist grim slurp hyprpicker swappy imagemagick jq \
    pamixer pavucontrol playerctl brightnessctl nwg-look nwg-displays \
    python-requests python-pyquery python-json5 xdg-user-dirs xdg-utils gvfs gvfs-mtp \
    qt5ct qt6ct kvantum kvantum-qt5 tmux neovim fzf ripgrep fd lsd bat zoxide btop fastfetch yazi yad \
    adwaita-fonts gsettings-desktop-schemas dconf papirus-icon-theme noto-fonts noto-fonts-emoji noto-fonts-cjk ttf-jetbrains-mono-nerd \
    otf-font-awesome mpv plymouth bc libspng \
    || { echo '[ERROR] Essential desktop package transaction failed.'; exit 1; }

# zsh.sh in Phase A installs zsh; we set the shell after that runs.
# Here we ensure at minimum /bin/bash is set so 'su -' works reliably.
usermod -s /bin/bash "${TARGET_USER}" 2>/dev/null || true

echo "    Shims installed."

# Stage cached assets before Phase A: oh-my-zsh, icons, and local git mirrors
# make the install fast and independent of flaky GitHub/CDN connectivity.
ASSET_ROOT=/opt/hyprflux/assets
GIT_CONFIG_FILE=/tmp/hyprflux-gitconfig
: > "$GIT_CONFIG_FILE"
mkdir -p "${TARGET_HOME}"
if [[ -d "$ASSET_ROOT" ]]; then
    chown -R "${TARGET_USER}:${TARGET_USER}" "$ASSET_ROOT"
    if [[ -d "$ASSET_ROOT/icons" ]]; then
        mkdir -p "${TARGET_HOME}/.local/share/icons/apps"
        cp -a "$ASSET_ROOT/icons/." "${TARGET_HOME}/.local/share/icons/apps/"
        chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.local"
    fi
    if [[ -d "$ASSET_ROOT/oh-my-zsh" && ! -e "${TARGET_HOME}/.oh-my-zsh" ]]; then
        cp -a "$ASSET_ROOT/oh-my-zsh" "${TARGET_HOME}/.oh-my-zsh"
        chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.oh-my-zsh"
    fi
    if [[ -d "$ASSET_ROOT/nvim-data/lazy" && ! -e "${TARGET_HOME}/.local/share/nvim" ]]; then
        mkdir -p "${TARGET_HOME}/.local/share"
        cp -a "$ASSET_ROOT/nvim-data" "${TARGET_HOME}/.local/share/nvim"
        rm -f "${TARGET_HOME}/.local/share/nvim/.hyprflux-complete" \
            "${TARGET_HOME}/.local/share/nvim/.hyprflux-source-revision"
        chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.local/share/nvim"
    fi
    for entry in \
        "nvim.git|https://github.com/ahmad9059/nvim" \
        "tmuxifier.git|https://github.com/jimeh/tmuxifier.git" \
        "tpm.git|https://github.com/tmux-plugins/tpm" \
        "dracula-tmux.git|https://git::@github.com/dracula/tmux" \
        "vim-tmux-navigator.git|https://git::@github.com/christoomey/vim-tmux-navigator" \
        "tmux-resurrect.git|https://git::@github.com/tmux-plugins/tmux-resurrect" \
        "AgentsTmux.git|https://git::@github.com/ahmad9059/AgentsTmux"; do
        repo="${entry%%|*}"
        url="${entry#*|}"
        if [[ -d "$ASSET_ROOT/git/$repo/objects" ]]; then
            printf '[url "%s"]\n\tinsteadOf = %s\n' "$ASSET_ROOT/git/$repo" "$url" >> "$GIT_CONFIG_FILE"
        fi
    done
fi

# ============================================================================
# PHASE A: Run base-installer install scripts
# ============================================================================

HYPRFLUX_DIR="${TARGET_HOME}/HyprFlux"  # merged repo root
ARCH_HYPR_DIR="${HYPRFLUX_DIR}/base-installer"  # merged into HyprFlux repo
INSTALL_SCRIPTS="${ARCH_HYPR_DIR}/install-scripts"

echo ""
echo "==> Phase A: base-installer components"
echo ""

# Helper function to run an install script as the target user.
# Uses -s /bin/bash explicitly so it works before zsh is installed.
run_as_user() {
    local script="$1"
    local script_name stage_seconds=2400 stage_status
    script_name=$(basename "$script")

    if [[ ! -f "$script" ]]; then
        echo "    [WARN] ${script_name} (not found)"
        FAILED_COMPONENTS+=("$script_name")
        return 0
    fi

    echo "    Running ${script_name}..."
    # A much larger bundle than the ordinary components.
    [[ "$script_name" == 01-hypr-pkgs.sh ]] && stage_seconds=7200
    if run_stage "$stage_seconds" su - "${TARGET_USER}" -s /bin/bash -c "
        export HOME=\"${TARGET_HOME}\"
        export PATH=\"/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin\"
        # Several upstream scripts use set -e with tput during initialization.
        # A batch chroot may inherit TERM=dumb, making them exit without a log.
        export TERM=xterm-256color
        export HYPRFLUX_LOGS_DIR=\"${TARGET_HOME}/HyprFlux/logs\"
        cd \"${ARCH_HYPR_DIR}\" 2>/dev/null || cd \"\$HOME\"
        bash \"${script}\"
    " </dev/null; then
        return 0
    else
        stage_status=$?
        if (( stage_status == 124 || stage_status == 125 || stage_status >= 128 )); then
            echo "    [ERROR] ${script_name} timed out or was interrupted; descendants stopped. Aborting installation."
            exit "$stage_status"
        fi
        echo "    [WARN] ${script_name} had issues (continuing)"
        FAILED_COMPONENTS+=("$script_name")
        return 0
    fi
}

# Ensure unified log dir exists and is writable by the target user
mkdir -p "${TARGET_HOME}/HyprFlux/logs/installer"
chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/HyprFlux/logs"

# Inject HyprFlux's own zsh.sh over the base one (same as base-installer
# install.sh does). Official packages and direct AUR builds suffice for the
# ISO profiles; do not run the optional third-party repository bootstrap here.
cp "${HYPRFLUX_DIR}/scripts/zsh.sh" "${INSTALL_SCRIPTS}/zsh.sh" 2>/dev/null || true
chmod +x "${INSTALL_SCRIPTS}/zsh.sh" 2>/dev/null || true
# Upstream Global_functions enables `set -e`, which aborts whole component
# scripts on a single optional package/network failure. Remove it so failures
# are reported and processing continues; the wrapper validates the final state.
if [[ -f "${INSTALL_SCRIPTS}/Global_functions.sh" ]]; then
    sed -i '/^[[:space:]]*set -e[[:space:]]*$/d' "${INSTALL_SCRIPTS}/Global_functions.sh"
    # AUR packages are in the local repository as well.
    sed -i 's|^ISAUR=.*|ISAUR="sudo pacman"|' "${INSTALL_SCRIPTS}/Global_functions.sh"
fi

# A1: Base packages
echo "[A1] Installing base packages..."
run_as_user "${INSTALL_SCRIPTS}/00-base.sh"

# A2: Pacman configuration
echo "[A2] Configuring pacman..."
run_as_user "${INSTALL_SCRIPTS}/pacman.sh"

# A3: AUR helper for the user's own later installations
echo "[A3] Installing yay..."
pacman -S --needed --noconfirm yay-bin || exit 1

# A4: Hyprland packages
echo "[A4] Installing Hyprland ecosystem packages..."
pacman -S --needed --noconfirm waybar-git wlogout || exit 1
desktop_commands_present || exit 1
run_as_user "${INSTALL_SCRIPTS}/01-hypr-pkgs.sh"

# A4b: build-root.sh refuses an image with missing applications.
AUR_MISSING=()
for package in mpvpaper waybar-git visual-studio-code-bin 64gram-desktop-bin vesktop \
    foliate localsend-bin tuxedo-bin claude-code opencode-bin openai-codex-bin freedownloadmanager; do
    pacman -Q "$package" >/dev/null 2>&1 || AUR_MISSING+=("$package")
done
record_missing_applications /var/log/hyprflux-installer/missing-applications.txt "${AUR_MISSING[@]}"
echo full > /etc/hyprflux-install-profile

# A5: PipeWire audio
echo "[A5] Installing PipeWire audio stack..."
pacman -Q pipewire pipewire-audio pipewire-alsa pipewire-pulse wireplumber sof-firmware >/dev/null
echo '    Required audio packages verified; user-service activation is deferred to first login.'

# A6: Fonts
echo "[A6] Installing fonts..."
run_as_user "${INSTALL_SCRIPTS}/fonts.sh"

# A7: Hyprland compositor
echo "[A7] Installing Hyprland compositor..."
run_as_user "${INSTALL_SCRIPTS}/hyprland.sh"

# A8: Bluetooth
echo "[A8] Installing Bluetooth support..."
run_as_user "${INSTALL_SCRIPTS}/bluetooth.sh"

# A9: SDDM display manager
echo "[A9] Installing SDDM..."
run_as_user "${INSTALL_SCRIPTS}/sddm.sh"

# A11: Zsh + Oh My Zsh
echo "[A11] Installing Zsh + Oh My Zsh..."
run_as_user "${INSTALL_SCRIPTS}/zsh.sh"

# A12: Thunar file manager
echo "[A12] Installing Thunar file manager..."
run_as_user "${INSTALL_SCRIPTS}/thunar.sh"

# A13: XDG Desktop Portal for Hyprland
echo "[A13] Installing xdg-desktop-portal-hyprland..."
run_as_user "${INSTALL_SCRIPTS}/xdph.sh"

# A15: Dotfiles (verifies merged base-dots; config deployed once by module 02)
echo "[A15] Installing Hyprland dotfiles..."
run_as_user "${INSTALL_SCRIPTS}/dotfiles-main.sh"

echo ""
echo "    Phase A complete."

# ============================================================================
# PHASE B: Run HyprFlux dotsSetup modules
# ============================================================================

HYPRFLUX_DIR="${TARGET_HOME}/HyprFlux"

echo ""
echo "==> Phase B: HyprFlux dotfiles modules"
echo ""

# --- Create config environment file for modules ---
# HyprFlux modules expect certain variables from dotsSetup.sh
wallpaper_repo_for_target="https://github.com/ahmad9059/wallpapers-bank"
if [[ -d /opt/hyprflux/wallpapers.git/objects ]]; then
    chown -R "${TARGET_USER}:${TARGET_USER}" /opt/hyprflux/wallpapers.git
    wallpaper_repo_for_target="/opt/hyprflux/wallpapers.git"
fi
CONFIG_ENV_FILE="/tmp/hyprflux-module-env.sh"
cat > "${CONFIG_ENV_FILE}" << MODULE_ENV_EOF
export HYPRFLUX_ISO_MODE=1
export HYPRFLUX_DIR="${HYPRFLUX_DIR}"
# modules/expect these from dotsSetup.sh — REPO_DIR is the merged repo root
export REPO_DIR="${HYPRFLUX_DIR}"
export SDDM_THEME_NAME="HyprFlux-sddm-theme"
export SDDM_THEME_SOURCE="${HYPRFLUX_DIR}/utilities/HyprFlux-sddm-theme"
export SDDM_THEME_DEST="/usr/share/sddm/themes/HyprFlux-sddm-theme"
export SDDM_CONF="/etc/sddm.conf"
export GRUB_THEME_ARCHIVE="${HYPRFLUX_DIR}/utilities/HyprFlux-1080p.tar.xz"
export GRUB_THEME_DIR="/tmp/hyprflux-grub"
export PLYMOUTH_THEME_ARCHIVE="${HYPRFLUX_DIR}/utilities/hyprflux-plymouth.tar.xz"
export PLYMOUTH_THEME_DIR="/tmp/hyprflux-plymouth"
export PLYMOUTH_THEME_NAME="hyprflux"
export GTK_THEME="HyprFlux-Compact"
export ICON_THEME="Papirus-Dark"
export CURSOR_THEME="Future-black Cursors"
export CURSOR_SIZE=24
export FONT_NAME="Adwaita Sans 11"
export TERMINAL="kitty"
export BROWSER="google-chrome-stable"
export WALLPAPER_REPO="${wallpaper_repo_for_target}"
export WALLPAPER_DIR="${TARGET_HOME}/Pictures/wallpapers"
export BACKUP_DIR="/tmp/hyprflux-dotfiles-backup"
export NVIM_CONFIG_DIR="${TARGET_HOME}/.config/nvim"
export REPO_URL_NVIM="https://github.com/ahmad9059/nvim"
export TMUXIFIER_REPO="https://github.com/jimeh/tmuxifier.git"
export BIBATA_CURSOR_ARCHIVE="${HYPRFLUX_DIR}/utilities/Bibata-Modern-Classic.tar.xz"
export DESKTOP_DIR="${TARGET_HOME}/.local/share/applications"
export ICON_DIR="${TARGET_HOME}/.local/share/icons/apps"
export WEBAPPS_CONF="${HYPRFLUX_DIR}/config/webapps.conf"
export WAYBAR_STYLE_TARGET="${TARGET_HOME}/.config/waybar/style.css"
export WAYBAR_LAYOUT_TARGET="${TARGET_HOME}/.config/waybar/config"
export CUSTOM_WAYBAR_STYLE="${TARGET_HOME}/.config/waybar/style/HyprFlux-Default.css"
export CUSTOM_WAYBAR_LAYOUT="${TARGET_HOME}/.config/waybar/configs/HyprFlux-Default-Laptop"
export BIBATA_CURSOR_URL="https://github.com/LOSEARDES77/Bibata-Cursor-hyprcursor/releases/download/1.0/hypr_Bibata-Modern-Classic.tar.gz"
MODULE_ENV_EOF

# Run modules in order
if [[ -d "${HYPRFLUX_DIR}/modules" ]]; then
    for module in "${HYPRFLUX_DIR}"/modules/[0-9]*.sh; do
        [[ ! -f "$module" ]] && continue
        # Detects the graphics card and sensors: the installer runs it.
        [[ "$module" == */16-hardware-detect.sh ]] && continue
        module_name=$(basename "$module")
        module_script="$module"
        # The pinned Neovim config is cloned now from the local cache; Lazy,
        # base46 and all plugin repositories are already staged offline, so
        # skip the network plugin-bootstrap command in chroot.
        if [[ "$module_name" == 03-neovim.sh ]]; then
            module_script="/tmp/hyprflux-${module_name}"
            cp "$module" "$module_script"
            python3 - "$module_script" <<'PATCH_NVIM_EOF'
from pathlib import Path
import sys
path = Path(sys.argv[1])
patched = []
for line in path.read_text().splitlines(keepends=True):
    if 'nvim --headless' in line:
        indent = line[:len(line) - len(line.lstrip())]
        line = indent + '# chroot: nvim plugin data already staged offline\n'
    patched.append(line)
path.write_text("".join(patched))
PATCH_NVIM_EOF
        fi
        
        echo "    [B] ${module_name}..."
        # A separate strict Bash process preserves errexit even though the
        # parent collects failures. Never suppress stderr: it is diagnostic.
        run_stage 1200 su - "${TARGET_USER}" -s /bin/bash -c "
            set -e
            export HOME=\"${TARGET_HOME}\"
            export GIT_CONFIG_SYSTEM=\"${GIT_CONFIG_FILE}\"
            source \"${CONFIG_ENV_FILE}\"
            cd \"${HYPRFLUX_DIR}\"
            source lib/common.sh
            source lib/packages.sh
            source lib/git.sh
            source \"${module_script}\"
        " </dev/null || {
            echo "    [WARN] ${module_name} failed; recorded in installation summary."
            FAILED_COMPONENTS+=("$module_name")
        }
    done
else
    echo "    [ERROR] HyprFlux modules directory not found"
    exit 1
fi

echo ""
echo "    Phase B complete."

# Cached repositories/icons copied from the ISO only served the install.
rm -rf /opt/hyprflux/wallpapers.git "$ASSET_ROOT" "$GIT_CONFIG_FILE"

validate_waybar "${TARGET_HOME}/.config/waybar" || exit 1
# Desktop assets/setup belong to the pinned HyprFlux modules. Validate their
# output here; do not patch Foot, recolor icons, or install parallel launchers.
runuser -u "$TARGET_USER" -- env HOME="$TARGET_HOME" foot --check-config || exit 1

# ============================================================================
# PHASE C: Enable system services
# ============================================================================

echo ""
echo "==> Phase C: Enabling system services"

# Now that zsh has been installed by Phase A, switch user shell to zsh
if command -v zsh &>/dev/null; then
    usermod -s "$(command -v zsh)" "${TARGET_USER}" 2>/dev/null \
        && echo "    Shell set to zsh for ${TARGET_USER}." \
        || echo "    [WARN] Could not set zsh shell (non-fatal)"
fi

# Enable display manager and core services
/usr/bin/systemctl enable sddm 2>/dev/null \
    && echo "    sddm enabled." \
    || echo "    [WARN] Could not enable sddm"

/usr/bin/systemctl enable bluetooth 2>/dev/null \
    && echo "    bluetooth enabled." \
    || echo "    [WARN] Could not enable bluetooth (non-fatal)"

/usr/bin/systemctl enable NetworkManager 2>/dev/null \
    && echo "    NetworkManager enabled." \
    || true  # Already enabled in Step 9 -- not critical here

# Set graphical target as default (needed for SDDM to auto-start)
/usr/bin/systemctl set-default graphical.target 2>/dev/null \
    && echo "    Default target set to graphical." \
    || echo "    [WARN] Could not set graphical target"

echo "    Services enabled."

# ============================================================================
# PHASE D: Create first-boot fixup service
# ============================================================================

echo ""
echo "==> Phase D: Creating first-boot fixup"

# Create autostart directory
mkdir -p "${TARGET_HOME}/.config/autostart"
mkdir -p "${TARGET_HOME}/.local/bin"

# Create autostart desktop entry
cat > "${TARGET_HOME}/.config/autostart/hyprflux-first-boot.desktop" << DESKTOP_EOF
[Desktop Entry]
Type=Application
Name=HyprFlux First Boot Setup
Exec=${TARGET_HOME}/.local/bin/hyprflux-first-boot.sh
Terminal=false
X-GNOME-Autostart-enabled=true
DESKTOP_EOF

# Create first-boot script
cat > "${TARGET_HOME}/.local/bin/hyprflux-first-boot.sh" << 'FIRSTBOOT_EOF'
#!/bin/bash
# HyprFlux first-boot fixup
# Applies settings that couldn't be configured in chroot (no dbus)

MARKER="$HOME/.config/hyprflux-first-boot-done"
mkdir -p "$HOME/.local/state/hyprflux"
exec 9>"$HOME/.local/state/hyprflux/first-boot.lock"
flock -n 9 || exit 0
exec >>"$HOME/.local/state/hyprflux/first-boot.log" 2>&1
session_pending=0

# Only run once
if [[ -f "$MARKER" ]]; then
    exit 0
fi

# Wait for desktop to initialize
sleep 3

# Apply GTK theme via gsettings
if command -v gsettings &>/dev/null; then
    gsettings set org.gnome.desktop.interface gtk-theme "HyprFlux-Compact" || session_pending=1
    gsettings set org.gnome.desktop.interface icon-theme "Papirus-Dark" || session_pending=1
    gsettings set org.gnome.desktop.interface cursor-theme "Future-black Cursors" || session_pending=1
    gsettings set org.gnome.desktop.interface cursor-size 24 || session_pending=1
    gsettings set org.gnome.desktop.interface font-name "Adwaita Sans 11" || session_pending=1
    gsettings set org.gnome.desktop.interface color-scheme "prefer-dark" || session_pending=1
fi

# Export the gsettings just applied into GTK config files. Do not use -a:
# that restores a prior nwg-look backup, which a fresh installation lacks.
if command -v nwg-look &>/dev/null; then
    nwg-look -x || session_pending=1
fi

# Apply and persist the default wallpaper on the first desktop login.
# StartupWallpapers.sh restores this saved selection on subsequent logins.
wallpaper_state="$HOME/.local/state/hyprflux/wallpapers.json"
if [[ ! -s "$wallpaper_state" ]] \
    && [[ -f "$HOME/.config/hypr/scripts/hyprflux/wallpaper.py" ]] \
    && [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" && -n "${WAYLAND_DISPLAY:-}" ]] \
    && command -v python3 &>/dev/null; then
    default_wallpaper=""
    for candidate in "$HOME/Pictures/wallpapers/wallpaper-5.jpg" \
        "$HOME/Pictures/wallpapers/wallpaper-1.jpg"; do
        if [[ -f "$candidate" ]]; then
            default_wallpaper="$candidate"
            break
        fi
    done
    if [[ -z "$default_wallpaper" && -d "$HOME/Pictures/wallpapers" ]]; then
        default_wallpaper=$(find "$HOME/Pictures/wallpapers" -maxdepth 1 -type f \
            \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \) \
            | sort | head -1 || true)
    fi
    if [[ -n "$default_wallpaper" ]]; then
        if ! PYTHONPATH="$HOME/.config/hypr/scripts" python3 - "$default_wallpaper" <<'WALLPAPER_EOF'
import sys
from pathlib import Path
from hyprflux import wallpaper
wallpaper.apply(Path(sys.argv[1]), wallpaper.focused())
WALLPAPER_EOF
        then
            session_pending=1
        fi
    else
        session_pending=1
    fi
fi

# Enable pipewire user services
systemctl --user enable --now pipewire.socket || session_pending=1
systemctl --user enable --now pipewire-pulse.socket || session_pending=1
systemctl --user enable --now wireplumber.service || session_pending=1

# Resolve the notification icon once so optional-app recovery notices are
# branded like the first-boot completion notification.
success_icon="$HOME/.local/share/icons/hyprflux-first-boot-success.svg"
papirus_icon="/usr/share/icons/Papirus/24x24/actions/dialog-ok-apply.svg"
notification_icon="dialog-ok-apply"
if mkdir -p "$(dirname "$success_icon")" && [[ -r "$papirus_icon" ]] \
    && sed 's/class="ColorScheme-Text"/class="ColorScheme-PositiveText"/g' \
        "$papirus_icon" > "$success_icon"; then
    notification_icon="$success_icon"
fi

# Never compile software or ask for sudo in a graphical autostart process.
if [[ -s /var/log/hyprflux-installer/missing-applications.txt ]]; then
    notify-send --icon="$notification_icon" "HyprFlux" "Optional apps need attention; see /var/log/hyprflux-installer/missing-applications.txt" 2>/dev/null || true
fi

# Optional application recovery must not prevent session settings completing.
# Do not grant permanent root privileges to make unattended AUR installs work.
if [ "$session_pending" -eq 0 ]; then
    mkdir -p "$(dirname "$MARKER")"
    touch "$MARKER"
    rm -f "$HOME/.config/autostart/hyprflux-first-boot.desktop"
    notify-send --icon="$notification_icon" "HyprFlux" "First-boot setup complete!" 2>/dev/null || true
else
    notify-send --icon="$notification_icon" "HyprFlux" "Session setup will retry next login; see ~/.local/state/hyprflux/first-boot.log" 2>/dev/null || true
fi
FIRSTBOOT_EOF

chmod +x "${TARGET_HOME}/.local/bin/hyprflux-first-boot.sh"
install_waybar_session_service "$TARGET_HOME"

# Hyprland does not process XDG autostart entries by itself. Launch explicitly;
# the script's flock and completion marker make duplicate launches harmless.
if [[ -f "${TARGET_HOME}/.config/hypr/hyprland.lua" ]]; then
    cat >> "${TARGET_HOME}/.config/hypr/hyprland.lua" <<'LUA_EOF'

-- HyprFlux ISO: deferred desktop-session settings
hl.on("hyprland.start", function()
    hl.exec_cmd(os.getenv("HOME") .. "/.local/bin/hyprflux-start-waybar.sh")
end)
LUA_EOF
    printf '\nhl.config({ input = { kb_layout = "us", kb_variant = "" } })\n' >> "${TARGET_HOME}/.config/hypr/hyprland.lua"
fi

# Fix ownership
chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.config" 2>/dev/null || true
chown -R "${TARGET_USER}:${TARGET_USER}" "${TARGET_HOME}/.local" 2>/dev/null || true

echo "    First-boot fixup created."

# ============================================================================
# CLEANUP
# ============================================================================

echo ""
echo "==> Cleanup"

# Revoke installation-only privileges; no passwordless pacman rule remains.
rm -f /etc/sudoers.d/hyprflux-temp

# Remove shim scripts
rm -f /usr/local/bin/chsh
rm -f /usr/local/bin/gsettings
rm -f /usr/local/bin/nwg-look
rm -f /usr/local/bin/mkinitcpio /usr/local/bin/grub-mkconfig /usr/local/bin/grub-install
rm -f "${CONFIG_ENV_FILE}" /tmp/hyprflux-03-neovim.sh /tmp/hyprflux-10-tmux.sh /tmp/hyprflux-gitconfig

# build-root.sh archives the logs and removes the ~/HyprFlux checkout, so fresh
# installations have only standard user folders.

# Remove install-only artifacts from the target home and prevent XDG
# user-dirs-update from recreating an unwanted ~/Projects folder at login.
rm -rf "${TARGET_HOME}/dotfiles_backup" "${TARGET_HOME}/Projects"
if [[ -f /etc/xdg/user-dirs.defaults ]]; then
    sed -i '/^PROJECTS=/d' /etc/xdg/user-dirs.defaults
fi
if [[ -f "${TARGET_HOME}/.config/user-dirs.dirs" ]]; then
    sed -i '/^XDG_PROJECTS_DIR=/d' "${TARGET_HOME}/.config/user-dirs.dirs"
fi

echo "    Cleanup complete."

# Enforce postconditions, not the exit status of permissive upstream scripts.
critical_failed=0
validate_dbus_policies || critical_failed=1
pacman -Dk || critical_failed=1
pacman -Qk hyprland sddm pipewire pipewire-audio pipewire-alsa pipewire-pulse wireplumber sof-firmware networkmanager waybar-git wlogout google-chrome kvantum-qt5 \
    cliphist kvantum rofi imagemagick swaync wl-clipboard kitty hypridle hyprlock \
    firefox chromium thunar foot qt6-5compat gsettings-desktop-schemas dconf papirus-icon-theme || critical_failed=1
for command in Hyprland kitty rofi waybar wlogout awww-daemon firefox chromium google-chrome-stable thunar pipewire wireplumber; do
    if ! command -v "$command" >/dev/null; then
        echo "[ERROR] Required desktop command missing: $command"
        critical_failed=1
    fi
done
for config in hypr/hyprland.lua waybar/config waybar/style.css; do
    if [[ ! -s "${TARGET_HOME}/.config/$config" ]]; then
        echo "[ERROR] Required config missing: $config"
        critical_failed=1
    fi
done
if ! compgen -G "${TARGET_HOME}/Pictures/wallpapers/*.jpg" >/dev/null \
    && ! compgen -G "${TARGET_HOME}/Pictures/wallpapers/*.png" >/dev/null; then
    echo '[ERROR] Wallpaper repository is missing from the installed home.'
    critical_failed=1
fi
/usr/bin/systemctl enable sddm NetworkManager || critical_failed=1
/usr/bin/systemctl set-default graphical.target || critical_failed=1
[[ -L /etc/systemd/system/display-manager.service ]] || critical_failed=1
visudo -c || critical_failed=1
# Hyprland 0.57 requires XDG_RUNTIME_DIR even for config-only checks. Keep the
# private path short enough for its Unix sockets, then remove it on exit.
if ! timeout 60 su - "$TARGET_USER" -s /bin/bash -c \
    'set -euo pipefail
     runtime=$(mktemp -d /tmp/hv.XXXXXX)
     trap '\''rm -rf "$runtime"'\'' EXIT
     XDG_RUNTIME_DIR="$runtime" Hyprland --config "$HOME/.config/hypr/hyprland.lua" --verify-config'; then
    echo '[ERROR] Installed Hyprland rejects the deployed configuration.'
    critical_failed=1
fi
mkdir -p /var/log/hyprflux-installer
printf '%s\n' "${FAILED_COMPONENTS[@]}" > /var/log/hyprflux-installer/failed-components.txt
if (( critical_failed )); then
    echo '[ERROR] Desktop validation failed. Installation is NOT complete.'
    exit 1
fi
if (( ${#FAILED_COMPONENTS[@]} )); then
    printf '[WARN] Components needing attention: %s\n' "${FAILED_COMPONENTS[*]}"
fi

echo ""
echo "============================================"
echo "  HyprFlux chroot wrapper complete!"
echo "============================================"

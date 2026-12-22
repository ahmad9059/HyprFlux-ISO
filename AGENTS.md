# HyprFlux ISO

## Goal

Build a custom Arch Linux ISO for **HyprFlux** -- a Hyprland desktop distribution. The ISO boots into a TUI installer (styled like Omarchy with a large ASCII logo at top and scrolling installation output below) that:
1. Installs base Arch Linux
2. Runs the merged HyprFlux installation pipeline (base-installer/ + base-dots/ are now subdirs of the HyprFlux repo) inside chroot
3. Produces a fully configured Hyprland desktop on reboot

## Requirements

- **Both UEFI and Legacy BIOS boot support**
- **Fully offline install**: packages (repository metadata + all official/Chaotic/AUR dependencies), pinned HyprFlux source, wallpapers, icons, Neovim/tmux git mirrors, Neovim Lazy plugin/base46 cache, tmux plugin repos and Chaotic keyring/mirrorlist are embedded in the ISO; no internet is required during installation or first Neovim/tmux launch
- **TUI design**: cyan HyprFlux logo on top, one short question per screen below it, background `#11111B`, text and selection `#A9B1D6`, `>` prompt and progress bar in the same cyan as the logo, arrow-key navigation with Esc to go back; a progress bar, elapsed time and a six-line log while installing. Must look the same on every screen resolution
- Two partition options: **Automatic** (wipe entire disk) and **Manual** (user partitions with EFI/Swap/Root)
- archiso configuration: timezone from an online lookup (asked only when that fails, editable in the review) and user creation; no hostname, keyboard or locale question (`hyprflux`, US keyboard, `en_US.UTF-8`)
- **Chroot Wrapper approach** (Option A): custom wrapper replaces base-installer's whiptail flow, runs individual scripts with chroot-safe shims (base-installer + base-dots are MERGED into the HyprFlux repo)

## Architecture

```
ISO Boot Process:
  UEFI  -> GRUB -> kernel + initramfs -> live env
  BIOS  -> syslinux     -> kernel + initramfs -> live env

Live Environment:
  auto-login root (tty1) -> .zlogin -> hyprflux-install.sh

Installation Pipeline:
  Step 0:  Network setup (optional; bundled offline cache skips internet)
  Step 1:  Welcome prompt, then every question and a review (run_wizard)
  Steps 2-6: Config (timezone, clock, user, NVIDIA driver, disk, swap)
  Step 7:  Disk partitioning (auto/manual), only after the review and erase prompt
  Step 8:  pacstrap base system from embedded [hyprflux-offline] repository
  Step 9:  chroot system config (locale, GRUB, users)
  Step 10: HyprFlux integration (chroot wrapper; offline source/assets/packages)
  Step 11: Restore online pacman repos + Chaotic-AUR, cleanup, reboot

Chroot Wrapper (Step 10):
  Phase A: base-installer scripts from HyprFlux/base-installer/ (individually, with shims; offline cache uses ISAUR="sudo pacman")
  Phase B: HyprFlux dotsSetup modules (01-17; cached git assets, plugin bootstrap deferred)
  Phase C: Enable system services (sddm, bluetooth, NetworkManager)
  Phase D: First-boot fixup service (GTK/gsettings, pipewire)
```

## Project Structure

```
hyprflux-iso/
+-- build.sh                            # Master build script (~90 lines)
+-- profiledef.sh                       # archiso profile definition
+-- packages.x86_64                     # Live env packages
+-- pacman.conf                         # Build-time pacman config
+-- airootfs/
|   +-- etc/
|   |   +-- hostname, locale.conf, locale.gen
|   |   +-- passwd (root shell = zsh), shadow
|   |   +-- motd
|   |   +-- mkinitcpio.conf.d/archiso.conf
|   |   +-- mkinitcpio.d/linux.preset
|   |   +-- systemd/
|   |       +-- journal.conf.d/volatile-storage.conf
|   |       +-- logind.conf.d/do-not-suspend.conf
|   |       +-- system/
|   |           +-- pacman-init.service
|   |           +-- getty@tty1.service.d/autologin.conf
|   +-- root/
|       +-- .zlogin                     # Auto-launches installer on tty1
|       +-- hyprflux-install.sh         # Main installer (~500 lines)
|       +-- lib/
|           +-- tui.sh                  # TUI framework (banner, colors, dialogs)
|           +-- common.sh               # Shared utilities
|           +-- hyprflux-chroot-wrapper.sh  # Chroot integration (~450 lines)
+-- efiboot/loader/                     # systemd-boot entries (UEFI)
+-- grub/grub.cfg                       # GRUB fallback (UEFI)
+-- syslinux/                           # Syslinux configs (BIOS)
+-- plans/                              # Phase plans (6 files)
+-- references/                         # Read-only reference repos (NOT tracked in git)
|   +-- HyprFlux/                       # HyprFlux dotfiles repo
|   +-- HyprFlux/                        # HyprFlux repo (base-installer/ +
|   |                                   #   base-dots/ merged in)
+-- test-qemu.sh                        # QEMU test launcher
+-- .github/workflows/build-iso.yml     # CI/CD
```

## Phase Plans

All plans are in `plans/` at repo root. There are 6 phases:

1. **Phase 1** (`plans/phase-1-archiso-profile.md`): archiso profile, build script, packages, systemd units
2. **Phase 2** (`plans/phase-2-boot-configuration.md`): systemd-boot, syslinux, GRUB boot configs
3. **Phase 3** (`plans/phase-3-tui-framework.md`): TUI framework, ASCII banner, dialog wrappers, auto-launch
4. **Phase 4** (`plans/phase-4-installer-logic.md`): Network, config prompts, disk partitioning, pacstrap, chroot config
5. **Phase 5** (`plans/phase-5-hyprflux-integration.md`): Chroot wrapper, shims, base-installer scripts, HyprFlux modules, first-boot service
6. **Phase 6** (`plans/phase-6-cicd-testing.md`): GitHub Actions CI/CD, testing checklist, release process

**IMPORTANT**: Always read the relevant plan file(s) before implementing or modifying any phase. Plans contain exact specifications, line-number references to upstream repos, and critical notes about chroot-safety issues.

## Key Technical Decisions

- **Local offline pacman repository**: build stages `airootfs/opt/hyprflux/package-cache` (gitignored) with signed official/Chaotic packages + locally built AUR-only binaries, builds `hyprflux-offline.db.tar.gz` via `repo-add --include-sigs`. Installer uses `[hyprflux-offline]` via `file://` on live and target, then restores the original online `/etc/pacman.conf` and re-adds `[chaotic-aur]` (keyring/mirrorlist packages cached) so future updates avoid AUR source builds.
- **Offline assets**: `airootfs/opt/hyprflux/{wallpapers.git,assets,aur-packages}` are gitignored build-time caches populated by `scripts/fetch-*.sh`/`.py`; assets include cached HyprFlux source, nvim/tmux/tpm/tmuxifier git repos, tmux plugin repos, oh-my-zsh, webapp icons, Chaotic key/keyrings, and `assets/nvim-data` (Lazy plugins + base46 cache harvested by `scripts/fetch-nvim-plugins.py` and verified to start with git unavailable). Installation copies cached HyprFlux source/nvim data and installs git assets via `GIT_CONFIG_SYSTEM` insteadOf.
- **Mandatory offline cache**: `build.sh` refuses builds without `HYPRFLUX_PACKAGE_CACHE`; `scripts/build-container.sh` always supplies its persistent cache. Every ISO embeds the complete offline repository.
- **install_dir = "hyprflux"** (not default "arch") -- requires `archisobasedir=%INSTALL_DIR%` on all boot cmdlines
- **NetworkManager only** -- no systemd-networkd (needed for nmcli/nmtui in installer)
- **Real systemctl only in chroot**: systemctl detects offline/chroot operation;
  never replace `/usr/bin/systemctl`, because mkinitcpio copies it into
  systemd-based initramfs images
- **chsh shim** in chroot: no-op script (shell pre-set via `usermod`)
- **gsettings/nwg-look shims** in chroot: actual scripts in `/usr/local/bin/` (not function exports, which don't survive `su -`)
- **NVIDIA detection** happens BEFORE chroot (needs live PCI bus, `lspci`)
- **First-boot service** handles: GTK gsettings, nwg-look, pipewire user services
- **Module config variables** from dotsSetup.sh are written to a shared env file sourced per module

## Reference Repos (in references/, read-only)

Shared desktop configuration and dependencies belong in the HyprFlux source
repo, not ISO-only patches: Foot syntax/blur, color generation, Papirus cyan
setup/hooks, SDDM theme dependencies, and Kitty virtual-GPU handling. Publish a
focused upstream fix and pin its exact revision here. The ISO should validate
the resulting desktop and retain only genuinely offline/chroot adaptations.
Do not reintroduce duplicate desktop-fix helpers or sed-rewrite theme modules.

- **HyprFlux** (`references/HyprFlux/`): `install.sh` (123 lines), `dotsSetup.sh` (127 lines), `lib/` (common.sh, packages.sh, git.sh), `modules/` (01-17)
- **base-installer** (`references/HyprFlux/base-installer/` — merged, was Arch-Hyprland): `install.sh` (pre-patched, no whiptail), `install-scripts/` (00-base.sh, pacman.sh, yay.sh, etc.), `install-scripts/Global_functions.sh`
- **base-dots** (`references/HyprFlux/base-dots/` — merged, was Hyprland-Dots): upstream-derived dotfiles (pre-patched for non-interactive copy.sh; no clone at install time)

## Chroot Wrapper Shims

The chroot wrapper installs temporary shims to handle operations that fail in chroot:

| Shim | Location | Purpose |
|------|----------|---------|
| chsh | `/usr/local/bin/chsh` | No-op (shell set via usermod) |
| gsettings | `/usr/local/bin/gsettings` | No-op (deferred to first-boot) |
| nwg-look | `/usr/local/bin/nwg-look` | No-op (no display in chroot) |

All shims are cleaned up at the end of the wrapper.

## Current Status

- All 6 phase plans are written, reviewed, and corrected (18 issues found and fixed)
- **Implementation complete**: TUI installer (`hyprflux-install.sh`), chroot wrapper (`hyprflux-chroot-wrapper.sh`), boot configs (systemd-boot/GRUB/syslinux), live env config — all in place
- **Offline mode**: local pacman repo + cached HyprFlux source/assets/wallpapers/keyrings/AUR binaries; installer needs no network, restores online repo config including Chaotic-AUR after success; offline install/boot passes in QEMU for UEFI and BIOS
- **Integration**: Step 10 uses the cached pinned HyprFlux source (or clones online as fallback) and runs the chroot wrapper INSIDE chroot during installation (Phase A: base-installer scripts; Phase B: dotfiles modules 01-16; Phase C: services; Phase D: first-boot autostart fixup for gsettings/nwg-look/pipewire-user). No post-reboot install step.
- Live env: root auto-login on tty1 (+ serial ttyS0), `.zlogin` launches the installer, pacman-init + sshd enabled, plymouth live splash with HyprFlux theme
- Next step: continue exact-image QEMU matrix verification (see `tests/README.md`)

## Build & Test

Fast regression checks: `python3 -m unittest discover -s tests -v`.
Automated disposable KVM install/boot tests: see `tests/README.md`.
Do not treat a passing build or mocked test as proof of an installed desktop.
Releases remain drafts until the exact image passes the acceptance matrix.

Installer changes must preserve stage logs, propagate critical errors, retain
real systemctl, and never leave temporary sudo access or shims on failure.
Target initramfs hook ordering is enforced by `lib/configure-initramfs.sh`.

```bash
# Build the ISO (isolated builder + embedded offline package cache)
bash scripts/build-container.sh

# Native build alternative requires a populated package cache:
sudo env HYPRFLUX_PACKAGE_CACHE=/var/cache/pacman/pkg bash build.sh

# Offline-capable QEMU install/boot test (network disabled in guest)
python3 tests/qemu-smoke.py --install --embedded --offline path/to.iso
python3 tests/qemu-smoke.py --boot .qemu-tests/uefi-<run> --3d --offline

# Legacy helper scripts
./test-qemu.sh --uefi    # UEFI boot test
./test-qemu.sh --bios    # Legacy BIOS boot test
./test-qemu.sh --boot-disk # Boot existing installed qcow2 without recreating it
```

## Conventions

- Bash scripts use `set -euo pipefail`
- All installer variables prefixed with `INSTALL_` (e.g., `INSTALL_TIMEZONE`, `INSTALL_USERNAME`)
- archiso template variables: `%ARCHISO_UUID%`, `%INSTALL_DIR%`, `%ARCH%` (replaced by mkarchiso at build time)
- Chroot wrapper scripts use `|| true` on non-critical operations for resilience
- TUI: use only the `tui_*` functions in `lib/tui.sh` (never print to the screen directly; `log_*` goes to the log files). Keep text to a title and at most one short note. Widgets return `TUI_BACK`/`TUI_CANCEL`; no wizard step may write to a disk

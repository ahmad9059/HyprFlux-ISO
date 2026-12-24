# HyprFlux ISO

## Goal

Build a custom Arch Linux ISO for **HyprFlux** -- a Hyprland desktop distribution. The ISO boots into a TUI installer (styled like Omarchy with a large ASCII logo at top and scrolling installation output below) that:
1. Unpacks a complete, prebuilt HyprFlux system (Arch Linux + desktop) onto the disk
2. Sets up what differs between computers (account, fstab, graphics, bootloader)
3. Produces a fully configured Hyprland desktop on reboot

## Requirements

- **Both UEFI and Legacy BIOS boot support**
- **Fully offline install**: the ISO holds the finished system; no internet is required during installation or first Neovim/tmux launch
- **ISO under 5 GB, installation as fast as possible**: anything that is the same on every computer happens at ISO build time, never in the installer
- **TUI design**: cyan HyprFlux logo on top, one short question per screen below it, background `#11111B`, text and selection `#A9B1D6`, `>` prompt and progress bar in the same cyan as the logo, arrow-key navigation with Esc to go back; a progress bar, elapsed time and a six-line log while installing. Must look the same on every screen resolution
- Two partition options: **Automatic** (wipe entire disk) and **Manual** (user partitions with EFI/Swap/Root)
- archiso configuration: timezone from an online lookup (asked only when that fails, editable in the review) and user creation; no hostname, keyboard or locale question (`hyprflux`, US keyboard, `en_US.UTF-8`)
- **Chroot wrapper**: runs base-installer scripts and dotsSetup modules without whiptail, with chroot-safe shims, while the ISO is built (base-installer + base-dots are MERGED into the HyprFlux repo)

## Architecture

```
ISO Boot Process:
  UEFI  -> GRUB -> kernel + initramfs -> live env
  BIOS  -> syslinux     -> kernel + initramfs -> live env

Live Environment:
  auto-login root (tty1) -> .zlogin -> hyprflux-install.sh

Image build (build.sh -> image/build-root.sh, in the builder container):
  temporary pacman repository from the package cache + AUR packages
  -> pacstrap into work/image/root
  -> image/hyprflux-chroot-wrapper.sh:
       Phase A: base-installer scripts (individually, with shims)
       Phase B: HyprFlux dotsSetup modules (01-17; cached git assets)
       Phase C: enable services (sddm, bluetooth, NetworkManager)
       Phase D: first-boot fixup autostart (GTK/gsettings, wallpaper, pipewire)
  -> remove everything machine-specific, record files with the placeholder user
  -> image/pack-root.py: long zstd archives + a list of files shared with the
     live system, moved into its airootfs as /opt/hyprflux before mksquashfs

Installation (hyprflux-install.sh):
  run_wizard           every question and the review; nothing is written.
                       The SHA512 check of airootfs.sfs runs meanwhile
  partition_disk       or step_disk_manual
  unpack_system        lib/unpack-system.sh: three zstd archives in parallel, and
                       unsquashfs for the files the live system has as well
  configure_system     lib/configure-target.sh in the target: account, hardware,
                       graphics drivers, GRUB and initramfs in parallel
  verify_installation  initramfs, fstab, grub.cfg, image checksum
  step_cleanup_reboot  logs, sync, install time, Reboot button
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
|       +-- hyprflux-install.sh         # Installer
|       +-- lib/
|           +-- tui.sh                  # TUI framework (logo, questions, progress)
|           +-- common.sh               # Shared utilities
|           +-- unpack-system.sh       # Writes the prepared system to the disk
|           +-- configure-target.sh     # Per-computer setup, runs in the target
|           +-- configure-initramfs.sh  # Target initramfs
+-- image/                              # Build time only
|   +-- build-root.sh                   # Installs the complete system once
|   +-- hyprflux-chroot-wrapper.sh      # Desktop phases A-D
|   +-- pack-root.py                    # Compresses the result for the ISO
|   +-- package-cache.py, run-stage.py
+-- efiboot/loader/                     # systemd-boot entries (UEFI)
+-- grub/grub.cfg                       # GRUB fallback (UEFI)
+-- syslinux/                           # Syslinux configs (BIOS)
+-- plans/                              # Phase plans (6 files)
+-- references/                         # Read-only reference repos (NOT tracked in git)
|   +-- HyprFlux/                       # HyprFlux dotfiles repo
|   +-- HyprFlux/                        # HyprFlux repo (base-installer/ +
|   |                                   #   base-dots/ merged in)
+-- test-qemu.sh                        # QEMU test launcher
+-- .github/workflows/build-iso.yml     # CI build
+-- .github/workflows/refresh-iso.yml   # Builds, tests and publishes main on every push and every ~10 days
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

- **Prebuilt root image**: pacman unpacks one package at a time, so the system is installed once at build time (`image/build-root.sh`) and only unpacked by the installer. `image/pack-root.py` stores it as long-window zstd archives of similar files, 40 % smaller than squashfs (which compresses 1 MiB at a time), without the files that the live system has as well. It first removes what the live system does not need (`LIVE_UNUSED`, older Intel Wi-Fi firmware), and archives the remaining firmware uncompressed; `unpack-system.sh` compresses it again on the disk. A `mksquashfs` wrapper in `build.sh` adds it, because mkarchiso resets owners and modes of profile files.
- **Image contents**: no machine ID, pacman keyring, SSH keys, passwords, bootloader or initramfs. Built for the placeholder account `hyprfluximageuser`; `user-files`/`user-links` list what the installer rewrites. The build fails on any missing application.
- **Graphics drivers**: `/opt/hyprflux/drivers` holds the prebuilt packages for `nvidia` (no DKMS), `nouveau`, `amd` and `intel`, with one package list each. `detect_drivers` picks them from the PCI devices (NVIDIA before Turing gets Nouveau) and `configure-target.sh` installs them with `pacman -U`. No question; the review can switch NVIDIA to Nouveau. The live initramfs leaves out Nouveau, amdgpu and xe with their firmware (`hyprflux_trim` hook).
- **Offline assets**: `airootfs/opt/hyprflux/{wallpapers.git,assets,aur-packages}` are gitignored build-time caches populated by `scripts/fetch-*`; the image is installed from them and they are not copied to the ISO.
- **Package cache**: `build.sh` refuses builds without `HYPRFLUX_PACKAGE_CACHE`; `scripts/build-container.sh` always supplies its persistent cache.
- **install_dir = "hyprflux"** (not default "arch") -- requires `archisobasedir=%INSTALL_DIR%` on all boot cmdlines
- **NetworkManager only** -- no systemd-networkd (needed for nmcli/nmtui in installer)
- **Real systemctl only in chroot**: systemctl detects offline/chroot operation;
  never replace `/usr/bin/systemctl`, because mkinitcpio copies it into
  systemd-based initramfs images
- Shims exist only during the image build: chsh (shell pre-set via `usermod`)
- gsettings/nwg-look: actual scripts in `/usr/local/bin/` (not function exports, which don't survive `su -`)
- **First-boot autostart** handles: GTK gsettings, nwg-look, wallpaper, pipewire user services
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
- **Implementation complete**: TUI installer, prebuilt image, boot configs, live environment
- The phase plans describe the original design (pacstrap on the target); the architecture above replaces it
- Live env: root auto-login on tty1 (+ serial ttyS0), `.zlogin` launches the installer, pacman-init + sshd enabled, plymouth live splash with HyprFlux theme
- Next step: continue exact-image QEMU matrix verification (see `tests/README.md`)

## Build & Test

Fast regression checks: `python3 -m unittest discover -s tests -v`.
Automated disposable KVM install/boot tests: see `tests/README.md`.
Do not treat a passing build or mocked test as proof of an installed desktop.
New versions remain drafts until the exact image passes the acceptance matrix.
Every push to `main` that can change the ISO is published by `refresh-iso.yml` once
`tests/ci-vm-test.sh` passes (`[skip ci]` prevents it), so never leave `main` in a state that must not reach users.

Installer changes must preserve stage logs, propagate critical errors, retain
real systemctl, and never leave temporary sudo access or shims on failure.
Only `image/` and `scripts/` may install shared packages or dotfiles.
Target initramfs hook ordering is enforced by `lib/configure-initramfs.sh`.

```bash
# Build the ISO (isolated builder with a persistent package cache)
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

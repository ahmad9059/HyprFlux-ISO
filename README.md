# HyprFlux ISO

<p align="center">
  <img src="https://raw.githubusercontent.com/ahmad9059/HyprFlux/main/review/HyprFlux.svg" alt="HyprFlux" width="720" />
</p>

HyprFlux ISO is a custom Arch Linux live ISO that boots into a branded text-based installer and provisions a HyprFlux desktop system on real hardware or in a virtual machine. It is built on top of `archiso`, targets `x86_64`, supports both UEFI and legacy BIOS boot, and is designed for fully offline installation: the complete HyprFlux system is installed once while the ISO is built, and the installer copies it to the disk. Internet is only needed for later system updates after installation.

The project focuses on three goals:

- provide a clean, repeatable, offline-capable Arch-based installation experience for HyprFlux
- preserve a minimal and maintainable ISO build profile
- automate image production and validation through local testing and GitHub Actions

## Overview

The ISO boots to a live Arch environment and auto-logs into `tty1`, where the HyprFlux installer launches automatically. The installer collects system configuration, partitions disks, unpacks the prebuilt system in parallel, and then sets up what differs between computers: the account, timezone, `fstab`, graphics settings, initramfs and bootloader. Only dbus-dependent settings are deferred to a first-boot autostart fixup.

At a high level, the project includes:

- an `archiso` profile with branded boot assets and live-environment configuration
- a custom TUI installer with one short question per screen, a final review and a live progress view
- both automatic and manual partitioning flows
- an image builder that installs base Arch plus HyprFlux once, at build time
- QEMU-based test tooling
- a GitHub Actions workflow for automated ISO builds

## Current Boot and Install Model

While the ISO is built, `image/build-root.sh` installs Arch Linux and the whole
HyprFlux desktop into a directory. It holds no machine ID, keys, passwords,
bootloader or initramfs.

The live ISO then:

1. Logs in as `root` on `tty1` and launches `hyprflux-install.sh`
2. Asks every question, and meanwhile checks the image against its SHA512
3. Partitions and mounts the target disk
4. Unpacks the prebuilt system
5. Creates the account, `fstab`, machine ID and package keyring, detects the hardware
6. Installs the NVIDIA, AMD or Intel driver packages the computer needs, from the ISO
7. Builds the initramfs, installs GRUB and verifies both
8. Reboots into the installed HyprFlux desktop

Only desktop-session settings are deferred to first login. The ISO build fails when
any application is missing; first login never silently compiles software or requests sudo.

### Application profile

The installer no longer prompts for a profile. **Full** is the fixed default: the
configured Hyprland, Waybar, Rofi, browsers, file manager, audio, networking,
fonts and desktop tools, plus the upstream editor, chat, AI, media and extended
font collections.

`/etc/hyprflux-install-profile`
records `full`. These changes require a newly built ISO; see `tests/STATUS.md` for
current verification limits.

## Key Features

- `x86_64` Arch Linux live ISO based on `archiso`
- UEFI boot support through GRUB
- legacy BIOS boot support through Syslinux
- fully offline installation from a prebuilt system image, including Neovim and tmux plugins and AUR packages
- custom TUI installer with arrow-key navigation, going back, a review of every answer, and text scaled to the screen resolution
- automatic and manual disk partitioning paths
- NetworkManager-based network setup in the live environment (optional during installation)
- root auto-login on `tty1` to launch the installer immediately
- QEMU test launcher for UEFI and BIOS validation
- GitHub Actions workflow for automated build and artifact publishing

## Repository Layout

```text
.
├── .github/workflows/build-iso.yml      # CI build
├── airootfs/                            # Live filesystem contents copied into ISO
│   ├── etc/                             # Live system configuration
│   ├── root/                            # Installer entrypoint and shell startup
│   └── usr/share/                       # Live assets such as plymouth/theme data
├── build.sh                             # Local mkarchiso wrapper
├── efiboot/                             # Loader assets used by archiso tooling
├── grub/                                # UEFI GRUB configuration and theme assets
├── image/                               # Builds the system image (build time only)
├── pacman.conf                          # Build-time pacman configuration
├── packages.x86_64                      # Packages included in the live ISO
├── plans/                               # Design and implementation planning documents
├── profiledef.sh                        # archiso profile definition
├── references/                          # Upstream reference repos and assets
├── syslinux/                            # BIOS boot menu configuration
├── test-qemu.sh                         # Local QEMU test helper
└── README.md
```

## Installer Pipeline

The main installer lives at `airootfs/root/hyprflux-install.sh` and uses helper libraries in `airootfs/root/lib/`.

The installer pipeline is structured as follows:

- `Step 0` Network setup
- `Step 1` Welcome prompt
- `Step 2` Timezone, found online or asked without a connection
- `Step 3` Clock check, only when network time is unavailable
- `Step 4` Username and password
- `Step 5` Graphics drivers, detected without a question
- `Step 6` Disk, swap and a review of every answer
- `Step 7` Disk partitioning
- `Step 8` Unpack the prebuilt system
- `Step 9` Set up this computer with `lib/configure-target.sh`
- `Step 10` Boot verification
- `Step 11` Cleanup and reboot

## Boot Configuration

The ISO supports both firmware paths:

- `UEFI`: GRUB-based menu and boot chain
- `BIOS`: Syslinux-based menu and boot chain

Relevant files:

- `profiledef.sh`
- `grub/grub.cfg`
- `syslinux/syslinux.cfg`
- `syslinux/archiso_sys-linux.cfg`
- `efiboot/loader/entries/*`

The profile uses:

- `install_dir="hyprflux"`
- `bootmodes=('bios.syslinux' 'uefi.grub')`
- compressed `squashfs` airoot image generation

## Live Environment Design

The live environment is intentionally minimal and task-focused.

- root shell is `zsh`
- `tty1` auto-login launches the installer via `.zlogin`
- NetworkManager is the only network manager used in the live image
- the TUI library draws every screen itself (lists, search, text fields, buttons, progress) and picks a console font that fits the screen resolution
- build-time assets such as GRUB themes and Plymouth themes can be shipped directly under `airootfs/usr/share/`

## Build Requirements

Local builds are expected to run on Arch Linux or an Arch-compatible environment with the required tooling installed.

Minimum host requirements for a native `build.sh` run:

- `archiso` and `pacman` (for `repo-add`)
- `python3`, `git`, `curl`, `gnupg`
- base-devel/makepkg on a non-root user if AUR packages must be built
- a populated pacman package cache via `HYPRFLUX_PACKAGE_CACHE`
- root privileges for `mkarchiso`

Recommended packages for local testing:

- `qemu-desktop` or `qemu-full`
- `edk2-ovmf`

## Building the ISO

Preferred isolated build (Docker must already be usable; host packages are not modified):

```bash
bash scripts/build-container.sh
```

The container always uses its persistent package cache, prefetches the full live/base/desktop/full/Chaotic-AUR package set, builds missing AUR-only binary packages into `airootfs/opt/hyprflux/aur-packages/`, prepares cached Neovim Lazy plugin/base46 data and tmux plugin repositories, generates the local `[hyprflux-offline]` repository and fails if required packages or assets are missing.

Native build equivalent (also requires a populated package cache, cached AUR packages and `nvim`/git for fresh Neovim plugin data):

```bash
sudo env HYPRFLUX_PACKAGE_CACHE=/var/cache/pacman/pkg \
  bash build.sh
```

What `build.sh` does:

- verifies root access, `mkarchiso` and a populated `HYPRFLUX_PACKAGE_CACHE`
- stages a temporary profile and a temporary pacman repository from the signed package cache plus locally built AUR packages
- generates `hyprflux-offline.db.tar.gz` with `repo-add --include-sigs`
- validates required offline packages before building
- installs the complete system into `work/image` with `image/build-root.sh`
- compresses it with `image/pack-root.py`, leaving out files that the live system has as well
- runs `mkarchiso -v -w work -o out/build-... <staged profile>`
- writes a `.sha256` sidecar and optional signature for the generated ISO
- optionally removes the `work/` directory after a successful build

Build output is written to a unique directory:

- `out/build-*/hyprflux-*.iso`
- `out/build-*/hyprflux-*.iso.sha256`
- `out/build-*/package-cache-manifest.json`

## Testing in QEMU

For fast regression checks, isolated automated installs, source hot-loading and
post-reboot desktop verification, see [tests/README.md](tests/README.md).

```bash
python3 -m unittest discover -s tests -v
python3 tests/qemu-smoke.py path/to.iso
```

Existing disks are now preserved by default. Use `--boot-disk` to boot one, or
explicitly pass `--overwrite-disk` when you intend to erase a test disk.

The repository ships a test helper at `test-qemu.sh`.

Default UEFI boot test:

```bash
./test-qemu.sh
```

Legacy BIOS test:

```bash
./test-qemu.sh --bios
```

Boot the existing installed disk without attaching the ISO or recreating it:

```bash
./test-qemu.sh --boot-disk --software
```

Test UEFI fallback boot with a fresh OVMF variable store:

```bash
./test-qemu.sh --boot-disk --fresh-vars --software
```

Test characteristics:

- creates a fresh `40G` qcow2 disk image for each run
- boots installation media once, then prioritizes the installed disk
- preserves OVMF variables beside the qcow2 for repeat boots
- refuses stale ISOs whose profile source files are newer
- boots the most recent ISO from `out/` if no path is provided
- attaches virtio graphics, network, and storage devices

## Writing the ISO to USB

After building, write the ISO to a removable device with `dd`:

```bash
sudo dd bs=4M if=out/hyprflux-*.iso of=/dev/sdX status=progress oflag=sync
```

Replace `/dev/sdX` with the correct target device.

## CI and Release Workflow

The project includes a GitHub Actions workflow at `.github/workflows/build-iso.yml`.

The workflow:

- runs inside an `archlinux:latest` container
- installs `archiso`, `grub`, `git`, `base-devel` and build dependencies
- fetches/builds AUR-only binary packages so the package repository is complete
- builds the ISO with the prebuilt system image
- uploads the ISO and checksum as workflow artifacts

### ISO refresh

`.github/workflows/refresh-iso.yml` publishes `main` with the latest Arch packages
after every push that can change the ISO, and on the 1st, 11th and 21st of each
month. Changes to documentation do not start it, and neither do commits with
`[skip ci]` in the message. It:

1. builds the ISO from `main`, so `main` must always be fit to publish
2. boots its UEFI and BIOS menus, installs it offline and checks the desktop after
   the reboot, in virtual machines (`tests/ci-vm-test.sh`)
3. uploads it to Cloudflare R2, checks the public copy, and then deletes the ISO it
   replaces (`scripts/upload-r2.sh`)
4. updates the checksum in the GitHub release and `releases/latest.json`

If a step fails, the published ISO stays. To run it by hand, start **Refresh ISO**
in the Actions tab; it publishes only when **publish** is selected.

<https://www.hyprflux.dev/download/latest> always leads to the current ISO, and
`/download/latest.sha256` to its checksum.

New versions are released by hand: test the ISO, create the GitHub release, then
run `scripts/upload-r2.sh <version> <iso>` with an R2 key. Later refreshes keep
that version. [SourceForge](https://sourceforge.net/projects/hyprflux/files/) is
the mirror for these.

Triggers:

- called by the ISO refresh
- pull requests targeting `main`
- manual `workflow_dispatch`

## Customization Points

The repository is structured so common ISO customizations remain straightforward.

### Packages

Live ISO packages are defined in `packages.x86_64`.

Use this file to add or remove:

- live-environment tooling
- firmware
- network utilities
- editor and shell packages
- splash or boot-related packages such as `plymouth`

### Live Filesystem

Everything under `airootfs/` is copied into the live image.

Typical customizations include:

- `/root/.zlogin`
- `/root/hyprflux-install.sh`
- `/root/lib/tui.sh`
- `/etc/systemd/system/*`
- `/usr/share/plymouth/themes/*`
- `/usr/share/grub/themes/*`

### Boot Menus

Adjust boot menu behavior in:

- `grub/grub.cfg` for UEFI GRUB
- `syslinux/` for BIOS Syslinux menus
- `efiboot/loader/entries/` if needed by your archiso boot tooling layout

### Installer Behavior

Primary installer logic is in:

- `airootfs/root/hyprflux-install.sh`
- `airootfs/root/lib/common.sh`
- `airootfs/root/lib/tui.sh`
- `airootfs/root/lib/configure-target.sh`

Everything that is the same on every computer (packages, dotfiles, services)
belongs in `image/build-root.sh` and `image/hyprflux-chroot-wrapper.sh`.

## Reference Sources

The project uses read-only upstream references under `references/`.

These are used as implementation references and asset sources:

- `references/HyprFlux`
- `references/HyprFlux/` (base-installer/ + base-dots/ merged in)

Typical uses include:

- asset reuse such as GRUB and Plymouth themes
- understanding the upstream HyprFlux installation modules
- aligning ISO integration with the HyprFlux desktop stack

## Development Notes

- shell scripts generally use `set -euo pipefail`
- installer variables use the `INSTALL_` prefix
- `profiledef.sh` controls boot modes, ISO naming, and permissions inside the live image
- `%INSTALL_DIR%`, `%ARCHISO_UUID%`, and `%ARCH%` are `archiso` template values resolved during build

## Troubleshooting

### `mkarchiso` fails because `grub-install` is missing

Ensure the build host has `grub` installed. This is required when using `uefi.grub` in `profiledef.sh`.

### CI fails on the UEFI GRUB validation step

The GitHub Actions container must install `grub` in addition to `archiso`.

### No ISO is generated in `out/`

Review the `mkarchiso` output and confirm:

- the build ran as root
- `profiledef.sh` is in the repository root
- `packages.x86_64` does not reference unavailable packages

### Boot menu changes do not appear

Always rebuild from a clean state when changing boot assets:

```bash
bash scripts/build-container.sh
```

For a native build, set `HYPRFLUX_PACKAGE_CACHE` as shown above. Prior candidate ISOs in `out/build-*/` are preserved.

### QEMU UEFI boot shows extra firmware text

Some firmware output comes from OVMF itself before GRUB or the kernel starts. This is separate from ISO theming and can vary by QEMU and OVMF version.

## Project Status

This repository contains an actively developed HyprFlux ISO build profile with:

- a working `archiso` layout
- a branded TUI installer
- UEFI and BIOS boot support
- local QEMU testing support
- GitHub Actions-based ISO builds

Behavior and integration details may continue to evolve as the HyprFlux installation flow and upstream assets are refined.

## License and Upstream Attribution

The HyprFlux code in this repository is released under the [MIT License](LICENSE). Files adapted from upstream projects, such as the `archiso` profile, and the packages on the ISO keep their own licenses.

This repository contains project-specific code and configuration for building the HyprFlux ISO. It also references upstream projects and assets used for integration, testing, and customization.

Please review the licenses of:

- Arch Linux and `archiso`
- HyprFlux
- base-installer (was Arch-Hyprland; merged into HyprFlux repo)
- base-dots (was Hyprland-Dots; merged into HyprFlux repo)
- bundled theme assets under `references/`

## Author

Maintained by Ahmad and the HyprFlux project.

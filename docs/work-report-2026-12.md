# Work report: 12 to 26 December 2026

Everything that changed in the last two weeks in the three HyprFlux repositories:

| Repository | What it is |
|---|---|
| [HyprFlux](https://github.com/ahmad9059/HyprFlux) | The desktop: dotfiles, base installer and modules |
| [HyprFlux-ISO](https://github.com/ahmad9059/HyprFlux-ISO) | The installation image and its installer |
| [HyprFluxDocs](https://github.com/ahmad9059/HyprFluxDocs) | The website, <https://www.hyprflux.dev> |

Written on 26 December 2026 from the code changes in each repository, the CI runs,
the releases and the test notes. Times are Pakistan time (UTC+5) unless
marked UTC. The last commit covered is
`5639336` in HyprFlux from 26 December. The commit that added this report is not counted.

## Contents

1. [Summary](#1-summary)
2. [Timeline](#2-timeline)
3. [HyprFlux-ISO](#3-hyprflux-iso)
4. [HyprFlux](#4-hyprflux)
5. [HyprFluxDocs](#5-hyprfluxdocs)
6. [Release v2.0.0 and downloads](#6-release-v200-and-downloads)
7. [Testing](#7-testing)
8. [Problems found and fixed](#8-problems-found-and-fixed)
9. [Open items](#9-open-items)
10. [All commits](#10-all-commits)

## 1. Summary

HyprFlux 2.0.0 was released. The ISO used to install packages one at a time on the
user's computer. It now carries the finished system and copies it to the disk.

| | Before | Now |
|---|---|---|
| Installation | Ran pacman and the desktop setup on the target | Unpacks a prebuilt system |
| Time | Not measured | 56 seconds in a virtual machine (25 December) |
| Internet | Needed throughout | Not needed, also not for the first Neovim and tmux start |
| Questions | Network, timezone, keyboard, hostname, account, graphics, application profile, disk | Account, disk and swap; timezone and clock only when they cannot be found online |
| Graphics drivers | Asked, then downloaded | On the ISO for NVIDIA, AMD and Intel, chosen automatically |
| Smallest disk | 26 GiB, or 33 GiB with all applications | 25 GiB with all applications |
| ISO size | 4.7 GB (first 2.0.0 build) | 3.2 GB |
| Download | SourceForge | Cloudflare R2 through `www.hyprflux.dev`, SourceForge as mirror |
| Publishing | By hand | Built, tested and published after each relevant push and three times a month |
| Website | 1.5.0 documentation | 2.0.0 documentation, new landing page, support page, RSS feed |

### Size of the work

| Repository | Commits | Files changed | Lines added | Lines removed |
|---|---:|---:|---:|---:|
| HyprFlux | 14 | 32 | 290 | 287 |
| HyprFlux-ISO | 32 | 67 | 5,385 | 3,523 |
| HyprFluxDocs | 32, and 1 merge | 146 | 3,472 | 11,828 |
| **Total** | **78, and 1 merge** | **245** | **9,147** | **15,638** |

Most lines removed from HyprFluxDocs are generated VitePress cache files and the
lockfile. Two of the HyprFlux-ISO commits were made by the publishing workflow.

## 2. Timeline

| Date | HyprFlux | HyprFlux-ISO | HyprFluxDocs |
|---|---|---|---|
| 12 Dec | Installer no longer stops halfway on simple terminals | | |
| 21 Dec | | Test fixes; installer made more consistent | Light mode, theme colours, page transitions, icons |
| 22 Dec | Text logo for Fastfetch | Fully offline installation; Neovim and tmux plugins on the ISO; new installer interface; clean home folder; install timer | |
| 23 Dec | | Prebuilt system image and graphics drivers; release process tried out | Release 2.0.0 and download pages |
| 24 Dec | README for 2.0.0; eleven applications removed | Hosting on Cloudflare R2; automatic refresh | Every guide updated; downloads from our own domain; permanent "latest" link |
| 25 Dec | README buttons | ISO reduced to 3.2 GB; automatic publishing; Neovim completion fix; MIT license | Support page, RSS, new landing page, shortcut corrections, 4K screenshots |
| 26 Dec | CachyOS screenshot in the README replaced | | |

There were no commits from 13 to 20 December.

## 3. HyprFlux-ISO

### 3.1 How an installation works now

```
Boot -> logo and questions          the image is checked and the timezone looked up meanwhile
     -> review and "Erase?"         nothing has been written to a disk so far
     -> partition, format, mount    GPT, ext4 root, 1 GiB EFI or 1 MiB BIOS boot, optional swap
     -> unpack the system           three archives and the shared files, in parallel
     -> set up this computer        account, hardware, drivers, GRUB, initramfs
     -> check the result            initramfs, fstab, boot menu, image checksum
     -> "Reboot" button
```

`hyprflux-install.sh` went from 1,452 to 826 lines, because installing packages is
no longer its job.

### 3.2 New installer interface

Commits `f457d62`, `b73cb22`, `d3c5391`. Files: `lib/tui.sh`, `hyprflux-install.sh`

The interface was rewritten in plain Bash. The `gum` and `fzf` programs it used
before are gone from the live system.

**Look**

- One question per screen: logo, title, short note, one control, one line of key
  hints.
- Background `#11111B`, text and selection `#A9B1D6`. Cyan is only for the logo, the
  prompt and the progress bar, and red only for errors.
- On the Linux console, which has 16 colours, the installer redefines the palette to
  get the same colours.
- It picks the largest Terminus Bold font that still leaves 112 by 34 characters.
  The logo covers about half the width from 1024x768 to 4K, and the font is chosen
  again when the graphics driver changes the resolution.
- Each screen is sent in one write, so it does not flicker.

**Behaviour**

- Arrow keys, Tab, Home, End, Page Up and Page Down work. Esc goes back and keeps
  the answers. Ctrl+C quits cleanly from every step.
- Keys pressed before a screen appears are dropped, so a held Enter key cannot
  answer a question nobody has seen.
- The timezone list filters while you type.
- The review lists every answer. Selecting one opens its question again.
- The erase question starts on **No, go back**.
- A disk that is too small, in use or read-only gives a message and returns to the
  list. The disk is checked again right before it is erased.
- A failure shows the reason, the end of the log and the command to try again.

**Questions that were removed**

| Question | Now |
|---|---|
| Keyboard | US keyboard |
| Application profile, "Desktop" or "Full" | Always the complete set |
| Hostname | Always `hyprflux` |
| Timezone | Found online (`geoip.kde.org`); asked only if that fails |
| Graphics driver | Detected; NVIDIA owners can switch to Nouveau in the review |

The installer waits up to 5 seconds for the timezone after the welcome screen, and
not at all without a network. Without network time it asks whether the clock is
right.

The live system also starts it faster. A fixed one-second pause was removed, the
login no longer waits up to 5 seconds for other boot jobs, and no login text flashes
up before the installer.

### 3.3 Prebuilt system image

Commit `b8aecab`, the largest change of the two weeks

The complete system, about 950 packages, is installed once while the ISO is built.

**Building it: `image/build-root.sh`**

1. Makes a temporary package repository from the package cache and the prebuilt AUR
   packages.
2. Installs Arch Linux and then the HyprFlux desktop for a placeholder account,
   `hyprfluximageuser`.
3. Stops the build if an application is missing or a component failed.
4. Collects the graphics driver packages in a separate folder.
5. Removes everything that belongs to one machine: machine ID, package keyring, SSH
   keys, random seed, passwords, bootloader and initramfs.
6. Records every text file and link that contains the placeholder name. The build
   fails if the name is in a binary file or a file name, where it could not be
   replaced.

**Compressing it: `image/pack-root.py`**

- squashfs compresses 1 MiB at a time. This script puts similar files next to each
  other in long zstd streams, which are about 40 % smaller.
- It writes three archives of about the same size, so they can be unpacked in
  parallel.
- Files that are identical in the live system are not stored twice. The installer
  copies them from there.

**Installing it: `unpack-system.sh` and `configure-target.sh`**

- The progress bar shows how much has been written to the disk.
- The home folder is renamed for the new user, and the recorded files and links are
  changed to the new name.
- Each installation gets its own machine ID and package keyring.
- The monitor setup uses each display's own resolution, not the one seen during the
  installation.
- GRUB and the initramfs are built at the same time, because they are the slowest
  steps.
- On UEFI, GRUB is also installed as the fallback loader, so the disk still starts
  after a firmware reset or in another computer.

**Checking it**

- The image is compared with its SHA512 checksum while the questions are answered.
  This also loads it into memory, so a slow USB drive holds up the installation
  less. Computers with little memory do the check later.
- Before **Reboot** appears, the installer checks that the initramfs has the disk
  drivers and an intact `systemctl`, and that `fstab` and the boot menu point to the
  new disk.

### 3.4 Graphics drivers

Commit `b8aecab`

The installer reads the graphics cards from the PCI devices. A laptop with two cards
gets both drivers.

| Card | Packages |
|---|---|
| NVIDIA GTX 16, RTX 20 or newer | `nvidia-open`, `nvidia-utils`, `nvidia-settings`, `libva-nvidia-driver` |
| Older NVIDIA | `vulkan-nouveau` |
| AMD | `vulkan-radeon` |
| Intel | `vulkan-intel`, `intel-media-driver` |

- The NVIDIA module is prebuilt for the kernel on the ISO, so nothing is compiled.
- For NVIDIA, the modules are added to the initramfs and display mode setting is
  turned on. The installation stops if the module does not match the kernel.
- With Nouveau, the NVIDIA-only environment settings are removed.
- One old NVIDIA card makes the installer use Nouveau for all NVIDIA cards.

### 3.5 Steps before the prebuilt image

Commits `6d096e1`, `95f38dd`, `e019abe`, `67f78c1`, `f41863c`

The installer first became offline by putting a package repository on the ISO and
running pacman from it. The prebuilt image replaced that part on 23 December. These
parts are still used, now while the ISO is built:

| Script | What it collects |
|---|---|
| `scripts/prefetch-packages.py` | All packages, from several mirrors with retries, without changing the build computer |
| `scripts/fetch-aur-packages.sh` | Six AUR packages: LocalSend, Codex, OpenCode, Tuxedo, Yay and the Victor Mono font |
| `scripts/fetch-hyprflux-assets.py` | The pinned HyprFlux source, Neovim and tmux repositories, Oh My Zsh, 21 web app icons and Chaotic-AUR keys |
| `scripts/fetch-nvim-plugins.py` | All Neovim plugins at the versions of the lock file, then a test start without Git |
| `scripts/fetch-wallpapers.sh` | The wallpaper collection |

The build stops if a required part is missing or if the Neovim plugins do not belong
to the cached configuration. The installed system gets the normal online
repositories and Chaotic-AUR for updates.

### 3.6 First login and home folder

Commit `5a9b3c7`

- The first login applies `wallpaper-5.jpg` and saves it. If a setup step fails, it
  runs again at the next login.
- `HyprFlux`, `dotfiles_backup` and `Projects` are no longer left in the home folder.
  The installer logs are in `/var/log/hyprflux-installer/`.

### 3.7 Progress, time and restart

Commits `12e518e`, `520351e`, `f41863c`, `d3c5391`

- The bar follows real work: data written, initramfs steps and driver installation.
  Before, it could stand still for up to 81 seconds.
- Six lines of the log are shown below it, without control characters.
- The time runs from the last question until the data is safely on the disk. It is
  shown at the end and saved in `install-time.txt`.
- Only a new Enter press on **Reboot** restarts the computer. The installer refuses
  to restart if the disk or swap cannot be released.

### 3.8 Smaller ISO

Commit `60b8b04`: from 4,711,866,368 to 3,183,706,112 bytes in the current build,
about 32 % less.

- Eleven applications were removed (see [4.2](#42-fewer-applications)).
- The live system lost manuals, translations, headers, static libraries and sound
  firmware, which only the installed system needs.
- For each Intel Wi-Fi card, the live system keeps only the newest firmware that its
  driver can load.
- Firmware is stored without its own compression, because similar files then compress
  better together. The installer compresses it again.
- The large graphics drivers are left out of the boot image: Nouveau (100 MB of
  firmware), amdgpu (30 MB) and xe (5 MB). They load a few seconds later.
- `image/shallow-repository.sh` keeps only the current commit of each Neovim plugin.
  Updates still work.

### 3.9 Hosting

Commits `0865f3a`, `d4b58c4`, `54558b6`, `b7da657`

GitHub release files are limited to 2 GiB, and SourceForge was slow. In one
20-second sample each, Cloudflare R2 reached 1.6 MB/s and SourceForge 0.1 MB/s.

`scripts/upload-r2.sh` publishes an ISO in this order:

1. Check the file against its checksum.
2. Check that two ISOs fit in the free 10 GB, before changing anything.
3. Upload, then download the public copy and compare it.
4. Point `latest.json` to the new ISO.
5. Wait three minutes, then delete the old ISO.

If a check fails, the old ISO stays available. The expected cost is $0 a month.

DNS moved from Spaceship to Cloudflare. ECH was turned off, because some internet
providers cut connections that use it. Details:
[iso-hosting-and-releases.md](iso-hosting-and-releases.md).

### 3.10 Automatic publishing

Commits `eca48c4`, `8ec0be2`, `a386f6e`, `64ac599`, `60a53cc`, `438a836`, `da401a2`

On 23 December, splitting the ISO into parts for GitHub and copying it from
SourceForge were tried and dropped. `.github/workflows/refresh-iso.yml` now does the
work:

1. **Build** the ISO with current Arch packages.
2. **Test** it in a UEFI and a BIOS virtual machine: its boot menu, an offline
   installation, and the desktop after the restart.
3. **Publish** it to R2, update the GitHub release and record it in
   `releases/latest.json`.

It runs after each push to `main` that can change the ISO, and on the 1st, 11th and
21st of each month. Documentation changes and `[skip ci]` commits do not start it. A
second ISO on the same day gets a number, such as `2026.12.24.2`, because published
files never change.

### 3.11 Other changes

- `f61d4d6`: Neovim completion works offline (see [section 8](#8-problems-found-and-fixed)).
- `19645e3`: the test tools can use a window when the graphics driver does not
  support drawing without one.
- `38fff5b`: moved to the HyprFlux revision with the text logo.
- `bd1cb49`: added the MIT license.

## 4. HyprFlux

### 4.1 Installer reliability

Commit `c7d5362`

With `TERM=dumb`, the installer reported success but left the desktop incomplete:
Hyprlock and Hypridle were missing and SDDM was not enabled. The first `tput` command
failed, which stopped each script after its first package, and the main installer
ignored their exit codes.

- `install.sh` replaces a missing or `dumb` terminal type with `xterm-256color`.
- `Global_functions.sh` calls `tput` through a helper that cannot stop a script.
- `base-installer/install.sh` shows a warning with the exit code when a script fails.
- `02-Final-Check.sh` looks for the packages that are really installed: `rofi`,
  `awww` and `waybar-git`.
- Three new tests cover this, and the EC2 test guide says to check more than the exit code.

### 4.2 Fewer applications

Commits `201a4cb`, `3444369`

| Removed | Type |
|---|---|
| Firefox, Chromium | Browsers |
| Visual Studio Code, Rust | Development |
| OBS Studio, Kdenlive | Video |
| 64gram, Vesktop | Chat |
| Foliate | E-books |
| Free Download Manager, rclone | Downloads and sync |

- Google Chrome is the default browser and opens with `SUPER+B`.
- PDF files and web pages open in Chrome, and shell scripts in Mousepad.
- The matching shortcuts, file associations, window rules and Waybar icons were removed.
  `SUPER+C`, `SUPER+M`, `SUPER+R`, `SUPER+T`, `SUPER+X` and `SUPER+ALT+K` are free.
- A test checks that five of those shortcuts do not start a missing application.
- Existing installations keep the applications.
- Wallpapers are installed without their Git history, which was as large as the
  pictures.

### 4.3 Desktop

- `eb86b2f`: Fastfetch shows the HyprFlux shield as text, so it appears in every
  terminal. Three other Fastfetch layouts keep the image.
- `09fe246`: corrected the description of `SUPER+SHIFT+R`, in the shortcut list and
  the architecture guide.

### 4.4 README and changelog

Commits `954f787`, `88d7f95`, `ccf2315`, `560fb08`, `6d00887`, `179d832`,
`850535b`, `1712864`, `5639336`

- Describes both ways to install: the offline ISO for a new computer, and the online
  command for an existing Arch Linux.
- A table compares their requirements. The ISO needs a 25 GiB disk; the old text said
  10 GB.
- Links to the latest ISO instead of a dated file, without a fixed size.
- Download buttons and wording that match the website.
- The changelog covers 2.0.0 and the later application removals.
- The desktop screenshot showed CachyOS. It now shows a clean HyprFlux installation and
  is stored as `review/desktop.webp`.

README screenshots must stay 1920x1080. GitHub sizes table columns by picture width, so
a first 3840-pixel version made the right column twice as wide as the left (522 and 261
pixels). After the fix all ten measured 391 to 392 pixels on the live page. Use a new
file name when replacing a picture, because GitHub and browsers keep old copies.

## 5. HyprFluxDocs

### 5.1 Theme and interface

Commits `e2df4aa`, `cd9189b`, `7dec6c3`, `7eb5a2f`, `450c575`, `7c42e17`, `4011ed5`

- **Light mode**: a warm cream palette, also for cards, notes and blog posts that
  were dark in both modes.
- **Colours in one place**: `style.css` holds all colour variables.
  `scripts/check-docs.mjs` fails when a page or `custom.css` has a hardcoded colour.
- **Icons**: one for every sidebar entry, and for eight more code block languages.
- **Page transitions**: first added as workspace-style slides with a growing circle
  for the theme switch, then reduced to short fades. They are off for visitors who
  prefer reduced motion. A thin line appears when a page loads slowly.
- **Speed**: system fonts instead of Inter and Google Fonts, images that load only
  when needed, and a favicon of 15 KB instead of 285 KB.
- **Packages**: Vite 6 to 8 and newer VitePress and Tailwind versions. 14 generated
  cache files were removed from the repository.

### 5.2 Documentation for 2.0.0

Commits `1e2692c`, `62cc6d7`, `5945971`, `37831e3`, `bf60476`, `030b263`

The guides described 1.5.0. They were compared with the current source and corrected:

| Page | Main corrections |
|---|---|
| Arch Linux guide | Now a full `archinstall` walkthrough, from the USB drive to the first login |
| ISO installation, quick start | New screens, offline installation, automatic drivers |
| Hardware | Drivers by installation route, touchpad detection, log locations |
| Troubleshooting | Separate steps for the ISO and for existing Arch |
| Shortcuts | Three old conflicts are gone; removed applications and private maintainer shortcuts are no longer listed |
| Scripts | Rewritten tables for the Python-based scripts, their options and environment variables |
| Waybar | Layout presets, personal overrides, what each mouse button does |
| SwayNC | Real sizes, timeouts, buttons and the volume slider |
| Wlogout | Keys, and why Suspend or Hibernate can be hidden |
| Wallpapers | Saved per monitor; video wallpapers return after a restart |
| GTK and Qt | Kvantum is active for Qt 5 and Qt 6; one platform variable |
| Rofi, Hypridle, Hyprlock, Kitty, Cava | Current commands, and removed warnings about defects that are fixed |

Pages link to the exact HyprFlux revision they describe, now `179d832`. The check
script fails when HyprFlux moves on, as a reminder to review them.

### 5.3 Release and download pages

Commits `0476416`, `d89debd`, `d21a182`, `94eda32`, `cf3cf18`, `3840675`, `303192d`, `1d4159a`, `0f2ab42`

- A release article for 2.0.0, and five new pictures of the installer.
- The download page offers a direct download, GitHub and SourceForge. The Google
  Drive mirror and the short-lived split download are gone.
- `api/download.js` sends `/download/latest` to the current ISO. It reads
  `latest.json` from R2 and points to SourceForge if that fails.
- The page reads the version, size, file name and checksum of the current ISO, so it
  needs no change after a new build.

### 5.4 Support and RSS

Commit `1e4e26c`

- [Support page](https://www.hyprflux.dev/general/support): questions go to GitHub
  Discussions, bugs to Issues, and there is a list of what to include in a report.
- `docs/.vitepress/feed.ts` writes the [RSS feed](https://www.hyprflux.dev/feed.xml)
  from the blog posts. The build fails if a post has no date.
- Short addresses `/download` and `/support`.

### 5.5 Landing page

Commits `6abf5af`, `cd8c718`, `b82d170`, `39211cd`, `abe09c7`, `d1133bc`

The page is now made of its own components in `docs/.vitepress/theme/home/`:

| Part | Content |
|---|---|
| `HomeHero.vue` | Full-screen wallpaper, headline, and two buttons: Download ISO and Quick start |
| `HomePage.vue` | What HyprFlux is, its eight parts with links, and both ways to install |
| `InstallerTour.vue` | The five installer steps with pictures |
| `ScreenGallery.vue` | Seven screens to swipe through, with a background colour for each |
| `KeyboardMap.vue` | A keyboard that shows what Super and each key does |

- The first versions had an interactive desktop at the top, of about 400 and later
  565 lines. It was replaced by the single wallpaper the same night.
- The gallery pictures were replaced twice. The current ones come from 4K screenshots
  of a clean HyprFlux installation.
- The gallery shows Desktop, Wallpapers, Launcher, Neovim, Files, Login and Lock screen.
  Launcher replaced Music, which showed `ncmpcpp`, a player HyprFlux does not include.
- For the pictures only, the launcher, wallpaper picker and lock screen text was enlarged
  and the tmux weather was set to London. Both problems are in [Open items](#9-open-items).
- Pictures are AVIF files in several sizes, up to 3840 pixels wide for the wallpaper
  and 2880 for the gallery. A phone loads a small one.
- Lighthouse gave 100 in all four categories on mobile and desktop when the redesign
  was measured. It was not recorded again for the final pictures.

### 5.6 DistroWatch

Commits `5a32cec`, `12c63b2`, `dc47408`

HyprFlux has been on the DistroWatch waiting list since 18 March 2026. The support
page, project description, license and RSS feed provide information DistroWatch asks
for.

`scripts/distrowatch-vote.sh` was also added. It casts votes automatically through
Tor, one per exit address. The target was raised from 500 to 1,058. The last count
in the local log is 496, so the target had not been reached there. These votes do
not show how many people support HyprFlux.

## 6. Release v2.0.0 and downloads

| Item | Value |
|---|---|
| File | `hyprflux-2026.12.24.3-x86_64.iso` |
| Size | 3,183,706,112 bytes |
| SHA256 | `cf7222a68ea912894f9aef5b6ab262c2bd38b85cc352633834fc253354cdecf0` |
| Built from | HyprFlux-ISO `bd1cb49` with HyprFlux `3444369`; later HyprFlux commits only change the README |
| Release notes | [HyprFlux](https://github.com/ahmad9059/HyprFlux/releases/tag/v2.0.0), [HyprFlux-ISO](https://github.com/ahmad9059/HyprFlux-ISO/releases/tag/v2.0.0) |
| Mirror | [SourceForge](https://sourceforge.net/projects/hyprflux/files/v2.0.0/), with the same file |

These links always lead to the current ISO:

- <https://www.hyprflux.dev/download/latest>
- <https://www.hyprflux.dev/download/latest.sha256>
- <https://www.hyprflux.dev/download/latest.json>

### Publishing runs

All on 24 December, in UTC:

| Run | Commit | Build | UEFI | BIOS | Publish |
|---|---|---|---|---|---|
| [51635170062](https://github.com/ahmad9059/HyprFlux-ISO/actions/runs/51635170062) | `60a53cc` | Passed | Passed | Passed | Skipped, test run |
| [51641995571](https://github.com/ahmad9059/HyprFlux-ISO/actions/runs/51641995571) | `60a53cc` | Passed | Passed | Passed | Uploaded `2026.12.24`, then failed to record it |
| [51650508634](https://github.com/ahmad9059/HyprFlux-ISO/actions/runs/51650508634) | `438a836` | Passed | Passed | Passed | `2026.12.24.2` |
| [51658325622](https://github.com/ahmad9059/HyprFlux-ISO/actions/runs/51658325622) | `bd1cb49` | Passed | Passed | Passed | `2026.12.24.3`, current |

In these runs, building took 38 to 55 minutes, each test 4 to 6 minutes, and a
successful publish 5 to 8 minutes.

## 7. Testing

| Test | Result |
|---|---|
| Installation and desktop start in UEFI and BIOS virtual machines, offline | Passed for the current ISO in CI |
| Automatic and manual partitioning, UEFI and BIOS, offline | Passed on the 22 December builds |
| Installation time | 56 seconds in a virtual machine on 25 December |
| Computer with an NVIDIA card | Works, as reported by the maintainer |
| Computer with an AMD card | Not tested |
| Wi-Fi, sound, suspend and external displays | No recorded test on real hardware |

### What the installed-system test checks

- SDDM, Hyprland, Waybar, NetworkManager and PipeWire run.
- The wallpaper is shown and saved.
- The home folder has no installer files, and the logs are in `/var/log`.
- The online repositories, including Chaotic-AUR, are set up.
- Neovim starts without internet and does not call Git. tmux starts with its plugins.
- The completion screen really waits for Enter.

### New test tools

- `qemu-smoke.py --install --wizard` answers the real questions like a person,
  including the manual partitioning commands.
- `--tui-preview --resolution` photographs every installer screen at a chosen size.
- `--drivers nvidia,amd,intel` installs the drivers in a virtual machine without such
  cards.
- `ci-vm-test.sh` runs the complete test on GitHub's servers without a graphics card.

The number of fast tests in HyprFlux-ISO grew from 108 to 124. New ones cover the
installer screens and navigation, disk safety, driver detection, image packing and
publishing. How to run them: [tests/README.md](../tests/README.md).

## 8. Problems found and fixed

| Problem | Cause | Fix |
|---|---|---|
| Installer reported success with parts of the desktop missing | A failing terminal command stopped scripts, and exit codes were ignored | `c7d5362` |
| Progress bar did not move for up to 81 seconds | Copying and package hooks reported nothing | `f41863c`, `d3c5391` |
| Completion screen could be skipped | Keys pressed earlier were still waiting | `520351e` |
| Installer files left in the home folder | Setup ran in the user's home | `5a9b3c7` |
| No wallpaper at first login | It was not applied by the first start script | `5a9b3c7` |
| A disk that was too small ended the installer | The size was checked after the last question | `f457d62` |
| Neovim: "No fuzzy matching library found" | Shrinking the ISO removed the Git tag that blink.cmp uses to find its library | `f61d4d6` |
| kulala.nvim half installed | A submodule could not be downloaded | `f61d4d6` |
| Firefox showed `PR_CONNECT_RESET_ERROR` on download | Some providers cut connections that use ECH | ECH turned off, explained in `54558b6` |
| Published ISO could not be recorded | The Git step failed; the next commit set the Git identity and handled a moved `main` | `da401a2` |
| Download links stopped working after a refresh | Links named a dated file | `303192d`, `560fb08` |
| README screenshot columns had different widths | One picture was 3840 pixels wide; cached copies kept the old layout | `1712864`, `5639336` |

## 9. Open items

| Item | Repository |
|---|---|
| The tmux weather location is one fixed city for every user (`.tmux.conf`, line 47) | HyprFlux |
| Rofi and Hyprlock text is about half the expected size on a 4K screen at 2x scaling | HyprFlux |
| README launcher picture (`review/4.webp`) shows removed applications; `review/9.webp` shows `ncmpcpp`, which is not included | HyprFlux |
| The download and showcase pages still use the CachyOS picture (`/showcase/5.webp` and `.avif`) | HyprFluxDocs |
| AMD graphics are not tested on a real computer | HyprFlux-ISO |
| SourceForge uploads are done by hand, so the mirror can fall behind | HyprFlux-ISO |
| The "Current state" table in `iso-hosting-and-releases.md` still shows the 22 December ISO | HyprFlux-ISO |
| The ISO has a checksum but no signature. The build supports signing, but no signed file is published | HyprFlux-ISO |
| The one-line installer does not set a wallpaper; the ISO does | HyprFlux |
| A comment in `image/hyprflux-chroot-wrapper.sh` names `configure-hardware.sh`, which does not exist | HyprFlux-ISO |
| DNSSEC is off since the DNS move; turning it on again is optional | Hosting |

## 10. All commits

Oldest first in each repository.

### HyprFlux

| Date | Commit | Change |
|---|---|---|
| 12 Dec 00:26 | [`c7d5362`](https://github.com/ahmad9059/HyprFlux/commit/c7d53621456180fb62e30e4cb7c875aff1148df1) | installer: never abort on tput; surface child failures |
| 22 Dec 23:42 | [`eb86b2f`](https://github.com/ahmad9059/HyprFlux/commit/eb86b2f8829445b6f3fb1fa5124da1db57c12d56) | fastfetch: use the HyprFlux shield as text art |
| 24 Dec 16:52 | [`954f787`](https://github.com/ahmad9059/HyprFlux/commit/954f7876a1de6c8dbb0434a66934f018c03f47b2) | docs: point ISO downloads to v2.0.0 and describe the offline installer |
| 24 Dec 16:54 | [`88d7f95`](https://github.com/ahmad9059/HyprFlux/commit/88d7f95e7e1d707e72699260f4207b9d61ccf7f9) | docs: correct the storage requirement |
| 24 Dec 20:07 | [`09fe246`](https://github.com/ahmad9059/HyprFlux/commit/09fe246877479c155692163c58f09ddbb749c044) | hypr: correct the SUPER+SHIFT+R description |
| 24 Dec 21:55 | [`ccf2315`](https://github.com/ahmad9059/HyprFlux/commit/ccf2315b5c55bfe7ad1f96d40bc262ba60b860d3) | docs(readme): link the ISO on www.hyprflux.dev |
| 24 Dec 22:37 | [`560fb08`](https://github.com/ahmad9059/HyprFlux/commit/560fb083ef0d679083c32989fcdb701e197ec6d7) | docs(readme): link the latest ISO |
| 24 Dec 22:44 | [`201a4cb`](https://github.com/ahmad9059/HyprFlux/commit/201a4cbafca32f4354b57d498d165ce8ee36246f) | feat(packages): drop Kdenlive, 64gram, Foliate, Vesktop, Rust, Chromium, rclone and FDM |
| 24 Dec 23:00 | [`3444369`](https://github.com/ahmad9059/HyprFlux/commit/344436913b1678670bce930dfd3e65921a7b1911) | feat(packages): drop Firefox, VS Code and OBS Studio |
| 25 Dec 00:12 | [`6d00887`](https://github.com/ahmad9059/HyprFlux/commit/6d00887b5294b3ea030d45843cba38fad0e1778b) | docs(readme): drop the fixed ISO size |
| 25 Dec 12:55 | [`179d832`](https://github.com/ahmad9059/HyprFlux/commit/179d8321f3566a34a02bdf3a408d657a0e833d37) | docs(readme): add download buttons and match the site |
| 26 Dec 14:28 | [`850535b`](https://github.com/ahmad9059/HyprFlux/commit/850535bdba75a8f0f4c8ddd0029326a104003503) | docs(readme): replace the CachyOS screenshot with a 4K one of HyprFlux |
| 26 Dec 14:30 | [`1712864`](https://github.com/ahmad9059/HyprFlux/commit/1712864c03db5831286709e91476f71d2cf72911) | docs(readme): restore the screenshot size so the table columns stay even |
| 26 Dec 14:31 | [`5639336`](https://github.com/ahmad9059/HyprFlux/commit/5639336a0ce3e5072b4b428216dfcbbd4663d348) | docs(readme): rename the desktop screenshot to get past cached copies |

### HyprFlux-ISO

| Date | Commit | Change |
|---|---|---|
| 21 Dec 17:13 | [`19645e3`](https://github.com/ahmad9059/HyprFlux-ISO/commit/19645e3feb41d52724da55f4a76d14593385cf0f) | fix the tests |
| 21 Dec 22:04 | [`f457d62`](https://github.com/ahmad9059/HyprFlux-ISO/commit/f457d62f65c4fc55fea8072257f059733026a149) | improved the iso installer with more consistent use |
| 22 Dec 00:33 | [`6d096e1`](https://github.com/ahmad9059/HyprFlux-ISO/commit/6d096e139839faebd3b336f154311cab5068ffa5) | feat(iso): cache desktop assets and harden installer flow |
| 22 Dec 03:38 | [`95f38dd`](https://github.com/ahmad9059/HyprFlux-ISO/commit/95f38dd02d8a093d6bc089e99d53a21d85bea1ec) | feat(iso): make installation fully offline |
| 22 Dec 04:31 | [`e019abe`](https://github.com/ahmad9059/HyprFlux-ISO/commit/e019abe3781df8df9f33372453a94d33f849da67) | feat(iso): cache Neovim and tmux plugins offline |
| 22 Dec 09:39 | [`67f78c1`](https://github.com/ahmad9059/HyprFlux-ISO/commit/67f78c173b848df0081c68fab09a35f99df4fba7) | chore(iso): pin latest HyprFlux dotfiles |
| 22 Dec 17:13 | [`5a9b3c7`](https://github.com/ahmad9059/HyprFlux-ISO/commit/5a9b3c701fcf39789c3232064902353ab7e5d6c6) | fix(iso): clean home folders and apply wallpaper on first boot |
| 22 Dec 18:17 | [`12e518e`](https://github.com/ahmad9059/HyprFlux-ISO/commit/12e518e716065bd7ccffcb2cc716830f5bf2aaee) | fix(iso): center initramfs progress and show install timer |
| 22 Dec 19:30 | [`520351e`](https://github.com/ahmad9059/HyprFlux-ISO/commit/520351ed9107d1c3c6eebd3c0539b02dfa0538d9) | fix(iso): keep completion screen until reboot confirmation |
| 22 Dec 21:59 | [`b73cb22`](https://github.com/ahmad9059/HyprFlux-ISO/commit/b73cb2244ddc54a7af616dff5b7f333c75a1b430) | iso fixed for tui installer |
| 22 Dec 22:38 | [`f41863c`](https://github.com/ahmad9059/HyprFlux-ISO/commit/f41863c8d87aed30228e3ac51f8cc00af53c4537) | feat(iso): show copy progress in the installer |
| 22 Dec 22:52 | [`d3c5391`](https://github.com/ahmad9059/HyprFlux-ISO/commit/d3c53915f90a648f57fcb3b63ee0f8b0da18427b) | feat(iso): use a bold installer font |
| 22 Dec 23:00 | [`dcc1780`](https://github.com/ahmad9059/HyprFlux-ISO/commit/dcc1780872cda7ac6b1d09ef414c743098942405) | feat(iso): always use the hostname hyprflux |
| 22 Dec 23:14 | [`6bedb13`](https://github.com/ahmad9059/HyprFlux-ISO/commit/6bedb13329a1029465cb9a15999ef4f191fbb339) | feat(iso): set the timezone automatically when online |
| 22 Dec 23:42 | [`38fff5b`](https://github.com/ahmad9059/HyprFlux-ISO/commit/38fff5bf177a7515ec62e1c4661546990cad8e0e) | chore(iso): pin HyprFlux with the text fastfetch logo |
| 23 Dec 03:16 | [`b8aecab`](https://github.com/ahmad9059/HyprFlux-ISO/commit/b8aecab514ff5484302897ac32e0cd163998d5dc) | feat(iso): install a prebuilt system and bundle graphics drivers |
| 23 Dec 22:55 | [`eca48c4`](https://github.com/ahmad9059/HyprFlux-ISO/commit/eca48c4ccad4caec39795c854ffd7b94538f889d) | ci(release): publish the ISO in parts and keep existing releases |
| 23 Dec 23:23 | [`8ec0be2`](https://github.com/ahmad9059/HyprFlux-ISO/commit/8ec0be296622fa56df7a9d35dd3d63758f390186) | ci(release): copy a tested ISO from SourceForge [skip ci] |
| 23 Dec 23:40 | [`a386f6e`](https://github.com/ahmad9059/HyprFlux-ISO/commit/a386f6e284544990eb02032b19d315ae67ae709a) | ci: stop releasing ISOs from GitHub Actions [skip ci] |
| 23 Dec 23:41 | [`64ac599`](https://github.com/ahmad9059/HyprFlux-ISO/commit/64ac599bbde2e20029b491a727c40b86cc9a2440) | test: expect no releases from CI [skip ci] |
| 24 Dec 21:56 | [`0865f3a`](https://github.com/ahmad9059/HyprFlux-ISO/commit/0865f3a6cb513de604f180fbee0109236ad83c75) | build(release): upload tested ISOs to Cloudflare R2 [skip ci] |
| 24 Dec 22:32 | [`60a53cc`](https://github.com/ahmad9059/HyprFlux-ISO/commit/60a53cc7df884fb66ddec85dda5cb381c13a1050) | ci: refresh the published ISO every ten days [skip ci] |
| 24 Dec 22:36 | [`b7da657`](https://github.com/ahmad9059/HyprFlux-ISO/commit/b7da65742b9fa406b12d154cbaa46f2624750fc1) | docs added for iso hosting and relaeas |
| 25 Dec 00:06 | [`60b8b04`](https://github.com/ahmad9059/HyprFlux-ISO/commit/60b8b04c168123b1a3e536e4fa9382ef37299a98) | feat(iso): shrink the ISO from 4.7 to 3.2 GB |
| 25 Dec 00:11 | [`438a836`](https://github.com/ahmad9059/HyprFlux-ISO/commit/438a8360523937b2f79e60d7c8e127d8d7c15043) | ci: publish every push to main that changes the ISO |
| 25 Dec 00:15 | [`da401a2`](https://github.com/ahmad9059/HyprFlux-ISO/commit/da401a27852e1652e14eeaa9d8c88ef73e765879) | ci: record a published ISO when main moved meanwhile [skip ci] |
| 25 Dec 00:22 | [`d4b58c4`](https://github.com/ahmad9059/HyprFlux-ISO/commit/d4b58c43db856ee1d7511dd59a98d57f4445f6b2) | ci: keep only the latest ISO on R2 [skip ci] |
| 25 Dec 00:41 | [`f61d4d6`](https://github.com/ahmad9059/HyprFlux-ISO/commit/f61d4d6385d215d7c3440a2585ef91f975a80753) | fix(nvim): ship the blink.cmp library and keep plugin version tags [skip ci] |
| 25 Dec 01:04 | [`54558b6`](https://github.com/ahmad9059/HyprFlux-ISO/commit/54558b68df4f71771d4b31c4fffcd5f2f418b45c) | docs: explain why ECH is off [skip ci] |
| 25 Dec 01:05 | [`bd1cb49`](https://github.com/ahmad9059/HyprFlux-ISO/commit/bd1cb497185b3861e09f85c8be8f381b2e128169) | docs: add the MIT license [skip ci] |
| 25 Dec 01:22 | [`23ec1b5`](https://github.com/ahmad9059/HyprFlux-ISO/commit/23ec1b5a802e9437d8cdf68d72cafcc954c3256e) | chore(release): record hyprflux-2026.12.24.2-x86_64.iso [skip ci] |
| 25 Dec 02:22 | [`e151148`](https://github.com/ahmad9059/HyprFlux-ISO/commit/e15114897255e403b4562c97a78c1e7bb6d90213) | chore(release): record hyprflux-2026.12.24.3-x86_64.iso [skip ci] |

### HyprFluxDocs

| Date | Commit | Change |
|---|---|---|
| 21 Dec 01:19 | [`1e2692c`](https://github.com/ahmad9059/HyprFluxDocs/commit/1e2692cd893413b54a59f9672a211e89ed942d7d) | docs updated |
| 21 Dec 01:21 | [`e2df4aa`](https://github.com/ahmad9059/HyprFluxDocs/commit/e2df4aab54565de46b4746511405e92b646a985e) | fix the download soruces colors |
| 21 Dec 01:22 | [`cd9189b`](https://github.com/ahmad9059/HyprFluxDocs/commit/cd9189ba02589f64fa5048bc7949c36a7bcc1e7d) | theme updated light mode |
| 21 Dec 01:25 | [`7dec6c3`](https://github.com/ahmad9059/HyprFluxDocs/commit/7dec6c3574b0279d3079236e3b332421d74fff03) | fixed stuff |
| 21 Dec 01:29 | [`7eb5a2f`](https://github.com/ahmad9059/HyprFluxDocs/commit/7eb5a2fd4ad5a99df4019a97fac03105204c5523) | updated the docs so that it can have the checks for hardcoded stuff |
| 21 Dec 08:20 | [`450c575`](https://github.com/ahmad9059/HyprFluxDocs/commit/450c57583547a5b12d3c75d1b2b56f99901623e7) | Add route transitions, sidebar and code icons, UI polish, perf and package updates |
| 23 Dec 23:10 | [`0476416`](https://github.com/ahmad9059/HyprFluxDocs/commit/0476416d21ca9974f86037c21324025a5c3999e2) | Add the v2.0.0 release and update the download and install pages |
| 23 Dec 23:10 | [`70d6eea`](https://github.com/ahmad9059/HyprFluxDocs/commit/70d6eea1194fb932bd8315db5278978a799b096c) | Merge branch 'release-v2.0.0' |
| 23 Dec 23:13 | [`d89debd`](https://github.com/ahmad9059/HyprFluxDocs/commit/d89debd479e43d5b3c9a4adcba16e52310d159af) | Offer the v2.0.0 ISO as a single direct download |
| 23 Dec 23:20 | [`d21a182`](https://github.com/ahmad9059/HyprFluxDocs/commit/d21a182118360610a4d74a5f1f2f753010c98b93) | Fill in the v2.0.0 file name, date and checksum |
| 23 Dec 23:40 | [`94eda32`](https://github.com/ahmad9059/HyprFluxDocs/commit/94eda32e9a5cbdbbacf84a0d5b1de226dd01ec33) | Remove the split GitHub download |
| 24 Dec 16:55 | [`62cc6d7`](https://github.com/ahmad9059/HyprFluxDocs/commit/62cc6d7df4a3f897ab354c8af11e1bfd3b0bd24e) | docs: update every guide for HyprFlux 2.0.0 |
| 24 Dec 20:07 | [`5945971`](https://github.com/ahmad9059/HyprFluxDocs/commit/5945971a0458e21fc63e35d14f5c0a4002390d52) | docs: update the verified source revision |
| 24 Dec 20:20 | [`7c42e17`](https://github.com/ahmad9059/HyprFluxDocs/commit/7c42e17b7e2cb4b078d3117dbd033e6b033fa7fd) | feat: slide between pages like workspaces and link the ISO from the landing page |
| 24 Dec 20:26 | [`4011ed5`](https://github.com/ahmad9059/HyprFluxDocs/commit/4011ed546682ac24b5cdf2d4deb6f11f3ec0ea01) | style: reduce motion to short, quiet fades |
| 24 Dec 21:18 | [`cf3cf18`](https://github.com/ahmad9059/HyprFluxDocs/commit/cf3cf185c7c6fe01e90c49767a26e610b6e1c824) | feat(download): serve ISOs from www.hyprflux.dev through Cloudflare R2 |
| 24 Dec 21:56 | [`3840675`](https://github.com/ahmad9059/HyprFluxDocs/commit/3840675cfc93a0b458f3f9050709c09f52e10e97) | feat(download): link the ISO on www.hyprflux.dev |
| 24 Dec 21:56 | [`37831e3`](https://github.com/ahmad9059/HyprFluxDocs/commit/37831e377d7579d62d9c30a4bbf56194d0e8281b) | docs: update the source revision label |
| 24 Dec 22:30 | [`303192d`](https://github.com/ahmad9059/HyprFluxDocs/commit/303192d9de296788bad8a9cebed3d54098a55623) | feat(download): link to the latest ISO instead of a dated file |
| 24 Dec 22:37 | [`bf60476`](https://github.com/ahmad9059/HyprFluxDocs/commit/bf604765f35c59086daf9a2cdac020ae730b31a3) | docs: update the source revision |
| 25 Dec 00:12 | [`1d4159a`](https://github.com/ahmad9059/HyprFluxDocs/commit/1d4159ad0899e6f0c546922e4b14ba0254407d0f) | feat(download): show the size of the current ISO |
| 25 Dec 00:12 | [`0f2ab42`](https://github.com/ahmad9059/HyprFluxDocs/commit/0f2ab4263ea26eea84f60f2fbdbe78f6ba4758a4) | feat(download): show the version of the current ISO |
| 25 Dec 01:07 | [`1e4e26c`](https://github.com/ahmad9059/HyprFluxDocs/commit/1e4e26cfbb8c87de502c725bca0a515c99db348f) | feat: add a support page, an about section and an RSS feed |
| 25 Dec 01:29 | [`6abf5af`](https://github.com/ahmad9059/HyprFluxDocs/commit/6abf5af507d1dc332e3e8d0ff163e8dc286dca9a) | feat(home): redesign the landing page |
| 25 Dec 01:49 | [`cd8c718`](https://github.com/ahmad9059/HyprFluxDocs/commit/cd8c7185c889eecf03bf8a4b1930450705b796d2) | feat(home): turn the hero into a live desktop and rebuild the gallery |
| 25 Dec 02:06 | [`b82d170`](https://github.com/ahmad9059/HyprFluxDocs/commit/b82d170cacaa01a76cfbd51345edd9687491be2c) | feat(home): simplify the hero to one wallpaper, headline, and two buttons |
| 25 Dec 02:09 | [`39211cd`](https://github.com/ahmad9059/HyprFluxDocs/commit/39211cd5d619204b97ed7dbefbf74ca9aec18468) | fix(home): show the full hero wallpaper in high resolution |
| 25 Dec 12:59 | [`030b263`](https://github.com/ahmad9059/HyprFluxDocs/commit/030b263664bbf5e30dd0d5612c877d9ca8b7d090) | docs: match the shortcuts and applications to the current HyprFlux |
| 25 Dec 13:00 | [`5a32cec`](https://github.com/ahmad9059/HyprFluxDocs/commit/5a32cec4d5cace0dff362c9a61d1d56ef461426f) | feat: add a DistroWatch vote script using Tor |
| 25 Dec 14:34 | [`12c63b2`](https://github.com/ahmad9059/HyprFluxDocs/commit/12c63b2a501c381837244c5a1ee397aabf235aa6) | docs: record the DistroWatch listing and vote automation |
| 25 Dec 14:39 | [`dc47408`](https://github.com/ahmad9059/HyprFluxDocs/commit/dc47408f759396bb17e70ff92d6542dd533061b4) | chore: raise the DistroWatch vote target to 1058 |
| 25 Dec 14:55 | [`abe09c7`](https://github.com/ahmad9059/HyprFluxDocs/commit/abe09c7c10154d72d438a50dea1c37f66d62373b) | feat(home): use sharp screenshots and a new desktop image |
| 25 Dec 15:16 | [`d1133bc`](https://github.com/ahmad9059/HyprFluxDocs/commit/d1133bce1e3fc5accc9f3c5cf31aa4e178bb4789) | feat(home): 4K screenshots from a clean HyprFlux install |

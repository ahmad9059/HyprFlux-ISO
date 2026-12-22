#!/usr/bin/env python3
"""Prefetch current repository packages into a build package cache.

Collects packages needed by the live ISO, target base system, HyprFlux desktop
transaction, full application bundle, and Chaotic-AUR binary packages. Uses an
isolated sync database and GnuPG directory so the build host's pacman and
keyring state are never modified. AUR-only names not found in a repository are
reported and skipped instead of failing the prefetch.
"""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile
import time

PACKAGE = re.compile(r"^[a-z0-9@_+.-]+$")
CHAOTIC_FINGERPRINT = "3056513887B78AEB"
OFFICIAL_MIRRORS = (
    "https://geo.mirror.pkgbuild.com/$repo/os/$arch",
    "https://fastly.mirror.pkgbuild.com/$repo/os/$arch",
    "https://mirror.rackspace.com/archlinux/$repo/os/$arch",
    "https://mirrors.mit.edu/archlinux/$repo/os/$arch",
    "https://mirror.fcix.net/archlinux/$repo/os/$arch",
    "https://ftp.halifax.rwth-aachen.de/archlinux/$repo/os/$arch",
)
CHAOTIC_MIRRORS = (
    "https://geo-mirror.chaotic.cx/$repo/$arch",
    "https://cdn-mirror.chaotic.cx/$repo/$arch",
)

# Official repository packages from the extended application bundle and
# upstream installer scripts (sddm/thunar/fonts/zsh/build tools).
FULL_BUNDLE_CANDIDATES = (
    "inxi", "swww", "unzip", "cava", "loupe", "gnome-system-monitor",
    "mousepad", "mpv-mpris", "nvtop", "pacman-contrib", "qalculate-gtk",
    "yt-dlp", "qt6-5compat", "npm", "rclone", "lazygit", "github-cli",
    "alacritty", "tldr", "obs-studio", "vlc", "luacheck", "luarocks",
    "obsidian", "tuned", "ttf-noto-nerd", "kdenlive", "swww",
    "qt6-declarative", "qt6-svg", "qt6-virtualkeyboard",
    "qt6-multimedia-ffmpeg", "qt5-quickcontrols2",
    "ffmpegthumbnailer", "xarchiver", "umockdev",
    "adobe-source-code-pro-fonts", "ttf-droid", "ttf-fira-code",
    "ttf-fantasque-nerd", "ttf-jetbrains-mono", "ttf-victor-mono",
    "mercurial", "zsh-completions", "archlinux-keyring", "findutils",
    "cmake", "meson", "ninja", "scdoc", "rust", "dav1d", "catch2",
    "qt6-wayland", "libtorrent", "electron", "awww",
    "gtk-engines", "gtk-engine-murrine", "qt6-multimedia",
    "libayatana-appindicator", "libayatana-indicator",
)

# AUR-named packages available as prebuilt binaries in Chaotic-AUR.
CHAOTIC_CANDIDATES = (
    "wlogout", "yay-bin", "waybar-git", "mpvpaper",
    "visual-studio-code-bin", "64gram-desktop-bin", "vesktop",
    "foliate", "localsend-bin", "tuxedo-bin", "claude-code",
    "opencode-bin", "openai-codex-bin", "freedownloadmanager",
    "google-chrome", "chaotic-keyring", "chaotic-mirrorlist",
)


def tokens(text):
    text = re.sub(r"#.*", " ", text)
    return [token for token in re.findall(r"[\w@.+:-]+", text)]


def collect(root):
    root = Path(root)
    builder = (root / "image/build-root.sh").read_text()
    wrapper = (root / "image/hyprflux-chroot-wrapper.sh").read_text()
    live = (root / "packages.x86_64").read_text()
    base = []
    for name in ("BASE_PACKAGES", "nvidia_DRIVER", "nouveau_DRIVER", "amd_DRIVER", "intel_DRIVER"):
        match = re.search(r"\n" + name + r"=\((.*?)\)\n", builder, re.S)
        if match is None:
            raise ValueError(f"Could not extract {name} from the image builder")
        base += tokens(match.group(1))
    desktop_match = re.search(
        r"pacman -S --needed --noconfirm (hyprland.*?)\n\s*\|", wrapper, re.S)
    if desktop_match is None:
        raise ValueError("Could not extract HyprFlux desktop package transaction")
    desktop = tokens(desktop_match.group(1).replace("\\\n", " "))
    live_packages = [line.split("#", 1)[0].strip() for line in live.splitlines()]
    live_packages = [line for line in live_packages if line]
    packages = []
    groups = (live_packages, base, desktop, FULL_BUNDLE_CANDIDATES, CHAOTIC_CANDIDATES)
    for group in groups:
        for package in group:
            if PACKAGE.fullmatch(package) and package not in packages:
                packages.append(package)
    return packages


def run(config, dbpath, cachedir, logfile, *args, timeout=1800):
    command = [
        "pacman", "--config", str(config), "--dbpath", str(dbpath),
        "--logfile", str(logfile), "--cachedir", str(cachedir),
        "--noconfirm", "--disable-download-timeout", *args,
    ]
    try:
        return subprocess.run(command, timeout=timeout)
    except subprocess.TimeoutExpired:
        print(f"Package prefetch timed out after {timeout}s: {' '.join(args)}")
        return subprocess.CompletedProcess(command, 124)


def setup_isolated_keyring(gpgdir, temp, local_key=None, local_keyrings=None):
    subprocess.run(
        ["pacman-key", "--gpgdir", str(gpgdir), "--init"],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120,
    )
    subprocess.run(
        ["pacman-key", "--gpgdir", str(gpgdir), "--populate", "archlinux"],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300,
    )
    listed = subprocess.run(
        ["pacman-key", "--gpgdir", str(gpgdir), "--list-keys", CHAOTIC_FINGERPRINT],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
    )
    if listed.returncode != 0:
        added = False
        if local_key is not None and local_key.is_file():
            added = subprocess.run(
                ["pacman-key", "--gpgdir", str(gpgdir), "--add", str(local_key)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
            ).returncode == 0
        if not added:
            received = subprocess.run(
                ["pacman-key", "--gpgdir", str(gpgdir), "--recv-key",
                 CHAOTIC_FINGERPRINT, "--keyserver", "keyserver.ubuntu.com"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
            )
            if received.returncode != 0:
                keyfile = temp / "chaotic-key.asc"
                fetched = None
                for _ in range(3):
                    fetched = subprocess.run(
                        ["curl", "--fail", "--location", "--silent", "--show-error",
                         "--retry", "3", "--connect-timeout", "10", "--max-time", "60",
                         f"https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x{CHAOTIC_FINGERPRINT}",
                         "-o", str(keyfile)],
                        timeout=90,
                    )
                    if fetched.returncode == 0:
                        break
                    time.sleep(3)
                if fetched is None or fetched.returncode != 0:
                    return False
                subprocess.run(
                    ["pacman-key", "--gpgdir", str(gpgdir), "--add", str(keyfile)],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
                )
        subprocess.run(
            ["pacman-key", "--gpgdir", str(gpgdir), "--lsign-key", CHAOTIC_FINGERPRINT],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=60,
        )
    # Chaotic packages are signed by packager keys (e.g. TNE) bundled in the
    # chaotic-keyring package. Prefer the keyrings already cached in assets;
    # otherwise download/extract the keyring package.
    if local_keyrings is not None and (local_keyrings / "chaotic.gpg").is_file():
        if subprocess.run(
            ["pacman-key", "--gpgdir", str(gpgdir), "--populate-from", str(local_keyrings),
             "--populate", "chaotic"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180,
        ).returncode != 0:
            return False
        return True
    keyring_pkg = temp / "chaotic-keyring.pkg.tar.zst"
    fetched = False
    for url in (
        "https://geo-mirror.chaotic.cx/chaotic-aur/" + keyring_pkg.name,
        "https://cdn-mirror.chaotic.cx/chaotic-aur/" + keyring_pkg.name,
    ):
        for _ in range(2):
            result = subprocess.run(
                ["curl", "--fail", "--location", "--silent", "--show-error",
                 "--retry", "3", "--connect-timeout", "10", "--max-time", "90",
                 "-o", str(keyring_pkg), url],
                timeout=120,
            )
            if result.returncode == 0:
                fetched = True
                break
            time.sleep(3)
        if fetched:
            break
    if not fetched:
        return False
    extract = temp / "chaotic-keyring-files"
    extract.mkdir()
    if subprocess.run(["tar", "--zstd", "-xf", str(keyring_pkg), "-C", str(extract),
                       "usr/share/pacman/keyrings"], timeout=120).returncode != 0:
        return False
    keyring_dir = extract / "usr/share/pacman/keyrings"
    if subprocess.run(
        ["pacman-key", "--gpgdir", str(gpgdir), "--populate-from", str(keyring_dir),
         "--populate", "chaotic"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=180,
    ).returncode != 0:
        return False
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, required=True, help="Package cache directory to fill")
    parser.add_argument("--config", type=Path, required=True, help="pacman.conf to use for downloads")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--attempts", type=int, default=5)
    parser.add_argument("--repository-list", type=Path,
                        help="Write pacman -Sl output here for package-cache.py stage")
    args = parser.parse_args()
    cache = args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    packages = collect(args.root)
    with tempfile.TemporaryDirectory(prefix="hyprflux-prefetch-") as temp_raw:
        temp = Path(temp_raw).resolve()
        official_mirrorlist = temp / "mirrorlist"
        official_mirrorlist.write_text("".join(f"Server = {m}\n" for m in OFFICIAL_MIRRORS))
        chaotic_mirrorlist = temp / "chaotic-mirrorlist"
        chaotic_mirrorlist.write_text("".join(f"Server = {m}\n" for m in CHAOTIC_MIRRORS))
        gpgdir = temp / "gnupg"
        gpgdir.mkdir(mode=0o700)
        text = args.config.read_text().replace("/etc/pacman.d/mirrorlist", str(official_mirrorlist))
        options = ""
        if "ParallelDownloads" not in text:
            options += "ParallelDownloads = 5\n"
        if "DisableDownloadTimeout" not in text:
            options += "DisableDownloadTimeout\n"
        if "GPGDir" not in text:
            options += f"GPGDir = {gpgdir}\n"
        if options:
            text = text.replace("[options]\n", "[options]\n" + options, 1)
        chaotic = False
        try:
            assets = args.root / "airootfs/opt/hyprflux/assets"
            chaotic = setup_isolated_keyring(
                gpgdir, temp, local_key=assets / "chaotic-key.asc",
                local_keyrings=assets / "chaotic-keyrings",
            )
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Chaotic-AUR key setup unavailable: {error}")
        if chaotic:
            text += f"\n[chaotic-aur]\nInclude = {chaotic_mirrorlist}\n"
        else:
            print("Chaotic-AUR prefetch disabled; caching official repositories only.")
        config = temp / "pacman.conf"
        config.write_text(text)
        dbpath = temp / "db"
        (dbpath / "local").mkdir(parents=True)
        (dbpath / "sync").mkdir(parents=True)
        logfile = temp / "pacman.log"
        synced = False
        for attempt in range(1, args.attempts + 1):
            if run(config, dbpath, cache, logfile, "-Sy", timeout=300).returncode == 0:
                synced = True
                break
            print(f"Repository sync attempt {attempt}/{args.attempts} failed; retrying...")
        if not synced:
            raise SystemExit("Package prefetch failed to sync repository metadata")
        available = set(subprocess.check_output(
            ["pacman", "--config", str(config), "--dbpath", str(dbpath),
             "--cachedir", str(cache), "-Slq"],
            text=True,
        ).splitlines())
        if args.repository_list is not None:
            listing = subprocess.check_output(
                ["pacman", "--config", str(config), "--dbpath", str(dbpath),
                 "--cachedir", str(cache), "-Sl"],
                text=True,
            )
            args.repository_list.parent.mkdir(parents=True, exist_ok=True)
            args.repository_list.write_text(listing)
        selected = [package for package in packages if package in available]
        skipped = len(packages) - len(selected)
        print(f"Prefetch candidates: {len(packages)} requested, {len(selected)} in repositories, {skipped} AUR/unknown skipped"
              + (" (Chaotic-AUR enabled)." if chaotic else "."))
        if not selected:
            raise SystemExit("No repository packages matched the prefetch list")
        last = None
        for attempt in range(1, args.attempts + 1):
            result = run(config, dbpath, cache, logfile, "-Sw", "--needed", *selected, timeout=1200)
            if result.returncode == 0:
                return
            last = result.returncode
            print(f"Package prefetch attempt {attempt}/{args.attempts} failed; retrying...")
        raise SystemExit(f"Package prefetch failed after {args.attempts} attempts (exit {last})")


if __name__ == "__main__":
    main()

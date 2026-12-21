#!/usr/bin/env python3
"""Prefetch current repository packages into a build package cache.

Collects packages needed by the live ISO, target base system, HyprFlux desktop
transaction, and extended application bundle candidates, then downloads them
with pacman using an isolated sync database so the build host's database is
never modified. AUR-only names are filtered out against the current repos.
"""
import argparse
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

PACKAGE = re.compile(r"^[a-z0-9@_+.-]+$")

# Repository packages from the extended application bundle. Names that are
# AUR-only today are filtered against the synced repository list.
FULL_BUNDLE_CANDIDATES = (
    "inxi", "swww", "unzip", "cava", "loupe", "gnome-system-monitor",
    "mousepad", "mpv-mpris", "nvtop", "pacman-contrib", "qalculate-gtk",
    "yt-dlp", "qt6-5compat", "npm", "rclone", "lazygit", "github-cli",
    "alacritty", "tldr", "obs-studio", "vlc", "luacheck", "luarocks",
    "obsidian", "tuned", "ttf-noto-nerd", "kdenlive", "mpvpaper",
    "waybar-git", "visual-studio-code-bin", "64gram-desktop-bin",
    "vesktop", "foliate", "localsend-bin", "tuxedo-bin", "claude-code",
    "opencode-bin", "openai-codex-bin", "freedownloadmanager",
)


def tokens(text):
    text = re.sub(r"#.*", " ", text)
    return [token for token in re.findall(r"[\w@.+:-]+", text)]


def collect(root):
    root = Path(root)
    installer = (root / "airootfs/root/hyprflux-install.sh").read_text()
    wrapper = (root / "airootfs/root/lib/hyprflux-chroot-wrapper.sh").read_text()
    live = (root / "packages.x86_64").read_text()
    base_match = re.search(r"local base_pkgs=\((.*?)\n\s*\)", installer, re.S)
    if base_match is None:
        raise ValueError("Could not extract base_pkgs from installer")
    base = tokens(base_match.group(1))
    desktop_match = re.search(
        r"pacman_retry -S --needed --noconfirm (hyprland.*?)\n\s*\|", wrapper, re.S)
    if desktop_match is None:
        raise ValueError("Could not extract HyprFlux desktop package transaction")
    desktop = tokens(desktop_match.group(1).replace("\\\n", " "))
    live_packages = [line.split("#", 1)[0].strip() for line in live.splitlines()]
    live_packages = [line for line in live_packages if line]
    packages = []
    for group in (live_packages, base, desktop, FULL_BUNDLE_CANDIDATES):
        for package in group:
            if PACKAGE.fullmatch(package) and package not in packages:
                packages.append(package)
    return packages


def run(config, dbpath, cachedir, logfile, *args, check=True):
    command = [
        "pacman", "--config", str(config), "--dbpath", str(dbpath),
        "--logfile", str(logfile), "--cachedir", str(cachedir),
        "--noconfirm", "--disable-download-timeout", *args,
    ]
    return subprocess.run(command, check=check)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, required=True, help="Package cache directory to fill")
    parser.add_argument("--config", type=Path, required=True, help="pacman.conf to use for downloads")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--attempts", type=int, default=3)
    args = parser.parse_args()
    cache = args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    packages = collect(args.root)
    with tempfile.TemporaryDirectory(prefix="hyprflux-prefetch-") as temp_raw:
        temp = Path(temp_raw)
        config = temp / "pacman.conf"
        text = args.config.read_text()
        mirrorlist = temp / "mirrorlist"
        mirrorlist.write_text(
            "Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch\n"
            "Server = https://fastly.mirror.pkgbuild.com/$repo/os/$arch\n"
            "Server = https://mirror.rackspace.com/archlinux/$repo/os/$arch\n"
            "Server = https://mirrors.mit.edu/archlinux/$repo/os/$arch\n"
            "Server = https://mirror.fcix.net/archlinux/$repo/os/$arch\n"
            "Server = https://ftp.halifax.rwth-aachen.de/archlinux/$repo/os/$arch\n"
        )
        text = text.replace("/etc/pacman.d/mirrorlist", str(mirrorlist))
        options = ""
        if "DisableDownloadTimeout" not in text:
            options += "DisableDownloadTimeout\n"
        if "ParallelDownloads" not in text:
            options += "ParallelDownloads = 5\n"
        if options:
            text = text.replace("[options]\n", "[options]\n" + options, 1)
        config.write_text(text)
        dbpath = temp / "db"
        (dbpath / "local").mkdir(parents=True)
        (dbpath / "sync").mkdir(parents=True)
        logfile = temp / "pacman.log"
        run(config, dbpath, cache, logfile, "-Sy")
        available = subprocess.check_output(
            ["pacman", "--config", str(config), "--dbpath", str(dbpath),
             "--cachedir", str(cache), "-Slq"],
            text=True,
        ).splitlines()
        available = set(available)
        selected = [package for package in packages if package in available]
        skipped = len(packages) - len(selected)
        print(f"Prefetch candidates: {len(packages)} requested, {len(selected)} in repositories, {skipped} AUR/unknown skipped.")
        if not selected:
            raise SystemExit("No repository packages matched the prefetch list")
        last = None
        for attempt in range(1, args.attempts + 1):
            result = run(config, dbpath, cache, logfile, "-Sw", "--needed", *selected, check=False)
            if result.returncode == 0:
                return
            last = result.returncode
            print(f"Package prefetch attempt {attempt}/{args.attempts} failed; retrying...")
        raise SystemExit(f"Package prefetch failed after {args.attempts} attempts (exit {last})")


if __name__ == "__main__":
    main()

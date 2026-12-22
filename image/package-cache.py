#!/usr/bin/env python3
"""Copy the current signed packages from the build cache into a repository."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess

ARCHIVE = re.compile(r"[A-Za-z0-9@_+.:~-]+\.pkg\.tar\.(?:zst|xz|gz)")
PRIORITY = ('linux', 'linux-firmware', 'mkinitcpio', 'glibc', 'systemd', 'pacman',
            'archlinux-keyring', 'grub', 'networkmanager', 'mesa', 'hyprland',
            'waybar', 'waybar-git', 'wlogout', 'yay-bin', 'pipewire',
            'wireplumber', 'sddm', 'firefox', 'chromium')


def identity(name):
    if not ARCHIVE.fullmatch(name):
        raise ValueError('Invalid package archive filename')
    package, version, release, arch = name.split('.pkg.tar.')[0].rsplit('-', 3)
    if arch not in ('x86_64', 'any'):
        raise ValueError('Cache only supports x86_64/any packages')
    return package, f'{version}-{release}', arch


def repository_versions(path):
    versions = {}
    for line in path.read_text().splitlines():
        fields = line.split()
        if len(fields) >= 3:
            versions.setdefault(fields[1], fields[2])
    return versions


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def stage(source, destination, limit, versions=None):
    if not source.is_dir():
        raise ValueError('Package cache source is not a directory')
    destination.mkdir(parents=True, exist_ok=False)
    entries = []
    total = 0
    selected = {}
    skipped_stale = 0
    # Prefer a current repository version, never several cached versions of the
    # same package. Repo metadata is a build input, not installed into the ISO.
    for archive in sorted(source.iterdir()):
        signature = archive.with_name(archive.name + '.sig')
        if (not ARCHIVE.fullmatch(archive.name) or archive.is_symlink()
                or not archive.is_file() or signature.is_symlink()
                or not signature.is_file()):
            continue
        try:
            package, version, arch = identity(archive.name)
        except ValueError:
            continue
        if versions is not None and versions.get(package, '').removeprefix('0:') != version.removeprefix('0:'):
            skipped_stale += 1
            continue
        key = (package, arch)
        if key in selected:
            previous, previous_version = selected[key]
            if version != previous_version:
                if not shutil.which('vercmp'):
                    raise ValueError('vercmp or a repository version list is required to choose cached versions safely')
                comparison = int(subprocess.check_output(['vercmp', version, previous_version], text=True))
                if comparison <= 0:
                    continue
            elif archive.suffix != '.zst':
                continue
        selected[key] = (archive, version)
    rank = {name: index for index, name in enumerate(PRIORITY)}
    packages = sorted(selected.items(), key=lambda pair: (
        rank.get(pair[0][0], len(rank)) if not pair[0][0].startswith('linux-firmware-') else rank['linux-firmware'],
        pair[0]))
    for _, (archive, _) in packages:
        signature = archive.with_name(archive.name + '.sig')
        size = archive.stat().st_size + signature.stat().st_size
        if total + size > limit:
            continue
        for item in (archive, signature):
            target = destination / item.name
            shutil.copyfile(item, target)
            target.chmod(0o644)
            entries.append(dict(name=item.name, size=target.stat().st_size,
                                sha256=digest(target)))
        total += size
    if not entries:
        raise ValueError('No signed package pairs fit the cache limit')
    (destination / 'manifest.json').write_text(json.dumps(dict(
        files=entries, selection='current-repository-versions' if versions is not None else 'newest-cached-version',
        skipped_stale=skipped_stale, priority=list(PRIORITY)), indent=2) + '\n')
    print(f'Staged {len(entries) // 2} package pairs ({total} bytes).')
    print(f'Skipped {skipped_stale} stale/non-repository archives; base/Desktop packages take priority.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=('stage',))
    parser.add_argument('source', type=Path)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--limit-mib', type=int, default=2048)
    parser.add_argument('--repository-list', type=Path, help='Build host pacman -Sl output; exclude stale/unavailable versions')
    args = parser.parse_args()
    if args.limit_mib <= 0:
        parser.error('Cache limit must be positive')
    try:
        stage(args.source, args.destination, args.limit_mib * 2**20,
              repository_versions(args.repository_list) if args.repository_list else None)
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f'Package cache: {error}\n')


if __name__ == '__main__':
    main()

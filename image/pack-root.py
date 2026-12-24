#!/usr/bin/env python3
"""Compress the prepared system for the ISO.

    pack-root.py LIVE_ROOT IMAGE

Replaces IMAGE/root with files that lib/unpack-system.sh reads:

    firmware-files     firmware to compress again on the disk
    live-files         files the live system has as well; copied from there
    directories.tar    every folder with its owner, permissions and time
    system-N.tar.zst   everything else, for parallel unpacking
    boot/              contents of /boot, which may be a FAT partition
    size               KiB on disk, for the progress bar

squashfs compresses blocks of 1 MiB. Many files here are nearly the same (font
variants, several Chromium-based applications), so similar files are put next to
each other in a long zstd stream, which is about 40 % smaller.

Files that the live system does not need are removed from it first, so that they
are only in these archives. Firmware consists of single zstd files, which hides
how similar they are; it is archived without that compression.
"""
import filecmp
import os
import re
from pathlib import Path
import shutil
import stat
import subprocess
import sys

ARCHIVES = 3
# 128 MiB is the largest window zstd accepts without extra options, and what
# every unpacking process needs in memory.
ZSTD = ['zstd', '-T4', '--ultra', '-22', '--long=27', '--quiet']
TAR = ['tar', '--create', '--no-recursion', '--numeric-owner', '--xattrs', '--xattrs-include=*',
       '--null', '--verbatim-files-from']
# Never used by the installer; the installed system keeps all of it.
LIVE_UNUSED = ('usr/include', 'usr/share/doc', 'usr/share/gir-1.0', 'usr/share/gtk-doc',
               'usr/share/help', 'usr/share/info', 'usr/share/man', 'usr/share/vim/vim*/doc',
               'usr/share/locale/*/LC_MESSAGES', 'usr/lib/*.a', 'usr/lib/firmware/intel/sof*',
               'usr/lib/firmware/intel/avs')
FIRMWARE = 'usr/lib/firmware/'
WIFI = re.compile(r'(iwlwifi-.+)-c?(\d+)\.ucode\.zst')


def trim_live(live):
    for pattern in LIVE_UNUSED:
        for path in live.glob(pattern):
            if path.is_dir() and not path.is_symlink():
                shutil.rmtree(path)
            else:
                path.unlink()
    # Every Intel Wi-Fi card has firmware for many driver versions. The live
    # system has one kernel, which takes the newest that its driver knows.
    kernel, = (live / 'usr/lib/modules').iterdir()
    known = {}
    for name in subprocess.check_output(['modinfo', '--basedir', live, '-k', kernel.name,
                                         '-F', 'firmware', 'iwlwifi'], text=True).split():
        match = WIFI.fullmatch(os.path.basename(name) + '.zst')
        if match:
            known[match[1]] = int(match[2])
    if not known:
        raise SystemExit('The Intel Wi-Fi driver lists no firmware.')
    cards = {}
    for path in (live / FIRMWARE / 'intel/iwlwifi').glob('*.ucode.zst'):
        match = WIFI.fullmatch(path.name)
        if match and not path.is_symlink():
            cards.setdefault(match[1], []).append((int(match[2]), path))
    for card, versions in cards.items():
        # Some cards use the files of a sibling and are not listed.
        limit = known.get(card, max(known.values()))
        newest = max((number for number, _ in versions if number <= limit), default=None)
        for number, path in versions:
            if newest is not None and number != newest:
                path.unlink()


def unpack_firmware(root, files):
    """Replace FILE.zst by FILE in root and in the list; return the new names."""
    names = [entry[0][3] for entry in files if entry[0][3].startswith(FIRMWARE)
             and entry[0][3].endswith('.zst') and not os.path.islink(root / entry[0][3])]
    for name in names:
        if os.lstat(root / name).st_nlink != 1 or os.path.lexists(root / name[:-4]):
            raise SystemExit(f'Unexpected firmware file: {name}')
    for start in range(0, len(names), 200):
        # Keeps owner, permissions and time.
        subprocess.run(['zstd', '-d', '--rm', '--quiet', '--', *names[start:start + 200]], cwd=root, check=True)
    selected = set(names)
    for index, ((_, _, _, name), _) in enumerate(files):
        if name in selected:
            name = name[:-4]
            base = os.path.basename(name)
            files[index] = ((base.rpartition('.')[2], base, name, name), os.lstat(root / name).st_size + 1024)
    files.sort()
    return [name[:-4] for name in names]


def attributes(path):
    info = os.lstat(path)
    return (info.st_size, info.st_mode, info.st_uid, info.st_gid, int(info.st_mtime),
            [(name, os.getxattr(path, name, follow_symlinks=False))
             for name in sorted(os.listxattr(path, follow_symlinks=False))])


def scan(root, live):
    folders, files, shared = ['.'], [], []
    first_link = {}
    for folder, names, others in os.walk(root):
        if folder == str(root):
            names.remove('boot')
        for name in names + others:
            path = os.path.join(folder, name)
            relative = os.path.relpath(path, root)
            info = os.lstat(path)
            if stat.S_ISDIR(info.st_mode):
                folders.append(relative)
                continue
            twin = os.path.join(live, relative)
            # Small files compress better than a list of their names.
            if (stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size > 4096
                    and os.path.isfile(twin) and not os.path.islink(twin)
                    and attributes(path) == attributes(twin) and filecmp.cmp(path, twin, shallow=False)):
                shared.append(relative)
                continue
            # Similar files have the same extension or name. Hard links must
            # stay in one archive.
            order = first_link.setdefault((info.st_dev, info.st_ino), relative)
            base = os.path.basename(order)
            extension = base.rpartition('.')[2] if '.' in base else ''
            files.append(((extension, base, order, relative), info.st_size + 1024))
    files.sort()
    return sorted(folders), files, sorted(shared)


def split(files):
    """Cut the sorted list into ARCHIVES parts of about the same size."""
    total = sum(size for _, size in files)
    parts, done, previous = [[] for _ in range(ARCHIVES)], 0, None
    index = 0
    for (_, _, order, name), size in files:
        if order != previous:
            index = min(done * ARCHIVES // total, ARCHIVES - 1)
        parts[index].append(name)
        done += size
        previous = order
    return parts


def archive(root, names, output, compress):
    with output.open('wb') as target:
        tar = subprocess.Popen([*TAR, '--directory', root, '--files-from=-'], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE if compress else target)
        packer = subprocess.Popen(ZSTD, stdin=tar.stdout, stdout=target) if compress else None
        if packer:
            tar.stdout.close()
        tar.communicate('\0'.join(names).encode())
        if tar.returncode or (packer and packer.wait()):
            raise SystemExit(f'Could not write {output}')


def main():
    live, image = (Path(argument).resolve() for argument in sys.argv[1:])
    root = image / 'root'
    trim_live(live)
    folders, files, shared = scan(root, live)
    for name in folders + shared + [entry[0][3] for entry in files]:
        if '\n' in name:
            raise SystemExit(f'Unsupported file name: {name!r}')
    if not shared:
        # unsquashfs would take an empty list for "everything".
        raise SystemExit('The live system has no files in common with the image.')
    used = subprocess.check_output(['du', '-skx', root], text=True).split()[0]
    (image / 'size').write_text(used + '\n')
    firmware = unpack_firmware(root, files)
    (image / 'firmware-files').write_text(''.join(name + '\n' for name in firmware))
    (image / 'live-files').write_text('\n'.join(shared) + '\n')
    shutil.copytree(root / 'boot', image / 'boot')
    archive(root, folders, image / 'directories.tar', False)
    for number, names in enumerate(split(files), 1):
        archive(root, names, image / f'system-{number}.tar.zst', True)
    shutil.rmtree(root)
    for item in sorted(image.iterdir()):
        if item.is_file():
            print(f'{item.stat().st_size:>12} {item.name}')
    print(f'{len(shared)} files are shared with the live system.')


if __name__ == '__main__':
    main()

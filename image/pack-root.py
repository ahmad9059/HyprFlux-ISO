#!/usr/bin/env python3
"""Compress the prepared system for the ISO.

    pack-root.py LIVE_ROOT IMAGE

Replaces IMAGE/root with files that lib/unpack-system.sh reads:

    live-files         files the live system has as well; copied from there
    directories.tar    every folder with its owner, permissions and time
    system-N.tar.zst   everything else, for parallel unpacking
    boot/              contents of /boot, which may be a FAT partition
    size               KiB on disk, for the progress bar

squashfs compresses blocks of 1 MiB. Many files here are nearly the same (font
variants, five Chromium-based applications), so similar files are put next to
each other in a long zstd stream, which is about 40 % smaller.
"""
import filecmp
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys

ARCHIVES = 3
# 128 MiB is the largest window zstd accepts without extra options, and what
# every unpacking process needs in memory.
ZSTD = ['zstd', '-T4', '-19', '--long=27', '--quiet']
TAR = ['tar', '--create', '--no-recursion', '--numeric-owner', '--xattrs', '--xattrs-include=*',
       '--null', '--verbatim-files-from']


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
    folders, files, shared = scan(root, live)
    for name in folders + shared + [entry[0][3] for entry in files]:
        if '\n' in name:
            raise SystemExit(f'Unsupported file name: {name!r}')
    if not shared:
        # unsquashfs would take an empty list for "everything".
        raise SystemExit('The live system has no files in common with the image.')
    used = subprocess.check_output(['du', '-skx', root], text=True).split()[0]
    (image / 'size').write_text(used + '\n')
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

import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('pack_root', ROOT / 'image/pack-root.py')
pack = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pack)


def write(path, data=b'x'):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


class PackRootTests(unittest.TestCase):
    def test_live_system_keeps_the_wifi_firmware_its_driver_loads(self):
        with tempfile.TemporaryDirectory() as temp:
            live = Path(temp)
            (live / 'usr/lib/modules/7.0').mkdir(parents=True)
            wifi = live / 'usr/lib/firmware/intel/iwlwifi'
            for name in ('gl-c0-98', 'gl-c0-c106', 'gl-c0-c107', 'gl-c0-c108', '8265-36', '8265-34', 'bz-b0-c107', 'bz-b0-100'):
                write(wifi / f'iwlwifi-{name}.ucode.zst')
            write(wifi / 'iwlwifi-gl-c0.pnvm.zst')
            for name in ('usr/share/man/man1/a.1.gz', 'usr/share/locale/de/LC_MESSAGES/a.mo', 'usr/lib/a.a',
                         'usr/lib/firmware/intel/sof/a.zst'):
                write(live / name)
            write(live / 'usr/share/locale/locale.alias')
            listed = 'intel/iwlwifi/iwlwifi-gl-c0-c107.ucode\niwlwifi-8265-36.ucode\niwlwifi-gl-c0.pnvm\n'
            with mock.patch.object(pack.subprocess, 'check_output', return_value=listed):
                pack.trim_live(live)
            self.assertEqual({p.name for p in wifi.iterdir()}, {
                'iwlwifi-gl-c0-c107.ucode.zst', 'iwlwifi-8265-36.ucode.zst',
                'iwlwifi-bz-b0-c107.ucode.zst', 'iwlwifi-gl-c0.pnvm.zst'})
            self.assertFalse((live / 'usr/share/man').exists())
            self.assertFalse((live / 'usr/lib/a.a').exists())
            self.assertFalse((live / 'usr/lib/firmware/intel/sof').exists())
            self.assertTrue((live / 'usr/share/locale/locale.alias').exists())

    def test_firmware_is_archived_raw_and_compressed_again_on_the_disk(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            live, image, target, binaries = (base / name for name in ('live', 'image', 'target', 'bin'))
            root = image / 'root'
            target.mkdir()
            content = os.urandom(50000)
            packed = subprocess.run(['zstd', '-q'], input=content, stdout=subprocess.PIPE, check=True).stdout
            for tree in (live, root):
                write(tree / 'usr/lib/firmware/shared.bin.zst', packed)
            firmware = root / 'usr/lib/firmware/own file.bin.zst'
            write(firmware, packed)
            (root / 'usr/lib/firmware/link.bin.zst').symlink_to('own file.bin.zst')
            write(root / 'usr/bin/bash')
            (root / 'usr/bin/bash').chmod(0o755)
            for path in (firmware, live / 'usr/lib/firmware/shared.bin.zst', root / 'usr/lib/firmware/shared.bin.zst'):
                os.utime(path, (1000, 1000))
                path.chmod(0o640)
            write(root / 'boot/ucode.img')
            with mock.patch.object(pack, 'trim_live'), mock.patch('builtins.print'), \
                    mock.patch.object(pack.sys, 'argv', ['pack-root.py', str(live), str(image)]):
                pack.main()
            self.assertEqual((image / 'firmware-files').read_text(), 'usr/lib/firmware/own file.bin\n')
            # The live system is a squashfs on the ISO; copy its files here.
            write(binaries / 'unsquashfs', b'#!/bin/bash\nwhile [[ $1 != -dest ]]; do shift; done\n'
                  b'tar -C "$5" -T "$4" -c | tar -C "$2" -x\n')
            (binaries / 'unsquashfs').chmod(0o755)
            result = subprocess.run(['bash', str(ROOT / 'airootfs/root/lib/unpack-system.sh'), image, live, target],
                                    env={**os.environ, 'PATH': f'{binaries}:{os.environ["PATH"]}'},
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            installed = target / 'usr/lib/firmware'
            self.assertEqual({p.name for p in installed.iterdir()},
                             {'shared.bin.zst', 'own file.bin.zst', 'link.bin.zst'})
            for name in ('own file.bin.zst', 'link.bin.zst', 'shared.bin.zst'):
                self.assertEqual(subprocess.check_output(['zstd', '-dcq'], input=(installed / name).read_bytes()), content)
            info = (installed / 'own file.bin.zst').stat()
            self.assertEqual((info.st_mode & 0o777, int(info.st_mtime)), (0o640, 1000))

    def test_shallow_plugins_keep_the_tag_of_their_version(self):
        with tempfile.TemporaryDirectory() as temp:
            plugin = Path(temp) / 'plugin'
            env = {**os.environ, 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_CONFIG_NOSYSTEM': '1'}

            def git(*args):
                return subprocess.run(['git', '-C', str(plugin), '-c', 'user.name=T', '-c', 'user.email=t@example.invalid',
                                       *args], env=env, check=True, capture_output=True, text=True).stdout.strip()
            plugin.mkdir()
            git('init', '-q', '-b', 'main')
            for version in ('v1', 'v2'):
                (plugin / 'file').write_text(version)
                git('add', '.')
                git('commit', '-qm', version)
                git('tag', '-a', version, '-m', version)
            commit = git('rev-parse', 'HEAD')
            subprocess.run(['bash', str(ROOT / 'image/shallow-repository.sh'), str(plugin)], check=True)
            self.assertEqual(git('describe', '--tags', '--exact-match'), 'v2')
            self.assertEqual(git('tag'), 'v2')
            self.assertEqual(git('rev-parse', 'HEAD'), commit)
            self.assertEqual(git('rev-list', '--count', 'HEAD'), '1')
            self.assertEqual(git('status', '--porcelain'), '')


if __name__ == '__main__':
    unittest.main()

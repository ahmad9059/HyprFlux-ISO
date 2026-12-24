"""scripts/upload-r2.sh against a local folder instead of the R2 bucket."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
OLD, CURRENT, NEW = (f'hyprflux-2026.{day}-x86_64.iso' for day in ('12.01', '12.11', '12.11.2'))


@unittest.skipUnless(shutil.which('rclone') and shutil.which('jq'), 'needs rclone and jq')
class PublishingTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        self.bucket = self.temp / 'bucket'
        for name in (OLD, CURRENT):
            self.make_iso(self.bucket / 'v2.0.0', name)
        self.latest = self.bucket / 'latest.json'
        self.latest.write_text(json.dumps({'path': f'v2.0.0/{CURRENT}'}))
        self.iso = self.make_iso(self.temp / 'build', NEW)

    def make_iso(self, folder, name):
        folder.mkdir(parents=True, exist_ok=True)
        content = name.encode() * 100
        (folder / name).write_bytes(content)
        (folder / f'{name}.sha256').write_text(f'{hashlib.sha256(content).hexdigest()}  {name}\n')
        return folder / name

    def publish(self, iso=None, **env):
        env = {**os.environ, 'HYPRFLUX_R2_CONFIG': str(self.temp / 'none'), 'HYPRFLUX_R2_BUCKET': str(self.bucket),
               'HYPRFLUX_PUBLIC_URL': f'file://{self.bucket}', **env}
        return subprocess.run(['bash', 'scripts/upload-r2.sh', 'v2.0.0', str(iso or self.iso)],
                              cwd=ROOT, env=env, capture_output=True, text=True)

    def isos(self):
        return sorted(path.name for path in self.bucket.rglob('*.iso'))

    def assert_unchanged(self, result):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.isos(), [OLD, CURRENT])
        self.assertEqual(json.loads(self.latest.read_text())['path'], f'v2.0.0/{CURRENT}')

    def test_new_iso_replaces_the_oldest_and_keeps_the_previous(self):
        result = self.publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.isos(), [CURRENT, NEW])
        self.assertEqual(len(list(self.bucket.rglob('*.sha256'))), 2)
        latest = json.loads(self.latest.read_text())
        self.assertEqual(latest['path'], f'v2.0.0/{NEW}')
        self.assertEqual(latest['previous'], f'v2.0.0/{CURRENT}')
        self.assertEqual(latest['size'], self.iso.stat().st_size)
        self.assertEqual(latest['sha256'], hashlib.sha256(self.iso.read_bytes()).hexdigest())

    def test_nothing_changes_when_the_current_iso_is_unknown(self):
        self.latest.unlink()
        result = self.publish()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.isos(), [OLD, CURRENT])
        self.assertFalse(self.latest.exists())

    def test_nothing_changes_when_the_current_iso_is_missing(self):
        self.latest.write_text(json.dumps({'path': 'v2.0.0/hyprflux-2026.01.01-x86_64.iso'}))
        self.assertNotEqual(self.publish().returncode, 0)
        self.assertEqual(self.isos(), [OLD, CURRENT])

    def test_nothing_changes_above_the_storage_limit(self):
        self.assert_unchanged(self.publish(HYPRFLUX_R2_LIMIT_BYTES='5000'))

    def test_nothing_changes_for_a_damaged_iso(self):
        self.iso.write_bytes(b'damaged')
        self.assert_unchanged(self.publish())

    def test_the_published_iso_is_never_replaced(self):
        self.assert_unchanged(self.publish(self.bucket / 'v2.0.0' / CURRENT))

    def test_a_bad_public_copy_does_not_become_the_latest(self):
        result = self.publish(HYPRFLUX_PUBLIC_URL=f'file://{self.temp}/elsewhere')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(CURRENT, self.isos())
        self.assertEqual(json.loads(self.latest.read_text())['path'], f'v2.0.0/{CURRENT}')
        # The next run cleans up and succeeds.
        self.assertEqual(self.publish().returncode, 0)
        self.assertEqual(self.isos(), [CURRENT, NEW])


class RefreshWorkflowTests(unittest.TestCase):
    def test_only_tested_isos_are_published(self):
        workflow = (ROOT / '.github/workflows/refresh-iso.yml').read_text()
        self.assertIn('needs: [build, test]', workflow)
        self.assertIn('firmware: [uefi, bios]', workflow)
        self.assertIn('bash tests/ci-vm-test.sh', workflow)
        self.assertNotIn('continue-on-error', workflow)

        self.assertIn("github.event_name != 'workflow_dispatch' || inputs.publish", workflow)


@unittest.skipUnless(shutil.which('jq'), 'needs jq')
class VersionTests(unittest.TestCase):
    def test_every_iso_of_a_day_gets_its_own_name(self):
        for published, expected in (('2026.12.24', '2026.12.25'), ('2026.12.24.3', '2026.12.25'),
                                    ('2026.12.25', '2026.12.25.2'), ('2026.12.25.2', '2026.12.25.3'),
                                    ('2026.12.25.9', '2026.12.25.10')):
            with tempfile.TemporaryDirectory() as temp:
                (Path(temp) / 'latest.json').write_text(json.dumps({'file': f'hyprflux-{published}-x86_64.iso'}))
                env = {**os.environ, 'HYPRFLUX_TODAY': '2026.12.25', 'HYPRFLUX_PUBLIC_URL': f'file://{temp}'}
                result = subprocess.run(['bash', 'scripts/next-iso-version.sh'], cwd=ROOT, env=env, capture_output=True, text=True)
                self.assertEqual(result.stdout.strip(), expected, result.stderr)


if __name__ == '__main__':
    unittest.main()

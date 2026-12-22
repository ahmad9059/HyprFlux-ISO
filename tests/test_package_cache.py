"""Root-free package-cache and hardware-inventory tests; no network required."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def module(filename):
    spec = importlib.util.spec_from_file_location(filename, ROOT / 'airootfs/root/lib' / filename)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


class PackageCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'
        self.source.mkdir()
        self.cache = module('package-cache.py')
        self.name = 'linux-1.0-1-x86_64.pkg.tar.zst'
        (self.source / self.name).write_bytes(b'fixture package')
        (self.source / (self.name + '.sig')).write_bytes(b'fixture signature')
        self.staged = self.root / 'staged'
        self.target = self.root / 'target'

    def stage(self):
        self.cache.stage(self.source, self.staged, 1024)

    def test_stage_filters_partial_unsigned_and_symlink_files(self):
        (self.source / 'bad.pkg.tar.zst.part').write_bytes(b'partial')
        (self.source / 'unsigned.pkg.tar.zst').write_bytes(b'unsigned')
        (self.source / 'link.pkg.tar.zst').symlink_to(self.source / self.name)
        (self.source / 'link.pkg.tar.zst.sig').write_bytes(b'sig')
        self.stage()
        self.assertEqual(set(p.name for p in self.staged.iterdir()),
                         {self.name, self.name + '.sig', 'manifest.json'})

    def test_seed_preserves_existing_downloads_and_source(self):
        self.stage()
        original = (self.staged / self.name).read_bytes()
        self.cache.seed(self.staged, self.target, 0)
        self.assertEqual((self.target / self.name).read_bytes(), original)
        (self.target / self.name).write_bytes(b'existing download')
        self.cache.seed(self.staged, self.target, 0)
        self.assertEqual((self.target / self.name).read_bytes(), b'existing download')
        self.assertEqual((self.staged / self.name).read_bytes(), original)

    def test_corrupt_cache_rejected_before_copying(self):
        self.stage()
        (self.staged / self.name).write_bytes(b'corrupt')
        with self.assertRaises(ValueError):
            self.cache.seed(self.staged, self.target, 0)
        self.assertFalse(self.target.exists())

    def test_seeded_cache_directory_allows_download_user_access(self):
        self.stage()
        self.cache.seed(self.staged, self.target, 0)
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o755)

    def test_manifest_path_traversal_rejected(self):
        self.stage()
        (self.staged / 'manifest.json').write_text(json.dumps(dict(files=[
            dict(name='../escape.pkg.tar.zst', size=0, sha256='x')])))
        with self.assertRaises(ValueError):
            self.cache.seed(self.staged, self.target, 0)
        self.assertFalse(self.target.exists())

    def test_low_disk_reserve_skips_seed(self):
        self.stage()
        self.cache.seed(self.staged, self.target, 2**100)
        self.assertEqual(list(self.target.iterdir()), [])

    def test_limit_and_no_signed_pairs_fail_explicitly(self):
        with self.assertRaises(ValueError):
            self.cache.stage(self.source, self.staged, 1)

    def test_destination_symlink_is_never_overwritten(self):
        self.stage()
        self.target.mkdir()
        sentinel = self.root / 'sentinel'
        sentinel.write_bytes(b'keep')
        (self.target / self.name).symlink_to(sentinel)
        self.cache.seed(self.staged, self.target, 0)
        self.assertEqual(sentinel.read_bytes(), b'keep')

    def test_absent_cache_is_online_noop(self):
        self.cache.seed(self.root / 'absent', self.target, 0)
        self.assertFalse(self.target.exists())

    def test_curation_excludes_stale_versions_and_foreign_architectures(self):
        for name in ('linux-0.9-1-x86_64.pkg.tar.zst', 'linux-9.0-1-aarch64.pkg.tar.zst'):
            (self.source / name).write_bytes(b'old or foreign')
            (self.source / (name + '.sig')).write_bytes(b'signature')
        self.cache.stage(self.source, self.staged, 1024, {'linux': '1.0-1'})
        names = [row['name'] for row in json.loads((self.staged / 'manifest.json').read_text())['files']]
        self.assertEqual(set(names), {self.name, self.name + '.sig'})

    def test_base_packages_win_over_alphabetical_cache_entries(self):
        name = 'aaa-1-1-any.pkg.tar.zst'
        (self.source / name).write_bytes(b'fixture package')
        (self.source / (name + '.sig')).write_bytes(b'fixture signature')
        needed = sum(p.stat().st_size for p in self.source.iterdir() if p.name.startswith('linux-'))
        self.cache.stage(self.source, self.staged, needed, {'linux': '1.0-1', 'aaa': '1-1'})
        self.assertTrue((self.staged / self.name).exists())
        self.assertFalse((self.staged / name).exists())

    def test_seed_reports_every_package_for_the_progress_bar(self):
        import contextlib
        import io
        for name in ('aaa-1-1-any.pkg.tar.zst', 'aaa-1-1-any.pkg.tar.zst.sig'):
            (self.source / name).write_bytes(b'x' * 16)
        self.cache.stage(self.source, self.staged, 10**6, {'linux': '1.0-1', 'aaa': '1-1'})
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            self.cache.seed(self.staged, self.target, 0)
        lines = [line for line in output.getvalue().splitlines() if line.startswith('copying ')]
        self.assertEqual([line.split()[1] for line in lines], ['(0%)', '(50%)'])

    def test_seed_metrics_report_bytes_and_do_not_claim_network_savings(self):
        import json
        self.stage()
        report = self.root / 'metrics.json'
        self.cache.seed(self.staged, self.target, 0, report)
        result = json.loads(report.read_text())
        self.assertEqual(result['copied_pairs'], 1)
        self.assertEqual(result['copied_bytes'], 32)
        self.assertNotIn('network_bytes_saved', result)
        self.cache.seed(self.root / 'absent', self.target, 0, report)
        self.assertEqual(json.loads(report.read_text())['copied_pairs'], 0)

    def test_prefetch_collects_live_base_desktop_and_full_candidates(self):
        spec = importlib.util.spec_from_file_location(
            'prefetch_packages', ROOT / 'scripts/prefetch-packages.py')
        prefetch = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(prefetch)
        packages = prefetch.collect(ROOT)
        for expected in ('base', 'linux', 'grub', 'terminus-font', 'fzf', 'zsh', 'hyprland',
                         'sddm', 'firefox', 'ttf-jetbrains-mono-nerd', 'obs-studio',
                         'qt6-virtualkeyboard', 'cmake', 'scdoc', 'rust',
                         'waybar-git', 'wlogout', 'yay-bin', 'visual-studio-code-bin',
                         'libayatana-appindicator', 'libayatana-indicator',
                         'chaotic-keyring', 'chaotic-mirrorlist', 'awww',
                         'gtk-engine-murrine', 'google-chrome'):
            self.assertIn(expected, packages)
        self.assertEqual(len(packages), len(set(packages)))
        self.assertNotIn('--noconfirm', packages)
        build = (ROOT / 'build.sh').read_text()
        self.assertLess(build.index('scripts/prefetch-packages.py'),
                        build.index('package-cache.py" stage'))
        self.assertIn('HYPRFLUX_CACHE_LIMIT_MIB:-6144', build)
        self.assertIn('hyprflux-offline.db.tar.gz', build)
        self.assertIn('--include-sigs', build)
        self.assertIn('HYPRFLUX_PACKAGE_CACHE must point at the build package cache.', build)
        self.assertIn('cached HyprFlux source does not match pinned revision', build)
        self.assertIn('required cached asset missing', build)
        self.assertIn('cached wallpapers repository is missing', build)
        self.assertIn('cached webapp icons are missing', build)
        self.assertIn('chaotic-keyring chaotic-mirrorlist', build)
        self.assertIn('waybar-git wlogout awww google-chrome libayatana-appindicator libayatana-indicator', build)
        self.assertIn('git/AgentsTmux.git/objects', build)
        installer = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        self.assertIn('hyprflux-offline', installer)
        self.assertIn('configure_live_offline_pacman', installer)
        self.assertIn('write_target_offline_pacman_conf', installer)
        self.assertIn('pacman.conf.hyprflux-online', installer)
        self.assertIn('Restored online pacman repository configuration (including Chaotic-AUR)', installer)
        self.assertIn("Include = /etc/pacman.d/chaotic-mirrorlist", installer)
        wrapper = (ROOT / 'airootfs/root/lib/hyprflux-chroot-wrapper.sh').read_text()
        self.assertIn('OFFLINE_CACHE=true', wrapper)
        self.assertIn('ISAUR="sudo pacman"', wrapper)
        self.assertIn('PATCH_NVIM_EOF', wrapper)
        self.assertNotIn('PATCH_TMUX_EOF', wrapper)
        self.assertIn('Offline ISO package cache active', wrapper)
        self.assertIn('chaotic-keyring chaotic-mirrorlist', wrapper)
        self.assertIn('--populate-from /opt/hyprflux/assets/chaotic-keyrings', wrapper)
        self.assertIn('"$ASSET_ROOT/nvim-data/lazy"', wrapper)
        self.assertIn('https://git::@github.com/dracula/tmux', wrapper)
        self.assertIn('https://git::@github.com/christoomey/vim-tmux-navigator', wrapper)
        self.assertIn('https://git::@github.com/tmux-plugins/tmux-resurrect', wrapper)
        self.assertIn('https://git::@github.com/ahmad9059/AgentsTmux', wrapper)
        self.assertIn('export BROWSER="google-chrome-stable"', wrapper)
        self.assertIn('google-chrome-stable', wrapper)
        self.assertIn('google-chrome kvantum-qt5', wrapper)
        offline = wrapper.split('configure_chaotic_aur() {\n    if [[ "${OFFLINE_CACHE:-false}" == true ]]; then', 1)[1].split('\n    fi', 1)[0]
        self.assertLess(offline.index('pacman_retry -Sy --noconfirm'),
                        offline.index('chaotic-keyring chaotic-mirrorlist'))
        verifier = (ROOT / 'tests/guest-verify.sh').read_text()
        self.assertIn('HYPRFLUX_PACMAN_CONFIG_PASS', verifier)
        self.assertIn("grep -Eq '^\\[chaotic-aur\\]' /etc/pacman.conf", verifier)
        self.assertIn("grep -q '\\[hyprflux-offline\\]' /etc/pacman.conf", verifier)
        self.assertIn('pacman -Q chaotic-keyring chaotic-mirrorlist', verifier)
        self.assertIn('HYPRFLUX_NEOVIM_OFFLINE_PASS', verifier)
        self.assertIn('HYPRFLUX_TMUX_OFFLINE_PASS', verifier)
        self.assertIn('AgentsTmux', verifier)
        assets = (ROOT / 'scripts/fetch-hyprflux-assets.py').read_text()
        self.assertIn('dracula-tmux.git', assets)
        self.assertIn('vim-tmux-navigator.git', assets)
        self.assertIn('tmux-resurrect.git', assets)
        self.assertIn('AgentsTmux.git', assets)
        self.assertIn('c7d53621456180fb62e30e4cb7c875aff1148df1', assets)
        nvim_fetch = (ROOT / 'scripts/fetch-nvim-plugins.py').read_text()
        self.assertIn('Lazy! sync', nvim_fetch)
        self.assertIn('NVIM_OFFLINE_OK', nvim_fetch)
        self.assertIn('.hyprflux-complete', nvim_fetch)
        nvim_fetch_sh = (ROOT / 'scripts/fetch-nvim-plugins.sh').read_text()
        self.assertIn('hyprflux-iso-builder', nvim_fetch_sh)
        self.assertIn('fetch-nvim-plugins.py', nvim_fetch_sh)
        build = (ROOT / 'build.sh').read_text()
        self.assertIn('cached Neovim plugin data', build)
        self.assertIn('nvim-data/lazy/lazy.nvim', build)
        container = (ROOT / 'scripts/build-container.sh').read_text()
        self.assertIn('scripts/fetch-nvim-plugins.sh', container)
        self.assertIn('HYPRFLUX_PREFETCH_PACKAGES=${HYPRFLUX_PREFETCH_PACKAGES:-1}', container)
        self.assertIn("    '') cache_source=/var/cache/pacman/pkg", container)
        self.assertIn('--with-package-cache) cache_source=/var/cache/pacman/pkg; shift', container)

    def test_build_preserves_previous_images_and_uses_staged_profile(self):
        script = (ROOT / 'build.sh').read_text()
        self.assertNotIn('rm -rf "${WORK_DIR}" "${OUT_DIR}"', script)
        self.assertIn('out/build-', script)
        self.assertIn('"${PROFILE_DIR}"', script)
        self.assertIn('HYPRFLUX_PACKAGE_CACHE', script)
        self.assertLess(script.index('flock -n 9'), script.index('rm -rf "${WORK_DIR}"'))
        self.assertNotIn('if [[ -n "${HYPRFLUX_PACKAGE_CACHE:-}" ||', script)
        workflow = (ROOT / '.github/workflows/build-iso.yml').read_text()
        self.assertIn('fetch-aur-packages.sh', workflow)
        self.assertIn('HYPRFLUX_PACKAGE_CACHE: /var/cache/pacman/pkg', workflow)

    def test_inventory_does_not_force_resolution_or_drm_card(self):
        hardware = module('hardware-report.py')
        sysroot = self.root / 'sys'
        device = sysroot / 'bus/pci/devices/0000:01:00.0'
        device.mkdir(parents=True)
        (device / 'class').write_text('0x030000')
        (device / 'vendor').write_text('0x10de')
        (device / 'device').write_text('0x1234')
        connector = sysroot / 'class/drm/card1-eDP-1'
        connector.mkdir(parents=True)
        (connector / 'status').write_text('connected')
        (connector / 'modes').write_text('2560x1600\n1920x1200\n')
        report = hardware.inventory(sysroot)
        self.assertEqual(report['connectors'][0]['modes'][0], '2560x1600')
        self.assertIn('No live kernel driver', report['warnings'][0])
        wrapper = (ROOT / 'airootfs/root/lib/hyprflux-chroot-wrapper.sh').read_text()
        self.assertIn('mode = "preferred"', wrapper)
        self.assertIn('monitor=,preferred,auto,1', wrapper)


if __name__ == '__main__':
    unittest.main()

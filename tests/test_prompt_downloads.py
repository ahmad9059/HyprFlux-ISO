"""Focused cancellation, connectivity and base-download regression checks."""
from pathlib import Path
import tempfile
import unittest

from test_installer import ROOT, bash


class PromptDownloadTests(unittest.TestCase):
    def check_bash(self, code):
        result = bash('set -euo pipefail\n' + code)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_text_input_distinguishes_cancel_from_submitted_blank(self):
        source = (ROOT / 'airootfs/root/lib/tui.sh').read_text()
        function = 'tui_input() {' + source.split('tui_input() {', 1)[1].split('\n}', 1)[0] + '\n}'
        # Redirect only terminal control bytes; gum output/status are real shell
        # values. No physical terminal or production prompt is modified.
        function = function.replace('/dev/tty', '/dev/null')
        self.check_bash(function + '''
            ANSI_SHOW_CURSOR= ANSI_HIDE_CURSOR= PAD= LOGO_DISPLAY_WIDTH=60
            gum() { return 130; }
            value=unexpected
            if value=$(tui_input Hostname hyprflux); then exit 10; fi
            [[ -z "$value" ]]
            gum() { return 0; }
            [[ $(tui_input Hostname hyprflux) == hyprflux ]]
            gum() { printf custom-name; }
            [[ $(tui_input Hostname hyprflux) == custom-name ]]
        ''')

    def test_locale_defaults_to_english_without_a_selection_step(self):
        installer = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        self.assertNotIn('step_locale', installer)
        self.assertNotIn('Locale Configuration', installer)
        self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            [[ "$INSTALL_LOCALE" == en_US.UTF-8 ]]
        ''')

    def test_guest_locale_assertion_accepts_glibc_whitespace_not_comments(self):
        fixture = (ROOT / 'tests/guest-install.sh').read_text()
        assertion = next(line.strip() for line in fixture.splitlines()
                         if 'grep -Eq' in line and 'locale.gen' in line)
        with tempfile.TemporaryDirectory() as temp:
            etc = Path(temp) / 'etc'
            etc.mkdir()
            for content, accepted in [('en_US.UTF-8 UTF-8  \n', True),
                                      ('en_US.UTF-8\tUTF-8\n', True),
                                      ('#en_US.UTF-8 UTF-8\n', False)]:
                (etc / 'locale.gen').write_text(content)
                result = bash(f'MOUNT_POINT={temp!r}\n' + assertion)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)

    def test_wizard_removes_keyboard_profile_review_menus_and_defaults(self):
        source = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        main = source.split('main() {', 1)[1]
        for removed in ('step_keyboard', 'step_profile', 'step_review'):
            self.assertNotIn(removed, main)
            self.assertNotIn(f'{removed}()', source)
        self.assertIn('INSTALL_PROFILE="full"', source)
        self.assertIn('INSTALL_KEYMAP="us"', source)
        self.assertIn('INSTALL_XKB_LAYOUT="us"', source)
        self.assertLess(main.index('step_disk '), main.index('prepare_installation'))
        self.assertLess(main.index('prepare_installation'), main.index('step_base_install'))

    def test_required_prompt_cancellation_exits_cleanly_before_next_step(self):
        for step in ('step_timezone', 'step_hostname', 'step_user'):
            with self.subTest(step=step):
                result = self.check_bash('''
                    source airootfs/root/hyprflux-install.sh
                    show_banner() { :; }
                    set_status() { :; }
                    tui_print() { :; }
                    log_warn() { printf 'CANCELLED\\n'; }
                    curl() { return 1; }
                    timedatectl() { printf UTC; }
                    list_utf8_locales() { printf en_US.UTF-8; }
                    tui_search() { cat >/dev/null; return 130; }
                    tui_menu() { return 130; }
                    tui_input() { return 130; }
                ''' + step + '\nprintf "WRONGLY_CONTINUED\\n"')
                self.assertIn('CANCELLED', result.stdout)
                self.assertNotIn('WRONGLY_CONTINUED', result.stdout)

    def test_password_cancellation_is_not_an_install_failure(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            show_banner() { :; }
            set_status() { :; }
            log_warn() { printf 'CANCELLED\\n'; }
            tui_input() { printf fluxfixture; }
            validate_username() { return 0; }
            tui_password() { return 130; }
            step_user
            printf 'WRONGLY_CONTINUED\\n'
        ''')
        self.assertIn('CANCELLED', result.stdout)
        self.assertNotIn('WRONGLY_CONTINUED', result.stdout)

    def test_disk_menu_reselection_does_not_accumulate_stack_frames(self):
        self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            show_banner() { :; }
            set_status() { :; }
            tui_menu() { printf 'Automatic (wipe entire disk)'; }
            rounds=0
            step_disk_auto() {
                (( ${#FUNCNAME[@]} < 10 ))
                rounds=$((rounds + 1))
                INSTALL_RESELECT_DISK=true
                if (( rounds == 200 )); then INSTALL_RESELECT_DISK=false; fi
            }
            step_disk
            [[ $rounds == 200 ]]
        ''')

    def test_refusing_wipe_or_cancelling_input_cannot_reach_partitioning(self):
        for response in ('no', 'cancel'):
            with self.subTest(response=response):
                self.check_bash('''
                    source airootfs/root/hyprflux-install.sh
                    show_banner() { :; }
                    set_status() { :; }
                    disk_is_installable() { return 0; }
                    blockdev() { echo 42949672960; }
                    lsblk() { printf '/dev/fixture 40G Fixture\\n'; }
                    tui_menu() { printf '/dev/fixture (40G) Fixture'; }
                    start_progress() { exit 41; }
                    sgdisk() { exit 42; }
                    wipefs() { exit 43; }
                    tui_input() { ''' + ('return 130;' if response == 'cancel' else 'printf no;') + ''' }
                    step_disk_auto
                    [[ $INSTALL_RESELECT_DISK == true ]]
                ''')

    def test_too_small_automatic_disk_shows_error_and_returns_to_disk_menu(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            show_banner() { :; }
            set_status() { :; }
            log_warn() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 20G Fixture\\n'; }
            tui_menu() { printf '/dev/fixture (20G) Fixture'; }
            blockdev() { echo 21474836480; }
            tui_error() { printf 'SHOWN_ERROR=%s\\n' "$*"; }
            sgdisk() { echo UNSAFE_SGDISK; return 99; }
            wipefs() { echo UNSAFE_WIPEFS; return 99; }
            tui_yesno() { return 1; }
            INSTALL_PROFILE=desktop
            step_disk_auto
            [[ $INSTALL_RESELECT_DISK == true ]]
        ''')
        self.assertIn('SHOWN_ERROR=', result.stdout)
        self.assertIn('20 GiB', result.stdout)
        self.assertIn('at least 26 GiB', result.stdout)
        self.assertNotIn('UNSAFE_SGDISK', result.stdout)
        self.assertNotIn('UNSAFE_WIPEFS', result.stdout)

    def test_swap_size_too_large_for_disk_is_reprompted_not_fatal(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            show_banner() { :; }
            set_status() { :; }
            log_warn() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 30G Fixture\\n'; }
            tui_menu() { printf '/dev/fixture (30G) Fixture'; }
            blockdev() { echo 32212254720; }
            marker=$(mktemp)
            rm -f "$marker"
            trap 'rm -f "$marker"' EXIT
            tui_input() {
                if [[ " $* " == *" Type 'yes' "* ]]; then printf yes; return 0; fi
                if [[ ! -e "$marker" ]]; then touch "$marker"; printf 8; else printf 4; fi
            }
            tui_yesno() { return 0; }
            tui_error() { printf 'SHOWN_ERROR=%s\\n' "$*"; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            stop_progress() { :; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
            INSTALL_PROFILE=desktop
            set +e
            ( step_disk_auto )
            status=$?
            set -e
            [[ $status == 42 ]]
        ''')
        self.assertIn('can fit at most 4 GiB', result.stdout)
        self.assertIn('REACHED_PARTITIONING', result.stdout)

    def test_full_profile_exact_minimum_disk_skips_swap_prompt(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            show_banner() { :; }
            set_status() { :; }
            log_warn() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 33G Fixture\\n'; }
            tui_menu() { printf '/dev/fixture (33G) Fixture'; }
            blockdev() { echo 35433480192; }
            tui_input() { printf yes; }
            tui_yesno() { printf WRONG_SWAP_PROMPT; return 1; }
            tui_print() { printf 'SHOWN_INFO=%s\\n' "$*"; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            stop_progress() { :; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
            INSTALL_PROFILE=full
            set +e
            ( step_disk_auto )
            status=$?
            set -e
            [[ $status == 42 ]]
        ''')
        self.assertIn('No room for swap', result.stdout)
        self.assertIn('REACHED_PARTITIONING', result.stdout)
        self.assertNotIn('WRONG_SWAP_PROMPT', result.stdout)

    def test_check_network_skips_internet_when_offline_cache_available(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            offline_package_cache_available() { return 0; }
            check_internet() { printf CALLED_INTERNET; return 1; }
            systemctl() { :; }
            log_ok() { printf 'OK:%s\\n' "$*"; }
            show_banner() { printf WRONG_BANNER; }
            tui_menu() { printf WRONG_MENU; return 1; }
            check_network
        ''')
        self.assertIn('OK:', result.stdout)
        self.assertNotIn('CALLED_INTERNET', result.stdout)
        self.assertNotIn('WRONG_MENU', result.stdout)

    def test_parallel_download_configuration_is_atomic_and_idempotent(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / 'pacman.conf'
            original = '[options]\nSigLevel = Required DatabaseOptional\n#ParallelDownloads = 5\nParallelDownloads = 1\n[core]\nInclude = /etc/pacman.d/mirrorlist\n'
            config.write_text(original)
            self.check_bash(f'''source airootfs/root/lib/common.sh
                configure_parallel_downloads {str(config)!r}
                configure_parallel_downloads {str(config)!r}
            ''')
            text = config.read_text()
            self.assertEqual(text.count('ParallelDownloads'), 1)
            self.assertNotIn('DisableDownloadTimeout', text)
            self.assertIn('SigLevel = Required DatabaseOptional', text)
            self.assertIn('ParallelDownloads = 5\n[core]', text)
            self.assertIn('Include = /etc/pacman.d/mirrorlist', text)
            config.write_text('[core]\nServer = https://example.invalid\n')
            before = config.read_bytes()
            self.check_bash(f'''source airootfs/root/lib/common.sh
                if configure_parallel_downloads {str(config)!r}; then exit 20; fi
            ''')
            self.assertEqual(config.read_bytes(), before)
            self.assertEqual(list(Path(temp).iterdir()), [config])

    def test_live_download_setting_precedes_pacstrap(self):
        source = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        self.assertLess(source.index('configure_parallel_downloads /etc/pacman.conf'),
                        source.index('pacstrap -K'))

    def test_network_probe_falls_back_without_disabling_tls_or_timeouts(self):
        self.check_bash('''
            source airootfs/root/lib/common.sh
            calls=0
            curl() {
                calls=$((calls + 1))
                [[ " $* " == *' --max-time 8 '* ]] || return 99
                [[ " $* " != *' --insecure '* ]] || return 99
                if [[ "$*" == *https://archlinux.org/* ]]; then return 22; fi
                [[ "$*" == *https://geo.mirror.pkgbuild.com/core/os/x86_64/core.db* ]]
            }
            check_internet
            [[ $calls == 2 ]]
            curl() { return 6; }
            if check_internet; then exit 21; fi
        ''')


if __name__ == '__main__':
    unittest.main()

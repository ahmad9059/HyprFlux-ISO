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

    def test_every_question_comes_before_the_first_disk_write(self):
        source = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        main = source.split('\nmain() {', 1)[1]
        for removed in ('step_keyboard', 'step_profile', 'gum ', 'fzf'):
            self.assertNotIn(removed, source)
        self.assertIn('INSTALL_PROFILE="full"', source)
        self.assertIn('INSTALL_KEYMAP="us"', source)
        self.assertIn('INSTALL_XKB_LAYOUT="us"', source)
        order = [main.index(step) for step in ('run_wizard', 'partition_disk', 'prepare_installation', 'step_base_install')]
        self.assertEqual(order, sorted(order))
        wizard = source[source.index('step_welcome() {'):source.index('partition_disk() {')]
        for command in ('sgdisk', 'wipefs', 'mkfs', 'mkswap', 'partprobe'):
            self.assertNotIn(command, wizard)

    def test_required_prompt_cancellation_exits_cleanly_before_next_step(self):
        for step in ('step_timezone', 'step_hostname', 'step_username', 'step_password'):
            with self.subTest(step=step):
                result = self.check_bash('''
                    source airootfs/root/hyprflux-install.sh
                    tui_draw() { :; }
                    log_warn() { printf 'CANCELLED\\n'; }
                    curl() { return 1; }
                    timedatectl() { [[ $1 == show ]] && echo yes || printf UTC; }
                    tui_confirm() { return 0; }
                    tui_search() { cat >/dev/null; answer step_timezone UTC; }
                    tui_input() { if [[ ${1:-} == hyprflux ]]; then answer step_hostname box; else answer step_username fluxfixture; fi; }
                    tui_password() { answer step_password secret; }
                    step_disk() { printf 'WRONGLY_CONTINUED\\n'; exit 0; }
                    answer() { [[ $1 == "$stop" ]] && return 130; printf '%s' "$2"; }
                    stop=''' + step + '\nrun_wizard\n')
                self.assertIn('CANCELLED', result.stdout)
                self.assertNotIn('WRONGLY_CONTINUED', result.stdout)

    def test_going_back_and_forth_does_not_accumulate_stack_frames(self):
        self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            timedatectl() { echo yes; }
            rounds=0
            for name in step_welcome step_timezone step_hostname step_username step_password step_swap step_review; do
                eval "$name() { return 0; }"
            done
            step_disk() {
                (( ${#FUNCNAME[@]} < 6 ))
                rounds=$((rounds + 1))
                (( rounds >= 200 )) || return "$TUI_BACK"
            }
            run_wizard
            [[ $rounds == 200 ]]
        ''')

    def test_going_back_passes_over_steps_that_have_nothing_to_ask(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            timedatectl() { echo yes; }
            for name in step_welcome step_timezone step_hostname step_username step_password; do
                eval "$name() { return 0; }"
            done
            visits=0
            step_disk() { INSTALL_LAYOUT=manual; printf 'DISK '; }
            step_review() { visits=$((visits + 1)); printf 'REVIEW '; (( visits == 2 )) || return "$TUI_BACK"; }
            run_wizard
        ''')
        self.assertEqual(result.stdout.removesuffix('\x1b[?25h').split(), ['DISK', 'REVIEW', 'DISK', 'REVIEW'])

    def test_refusing_wipe_or_cancelling_input_cannot_reach_partitioning(self):
        for status in (1, 2, 130):
            with self.subTest(status=status):
                result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            tui_draw() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 40G Fixture\\n'; }
            blockdev() { echo 42949672960; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
                    reviews=$(mktemp); trap 'rm -f "$reviews"' EXIT
                    INSTALL_LAYOUT=automatic INSTALL_DISK=/dev/fixture
                    # Choose Install once, then leave the review.
                    tui_menu() { if [[ -s $reviews ]]; then return 130; fi; echo 1 > "$reviews"; printf Install; }
                    tui_confirm() { [[ $3 == no ]] || exit 40; return ''' + str(status) + '''; }
                    status=0; step_review || status=$?
                    [[ $status == 130 ]]
                ''')
                self.assertNotIn('REACHED_PARTITIONING', result.stdout)

    def test_too_small_automatic_disk_shows_error_and_returns_to_disk_menu(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            tui_draw() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 20G Fixture\\n'; }
            blockdev() { echo 21474836480; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
            tries=$(mktemp); trap 'rm -f "$tries"' EXIT
            tui_menu() { if [[ -s $tries ]]; then return 2; fi; echo 1 > "$tries"; printf /dev/fixture; }
            tui_error() { printf 'SHOWN_ERROR=%s\\n' "$*"; }
            INSTALL_PROFILE=desktop
            status=0; step_disk || status=$?
            [[ $status == 2 && -z $INSTALL_DISK ]]
        ''')
        self.assertIn('SHOWN_ERROR=', result.stdout)
        self.assertIn('20 GiB', result.stdout)
        self.assertIn('at least 26 GiB', result.stdout)
        self.assertNotIn('REACHED_PARTITIONING', result.stdout)

    def test_disk_that_changed_since_the_review_is_never_erased(self):
        for change in ('disk_is_installable() { return 1; }', 'blockdev() { echo 1000; }', 'blockdev() { return 1; }'):
            with self.subTest(change=change):
                result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            tui_draw() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 40G Fixture\\n'; }
            blockdev() { echo 42949672960; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
                    INSTALL_DISK=/dev/fixture
                    ''' + change + '''
                    status=0; ( partition_disk ) || status=$?
                    [[ $status == 42 ]]
                ''')
                self.assertIn('DIED=', result.stdout)
                self.assertNotIn('REACHED_PARTITIONING', result.stdout)

    def test_swap_size_too_large_for_disk_is_reprompted_not_fatal(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            tui_draw() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 30G Fixture\\n'; }
            blockdev() { echo 32212254720; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
            INSTALL_PROFILE=desktop INSTALL_DISK=/dev/fixture INSTALL_DISK_GIB=30
            tries=$(mktemp); trap 'rm -f "$tries"' EXIT
            tui_menu() {
                [[ " $* " != *" 8 GB "* && " $* " == *" 4 GB "* ]] || exit 40
                if [[ -s $tries ]]; then printf '4 GB'; else printf 'Other size'; fi
            }
            tui_input() { echo 1 > "$tries"; printf 8; }
            tui_error() { printf 'SHOWN_ERROR=%s\\n' "$*"; }
            step_swap
            [[ $USE_SWAP == true && $SWAP_SIZE == 4 ]]
            set +e
            ( set -e; partition_disk )
            status=$?
            set -e
            [[ $status == 42 ]]
        ''')
        self.assertIn('from 1 to 4', result.stdout)
        self.assertIn('REACHED_PARTITIONING', result.stdout)

    def test_full_profile_exact_minimum_disk_skips_swap_prompt(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            tui_draw() { :; }
            disk_is_installable() { return 0; }
            lsblk() { printf '/dev/fixture 33G Fixture\\n'; }
            blockdev() { echo 35433480192; }
            start_progress() { PROGRESS_LOG=$(mktemp); printf 'REACHED_PARTITIONING\\n'; }
            sgdisk() { return 17; }
            wipefs() { return 0; }
            die() { printf 'DIED=%s\\n' "$*"; exit 42; }
            tui_menu() { printf /dev/fixture; }
            INSTALL_PROFILE=full
            step_disk
            tui_menu() { printf WRONG_SWAP_PROMPT; }
            status=0; step_swap || status=$?
            [[ $status == "$STEP_SKIP" && $USE_SWAP == false ]]
            set +e
            ( set -e; partition_disk )
            status=$?
            set -e
            [[ $status == 42 ]]
        ''')
        self.assertIn('REACHED_PARTITIONING', result.stdout)
        self.assertNotIn('WRONG_SWAP_PROMPT', result.stdout)

    def test_check_network_skips_internet_when_offline_cache_available(self):
        result = self.check_bash('''
            source airootfs/root/hyprflux-install.sh
            offline_package_cache_available() { return 0; }
            check_internet() { printf CALLED_INTERNET; return 1; }
            systemctl() { :; }
            log_ok() { printf 'OK:%s\\n' "$*"; }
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

"""Rendering contracts without any installer/disk operations."""
from pathlib import Path
import re
import tempfile
import unittest

from test_installer import ROOT, bash

SOURCE = ROOT / 'airootfs/root/lib/tui.sh'


class PresentationTests(unittest.TestCase):
    def check(self, code, directory=None):
        """Run against the library with only the terminal device replaced."""
        with tempfile.TemporaryDirectory() as temp:
            library = Path(temp) / 'tui.sh'
            library.write_text(SOURCE.read_text().replace('</dev/tty', '</dev/null'))
            result = bash(f'set -euo pipefail\nsource {str(library)!r}\nINSTALL_LOG_DIR={directory or temp!r}\n' + code)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout.removesuffix('\x1b[?25h')

    def test_requested_colours_on_console_and_terminals(self):
        console = self.check('TUI_PROFILE=console; _tui_palette')
        self.assertIn('\x1b]P011111B', console)   # background
        self.assertIn('\x1b]P7A9B1D6', console)   # text and selection
        self.assertIn('\x1b]PE55FFFF', console)   # logo, prompt and progress bar
        self.assertEqual(len(re.findall(r'\x1b\]P[0-9A-F]{7}', console)), 16)
        # Other terminals would print or hang on the console-only sequence.
        self.assertEqual(self.check('TUI_PROFILE=truecolor; _tui_palette'), '')
        self.check('''
            TERM=xterm-256color; tty() { echo /dev/pts/1; }; _tui_colors
            [[ $RESET == *'38;2;169;177;214;48;2;17;17;27m' && $ACCENT == *'38;2;85;255;255m' ]]
            TERM=vt220; tty() { echo /dev/ttyS0; }; _tui_colors
            [[ $TUI_PROFILE == basic && $ACCENT == $'\\033[1;36m' ]]
            TERM=linux; tty() { echo /dev/tty1; }; _tui_colors
            [[ $TUI_PROFILE == console && $ACCENT == $'\\033[1;36m' ]]
        ''')

    def test_font_keeps_the_same_proportions_on_every_resolution(self):
        for width, height, font in ((640, 480, '16 1'), (800, 600, '16 1'), (1024, 768, '16 1'),
                                    (1280, 720, '20 1'), (1280, 800, '22 1'), (1366, 768, '22 1'),
                                    (1600, 900, '24 1'), (1920, 1080, '28 1'), (1920, 1200, '32 1'),
                                    (2560, 1440, '20 2'), (2880, 1800, '24 2'), (3440, 1440, '20 2'),
                                    (3840, 2160, '28 2'), (5120, 2880, '32 2')):
            with self.subTest(resolution=f'{width}x{height}'):
                self.assertEqual(self.check(f'_tui_font_for {width} {height}'), font)
                size, scale = map(int, font.split())
                cell = {16: 8, 20: 10, 22: 11, 24: 12, 28: 14, 32: 16}[size] * scale
                self.assertGreaterEqual(width // cell, 80)
                self.assertGreaterEqual(height // (size * scale), 30)
                if width / height < 2 and width >= 1024:
                    self.assertTrue(.40 < 66 * cell / width < .62)

    def test_font_is_only_changed_on_the_linux_console(self):
        self.check('''
            setfont() { echo CALLED; exit 9; }
            for TUI_PROFILE in basic truecolor; do tui_draw; done
        ''')
        self.assertIn('terminus-font', (ROOT / 'packages.x86_64').read_text().splitlines())

    def test_font_follows_the_console_in_use(self):
        output = self.check('''
            TUI_PROFILE=console
            stty() { echo "$cells"; }
            showconsolefont() { echo "$glyph"; }
            setfont() { echo "CALL setfont $*"; cells=$after glyph=other; }
            cells='67 240' glyph=8x16x256 after='38 137'   # 1920x1080, kernel font
            tui_draw; tui_draw
            cells='45 160' glyph=16x32x256 after='36 128'  # the driver switched to 2560x1440
            tui_draw; tui_draw
            cells='67 240' glyph=32x16x256 after='38 137'  # 3840x2160, rows first like the help says
            tui_draw
            cells='160 180' glyph=8x16x256 after='106 120' # 2560x1440 panel rotated to portrait
            tui_draw
            cells='25 80' glyph=broken                     # unknown font: leave it alone
            tui_draw
        ''')
        self.assertEqual(re.findall(r'CALL (.*)', output),
                         ['setfont ter-i28b', 'setfont -d ter-i20b', 'setfont -d ter-i28b', 'setfont ter-i24b'])

    def test_start_waits_for_the_real_console_after_a_quiet_boot(self):
        output = self.check('''
            TUI_PROFILE=console tries=0
            stty() { if (( tries < 3 )); then echo '50 160'; else echo '45 160'; fi; }
            showconsolefont() { tries=$((tries + 1)); (( tries >= 3 )) && echo 16x32x256; }
            setfont() { echo "CALL setfont $*"; }
            tui_start
        ''')
        # Something visible to the kernel, not to the user, comes before the font.
        self.assertLess(output.index('\x1b[0;30;40m.'), output.index('CALL'))
        self.assertEqual(re.findall(r'CALL (.*)', output), ['setfont -d ter-i20b'])

    def test_cyan_is_only_the_logo_the_prompt_and_the_progress_bar(self):
        frames = '''
            stty() { printf '30 100\\n'; }
            _tui_colors
            frame() { _paint_base; "$@"; _flush; }
            tui_error Wrong; tui_screen Title Note
            _list=(One Two) _list_filter=yes; frame _list_draw
            _list_query=o; frame _list_draw
            _list=() _list_filter=no; frame _list_draw
            _field=abc _field_at=1; frame _field_draw
            _field='' _field_default=hyprflux; frame _field_draw
            _buttons=(Yes No); frame _buttons_draw
            start_progress Working 40 60; echo line >> "$PROGRESS_LOG"; sleep .5; stop_progress
        '''
        allowed = r'(?=[ ]*[█╚]|> )'
        console = self.check("TERM=linux; tty() { echo /dev/tty1; }; _tui_fit_font() { :; }" + frames)
        rest = re.sub(r'\x1b\[1;36m' + allowed, '', console)
        self.assertEqual(set(re.findall(r'\x1b\[([0-9;]*)m', rest)), {'0', '90', '0;30;47', '1;31'})
        terminal = self.check('TERM=xterm-256color; tty() { echo /dev/pts/1; }' + frames)
        rest = re.sub(r'\x1b\[1;38;2;85;255;255m' + allowed, '', terminal)
        self.assertNotIn('85;255;255', rest)
        # Two lists and two fields have a prompt; progress has a long bar.
        self.assertEqual(len(re.findall(r'\x1b\[1;38;2;85;255;255m> ', terminal)), 4)
        self.assertRegex(terminal, r'\x1b\[1;38;2;85;255;255m█{20,}\x1b')
        self.assertGreaterEqual(rest.count('48;2;169;177;214m'), 5)

    def test_splash_hands_over_without_a_pause_or_login_text(self):
        unit = (ROOT / 'airootfs/etc/systemd/system/getty@tty1.service.d/autologin.conf').read_text()
        # Type=idle would hold the installer back for up to 5 seconds.
        self.assertIn('\nType=simple\n', unit)
        for option in ('--autologin root', '--skip-login', '--noissue', '--nonewline'):
            self.assertIn(option, unit)
        self.assertNotIn('sleep', (ROOT / 'airootfs/root/.zlogin').read_text())
        # Status lines of jobs that are still running must not cross the screen.
        installer = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        self.assertLess(installer.index('kill -s RTMIN+21 1'), installer.index('\ntui_start\n'))

    def test_logo_is_compact_only_when_it_does_not_fit(self):
        output = self.check('''
            stty() { printf '24 80\\n'; }
            tui_screen Title Note; tui_draw; echo; echo SPLIT
            stty() { printf '14 50\\n'; }
            tui_draw
        ''')
        full, compact = output.split('SPLIT')
        self.assertIn('██╗  ██╗██╗   ██╗██████╗', full)
        self.assertIn('HyprFlux', compact)
        self.assertNotIn('██╗', compact)

    def test_notice_is_shown_once_on_the_next_screen(self):
        output = self.check('''
            tui_error 'Wrong value'; tui_screen First; tui_draw; echo SPLIT
            tui_screen Second; tui_draw
        ''')
        first, second = output.split('SPLIT')
        self.assertIn('Wrong value', first)
        self.assertNotIn('Wrong value', second)

    def test_progress_keeps_header_static_sanitizes_display_and_retains_logs(self):
        with tempfile.TemporaryDirectory() as directory:
            output = self.check('''
                stty() { printf '24 80\\n'; }
                start_progress 'Installing HyprFlux' 10 20
                monitor=$_PROGRESS_PID
                printf '\\033[31mPackage ready\\033[0m\\007\\n' >> "$PROGRESS_LOG"
                sleep .5
                stop_progress
                ! kill -0 "$monitor" 2>/dev/null
                start_progress 'Checking' 20 30
                sleep .3
                stop_progress
            ''', directory)
            self.assertEqual(output.count('\x1b[H\x1b[2J'), 1)
            self.assertIn('Package ready', output)
            self.assertNotIn('\x07', output)
            self.assertTrue(any(b'\x07' in log.read_bytes() for log in Path(directory).glob('stage.*.log')))

    def test_progress_redraws_header_only_when_terminal_resizes(self):
        with tempfile.TemporaryDirectory() as directory:
            size = Path(directory) / 'size'
            size.write_text('24 80\n')
            output = self.check(f'''
                stty() {{ cat {str(size)!r}; }}
                start_progress 'Resize preview'
                sleep .4
                printf '16 60\\n' > {str(size)!r}.new
                mv {str(size)!r}.new {str(size)!r}
                sleep .6
                stop_progress
            ''')
            self.assertEqual(output.count('\x1b[H\x1b[2J'), 2)

    def test_progress_follows_real_installer_output(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / 'log'
            packages = 'Package (4)  New Version\ninstalling a...\ninstalling b...\n'
            for text, percent in (('nothing yet\n', 0), (packages, 40),
                                  (packages + 'installing c...\ninstalling d...\n( 5/10) Updating icon theme caches...\n', 90),
                                  ('copying (0%) a.pkg.tar.zst\ncopying (37%) firefox-133.0-1-x86_64.pkg.tar.zst\n', 37),
                                  (packages + 'Package (9)\ninstalling c...\ninstalling d...\ninstalling e...\n', 80),
                                  ('==> Phase 0: Setup\n' + packages, 16),
                                  ('==> Phase 0: Setup\n==> Phase A: base\n[A8] Bluetooth\n', 83),
                                  ('==> Phase 0: Setup\n[A4] Desktop\n' + '[OK] Package x has been successfully installed!\n' * 20, 61),
                                  ('==> Phase 0: Setup\n    [B] 16-hardware-detect.sh...\n', 99)):
                with self.subTest(text=text):
                    log.write_text(text)
                    self.assertEqual(self.check(f'_stage_percent {str(log)!r}'), str(percent))

    def test_progress_ranges_cover_the_installation_in_order(self):
        installer = (ROOT / 'airootfs/root/hyprflux-install.sh').read_text()
        ranges = [(int(a), int(b or a)) for a, b in
                  re.findall(r'(?:start_progress|run_with_progress) "[^"]+" (\d+)(?: (\d+))?', installer)]
        self.assertGreater(len(ranges), 10)
        self.assertEqual((ranges[0][0], ranges[-1][1]), (0, 100))
        for (_, end), (start, stop) in zip(ranges, ranges[1:]):
            self.assertLessEqual(end, start)
            self.assertLessEqual(start, stop)

    def test_progress_command_failure_is_not_hidden(self):
        with tempfile.TemporaryDirectory() as directory:
            self.check(f'''
                status=0
                run_with_progress failure 0 10 bash -c 'echo diagnostic; exit 7' || status=$?
                [[ $status == 7 ]]
                grep -q diagnostic {directory!r}/stage.*.log
                [[ -s $LAST_STAGE_LOG ]]
            ''', directory)

    def test_failure_screen_shows_the_reason_and_the_failing_log(self):
        with tempfile.TemporaryDirectory() as directory:
            result = bash(f'''
                source airootfs/root/lib/tui.sh; source airootfs/root/lib/common.sh
                INSTALL_LOG_DIR={directory!r}
                bash() {{ echo SHELL; }}
                start_progress Working 0 1
                printf '\\033(Bdisk \\033[31mfull\\033[0m\\n' >> "$PROGRESS_LOG"
                stop_progress
                die 'Could not write the disk.'
            ''')
            self.assertEqual(result.returncode, 1)
            for text in ('Installation failed', 'Could not write the disk.', 'disk full', directory, 'SHELL'):
                self.assertIn(text, result.stdout)
            self.assertNotIn('(B', result.stdout)


if __name__ == '__main__':
    unittest.main()

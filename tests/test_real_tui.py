"""Drive the real installer UI on a disposable PTY; no disks are touched."""
import errno
import fcntl
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import termios
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
UP, DOWN, RIGHT, LEFT = b'\x1b[A', b'\x1b[B', b'\x1b[C', b'\x1b[D'
ENTER, ESCAPE, CTRL_C, BACKSPACE = b'\r', b'\x1b', b'\x03', b'\x7f'
LIBRARY = 'source airootfs/root/lib/tui.sh\n'
REPORT = '\nprintf "\\nRESULT=%s;STATUS=%s\\n" "$value" "$status"\n'

# The production wizard with only hardware lookups simulated.
WIZARD = '''set -euo pipefail
source airootfs/root/hyprflux-install.sh
INSTALL_LOG_DIR=$(mktemp -d); trap 'rm -rf "$INSTALL_LOG_DIR"' EXIT
curl() { echo UNSAFE; sleep 9; }   # no question may wait for the network
id() { return 1; }
disk_is_installable() { return 0; }
lsblk() { printf '/dev/sda 50G Large\\n/dev/sdb 16G Small\\n'; }
blockdev() { if [[ $2 == /dev/sda ]]; then echo $((50 << 30)); else echo $((16 << 30)); fi; }
timedatectl() { if [[ $1 == show ]]; then echo yes; else printf 'Asia/Karachi\\nEurope/Rome\\nUTC\\n'; fi; }
sgdisk() { echo UNSAFE; }; wipefs() { echo UNSAFE; }
run_wizard
printf '\\nRESULT=%s;STATUS=0\\n' "$INSTALL_TIMEZONE|$INSTALL_HOSTNAME|$INSTALL_USERNAME|$INSTALL_PASSWORD|$INSTALL_LAYOUT|$INSTALL_DISK|$SWAP_SIZE"
'''
# Reaches the review with /dev/sda and the suggested 4 GB of swap.
TO_REVIEW = [
    ('Install HyprFlux', ENTER), ('Timezone', b'rome'), ('> rome', ENTER),
    ('Username', b'flux'), ('> flux', ENTER),
    ('Password', b'pw'), ('> ••', ENTER), ('Repeat password', b'pw'), ('> ••', ENTER),
    ('Where should', ENTER), ('Swap', ENTER),
]


class RealInputTests(unittest.TestCase):
    def drive(self, script, steps, rows=38, columns=120):
        """Send each key once its text shows up in output that follows the previous key.

        (rows, columns, keys) resizes the terminal right before sending the keys.
        """
        child, terminal = pty.fork()
        if child == 0:
            os.chdir(ROOT)
            os.execvpe('bash', ['bash', '-c', script],
                       {**os.environ, 'TERM': 'xterm-256color', 'LC_ALL': 'C.UTF-8'})
        fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack('HHHH', rows, columns, 0, 0))
        output, seen, pending = bytearray(), 0, list(steps)
        plain = ''
        try:
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                if select.select([terminal], [], [], 0.05)[0]:
                    try:
                        data = os.read(terminal, 65536)
                    except OSError as error:
                        if error.errno != errno.EIO:
                            raise
                        break
                    if not data:
                        break
                    output.extend(data)
                    continue
                # Only act on complete frames, once the terminal is quiet.
                plain = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', output[seen:].decode(errors='replace'))
                if pending and pending[0][0] in plain:
                    seen = len(output)
                    keys = pending.pop(0)[1]
                    if isinstance(keys, tuple):
                        fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack('HHHH', *keys[:2], 0, 0))
                        keys = keys[2]
                    os.write(terminal, keys)
            text = output.decode(errors='replace')
            self.assertFalse(pending, f'never reached {pending[:1]}; last output: {plain[-900:]}')
            return text
        finally:
            os.close(terminal)
            try:
                os.kill(child, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(child, 0)

    def widget(self, call, steps, **size):
        script = LIBRARY + f'value=; status=0; tui_screen Question; {call} || status=$?' + REPORT
        return self.drive(script, steps, **size)

    # --- Widgets ------------------------------------------------------------
    def test_text_field_edits_defaults_and_cancels(self):
        field = 'value=$(tui_input hyprflux)'
        self.assertIn('RESULT=hyprflux;STATUS=0', self.widget(field, [('Question', ENTER)]))
        self.assertIn('RESULT=;STATUS=2', self.widget(field, [('Question', ESCAPE)]))
        self.assertIn('RESULT=;STATUS=130', self.widget(field, [('Question', CTRL_C)]))
        edited = self.widget(field, [('Question', b'acd'), ('acd', LEFT), ('acd', LEFT), ('acd', b'b'),
                                     ('abcd', b'\x1b[F'), ('abcd', BACKSPACE), ('abc', ENTER)])
        self.assertIn('RESULT=abc;STATUS=0', edited)

    def test_password_is_never_displayed(self):
        output = self.widget('value=$(tui_password); value=${#value}',
                             [('Question', b's3cret'), ('••••••', ENTER)])
        self.assertIn('RESULT=6;STATUS=0', output)
        self.assertNotIn('s3cret', output)

    def test_menu_moves_wraps_skips_gaps_and_goes_back(self):
        menu = "value=$(tui_menu '' One Two '' Three)"
        for keys, expected in (([ENTER], 'One'), ([DOWN, ENTER], 'Two'), ([DOWN, DOWN, ENTER], 'Three'),
                               ([UP, ENTER], 'Three'), ([UP, UP, RIGHT], 'Two'),
                               ([DOWN, DOWN, DOWN, ENTER], 'One')):
            with self.subTest(keys=keys):
                output = self.widget(menu, [('Three', key) for key in keys])
                self.assertIn(f'RESULT={expected};STATUS=0', output)
        for key in (LEFT, ESCAPE):
            self.assertIn('RESULT=;STATUS=2', self.widget(menu, [('Three', key)]))
        self.assertIn('RESULT=Two;', self.widget("value=$(tui_menu Two One Two)", [('Two', ENTER)]))

    def test_search_filters_and_survives_no_match(self):
        search = "value=$(printf 'UTC\\nEurope/London\\nAmerica/New_York\\n' | tui_search UTC)"
        self.assertIn('RESULT=UTC;STATUS=0', self.widget(search, [('Question', ENTER)], rows=16, columns=60))
        self.assertIn('RESULT=America/New_York;', self.widget(
            search, [('Question', b'new y'), ('> new y', ENTER)]))
        self.assertIn('RESULT=Europe/London;', self.widget(
            search, [('Question', b'lonx'), ('No match', ENTER), ('', BACKSPACE), ('London', ENTER)]))

    def test_buttons_move_left_and_right(self):
        for default, keys, expected in (('yes', [ENTER], 0), ('yes', [RIGHT, ENTER], 1), ('no', [ENTER], 1),
                                        ('no', [LEFT, ENTER], 0), ('no', [RIGHT, ENTER], 1),
                                        ('yes', [ESCAPE], 2), ('yes', [CTRL_C], 130)):
            with self.subTest(default=default, keys=keys):
                output = self.widget(f'tui_confirm Accept Decline {default}',
                                     [('Decline', key) for key in keys])
                self.assertIn(f'STATUS={expected}', output)

    def test_keys_typed_before_a_screen_appears_cannot_answer_it(self):
        script = LIBRARY + '''stty -echo; echo TYPE; sleep 1
            value=; status=0; tui_screen Question; tui_button Reboot || status=$?''' + REPORT
        output = self.drive(script, [('TYPE', b'\n\n'), ('enter reboot', ESCAPE), ('enter reboot', ENTER)])
        self.assertIn('STATUS=0', output)

    def test_typing_during_a_resize_uses_the_new_size(self):
        # Without a repaint, the last full frame is still the one for 120 columns.
        output = self.widget('value=$(tui_input)', [
            ('Question', b'x' * 50), ('x' * 50, (24, 40, b'y')), ('enter continue', ENTER)])
        self.assertIn('RESULT=' + 'x' * 50 + 'y;STATUS=0', output)
        last = output[output.rindex('\x1b[2J'):output.index('RESULT=')]
        for row in re.split(r'\x1b\[\d+;1H', last)[1:]:
            self.assertLessEqual(len(re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', row).rstrip()), 40)

    def test_terminal_mode_is_restored(self):
        script = LIBRARY + '''before=$(stty -g); status=0
            tui_screen Question; tui_confirm Accept Decline || status=$?
            value=same; [[ $(stty -g) == "$before" ]] || value=changed''' + REPORT
        self.assertIn('RESULT=same;STATUS=2', self.drive(script, [('Decline', ESCAPE)]))

    def test_every_frame_fits_the_terminal(self):
        for rows, columns in ((14, 50), (24, 80), (38, 137), (67, 240)):
            with self.subTest(rows=rows, columns=columns):
                output = self.widget("value=$(seq 1 99 | tui_search 50)", [('Question', ENTER)],
                                     rows=rows, columns=columns)
                self.assertIn('RESULT=50;', output)
                painted = [int(row) for row in re.findall(r'\x1b\[(\d+);1H', output)]
                self.assertLessEqual(max(painted), rows)
                for line in re.split(r'\x1b\[\d+;1H', output.split('RESULT=')[0]):
                    self.assertLessEqual(len(re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', line).rstrip('\r\n')), columns)

    # --- The production wizard ----------------------------------------------
    def test_wizard_accepts_defaults_and_erase_needs_a_deliberate_choice(self):
        output = self.drive(WIZARD, TO_REVIEW + [
            ('Ready to install', ENTER), ('Erase /dev/sda?', ENTER),   # starts on "No"
            ('Ready to install', ENTER), ('Erase /dev/sda?', LEFT), ('Yes, erase', ENTER)])
        self.assertIn('RESULT=Europe/Rome|hyprflux|flux|pw|automatic|/dev/sda|4;STATUS=0', output)
        self.assertNotIn('UNSAFE', output)

    def lookup(self, network, curl, steps):
        """The wizard with a background location lookup, as main starts it."""
        return self.drive(WIZARD.replace('run_wizard\n', f'''TIMEZONE_GUESS="$INSTALL_LOG_DIR/zone"
            ip() {{ echo {network}; }}
            curl() {{ {curl}; }}
            guess_timezone & _LOOKUP_PID=$!
            run_wizard
'''), steps)

    def test_wizard_does_not_ask_for_a_timezone_it_found(self):
        # The answer arrives after Start was pressed.
        output = self.lookup('default', """sleep 1.5; echo '{"time_zone":"Asia\\/Karachi"}'""",
                             TO_REVIEW[:1] + [('1/5', b'flux')] + TO_REVIEW[4:] + [
            # Still editable from the review.
            ('Timezone   Asia/Karachi', DOWN), ('Install', ENTER), ('type to search', b'rome'), ('> rome', ENTER),
            ('Timezone   Europe/Rome', CTRL_C)])
        self.assertNotIn('type to search', output[:output.index('Username')])
        self.assertIn('Installation cancelled', output)

    def test_wizard_asks_for_the_timezone_when_the_lookup_fails(self):
        for network, curl in (("''", 'return 1'), ('default', "echo '<html>Just a moment'")):
            with self.subTest(curl=curl):
                started = time.monotonic()
                self.lookup(network, curl, TO_REVIEW[:3] + [('Username', CTRL_C)])
                self.assertLess(time.monotonic() - started, 4)

    def test_wizard_goes_back_and_keeps_answers(self):
        output = self.drive(WIZARD, TO_REVIEW[:6] + [
            ('> ••', ESCAPE), ('> flux', b'y'), ('> fluxy', ENTER)] + TO_REVIEW[5:] + [
            ('Ready to install', ESCAPE), ('Swap', ESCAPE), ('Where should', UP),
            ('Partition manually', ENTER), ('Manual', ESCAPE), ('Partition manually', ENTER),
            ('Manual', ENTER)])
        self.assertIn('RESULT=Europe/Rome|hyprflux|fluxy|pw|manual||0;STATUS=0', output)

    def test_wizard_review_edits_one_answer_and_returns(self):
        output = self.drive(WIZARD, TO_REVIEW + [
            ('Ready to install', DOWN), ('Install', DOWN), ('Install', ENTER),
            ('> flux', b'y'), ('> fluxy', ENTER), ('Username   fluxy', ENTER),
            ('Erase /dev/sda?', LEFT), ('Yes, erase', ENTER)])
        self.assertIn('|hyprflux|fluxy|', output)

    def test_wizard_explains_a_disk_that_is_too_small(self):
        output = self.drive(WIZARD, TO_REVIEW[:-2] + [
            ('Where should', DOWN), ('/dev/sdb', ENTER), ('needs at least 33 GiB', CTRL_C)])
        self.assertIn('/dev/sdb has 16 GiB', output)
        self.assertNotIn('RESULT=', output)

    def test_ctrl_c_quits_from_every_step_without_continuing(self):
        for count in range(len(TO_REVIEW)):
            with self.subTest(before=TO_REVIEW[count][0], count=count):
                output = self.drive(WIZARD, TO_REVIEW[:count] + [(TO_REVIEW[count][0], CTRL_C)])
                self.assertIn('Installation cancelled', output)
                self.assertNotIn('RESULT=', output)


if __name__ == '__main__':
    unittest.main()

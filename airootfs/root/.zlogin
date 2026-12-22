# .zlogin -- Auto-launch HyprFlux installer on tty1 (and serial console)
#
# This file is sourced by zsh on login. When root auto-logs in on tty1
# (via the getty autologin drop-in) or on the serial console ttyS0
# (serial-getty autologin drop-in), this launches the TUI installer.
#
# A lock file guarantees only ONE installer instance runs, even if both
# consoles are connected at the same time. Other TTYs (Ctrl+Alt+F2, etc.)
# get a plain shell for debugging.

if [[ "$(tty)" == "/dev/tty1" || "$(tty)" == "/dev/ttyS0" ]]; then
    # Prefer the serial console only when explicitly selected on the kernel
    # command line. The installer itself owns the single-instance lock.
    if [[ "$(tty)" == /dev/tty1 ]] && grep -q 'console=ttyS0' /proc/cmdline; then
        return
    fi

    # If the installer exits, its last screen says how to start it again.
    bash ~/hyprflux-install.sh || true
    printf '\n\033[?25h'
fi

#!/usr/bin/env bash
# Install an ISO in a virtual machine without network and check the desktop after
# the reboot. Works without a graphics card (Mesa renders in software), so it
# runs on GitHub's servers. Needs /dev/kvm, QEMU, OVMF, xorriso and Xvfb.
#
# Usage: tests/ci-vm-test.sh uefi|bios path/to.iso
set -euo pipefail

firmware=${1:?uefi or bios}
iso=${2:?path to the ISO}
options=()
case "$firmware" in
    uefi) ;;
    bios) options=(--bios) ;;
    *) echo "Unknown firmware: $firmware" >&2; exit 2 ;;
esac
cd "$(dirname "${BASH_SOURCE[0]}")/.."

echo "==> The ISO's own boot menu ($firmware)"
python3 tests/qemu-smoke.py --firmware-boot "${options[@]}" "$iso"

echo "==> Offline installation ($firmware)"
python3 tests/qemu-smoke.py --install --embedded --offline "${options[@]}" "$iso" | tee /tmp/hyprflux-install-test.log
state=$(sed -n 's/^State and logs: //p' /tmp/hyprflux-install-test.log)

echo "==> Installed desktop ($firmware)"
LIBGL_ALWAYS_SOFTWARE=1 GDK_BACKEND=x11 xvfb-run -a -s '-screen 0 1280x800x24 +extension GLX' \
    python3 tests/qemu-smoke.py --boot "$state" --3d --offline --timeout 1800

#!/usr/bin/env python3
"""Check KVM/virgl without an ISO or a disk, including clean QEMU shutdown."""
import argparse
from pathlib import Path
import subprocess
import tempfile
import time

from qmp import request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--render-node", type=Path, help="Also test EGL/virgl on this render device")
    parser.add_argument("--gl-display", choices=("gtk-gl", "sdl-gl"),
                        help="Test virgl through a windowed GL display (needs DISPLAY/WAYLAND_DISPLAY)")
    args = parser.parse_args()
    if args.render_node and args.gl_display:
        parser.error("--render-node and --gl-display are mutually exclusive")
    with tempfile.TemporaryDirectory(prefix="hqp-", dir="/tmp/opencode" if Path("/tmp/opencode").is_dir() else None) as temp:
        qmp = Path(temp) / "qmp.sock"
        command = ["qemu-system-x86_64", "-enable-kvm", "-cpu", "host", "-m", "128", "-S",
                   "-monitor", "none", "-serial", "none", "-no-user-config",
                   "-qmp", f"unix:{qmp},server=on,wait=off"]
        if args.gl_display:
            display = "gtk,gl=on" if args.gl_display == "gtk-gl" else "sdl,gl=on"
            command += ["-display", display, "-device", "virtio-vga-gl"]
        elif args.render_node:
            command += ["-display", f"egl-headless,rendernode={args.render_node}", "-device", "virtio-vga-gl"]
        else:
            command += ["-display", "none"]
        with (Path(temp) / "qemu.log").open("w+") as log:
            process = subprocess.Popen(command, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 15
                while not qmp.exists():
                    if process.poll() is not None or time.monotonic() > deadline:
                        raise RuntimeError("QEMU failed to initialize")
                    time.sleep(0.1)
                result = request(qmp, "query-kvm")
                if not result.get("enabled"):
                    raise RuntimeError(f"KVM not enabled: {result}")
                request(qmp, "quit")
                code = process.wait(timeout=10)
                if code != 0:
                    raise RuntimeError(f"QEMU shutdown failed: exit {code}")
                print("PASS: KVM" + (" + EGL/virgl" if args.render_node or args.gl_display else "")
                      + "; clean QMP shutdown")
            finally:
                if process.poll() is None:
                    process.kill()
                    process.wait()
                log.seek(0)
                output = log.read()
                if output:
                    print(output)


if __name__ == "__main__":
    main()

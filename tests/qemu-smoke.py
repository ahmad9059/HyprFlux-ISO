#!/usr/bin/env python3
"""KVM smoke/full-install runner with read-only source hot-loading and serial logs.

Direct boot is fast but does NOT test ISO firmware loaders. --firmware-boot does.
No host block device is ever attached. Each install gets a new disposable qcow2.
"""
import argparse
import base64
import binascii
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import time

from qmp import request

ROOT = Path(__file__).resolve().parents[1]


def run(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def send_serial(connection, data):
    # Pace UART input: a large socket write can overrun the emulated 16550
    # while the guest is in its tiny initramfs shell.
    for offset in range(0, len(data), 8):
        connection.sendall(data[offset:offset + 8])
        time.sleep(0.02)


def shell_ready(data):
    return b"Installer exited." in data or b"hyprflux#" in data


def marker_seen(data, marker, details=False):
    ending = rb"(?:[ \r\n]|$)" if details else rb"(?:[\r\n]|$)"
    return re.search(rb"(?:^|[\r\n])" + re.escape(marker) + ending, data) is not None


def guest_screenshot(data):
    match = re.search(rb"(?:^|[\r\n])HYPRFLUX_SCREENSHOT_BEGIN\r?\n([A-Za-z0-9+/=\r\n]+)HYPRFLUX_SCREENSHOT_END(?:[\r\n]|$)", data)
    if match is None:
        return None
    encoded = re.sub(rb"[\r\n]", b"", match[1])
    if len(encoded) > 22369624:
        raise ValueError("Guest screenshot exceeds 16 MiB")
    try:
        image = base64.b64decode(encoded, validate=True)
    except binascii.Error as error:
        raise ValueError("Invalid guest screenshot encoding") from error
    if not image.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError("Guest screenshot is not PNG")
    return image


def resumed_machine(metadata, profile):
    # A desktop-integration resume uses current hot-loaded scripts, even if
    # the original installation exercised the ISO's embedded installer.
    return {**metadata, "profile": profile, "embedded": False, "resumed": True}


def latest_iso(directory):
    # A checksum sidecar is written only after mkarchiso completes. Do not
    # silently select a partial image from a failed or still-running build.
    candidates = [path for pattern in ('*.iso', '*/*.iso')
                  for path in directory.glob(pattern)
                  if path.is_file() and not path.is_symlink()
                  and path.with_name(path.name + '.sha256').is_file()]
    return max(candidates, key=lambda path: (path.stat().st_mtime_ns, str(path)), default=None)


def manual_commands(device, bios):
    """What a person types into the installer's own partitioning shell."""
    part = f"/dev/{device}" + ("p" if device[-1].isdigit() else "")
    first = "-n1:0:+1M -t1:ef02" if bios else "-n1:0:+1G -t1:ef00"
    commands = [f"sgdisk -o {first} -n2:0:+2G -t2:8200 -n3:0:0 -t3:8300 /dev/{device}", "udevadm settle",
                f"mkswap {part}2 && swapon {part}2", f"mkfs.ext4 -qF {part}3", f"mount {part}3 /mnt/archinstall"]
    if not bios:
        commands += [f"mkfs.vfat -F32 {part}1", f"mount --mkdir {part}1 /mnt/archinstall/boot"]
    return "; ".join([*commands, "exit"])


def wizard_answers(swap, manual=""):
    """(text on screen, keys) for a complete installation with a review edit.

    MANUAL holds shell commands for the manual partitioning route.
    """
    up, down, left, enter = b"\x1b[A", b"\x1b[B", b"\x1b[D", b"\r"
    if manual:
        # The last entry of the disk list; the shell opens after the review.
        disk = [(b"Where should HyprFlux be installed?", up + enter)]
        start = [(b"Create and mount these", enter), (b"]# ", manual.encode() + enter)]
    else:
        # Swap starts on 4 GB; the list is No swap, 2, 4, ...
        swap_keys = {0: b"\x1b[H", 2: up, 4: b""}[swap]
        disk = [(b"Where should HyprFlux be installed?", enter), (b"Recommended below", swap_keys + enter)]
        # The erase question starts on "No".
        start = [(b"Everything on this disk will be lost.", left + enter)]
    return [
        (b"Install HyprFlux", enter),
        (b"type to search", b"utc"), (b"> utc", enter),
        (b"Is this time correct?", enter),
        (b"Computer name", enter),
        (b"Username", b"fluxcheck"), (b"> fluxcheck", enter),
        (b"For fluxcheck and root.", b"hyprflux-test-only"), (("•" * 18).encode(), enter),
        (b"Repeat password", b"hyprflux-test-only"), (("•" * 18).encode(), enter),
        *disk,
        # Change the computer name from the review, then install.
        (b"Ready to install", down * 2 + enter),
        (b"Computer name", b"hyprflux-test"), (b"> hyprflux-test", enter),
        (b"Computer   hyprflux-test", enter),
        *start,
    ]


def preview_walk(qmp, state):
    """Press keys on tty1 and screenshot every screen of the real wizard."""
    shots = state / "screens"
    shots.mkdir()
    for number, (name, keys) in enumerate((
        ("welcome", ""), ("timezone", "ret"), ("timezone-search", "l o n d"), ("clock", "ret"),
        ("hostname", "ret"), ("username", "ret"), ("username-error", "2 ret"),
        ("password", "home delete f l u x ret"), ("password-repeat", "p w ret"), ("graphics", "p w ret"),
        ("disk", "ret"), ("swap", "ret"), ("review", "ret"), ("erase", "ret"), ("erase-yes", "left"),
        ("progress", "ret"), ("complete", ""), ("failure", "ret"),
    )):
        for key in keys.split():
            request(qmp, "human-monitor-command", {"command-line": f"sendkey {key} 20"})
            time.sleep(0.4 if key == "ret" else 0.1)
        time.sleep({"progress": 2, "complete": 6}.get(name, 1))
        request(qmp, "screendump", {"filename": str(shots / f"{number:02}-{name}.png"), "format": "png"})
    print(f"Screenshots: {shots}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("iso", nargs="?", type=Path)
    parser.add_argument("--bios", action="store_true")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--install", action="store_true", help="Install onto a NEW disposable VM disk")
    mode.add_argument("--boot", type=Path, help="Boot and verify an installed test state directory")
    mode.add_argument("--resume", type=Path, help="Retry desktop integration on a configured test disk; never repartition")
    parser.add_argument("--firmware-boot", action="store_true", help="Test ISO firmware loader, not direct kernel boot")
    parser.add_argument("--3d", dest="three_d", action="store_true", help="Use virgl/EGL for real Hyprland session tests")
    parser.add_argument("--render-node", type=Path, help="EGL render device (otherwise probe available devices)")
    parser.add_argument("--disk-bus", choices=("virtio", "scsi", "sata", "nvme"), default="virtio")
    parser.add_argument("--swap", type=int, default=0, help="Swap GiB for full-install testing (0-8)")
    parser.add_argument("--profile", choices=("desktop", "full"), help="Application profile (new installs default to full)")
    parser.add_argument("--embedded", action="store_true", help="Test the ISO's embedded installer, not hot-loaded installer scripts (new installs only)")
    parser.add_argument("--package-cache", type=Path, help="Read-only host package cache to seed into the disposable target (normal pacman signature checks still apply)")
    parser.add_argument("--manual-layout", action="store_true", help="Use a prepared GPT manual-partition fixture and real manual validation (new install, no swap)")
    parser.add_argument("--timeout", type=int, default=None)
    parser.add_argument("--memory", type=int, help="Guest RAM in MiB (boot defaults to recorded install RAM)")
    parser.add_argument("--offline", action="store_true", help="No external guest networking; live smoke, offline install, or installed boot")
    parser.add_argument("--no-ntp", action="store_true", help="Mask live time synchronization for direct-boot testing")
    parser.add_argument("--password-login", action="store_true", help="New install: verify the real SDDM password login, without test autologin")
    parser.add_argument("--network-diagnostics", action="store_true", help="Collect live DNS/HTTPS probes without installing or claiming network acceptance")
    parser.add_argument("--tui-preview", action="store_true", help="Walk through the installer UI in a live VM and screenshot every screen; nothing is installed")
    parser.add_argument("--resolution", help="Screen size for --tui-preview, for example 1920x1080")
    parser.add_argument("--wizard", action="store_true", help="Install by answering the real on-screen questions of the ISO's own installer over the serial console")
    parser.add_argument("--ipv4-network", action="store_true", help="Disable IPv6 advertisement on this disposable QEMU user network")
    parser.add_argument("--virtual-audio", action="store_true", help="Test virtual Intel HDA and PipeWire streaming; host output is discarded")
    args = parser.parse_args()
    if args.embedded and not (args.install or args.tui_preview):
        parser.error("--embedded requires a new --install run or a --tui-preview")
    if args.network_diagnostics and (args.install or args.resume or args.boot or args.offline):
        parser.error("--network-diagnostics requires an online live-only run")
    if args.tui_preview:
        args.offline = True
    if args.wizard and args.swap not in (0, 2, 4):
        parser.error("--wizard supports --swap 0, 2 or 4")
    if args.wizard and (not args.install or args.package_cache):
        parser.error("--wizard requires a new --install without --package-cache")
    if args.resolution and not (args.tui_preview and re.fullmatch(r"[1-9][0-9]{2,3}x[1-9][0-9]{2,3}", args.resolution)):
        parser.error("--resolution needs --tui-preview and WIDTHxHEIGHT")
    if args.tui_preview and (args.install or args.resume or args.boot or args.network_diagnostics):
        parser.error("--tui-preview requires a separate live-only run")
    if args.offline and args.network_diagnostics:
        parser.error("--network-diagnostics requires an online live-only run")
    if args.password_login and not args.install:
        parser.error("--password-login selects a new installation; boot remembers the recorded setting")
    if args.memory is not None and not 512 <= args.memory <= 32768:
        parser.error("Guest memory must be between 512 and 32768 MiB")
    if args.no_ntp and args.firmware_boot:
        parser.error("--no-ntp uses direct kernel boot; test firmware loaders separately")
    if args.manual_layout and (not args.install or args.swap != 0):
        parser.error("--manual-layout requires a new --install with --swap 0")
    if args.package_cache:
        if args.boot or not (args.install or args.resume):
            parser.error("--package-cache requires --install or --resume")
        args.package_cache = args.package_cache.resolve()
        if not args.package_cache.is_dir() or any(char in str(args.package_cache) for char in ',\n\r'):
            parser.error("Package cache must be an existing directory without commas or newlines in its path")
    if args.boot and args.profile is not None:
        parser.error("--profile selects installation contents; it cannot change an already-installed boot test")
    args.install = args.install or bool(args.resume)
    args.timeout = args.timeout or (10800 if args.install else 600)
    if not 0 <= args.swap <= 8:
        parser.error("--swap must be between 0 and 8 GiB")
    for tool in ("qemu-system-x86_64", "qemu-img", "xorriso", "blkid"):
        if not shutil.which(tool):
            parser.error(f"Missing dependency: {tool}")
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        parser.error("KVM unavailable; enable virtualization and grant /dev/kvm access")
    if args.install and args.firmware_boot:
        parser.error("Use direct boot for automated installation; firmware ISO boot is a separate smoke test")
    base = ROOT / ".qemu-tests"
    base.mkdir(mode=0o700, exist_ok=True)
    if args.boot or args.resume:
        state = (args.boot or args.resume).resolve()
        if not state.is_relative_to(base.resolve()):
            parser.error("Installed test states must be inside this project's .qemu-tests directory")
        if args.boot and not (state / "installed.ok").is_file():
            parser.error("Not a completed test installation (installed.ok missing)")
        metadata = json.loads((state / "machine.json").read_text())
        args.memory = args.memory or metadata.get("memory_mib", 6144)
        args.password_login = metadata.get("password_login", False)
        args.ipv4_network = metadata.get("ipv4_network", False)
        args.virtual_audio = metadata.get("virtual_audio", False)
        args.bios = metadata["bios"]
        args.disk_bus = metadata["disk_bus"]
        args.profile = args.profile or metadata.get("profile", "full")
        if args.profile not in ("desktop", "full"):
            parser.error("Invalid application profile in machine metadata")
        if not isinstance(args.bios, bool) or args.disk_bus not in ("virtio", "scsi", "sata", "nvme"):
            parser.error("Invalid machine metadata")
    else:
        import tempfile
        state = Path(tempfile.mkdtemp(prefix="bios-" if args.bios else "uefi-", dir=base))
        run("qemu-img", "create", "-f", "qcow2", str(state / "disk.qcow2"), "40G")
        args.profile = args.profile or "full"
        args.memory = args.memory or 6144
        metadata = {"bios": args.bios, "disk_bus": args.disk_bus, "profile": args.profile, "embedded": args.embedded, "layout": "manual-gpt" if args.manual_layout else "automatic", "memory_mib": args.memory, "offline": args.offline, "no_ntp": args.no_ntp, "password_login": args.password_login}
        metadata["ipv4_network"] = args.ipv4_network
        metadata["network_diagnostics"] = args.network_diagnostics
        metadata["tui_preview"] = args.tui_preview
        metadata["virtual_audio"] = args.virtual_audio
        (state / "machine.json").write_text(json.dumps(metadata))
    disk_path = state / "disk.qcow2"
    if disk_path.is_symlink() or not disk_path.is_file():
        parser.error("Test disk must be a regular qcow2 file, never a symlink or host device")
    lock = (state / "runner.lock").open("w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        parser.error("This test state is already running")
    previous_command = (state / "command.txt").read_text() if (state / "command.txt").is_file() else ""
    if args.boot or args.resume:
        history = state / "previous-attempts" / str(time.time_ns())
        history.mkdir(parents=True)
        for name in ("serial.log", "qemu.log", "command.txt", "source.sha256", "image.sha256", "machine.json", "failure.png", "desktop.png"):
            if (state / name).is_file():
                shutil.copyfile(state / name, history / name)
    if args.resume:
        metadata = resumed_machine(metadata, args.profile)
        (state / "machine.json").write_text(json.dumps(metadata))
    # QEMU UNIX socket paths must fit sockaddr_un (108 bytes).
    import tempfile
    socket_directory = os.environ.get("TMPDIR") or ("/tmp/opencode" if Path("/tmp/opencode").is_dir() else None)
    sockets = tempfile.TemporaryDirectory(prefix="hq-", dir=socket_directory)
    serial = Path(sockets.name) / "serial.sock"
    qmp = Path(sockets.name) / "qmp.sock"
    if not isinstance(args.memory, int) or not 512 <= args.memory <= 32768:
        parser.error("Guest memory must be between 512 and 32768 MiB")
    command = ["qemu-system-x86_64", "-machine", "q35", "-enable-kvm", "-cpu", "host", "-m", str(args.memory), "-smp", "4",
               "-netdev", "user,id=net0" + (",restrict=on" if args.offline else "") + (",ipv6=off" if args.ipv4_network else ""), "-device", "virtio-net-pci,netdev=net0",
               "-chardev", f"socket,id=serial0,path={serial},server=on,wait=off",
               "-device", "isa-serial,chardev=serial0", "-monitor", "none", "-no-reboot",
               "-qmp", f"unix:{qmp},server=on,wait=off"]
    devices = {"virtio": "vda", "scsi": "sda", "sata": "sda", "nvme": "nvme0n1"}
    if args.virtual_audio:
        command += ["-audiodev", "none,id=testaudio", "-device", "intel-hda",
                    "-device", "hda-duplex,audiodev=testaudio"]
    if args.disk_bus == "virtio":
        command += ["-drive", f"file={state}/disk.qcow2,if=virtio,format=qcow2"]
    else:
        command += ["-drive", f"file={state}/disk.qcow2,if=none,id=target,format=qcow2"]
        if args.disk_bus == "scsi":
            command += ["-device", "virtio-scsi-pci,id=scsi", "-device", "scsi-hd,drive=target,bus=scsi.0"]
        elif args.disk_bus == "sata":
            command += ["-device", "ich9-ahci,id=ahci", "-device", "ide-hd,drive=target,bus=ahci.0"]
        else:
            command += ["-device", "nvme,drive=target,serial=HYPRFLUX_TEST"]
    if args.three_d:
        probes = []
        if args.render_node:
            probes.append(("egl-headless", args.render_node))
        else:
            for candidate in sorted(Path("/dev/dri").glob("renderD*")):
                if os.access(candidate, os.R_OK | os.W_OK):
                    probes.append(("egl-headless", candidate))
            # Some QEMU/driver combinations (e.g. egl-headless segfaulting on
            # teardown, or NVIDIA refusing headless EGL) need a backend backed
            # by an existing desktop session instead.
            if os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY"):
                probes += [("gtk-gl", None), ("sdl-gl", None)]
        gl_display = None
        node = None
        with (state / "graphics-preflight.log").open("w") as preflight:
            for mode, candidate in probes:
                probe_command = [sys.executable, str(ROOT / "tests/qemu-preflight.py")]
                if mode == "egl-headless":
                    probe_command += ["--render-node", str(candidate)]
                else:
                    probe_command += ["--gl-display", mode]
                result = subprocess.run(
                    probe_command, text=True, stdout=subprocess.PIPE,
                    stderr=subprocess.STDOUT, timeout=30,
                )
                label = f"{mode}:{candidate}" if candidate else mode
                preflight.write(f"{label}: exit {result.returncode}\n{result.stdout}\n")
                if result.returncode == 0:
                    gl_display, node = mode, candidate
                    break
        if gl_display is None:
            parser.error(f"No working EGL/virgl display; inspect {state}/graphics-preflight.log")
        if gl_display == "egl-headless":
            print(f"Verified graphics device: {node}", flush=True)
            command += ["-display", f"egl-headless,rendernode={node}", "-device", "virtio-vga-gl"]
        else:
            display = "gtk,gl=on" if gl_display == "gtk-gl" else "sdl,gl=on"
            print(f"Verified graphics display: {display}", flush=True)
            command += ["-display", display, "-device", "virtio-vga-gl"]
    else:
        size = ",xres={},yres={}".format(*args.resolution.split("x")) if args.resolution else ""
        command += ["-display", "none", "-device", "virtio-vga" + size]
    if not args.bios:
        code = Path("/usr/share/edk2/x64/OVMF_CODE.4m.fd")
        template = code.with_name("OVMF_VARS.4m.fd")
        if not code.is_file() or not template.is_file():
            parser.error("Install edk2-ovmf (expected /usr/share/edk2/x64/*.4m.fd)")
        # Fresh firmware state also tests EFI/BOOT/BOOTX64.EFI after installation.
        shutil.copyfile(template, state / "vars.fd")
        command += ["-drive", f"if=pflash,format=raw,readonly=on,file={code}",
                    "-drive", f"if=pflash,format=raw,file={state}/vars.fd"]
    if not args.boot:
        # Freeze this run's scripts. New runs pick up edits without rebuilding
        # the ISO, but an in-progress install cannot see half-written edits.
        source = state / (f"source-resume-{time.time_ns()}" if args.resume else "source")
        shutil.copytree(ROOT / "airootfs/root", source / "airootfs/root")
        (source / "tests").mkdir()
        for script in (ROOT / "tests").glob("guest-*.sh"):
            shutil.copyfile(script, source / "tests" / script.name)
        (state / "source.sha256").write_text("".join(
            f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.relative_to(source)}\n"
            for path in sorted(source.rglob("*")) if path.is_file()
        ))
        iso = args.iso.resolve() if args.iso else latest_iso(ROOT / "out")
        if iso is None or not iso.is_file():
            parser.error("Build an ISO or supply its path")
        with iso.open("rb") as image:
            digest = hashlib.file_digest(image, "sha256").hexdigest()
        (state / "image.sha256").write_text(f"{digest}  {iso}\n")
        command += ["-cdrom", str(iso), "-boot", "once=d"]
        if not args.firmware_boot:
            uuid = run("blkid", "-p", "-s", "UUID", "-o", "value", str(iso))
            payload = state
            names = ("vmlinuz-linux", "initramfs-linux.img")
            reuse_payload = args.resume and f"archisosearchuuid={uuid}" in previous_command and all((state / name).is_file() for name in names)
            if not reuse_payload:
                if args.resume:
                    payload = state / f"payload-resume-{time.time_ns()}"
                    payload.mkdir()
                for name in names:
                    run("xorriso", "-osirrox", "on", "-indev", str(iso), "-extract",
                        f"/hyprflux/boot/x86_64/{name}", str(payload / name))
            command += ["-kernel", str(payload / "vmlinuz-linux"), "-initrd", str(payload / "initramfs-linux.img"),
                         "-append", f"archisobasedir=hyprflux archisosearchuuid={uuid} cow_spacesize=2G plymouth.enable=0 console=ttyS0,115200n8 hyprflux.test=1 hyprflux.testdisk={devices[args.disk_bus]} hyprflux.testswap={args.swap} hyprflux.profile={args.profile} systemd.mask=getty@tty1.service" + (" systemd.mask=systemd-timesyncd.service" if args.no_ntp or args.offline else "") + (" hyprflux.offline=1" if args.offline else "") + (" hyprflux.passwordlogin=1" if args.password_login else "") + (" hyprflux.virtualaudio=1" if args.virtual_audio else "")]
        command += ["-fsdev", f"local,id=src,path={source},security_model=none,readonly=on",
                    "-device", "virtio-9p-pci,fsdev=src,mount_tag=hyprflux"]
        if args.package_cache:
            command += ["-fsdev", f"local,id=pkgcache,path={args.package_cache},security_model=none,readonly=on",
                        "-device", "virtio-9p-pci,fsdev=pkgcache,mount_tag=hyprflux-pkgcache"]
            (state / "package-cache.txt").write_text(f"Read-only package seed: {args.package_cache}\nNormal guest pacman signature validation remains enabled.\n")
    (state / "command.txt").write_text("\n".join(command) + "\n")
    print(f"State and logs: {state}", flush=True)
    with (state / "qemu.log").open("wb") as err, (state / "serial.log").open("wb") as log:
        process = subprocess.Popen(command, stdout=err, stderr=err)
        connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        completed = False
        try:
            deadline = time.monotonic() + args.timeout
            while not serial.exists():
                if process.poll() is not None:
                    raise RuntimeError((state / "qemu.log").read_text())
                if time.monotonic() > deadline:
                    raise TimeoutError("No QEMU serial socket")
                time.sleep(0.1)
            connection.connect(str(serial))
            connection.settimeout(1)
            buffer = b""
            interrupted = False
            started = False
            diagnosing = False
            firmware_stage = 0
            login_sent = False
            reboot_prompt_at = None
            reboot_confirmation_sent = False
            manual = manual_commands(devices[args.disk_bus], args.bios) if args.manual_layout else ""
            wizard = wizard_answers(args.swap, manual) if args.wizard else []
            while time.monotonic() < deadline:
                if (args.install and not args.boot and reboot_prompt_at is not None
                        and not reboot_confirmation_sent
                        and time.monotonic() - reboot_prompt_at >= 0.5):
                    # Require the production completion screen to wait before
                    # acknowledging its reboot prompt.
                    send_serial(connection, b"\n")
                    reboot_confirmation_sent = True
                if shutil.disk_usage(base).free < 2 * 1024 ** 3:
                    raise RuntimeError("Host has less than 2 GiB free; stopping the VM before the host filesystem fills")
                try:
                    data = connection.recv(65536)
                except socket.timeout:
                    if process.poll() is not None:
                        break
                    continue
                if not data:
                    break
                log.write(data)
                log.flush()
                buffer = (buffer + data)[-100000:]
                plain = re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", buffer)
                if (args.install and not args.boot and reboot_prompt_at is None
                        and not reboot_confirmation_sent
                        and b"enter reboot" in plain):
                    reboot_prompt_at = time.monotonic()
                if args.boot and args.password_login and not login_sent and marker_seen(plain, b"HYPRFLUX_TEST_GREETER_READY"):
                    # Public disposable test password only. No production
                    # credential or authentication bypass is used here.
                    time.sleep(2)
                    try:
                        request(qmp, "screendump", {"filename": str(state / "greeter.png"), "format": "png"})
                    except (OSError, RuntimeError) as error:
                        (state / "greeter-capture-error.log").write_text(str(error))
                    subprocess.run([sys.executable, str(ROOT / "tests/qemu-console.py"), str(state),
                                    "--text", "hyprflux-test-only\n"], check=True)
                    login_sent = True
                if args.firmware_boot and not args.bios:
                    if firmware_stage == 0 and b"Serial console" in plain:
                        # Select the third, serial-console entry from the real
                        # menu. Re-entering `normal` would reload grub.cfg and
                        # reset its default/timeout variables.
                        send_serial(connection, b"\x1b[B\x1b[B\r")
                        firmware_stage = 2
                elif args.firmware_boot and args.bios:
                    if firmware_stage == 0 and b"HyprFlux Installer" in plain:
                        send_serial(connection, b"\x1b")
                        firmware_stage = 1
                    elif firmware_stage == 1 and b"boot:" in plain:
                        send_serial(connection, b"hyprflux-serial\n")
                        firmware_stage = 2
                if not diagnosing and b"[rootfs ~]#" in plain:
                    send_serial(connection, b"echo HYPRFLUX_DIAG_BEGIN; cat /proc/cmdline; ls /dev/sr* /dev/vd* /dev/disk/by-uuid/*; blkid; dmesg | tail -40; echo HYPRFLUX_DIAG_END\n")
                    diagnosing = True
                if diagnosing and re.search(rb"[\r\n]HYPRFLUX_DIAG_END[\r\n]", plain):
                    raise RuntimeError(f"Live initramfs failed to find the ISO; diagnostics saved in {state}/serial.log")
                if args.wizard:
                    # Keys follow the text they answer, exactly like a person.
                    if wizard and wizard[0][0] in plain:
                        time.sleep(0.5)
                        send_serial(connection, wizard.pop(0)[1])
                        buffer = plain = b""
                    elif b"Installation failed" in plain or b"Installation cancelled" in plain:
                        raise RuntimeError("The installer stopped; inspect serial.log")
                    continue
                if not args.boot and not interrupted and (b"Arch Linux with the Hyprland desktop" in plain or b"No internet connection" in plain):
                    connection.sendall(b"\x03")
                    interrupted = True
                if not args.boot and not started and shell_ready(plain):
                    mount = "mkdir -p /run/hyprflux-source; mount -t 9p -o trans=virtio,version=9p2000.L,ro hyprflux /run/hyprflux-source"
                    task = "bash /run/hyprflux-source/tests/guest-install.sh" if args.install else "bash /run/hyprflux-source/tests/guest-smoke.sh"
                    if args.offline and not (args.install or args.resume):
                        task = "bash /run/hyprflux-source/tests/guest-offline-smoke.sh"
                    if args.network_diagnostics:
                        task = "bash /run/hyprflux-source/tests/guest-network-diagnostics.sh"
                    if args.tui_preview:
                        task = "bash /run/hyprflux-source/tests/guest-tui-preview.sh"
                    if args.embedded:
                        task = "HYPRFLUX_TEST_EMBEDDED=1 " + task
                    if args.package_cache:
                        task = "HYPRFLUX_TEST_PACKAGE_CACHE=1 " + task
                    if args.manual_layout:
                        task = "HYPRFLUX_TEST_MANUAL_LAYOUT=1 " + task
                    if args.resume:
                        task += " --resume"
                    command_line = mount + " && " + task
                    command_line += '; test_code=$?; [ "$test_code" -eq 0 ] || printf "\\nHYPRFLUX_TEST_FAILED guest-command-exit=%s\\n" "$test_code"\n'
                    send_serial(connection, command_line.encode())
                    started = True
                    buffer = b""
                marker = b"HYPRFLUX_TEST_BOOT_PASS" if args.boot else (b"HYPRFLUX_TEST_INSTALL_PASS" if args.install else b"HYPRFLUX_TEST_SMOKE_PASS")
                if args.network_diagnostics:
                    marker = b"HYPRFLUX_NETWORK_DIAGNOSTICS_COMPLETE"
                if args.tui_preview:
                    marker = b"HYPRFLUX_TUI_PREVIEW_READY"
                if marker_seen(plain, marker):
                    if args.install and not args.boot and not reboot_confirmation_sent:
                        raise RuntimeError(
                            "Guest reported install success before reboot confirmation was sent; "
                            "completion screen/prompt was skipped"
                        )
                    if args.tui_preview:
                        preview_walk(qmp, state)
                    if args.boot:
                        image = guest_screenshot((state / "serial.log").read_bytes())
                        if image is not None:
                            (state / "desktop.png").write_bytes(image)
                        else:
                            request(qmp, "screendump", {"filename": str(state / "desktop.png"), "format": "png"})
                    if args.install:
                        # Require the real reboot path to finish before making
                        # this disk eligible for installed-system boot tests.
                        result_code = process.wait(timeout=30)
                        if result_code != 0:
                            raise RuntimeError(f"QEMU installation exit: {result_code}")
                        (state / "installed.ok").touch()
                    print(marker.decode(), flush=True)
                    completed = True
                    return
                if marker_seen(plain, b"HYPRFLUX_TEST_FAILED", details=True) or marker_seen(plain, b"HYPRFLUX_TEST_BOOT_FAILED", details=True):
                    raise RuntimeError("Guest test failed; inspect serial.log and guest install logs")
            if args.wizard and reboot_confirmation_sent and process.wait(timeout=60) == 0:
                (state / "installed.ok").touch()
                completed = True
                print("HYPRFLUX_WIZARD_INSTALL_PASS", flush=True)
                return
            raise TimeoutError("Guest did not report success; inspect serial.log and qemu.log")
        finally:
            connection.close()
            if process.poll() is None:
                if not completed:
                    try:
                        request(qmp, "screendump", {"filename": str(state / "failure.png"), "format": "png"})
                    except (OSError, RuntimeError) as error:
                        (state / "screenshot-error.log").write_text(str(error))
                try:
                    request(qmp, "quit")
                    result_code = process.wait(timeout=10)
                    if result_code != 0:
                        raise RuntimeError(f"QEMU shutdown failed: exit {result_code}")
                except (OSError, subprocess.TimeoutExpired):
                    process.kill()
                    process.wait()
            sockets.cleanup()


if __name__ == "__main__":
    main()

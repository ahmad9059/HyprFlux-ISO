#!/usr/bin/env python3
"""Cache offline Neovim Lazy plugin data and base46 theme cache.

Runs the pinned nvim config once in an isolated temporary HOME with network
access, using the neovim package matching the ISO. The resulting
~/.local/share/nvim tree is verified to start with git unavailable, then copied
to the gitignored asset cache for the ISO installer.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

BLINK_LIBRARY = "lazy/blink.cmp/target/release/libblink_cmp_fuzzy.so"


def git(*args, check=True, text=True):
    return subprocess.run(["git", "-c", "safe.directory=*", *args], check=check,
                          text=text, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument(
        "--destination", type=Path,
        help="Output directory (default: airootfs/opt/hyprflux/assets/nvim-data)",
    )
    parser.add_argument("--force", action="store_true", help="Rebuild even if cached")
    args = parser.parse_args()
    root = args.root.resolve()
    destination = (args.destination or
                   root / "airootfs/opt/hyprflux/assets/nvim-data").resolve()
    config_repo = root / "airootfs/opt/hyprflux/assets/git/nvim.git"
    if not (config_repo / "objects").is_dir():
        raise SystemExit(
            f"Cached Neovim config repository is missing: {config_repo}\n"
            "Run scripts/fetch-hyprflux-assets.py first."
        )
    revision = git("--git-dir", str(config_repo), "rev-parse", "HEAD").stdout.strip()
    marker = destination / ".hyprflux-source-revision"
    complete = destination / ".hyprflux-complete"
    if (not args.force and complete.is_file() and marker.is_file()
            and marker.read_text().strip() == revision
            and (destination / "lazy/lazy.nvim").is_dir()
            and (destination / BLINK_LIBRARY).is_file()
            and (destination / "base46/defaults").is_file()):
        print(f"Reusing cached Neovim plugin data ({destination})")
        return

    if not shutil.which("nvim") or not shutil.which("git"):
        raise SystemExit("nvim and git are required to build cached Neovim plugin data")

    lock = json.loads(git(
        "--git-dir", str(config_repo), "show", "HEAD:lazy-lock.json"
    ).stdout)
    expected = sorted(lock)
    print(f"Preparing {len(expected)} Neovim Lazy plugins from pinned config {revision[:12]}...")

    with tempfile.TemporaryDirectory(prefix="hyprflux-nvim-") as temp_raw:
        temp = Path(temp_raw)
        home = temp / "home"
        home.mkdir()
        config_destination = home / ".config/nvim"
        clone = subprocess.run(
            ["git", "-c", "safe.directory=*", "clone", "-q", "--no-hardlinks",
             str(config_repo), str(config_destination)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=180,
        )
        if clone.returncode != 0:
            raise SystemExit(f"Could not clone cached Neovim config: {clone.stderr}")

        env = {
            "HOME": str(home),
            "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
            "LANG": "C.UTF-8",
            "GIT_TERMINAL_PROMPT": "0",
        }
        logs = temp / "logs"
        logs.mkdir()

        def run_nvim(extra_env, args, log_name, timeout):
            log = logs / log_name
            with log.open("wb") as stream:
                result = subprocess.run(
                    ["nvim", "--headless", *args],
                    env=extra_env, stdout=stream, stderr=subprocess.STDOUT,
                    timeout=timeout,
                )
            return result.returncode, log

        # First run bootstraps lazy.nvim and installs plugins; restore finishes
        # pending installs/builds at the versions of the lock file (sync would
        # update them). Retry both a few times on flaky networks.
        for attempt in range(1, 4):
            print(f"Bootstrapping Neovim plugins (attempt {attempt}/3)...")
            run_nvim(env, ["-c", "qa"], "bootstrap.log", 900)
            # Installing plugins rewrites the lock file.
            git("-C", str(config_destination), "checkout", "-q", "HEAD", "--", "lazy-lock.json")
            result, log = run_nvim(
                env, ["-c", "Lazy! restore", "-c", "qa"], "restore.log", 1200
            )
            # Lazy leaves plugins with submodules half checked out, which blocks
            # their updates.
            for name in expected:
                plugin = str(home / ".local/share/nvim/lazy" / name)
                git("-C", plugin, "checkout", "-q", "--force", "--detach", lock[name]["commit"], check=False)
                if git("-C", plugin, "status", "--porcelain", check=False).returncode:
                    # A submodule that could not be downloaded: make it an unused one.
                    for line in git("-C", plugin, "ls-files", "--stage").stdout.splitlines():
                        if line.startswith("160000 "):
                            Path(plugin, line.split("\t", 1)[1], ".git").unlink(missing_ok=True)
                    shutil.rmtree(Path(plugin, ".git/modules"), ignore_errors=True)
                git("-C", plugin, "clean", "-qfd", "-e", "doc/tags", check=False)
            missing = [
                name for name in expected
                if git("-C", str(home / ".local/share/nvim/lazy" / name), "rev-parse", "HEAD",
                       check=False).stdout.strip() != lock[name]["commit"]
            ]
            if not missing and (home / ".local/share/nvim/base46/defaults").is_file():
                break
            if attempt == 3:
                tail = log.read_text(errors="replace")[-2000:]
                print(tail, file=sys.stderr)
                raise SystemExit(
                    f"Neovim plugin sync incomplete; missing: {missing} "
                    f"(last exit {result})"
                )

        for name in expected:  # Raises if Git cannot read a plugin
            git("-C", str(home / ".local/share/nvim/lazy" / name), "status", "--porcelain")

        # blink.cmp downloads its matching library at the first completion, which
        # needs the internet. Fetch it now.
        library = home / ".local/share/nvim" / BLINK_LIBRARY
        for _ in range(3):
            run_nvim(env, ["-c", f"lua vim.opt.rtp:append('{home}/.local/share/nvim/lazy/blink.cmp'); local done; "
                           "require('blink.cmp.fuzzy.download').ensure_downloaded(function() done = true end); "
                           "vim.wait(120000, function() return done end)", "-c", "qa"], "blink.log", 180)
            if library.is_file():
                break
        else:
            print((logs / "blink.log").read_text(errors="replace")[-2000:], file=sys.stderr)
            raise SystemExit("The blink.cmp library could not be downloaded")

        # Verify the cached data starts with git unavailable (offline launch).
        fake_bin = temp / "fakebin"
        fake_bin.mkdir()
        git_calls = temp / "git-calls.log"
        fake_git = fake_bin / "git"
        fake_git.write_text(
            "#!/bin/sh\n"
            f"echo \"$*\" >> {git_calls}\n"
            "exit 1\n"
        )
        fake_git.chmod(0o755)
        offline_env = {
            **env,
            "PATH": f"{fake_bin}:{env['PATH']}",
            "GIT_TERMINAL_PROMPT": "0",
        }
        offline_code, offline_log = run_nvim(
            offline_env,
            ["-c", 'lua print("NVIM_OFFLINE_OK")', "-c", "qa"],
            "offline.log", 120,
        )
        offline_output = offline_log.read_text(errors="replace")
        if (offline_code != 0 or "NVIM_OFFLINE_OK" not in offline_output
                or git_calls.exists()):
            print(offline_output[-2000:], file=sys.stderr)
            raise SystemExit("Cached Neovim data did not start cleanly offline")

        destination.parent.mkdir(parents=True, exist_ok=True)
        staged = destination.with_name(f"{destination.name}.tmp-{os.getpid()}")
        if staged.exists():
            shutil.rmtree(staged)
        shutil.copytree(home / ".local/share/nvim", staged, symlinks=True)
        (staged / ".hyprflux-source-revision").write_text(revision + "\n")
        (staged / ".hyprflux-complete").touch()
        if destination.exists():
            shutil.rmtree(destination)
        staged.replace(destination)
    size_mib = sum(path.stat().st_size for path in destination.rglob("*")
                   if path.is_file()) / 1048576
    print(f"Cached Neovim plugin data with {len(expected)} plugins ({size_mib:.1f} MiB) "
          "and verified offline startup.")


if __name__ == "__main__":
    main()

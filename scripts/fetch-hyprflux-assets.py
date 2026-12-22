#!/usr/bin/env python3
"""Cache HyprFlux Git repositories and webapp icons into the ISO profile."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import tempfile
import time
import urllib.request

WEBAPPS = (
    ("Netflix", "https://www.netflix.com", "netflix"),
    ("WhatsApp", "https://web.whatsapp.com", "whatsapp"),
    ("ChatGPT", "https://chat.openai.com", "chatgpt"),
    ("YouTube", "https://www.youtube.com", "youtube"),
    ("GitHub", "https://github.com", "github"),
    ("Vercel", "https://vercel.com", "vercel"),
    ("tldraw", "https://www.tldraw.com", "tldraw"),
    ("LinkedIn", "https://www.linkedin.com", "linkedin"),
    ("X", "https://x.com", "x"),
    ("Chess", "https://www.chess.com", "chess"),
    ("Claude", "https://claude.ai", "claude"),
    ("Grok", "https://grok.com", "grok"),
    ("Gmail", "https://mail.google.com", "gmail"),
    ("DevTools", "https://appdevtools.com", "devtools"),
    ("HexEditor", "https://web.imhex.werwolv.net", "hexeditor"),
    ("Reddit", "https://www.reddit.com", "reddit"),
    ("Canva", "https://www.canva.com", "canva"),
    ("Figma", "https://www.figma.com", "figma"),
    ("Slack", "https://slack.com", "slack"),
    ("Microsoft365", "https://www.microsoft365.com", "microsoft365"),
    ("HyprFlux", "https://hyprFlux.dev", "hyprflux"),
)
REPOS = (
    ("nvim.git", "https://github.com/ahmad9059/nvim"),
    ("tmuxifier.git", "https://github.com/jimeh/tmuxifier.git"),
    ("tpm.git", "https://github.com/tmux-plugins/tpm"),
    ("dracula-tmux.git", "https://github.com/dracula/tmux.git"),
    ("vim-tmux-navigator.git", "https://github.com/christoomey/vim-tmux-navigator.git"),
    ("tmux-resurrect.git", "https://github.com/tmux-plugins/tmux-resurrect.git"),
    ("AgentsTmux.git", "https://github.com/ahmad9059/AgentsTmux"),
)
OH_MY_ZSH_REPO = "https://github.com/ohmyzsh/ohmyzsh.git"
OH_MY_ZSH_PLUGINS = (
    ("zsh-autosuggestions", "https://github.com/zsh-users/zsh-autosuggestions"),
    ("zsh-syntax-highlighting", "https://github.com/zsh-users/zsh-syntax-highlighting.git"),
)
CHAOTIC_KEY_URL = (
    "https://keyserver.ubuntu.com/pks/lookup?"
    "op=get&search=0x3056513887B78AEB"
)
CHAOTIC_KEYRING_URLS = (
    "https://geo-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst",
    "https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst",
)
HYPRFLUX_REPO = "https://github.com/ahmad9059/HyprFlux.git"
HYPRFLUX_REF = "c7d53621456180fb62e30e4cb7c875aff1148df1"


def git(*args, check=True, **kwargs):
    return subprocess.run(
        ["git", "-c", "safe.directory=*", *args], check=check, **kwargs
    )


def cached_repo(dest, name, url):
    repo = dest / "git" / name
    if repo.is_dir() and (repo / "objects").is_dir():
        probe = subprocess.run(
            ["git", "-c", "safe.directory=*", "--git-dir", str(repo),
             "rev-parse", "--verify", "HEAD"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if probe.returncode == 0:
            print(f"==> Reusing cached {name}")
            return True
    print(f"==> Caching {name} from {url} ...")
    with tempfile.TemporaryDirectory(prefix="hyprflux-asset-") as temp_raw:
        temp = Path(temp_raw)
        tree = temp / "tree"
        result = subprocess.run(
            ["git", "clone", "--depth=1", "--no-tags", url, str(tree)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        if result.returncode != 0:
            print(f"WARNING: could not clone {url}")
            return False
        subprocess.run(["rm", "-rf", str(tree / ".git")], check=True)
        env = {"GIT_AUTHOR_NAME": "HyprFlux", "GIT_AUTHOR_EMAIL": "cache@localhost",
               "GIT_COMMITTER_NAME": "HyprFlux", "GIT_COMMITTER_EMAIL": "cache@localhost",
               "PATH": __import__("os").environ.get("PATH", "")}
        git("-C", str(tree), "init", "-q", env=env)
        git("-C", str(tree), "add", "-A", ".", env=env)
        git("-C", str(tree), "-c", "commit.gpgsign=false", "commit", "-qm",
            "Cached asset", env=env)
        repo.parent.mkdir(parents=True, exist_ok=True)
        if repo.exists():
            subprocess.run(["rm", "-rf", str(repo)], check=True)
        git("clone", "--bare", "--no-hardlinks", str(tree), str(repo),
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    print(f"==> Cached {name} ({repo.stat().st_size} bytes metadata)")
    return True


def cached_tree(dest, name, url, marker=None):
    tree = dest / name
    check = tree / (marker or ".git-cached")
    if tree.is_dir() and check.exists():
        print(f"==> Reusing cached {name}")
        return True
    print(f"==> Caching {name} from {url} ...")
    for attempt in range(1, 4):
        with tempfile.TemporaryDirectory(prefix="hyprflux-asset-") as temp_raw:
            temp = Path(temp_raw)
            result = subprocess.run(
                ["git", "clone", "--depth=1", "--no-tags", url, str(temp / "tree")],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=180,
            )
            if result.returncode == 0:
                if tree.exists():
                    subprocess.run(["rm", "-rf", str(tree)], check=True)
                tree.parent.mkdir(parents=True, exist_ok=True)
                subprocess.run(["mv", str(temp / "tree"), str(tree)], check=True)
                subprocess.run(["rm", "-rf", str(tree / ".git")], check=True)
                check.touch()
                return True
            print(f"WARNING: clone attempt {attempt}/3 failed for {url}")
            time.sleep(3)
    return False


def fetch_chaotic_key(dest):
    target = dest / "chaotic-key.asc"
    if target.is_file() and b"BEGIN PGP PUBLIC KEY BLOCK" in target.read_bytes():
        print("==> Reusing cached Chaotic-AUR key")
        return True
    for attempt in range(1, 4):
        data = fetch(CHAOTIC_KEY_URL, timeout=30)
        if data and b"BEGIN PGP PUBLIC KEY BLOCK" in data:
            target.write_bytes(data)
            print("==> Cached Chaotic-AUR public key")
            return True
        print(f"WARNING: Chaotic-AUR key attempt {attempt}/3 failed")
        time.sleep(3)
    return False


def fetch_chaotic_keyrings(destination):
    target = destination / "chaotic-keyrings"
    if (target / "chaotic.gpg").is_file() and (target / "chaotic-trusted").is_file():
        print("==> Reusing cached Chaotic-AUR packager keyrings")
        return True
    package = destination / ".chaotic-keyring.pkg.tar.zst"
    for url in CHAOTIC_KEYRING_URLS:
        for attempt in range(1, 4):
            data = fetch(url, timeout=60)
            if data and len(data) > 1000:
                package.write_bytes(data)
                extract = destination / ".chaotic-keyring-extract"
                if extract.exists():
                    subprocess.run(["rm", "-rf", str(extract)], check=False)
                extract.mkdir(parents=True)
                result = subprocess.run(
                    ["tar", "--zstd", "-xf", str(package), "-C", str(extract),
                     "usr/share/pacman/keyrings"], timeout=120,
                )
                package.unlink(missing_ok=True)
                src = extract / "usr/share/pacman/keyrings"
                if result.returncode == 0 and (src / "chaotic.gpg").is_file():
                    target.mkdir(parents=True, exist_ok=True)
                    for item in ("chaotic.gpg", "chaotic-trusted", "chaotic-revoked"):
                        if (src / item).is_file():
                            (target / item).write_bytes((src / item).read_bytes())
                    subprocess.run(["rm", "-rf", str(extract)], check=False)
                    print("==> Cached Chaotic-AUR packager keyrings")
                    return True
                subprocess.run(["rm", "-rf", str(extract)], check=False)
            print(f"WARNING: Chaotic keyring attempt {attempt}/3 failed for {url}")
            time.sleep(3)
    return False


def fetch_hyprflux_source(destination):
    target = destination / "hyprflux-src"
    if (target / ".git").is_dir():
        head = subprocess.run(
            ["git", "-c", "safe.directory=*", "-C", str(target), "rev-parse", "HEAD"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        ).stdout.strip()
        if head == HYPRFLUX_REF:
            print("==> Reusing cached pinned HyprFlux source")
            return True
    print("==> Caching pinned HyprFlux source...")
    with tempfile.TemporaryDirectory(prefix="hyprflux-src-cache-") as temp_raw:
        temp = Path(temp_raw) / "repo"
        subprocess.run(["git", "init", "-q", str(temp)], check=True)
        subprocess.run(["git", "-C", str(temp), "remote", "add", "origin", HYPRFLUX_REPO], check=True)
        for attempt in range(1, 4):
            fetched = subprocess.run(
                ["git", "-C", str(temp), "fetch", "--depth=1", "origin", HYPRFLUX_REF],
                timeout=300,
            )
            if fetched.returncode == 0:
                break
            print(f"WARNING: HyprFlux source fetch attempt {attempt}/3 failed")
            time.sleep(3)
        else:
            return False
        subprocess.run(["git", "-C", str(temp), "checkout", "-q", "--detach", "FETCH_HEAD"], check=True)
        head = subprocess.run(
            ["git", "-C", str(temp), "rev-parse", "HEAD"],
            stdout=subprocess.PIPE, text=True, check=True,
        ).stdout.strip()
        if head != HYPRFLUX_REF:
            return False
        if target.exists():
            subprocess.run(["rm", "-rf", str(target)], check=True)
        subprocess.run(["mv", str(temp), str(target)], check=True)
    print("==> Cached pinned HyprFlux source")
    return True


def valid_image(data):
    if len(data) < 16:
        return False
    return (data.startswith(b"\x89PNG") or data.startswith(b"\xff\xd8\xff")
            or data.startswith(b"GIF8") or data[:4] == b"\x00\x00\x01\x00"
            or (data[:4] == b"RIFF" and data[8:12] == b"WEBP")
            or data.startswith(b"<svg") or data.startswith(b"<?xml"))


def fetch(url, timeout=20):
    request = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0 HyprFlux-Cache"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.read(4 * 1024 * 1024)
    except Exception:
        return None


def icon_worker(icons_dir, entry):
    name, url, icon = entry
    target = icons_dir / f"{icon}.png"
    if target.is_file() and target.stat().st_size > 100 and valid_image(target.read_bytes()):
        return icon, True, "cached"
    candidates = [
        f"https://cdn.jsdelivr.net/gh/homarr-labs/dashboard-icons/png/{icon}{variant}.png"
        for variant in ("-light", "-dark", "")
    ]
    candidates.append(f"https://www.google.com/s2/favicons?sz=128&domain={url}")
    candidates.append(f"{url.rstrip('/')}/favicon.ico")
    for candidate in candidates:
        for _ in range(2):
            data = fetch(candidate)
            if data and valid_image(data):
                icons_dir.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
                return icon, True, "downloaded"
    return icon, False, "unavailable"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--destination", type=Path, default=None)
    args = parser.parse_args()
    destination = args.destination or (args.root / "airootfs/opt/hyprflux/assets")
    destination.mkdir(parents=True, exist_ok=True)
    repo_ok = 0
    for name, url in REPOS:
        if cached_repo(destination, name, url):
            repo_ok += 1
    oh_my_zsh_ok = cached_tree(destination, "oh-my-zsh", OH_MY_ZSH_REPO, marker="oh-my-zsh.sh")
    if oh_my_zsh_ok:
        for plugin_name, plugin_url in OH_MY_ZSH_PLUGINS:
            plugin_dir = destination / "oh-my-zsh" / "custom" / "plugins" / plugin_name
            if not cached_tree(plugin_dir.parent, plugin_name, plugin_url,
                               marker=plugin_name + ".plugin.zsh" if plugin_name == "zsh-autosuggestions"
                               else plugin_name + ".zsh"):
                oh_my_zsh_ok = False
    key_ok = fetch_chaotic_key(destination)
    keyrings_ok = fetch_chaotic_keyrings(destination)
    source_ok = fetch_hyprflux_source(destination)
    icons_dir = destination / "icons"
    icons_dir.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(max_workers=6) as pool:
        results = list(pool.map(lambda e: icon_worker(icons_dir, e), WEBAPPS))
    ok = sum(1 for _, success, _ in results if success)
    print(f"==> Cached {repo_ok}/{len(REPOS)} repositories, oh-my-zsh={'yes' if oh_my_zsh_ok else 'no'}, "
          f"Chaotic key={'yes' if key_ok else 'no'}, keyrings={'yes' if keyrings_ok else 'no'}, "
          f"HyprFlux src={'yes' if source_ok else 'no'}, and {ok}/{len(WEBAPPS)} webapp icons.")
    if repo_ok != len(REPOS):
        raise SystemExit(1)
    if not (oh_my_zsh_ok and key_ok and keyrings_ok and source_ok):
        raise SystemExit(3)
    missing = [icon for icon, success, _ in results if not success]
    if missing:
        print("WARNING: icons unavailable at build time: " + ", ".join(missing))
        raise SystemExit(2)


if __name__ == "__main__":
    main()

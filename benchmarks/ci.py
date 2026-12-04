#!/usr/bin/env python3
"""Prepare pinned assets online, then run the ordinary guarded shootout."""

import argparse
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.request import urlopen

from shootout import HERE, MISE_DIGESTS, MISE_TAG, ROOT, sha256

GATE_REVISION = "f8faf5a1599091ce37a9bbc8ebd3ca8fc5ef9c02"
GATE_SHA256 = "383af974f4e31feaea7c33f4556cc68f8a22d62bdaf21442886707d80fcfd217"


def mise_platform(system: str, machine: str) -> str:
    platforms = {
        ("Linux", "x86_64"): "linux-x64-musl",
        ("Linux", "aarch64"): "linux-arm64-musl",
        ("Darwin", "arm64"): "macos-arm64",
    }
    try:
        return platforms[system, machine]
    except KeyError:
        raise ValueError(f"no CI mise asset for {system} {machine}") from None


def acquire(url: str, path: Path, digest: str) -> None:
    if path.is_file() and sha256(path) == digest:
        path.chmod(0o755)
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as directory:
        download = Path(directory) / path.name
        with urlopen(url, timeout=60) as response, download.open("wb") as out:
            shutil.copyfileobj(response, out)
        if sha256(download) != digest:
            raise ValueError(f"SHA-256 mismatch for {path.name}")
        download.chmod(0o755)
        download.replace(path)


def run(baseline: str | None) -> int:
    system, machine = platform.system(), platform.machine()
    asset = mise_platform(system, machine)
    work = ROOT / ".work"
    tools = work / "ci-tools"
    tools.mkdir(parents=True, exist_ok=True)
    binary = tools / f"mise-{MISE_TAG}-{asset}"
    acquire(f"https://github.com/jdx/mise/releases/download/{MISE_TAG}/{binary.name}", binary, MISE_DIGESTS[asset])
    runner = os.environ.get("RUNNER_LABEL", "local")
    loader = ""
    if system == "Linux":
        distro = platform.freedesktop_os_release()["PRETTY_NAME"]
        loader = f"; {distro} host userland with musl loader provisioned by setup"
    lock = json.loads((ROOT / ".github/tools.lock.json").read_text())["tools"]["cpython"]
    argv = [
        sys.executable, str(HERE / "shootout.py"), "--mise", str(binary),
        "--python-provenance", f"{lock['repository']} {lock['tag']} (.github/tools.lock.json)",
        "--host-details", f"{runner}; {system} {machine}{loader}",
    ]
    if baseline is None:
        return subprocess.call([*argv, "--controls-only"], cwd=ROOT)
    gate = tools / "perf-gate-ready"
    acquire(f"https://raw.githubusercontent.com/joshuarli/usr/{GATE_REVISION}/dotfiles/base/.local/bin/perf-gate-ready",
            gate, GATE_SHA256)
    with tempfile.TemporaryDirectory(prefix="perf-baseline-", dir=work) as parent:
        checkout = Path(parent) / "checkout"
        subprocess.run(["git", "worktree", "add", "--detach", str(checkout), baseline], cwd=ROOT, check=True)
        try:
            return subprocess.call([
                *argv, "--source", str(checkout), "--candidate", str(ROOT), "--startup", "--perf-gate", str(gate),
            ], cwd=ROOT)
        finally:
            subprocess.run(["git", "worktree", "remove", str(checkout)], cwd=ROOT, check=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", help="full SHA of the baseline for timing; omit to run controls only")
    args = parser.parse_args()
    if args.baseline is not None and not re.fullmatch("[0-9a-f]{40}", args.baseline):
        parser.error("--baseline requires a full 40-character commit SHA")
    try:
        return run(args.baseline)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.stderr.write(f"shootout CI: {error}\n")
        return 1


if __name__ == "__main__":
    sys.exit(main())

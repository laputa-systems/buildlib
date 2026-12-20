"""The launcher's narrow entries: the routing, and that each answers as `install.xsh` does."""

import hashlib
import json
import os
import shutil
import subprocess
from collections.abc import Callable
from pathlib import Path

import pytest

from xsh_library import ROOT, XSH, needs_xsh

MODULES = ROOT / "src/buildlib/xsh"
TRIPLE = "x86_64-unknown-linux-musl"


def seeded_launcher(tmp_path: Path) -> tuple[Path, Path, dict[str, str]]:
    """A launcher copy whose pinned runtime is a cached shell script that echoes its arguments."""
    runtime = b'#!/bin/sh\nprintf "%s\\n" "$@"\n'
    digest = hashlib.sha256(runtime).hexdigest()
    launcher = tmp_path / "bootstrap/buildlib-xsh"
    launcher.parent.mkdir()
    shutil.copy2(ROOT / "bootstrap/buildlib-xsh", launcher)
    shutil.copy2(ROOT / "bootstrap/buildlib-tasks", launcher.parent / "buildlib-tasks")
    rows = (f"{target} https://example.invalid/xsh {len(runtime)} {digest} {'0' * 40}\n" for target in (
        "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"))
    (launcher.parent / "xsh-runtime.lock").write_text("".join(rows))
    cached = tmp_path / "cache/buildlib-xsh"
    cached.mkdir(parents=True, mode=0o700)
    cached.chmod(0o700)
    (cached / digest).write_bytes(runtime)
    (cached / digest).chmod(0o700)
    return launcher, cached / digest, {"PATH": os.environ["PATH"], "XDG_CACHE_HOME": str(tmp_path / "cache")}


@pytest.mark.parametrize(("arguments", "entry", "separators"), [
    (["tools", "cache-key", "rg"], "tools_cache_key.xsh", ["--", "--"]),
    (["tools", "cached", "rg"], "tools_cached.xsh", ["--", "--"]),
    (["tools", "install", "rg", "--lock", "a b"], "tools_install.xsh", ["--", "--"]),
    (["tools", "receipt", "rg"], "install.xsh", ["--"]),
    (["tools", "--help"], "install.xsh", ["--"]),
    ([], "install.xsh", ["--"]),
])
def test_launcher_runs_each_command_through_its_entry(tmp_path: Path, arguments: list[str], entry: str,
                                                      separators: list[str]) -> None:
    launcher, _, env = seeded_launcher(tmp_path)

    ran = subprocess.run([launcher, *arguments], env=env, capture_output=True, text=True, check=True)

    assert ran.stdout.splitlines() == [str(tmp_path / "src/buildlib/xsh" / entry), *separators, *arguments]
    assert (MODULES / entry).is_file()


def test_launcher_creates_a_missing_tmpdir(tmp_path: Path) -> None:
    launcher, _, env = seeded_launcher(tmp_path)
    tmpdir = tmp_path / "work/tmp"

    subprocess.run([launcher, "tools", "install", "rg"], env={**env, "TMPDIR": str(tmpdir)}, capture_output=True,
                   check=True)

    assert tmpdir.is_dir()


def replace_with_link(product: Path) -> None:
    moved = product.with_name("moved")
    product.rename(moved)
    product.symlink_to(moved)


@pytest.mark.parametrize("tamper", [
    replace_with_link,
    lambda product: product.chmod(0o600),
    lambda product: product.chmod(0o720),
    lambda product: product.write_bytes(product.read_bytes().replace(b"printf", b"PRINTF")),
    lambda product: product.parent.chmod(0o770),
], ids=["symlink", "not-executable", "group-writable", "changed-bytes", "writable-cache"])
def test_launcher_refuses_a_tampered_runtime_cache(tmp_path: Path, tamper: Callable[[Path], object]) -> None:
    launcher, product, env = seeded_launcher(tmp_path)
    tamper(product)

    ran = subprocess.run(["sh", str(launcher), "tools", "cached", "rg"], env=env, capture_output=True, text=True,
                         check=False)

    assert ran.returncode != 0
    assert ran.stdout == ""


@needs_xsh
@pytest.mark.parametrize("command", ["cache-key", "cached", "install"])
def test_narrow_entry_answers_as_install_xsh_does(tmp_path: Path, command: str) -> None:
    lock = tmp_path / "tools.lock.json"
    asset = {"name": f"rg-{TRIPLE}.tar.xz", "size": 1, "sha256": "1" * 64}
    lock.write_text(json.dumps({"schema": 1, "tools": {"rg": {
        "repository": "laputa-systems/rg", "product": "rg", "tag": "release", "version": "", "assets": {TRIPLE: asset}}}}))
    env = {"PATH": "/usr/bin:/bin", "HOME": str(tmp_path), "XSH_MODULE_PATH": str(MODULES),
           "XDG_CACHE_HOME": str(tmp_path / "cache")}
    here = ["--lock", str(lock), "--target", TRIPLE]
    cases = [
        [], ["-h"], ["--help"], ["--bogus"], ["--lock"], ["rg", "--lock", str(tmp_path / "missing")],
        ["--", "rg", *here], ["nope", *here], ["rg", "--lock", str(lock), "--target", "bogus"],
    ]
    if command == "cache-key":
        cases.append(["rg", *here])
    if command == "cached":
        cases.append(["rg", *here, "--cache", str(tmp_path / "empty")])

    for case in cases:
        arguments = ["tools", command, *case]
        answers = [subprocess.run([str(XSH), str(MODULES / entry), *separators, *arguments], env=env, cwd=tmp_path,
                                  capture_output=True, text=True, check=False)
                   for entry, separators in (("install.xsh", ["--"]),
                                             (f"tools_{command.replace('-', '_')}.xsh", ["--", "--"]))]
        expected, actual = ((answer.returncode, answer.stdout, answer.stderr) for answer in answers)
        assert actual == expected, arguments

"""Differential fixtures for the XSH tools receipt command."""

import json
import os
import subprocess
from pathlib import Path

import pytest

from buildlib import locks, tools

XSH = os.environ.get("XSH_SELECTION")
ENTRY = Path(__file__).resolve().parents[1] / "src/buildlib/xsh/install.xsh"
TRIPLE = "x86_64-unknown-linux-musl"
pytestmark = pytest.mark.skipif(not XSH, reason="set XSH_SELECTION to a prepared XSH runtime")


@pytest.fixture
def fixture(tmp_path, monkeypatch):
    monkeypatch.chdir(tmp_path)
    entries = {}
    for index, name in enumerate(("rg", "cpython", "kache", "kache-engine")):
        spec = tools.spec_for(name)
        version = "3.15.1" if name == "cpython" else ""
        entries[name] = {"repository": spec.repository, "product": name, "tag": "rélease-😀\x7f" if name == "rg" else "release",
                         "version": version, "assets": {TRIPLE: {"name": spec.asset_name(version, TRIPLE),
                         "size": 1, "sha256": str(index + 1) * 64}}}
    lock = Path("tools.json")
    lock.write_text(json.dumps({"schema": 1, "tools": entries}))
    loaded = tools.load_lock(lock)
    cache = Path("cache é")
    dirs = {}
    for name in ("rg", "cpython", "kache"):
        spec = tools.spec_for(name)
        digest = tools.cache_key(loaded, [name], target=TRIPLE) if name == "kache" else loaded.entry(name).asset_for(TRIPLE).sha256
        directory = spec.program_dir(cache / name / digest)
        directory.mkdir(parents=True)
        for program in spec.programs:
            path = directory / program
            if name == "cpython":
                path.symlink_to("python3.15")
                path = path.with_name("python3.15")
            path.write_text("#!/bin/sh\nexit 0\n")
            path.chmod(0o755)
        dirs[name] = directory
    return lock, cache, dirs


def run_xsh(lock, cache, receipt, search, names):
    assert XSH is not None
    return subprocess.run([XSH, str(ENTRY), "--", "tools", "receipt", *names,
                           "--lock", str(lock), "--cache", str(cache), "--receipt", str(receipt), "--target", TRIPLE],
                          env={**os.environ, "PATH": search},
                          capture_output=True, text=True, check=False)


def compare(lock, cache, dirs, receipt, search, names, success=True):
    frozen = {str(p): (p.stat().st_mode, p.read_bytes()) for p in cache.rglob("*") if p.is_file()}
    oracle = receipt.with_name("python.json")
    if receipt.exists():
        oracle.write_bytes(receipt.read_bytes())
    elif oracle.exists():
        oracle.unlink()
    before = receipt.read_bytes() if receipt.exists() else None
    try:
        tools.record_selection(lock, names, cache, oracle, target=TRIPLE, search_path=search)
        python_ok = True
    except (tools.ToolError, locks.LockError, ValueError, OSError):
        python_ok = False
    result = run_xsh(lock, cache, receipt, search, names)
    assert frozen == {str(p): (p.stat().st_mode, p.read_bytes()) for p in cache.rglob("*") if p.is_file()}
    assert python_ok == success, "oracle outcome"
    assert (result.returncode == 0) == success, result.stderr
    if success:
        assert receipt.read_bytes() == oracle.read_bytes()
        selected = json.loads(oracle.read_bytes())["tools"]
        assert result.stdout == "".join(
            f"{tool} {program} {path}\n"
            for tool, record in sorted(selected.items())
            for program, path in sorted(record["programs"].items())
        )
    else:
        assert (receipt.read_bytes() if receipt.exists() else None) == before
        assert (oracle.read_bytes() if oracle.exists() else None) == before


def test_selection_and_retained_with_paired_kache(fixture):
    lock, cache, dirs = fixture
    receipt = Path("new/selected.json")
    search = os.pathsep.join(map(str, dirs.values()))
    compare(lock, cache, dirs, receipt, search, ["rg", "kache"])
    compare(lock, cache, dirs, receipt, search, ["cpython"])
    assert set(json.loads(receipt.read_text())["tools"]) == {"rg", "cpython", "kache"}
    assert json.loads(receipt.read_text())["tools"]["rg"]["programs"]["rg"] == str((dirs["rg"] / "rg").absolute())
    assert json.loads(receipt.read_text())["tools"]["cpython"]["programs"]["python3"] == str((dirs["cpython"] / "python3").absolute())


def test_first_executable_and_unchanged_failures(fixture):
    lock, cache, dirs = fixture
    receipt = Path("selected.json")
    shadow = Path("shadow")
    shadow.mkdir()
    (shadow / "decoy").write_text("decoy")
    (shadow / "rg").symlink_to("decoy")
    search = os.pathsep.join([str(shadow), str(dirs["rg"]), str(dirs["cpython"])])
    compare(lock, cache, dirs, receipt, search, ["rg"])
    (shadow / "decoy").chmod(0o755)
    compare(lock, cache, dirs, receipt, search, ["cpython"], success=False)
    receipt.unlink()
    compare(lock, cache, dirs, receipt, search, ["rg"], success=False)
    compare(lock, cache, dirs, receipt, str(dirs["cpython"]), ["rg"], success=False)
    (dirs["rg"] / "rg").unlink()
    compare(lock, cache, dirs, receipt, search, ["rg"], success=False)


@pytest.mark.parametrize("document", [
    '{"schema": 1.0, "tools": {}}', '{"schema": true, "tools": {}}',
    '{"schema": 1, "tools": {}, "extra": 1}',
    '{"schema": 1, "tools": {"rg": {"tag": "a", "version": "", "programs": {"rg": 1}}}}',
])
def test_bad_receipt_is_unchanged(fixture, document):
    lock, cache, dirs = fixture
    receipt = Path("selected.json")
    receipt.write_text(document)
    compare(lock, cache, dirs, receipt, str(dirs["rg"]), ["rg"], success=False)


def test_lexical_paths_and_retained_missing(fixture):
    lock, cache, dirs = fixture
    Path("alias").symlink_to(cache, target_is_directory=True)
    alias_dir = Path("alias") / dirs["rg"].relative_to(cache)
    receipt = Path("selected.json")
    compare(lock, Path("alias"), dirs, receipt, str(alias_dir), ["rg"])
    recorded = json.loads(receipt.read_text())["tools"]["rg"]["programs"]["rg"]
    assert recorded == str((alias_dir / "rg").absolute())
    compare(lock, Path("alias"), dirs, receipt, str(dirs["rg"]), ["rg"], success=False)
    compare(lock, cache, dirs, receipt, str(dirs["cpython"]), ["cpython"], success=False)


def test_unwritable_publication_leaves_existing_bytes(fixture):
    lock, cache, dirs = fixture
    directory = Path("locked")
    directory.mkdir()
    receipt = directory / "selected.json"
    compare(lock, cache, dirs, receipt, str(dirs["rg"]), ["rg"])
    before = receipt.read_bytes()
    directory.chmod(0o555)
    try:
        if os.access(directory, os.W_OK):
            pytest.skip("effective credentials can write the read-only directory")
        result = run_xsh(lock, cache, receipt, str(dirs["rg"]), ["rg"])
        assert result.returncode != 0
        assert receipt.read_bytes() == before
    finally:
        directory.chmod(0o755)


@pytest.mark.parametrize("name", [
    "gluon", "rg", "fd", "jaq", "ast-grep", "bun", "kache", "kache-engine", "git", "ssh", "oxish",
    "cmake", "node", "cpython", "llvm", "llvm-dev", "zig", "forge", "ffmpeg-runtime", "ffmpeg-tools",
    "ffmpeg-play-sdk", "ffmpeg-fixtures", "mold",
])
def test_program_table_matches_python(tmp_path, monkeypatch, name):
    monkeypatch.chdir(tmp_path)
    entries = {}
    for item in ([name, "kache-engine"] if name == "kache" else [name]):
        spec = tools.spec_for(item)
        version = "1.2.3" if spec.versioned else ""
        entries[item] = {"repository": spec.repository, "product": item, "tag": "release", "version": version,
                         "assets": {TRIPLE: {"name": spec.asset_name(version, TRIPLE), "size": 1,
                                              "sha256": ("b" if item == "kache-engine" else "a") * 64}}}
    lock = Path("tools.json")
    lock.write_text(json.dumps({"schema": 1, "tools": entries}))
    loaded = tools.load_lock(lock)
    spec = tools.spec_for(name)
    digest = tools.cache_key(loaded, [name], target=TRIPLE) if name == "kache" else loaded.entry(name).asset_for(TRIPLE).sha256
    directory = spec.program_dir(Path("cache") / name / digest)
    directory.mkdir(parents=True)
    for program in spec.programs:
        (directory / program).write_text("executable")
        (directory / program).chmod(0o755)
    compare(lock, Path("cache"), {}, Path("selected.json"), str(directory), [name])

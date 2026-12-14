"""Differential checks of the Python and XSH installers and Kache publication."""

import contextlib
import hashlib
import io
import json
import os
import shutil
import subprocess
import tarfile
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

import xsh_product
from local_transport import local_transport

from buildlib import targets, tools
from buildlib.__main__ import main as python_main


@dataclass(frozen=True)
class Member:
    name: str
    kind: Literal["file", "dir", "symlink", "hardlink"] = "file"
    data: bytes = b""
    mode: int = 0o644
    link: str = ""


@dataclass(frozen=True)
class Case:
    label: str
    tool: str
    version: str
    members: tuple[Member, ...]
    succeeds: bool = True
    damaged: bool = False


PROGRAM = b"#!/bin/sh\nexit 0\n"


def cases(triple: str) -> tuple[Case, ...]:
    def program(name: str) -> Member:
        return Member(name, data=PROGRAM, mode=0o755)

    backend = "dylib" if triple.endswith("-apple-darwin") else "so"
    static = "-static" if triple.endswith("-linux-musl") else ""
    shuck = f"shuck-{triple}{static}"

    return (
        Case("top-level bin", "bun", "1.2.3", (
            Member("bun-1.2.3", "dir", mode=0o755), Member("bun-1.2.3/bin", "dir", mode=0o755),
            program("bun-1.2.3/bin/bun"), Member("bun-1.2.3/bin/bunx", "symlink", link="bun"),
            Member("bun-1.2.3/share", "dir", mode=0o755), Member("bun-1.2.3/share/notice", data=b"notice\n"),
        )),
        Case("flat fallback", "git", "2.50.0", (program("git"), Member("git-shell", "hardlink", link="git"))),
        Case("flat bin", "git", "2.51.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"), Member("libexec", "dir", mode=0o755),
            Member("libexec/git-core", "dir", mode=0o755),
            Member("libexec/git-core/git-upload-pack", "symlink", link="../../bin/git"),
        )),
        Case("bare programs", "gluon", "", (program("gluon-build"), program("meson"), program("ninja"))),
        Case("bare rename", "rg", "", (program(f"rg-{triple}"),)),
        Case("bare gh", "gh", "", (program(f"gh-{triple}"),)),
        Case("bare shuck and its shellcheck link", "shuck", "", (program(shuck),)),
        Case("shuck archive already has shellcheck", "shuck", "", (program(shuck), program("shellcheck")),
             succeeds=False),
        Case("shuck archive without its program", "shuck", "", (program("other"),), succeeds=False),
        Case("mold top-level", "mold", "2.40.1", (
            Member("mold-2.40.1", "dir", mode=0o755), Member("mold-2.40.1/bin", "dir", mode=0o755),
            program("mold-2.40.1/bin/mold"), Member("mold-2.40.1/bin/ld.mold", "symlink", link="mold"),
        )),
        Case("top-level zig", "zig", "0.17.1", (
            Member("zig-0.17.1", "dir", mode=0o755), Member("zig-0.17.1/bin", "dir", mode=0o755),
            program("zig-0.17.1/bin/zig"), Member("zig-0.17.1/lib", "dir", mode=0o755),
        )),
        Case("top-level forge backend", "forge", "0.2.0.nightly20261109", (
            Member(f"forge-0.2.0.nightly20261109-{triple}", "dir", mode=0o755),
            Member(f"forge-0.2.0.nightly20261109-{triple}/bin", "dir", mode=0o755),
            program(f"forge-0.2.0.nightly20261109-{triple}/bin/forge"),
            Member(f"forge-0.2.0.nightly20261109-{triple}/lib", "dir", mode=0o755),
            Member(f"forge-0.2.0.nightly20261109-{triple}/lib/librustc_codegen_forge.{backend}", data=b"backend\n"),
            Member(f"forge-0.2.0.nightly20261109-{triple}/LICENSE-MIT", data=b"mit\n"),
        )),
        Case("symlinked program", "cpython", "3.15.1", (
            Member("cpython-3.15.1", "dir", mode=0o755), Member("cpython-3.15.1/bin", "dir", mode=0o755),
            program("cpython-3.15.1/bin/python3.15"), Member("cpython-3.15.1/bin/python3", "symlink", link="python3.15"),
        )),
        Case("damaged cache", "bun", "1.2.7", (
            Member("bun-1.2.7", "dir", mode=0o755), Member("bun-1.2.7/bin", "dir", mode=0o755),
            program("bun-1.2.7/bin/bun"),
        ), damaged=True),
        Case("escaping link", "bun", "1.2.4", (
            Member("bun-1.2.4", "dir", mode=0o755), Member("bun-1.2.4/bin", "dir", mode=0o755),
            program("bun-1.2.4/bin/bun"), Member("bun-1.2.4/bin/out", "symlink", link="../../../escape"),
        ), succeeds=False),
        Case("two top-level directories", "bun", "1.2.5", (
            Member("one", "dir", mode=0o755), Member("two", "dir", mode=0o755),
        ), succeeds=False),
        Case("missing bin", "bun", "1.2.6", (
            Member("bun-1.2.6", "dir", mode=0o755), program("bun-1.2.6/bun"),
        ), succeeds=False),
        Case("link escaping after unwrap", "bun", "1.2.8", (
            Member("bun-1.2.8", "dir", mode=0o755), Member("bun-1.2.8/bin", "dir", mode=0o755),
            program("bun-1.2.8/bin/bun"), Member("bun-1.2.8/bin/up", "symlink", link="../.."),
        ), succeeds=False),
        Case("link through the unwrapped name", "bun", "1.2.9", (
            Member("bun-1.2.9", "dir", mode=0o755), Member("bun-1.2.9/bin", "dir", mode=0o755),
            program("bun-1.2.9/bin/bun"), Member("bun-1.2.9/bin/self", "symlink", link="../../bun-1.2.9/bin/bun"),
        ), succeeds=False),
        Case("link chain leaving the payload", "git", "2.54.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"), Member("bin/root", "symlink", link=".."),
            Member("bin/out", "symlink", link="root/../outside"),
        ), succeeds=False),
        Case("contained link chain", "git", "2.55.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"), Member("libexec", "dir", mode=0o755),
            Member("bin/root", "symlink", link=".."), Member("bin/core", "symlink", link="root/libexec"),
        )),
        Case("duplicate member", "git", "2.52.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"),
            Member("bin/git", data=b"#!/bin/sh\nexit 1\n", mode=0o755),
        )),
        Case("hardlink alias", "git", "2.53.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"), Member("bin/git-alias", "hardlink", link="bin/git"),
        )),
        Case("member named like a copy", "git", "2.56.0", (
            Member("bin", "dir", mode=0o755), program("bin/git"), Member("bin/git-alias", "hardlink", link="bin/git"),
            Member("bin/git.separate", data=b"#!/bin/sh\nexit 2\n", mode=0o755),
            Member("bin/git-alias.separate", data=b"#!/bin/sh\nexit 3\n", mode=0o755),
        )),
    )


def build(path: Path, members: tuple[Member, ...]) -> None:
    mode = "w:gz" if path.name.endswith(".tar.gz") else "w:xz"
    with tarfile.open(path, mode) as bundle:
        for member in members:
            info = tarfile.TarInfo(member.name)
            info.mode = member.mode
            info.mtime = 0
            if member.kind == "dir":
                info.type = tarfile.DIRTYPE
                bundle.addfile(info)
            elif member.kind == "symlink":
                info.type = tarfile.SYMTYPE
                info.linkname = member.link
                bundle.addfile(info)
            elif member.kind == "hardlink":
                info.type = tarfile.LNKTYPE
                info.linkname = member.link
                bundle.addfile(info)
            elif member.kind == "file":
                info.size = len(member.data)
                bundle.addfile(info, io.BytesIO(member.data))


def snapshot(root: Path) -> dict[str, tuple[str, int, str]]:
    """Each cache entry's kind, mode and content, with regular files that share an inode named by their first path."""
    found: dict[str, tuple[str, int, str]] = {}
    inodes: dict[tuple[int, int], str] = {}
    for path in sorted(root.rglob("*")):
        entry = path.lstat()
        relative = str(path.relative_to(root))
        if path.is_symlink():
            found[relative] = ("symlink", 0, os.readlink(path))
        elif path.is_dir():
            found[relative] = ("dir", entry.st_mode & 0o777, "")
        elif path.is_file():
            first = inodes.setdefault((entry.st_dev, entry.st_ino), relative)
            digest = hashlib.sha256(path.read_bytes()).hexdigest()
            found[relative] = ("file", entry.st_mode & 0o777, digest if first == relative else f"{digest} linked to {first}")
        else:
            raise ValueError(f"unexpected special file in the tool cache: {path}")
    return found


def lane_root(directory: Path, label: str, lane: str) -> tuple[Path, Path]:
    root = directory / "layouts" / label.replace(" ", "-") / lane
    root.mkdir(parents=True)
    return root / "tools.lock.json", root / "cache"


def located(xsh: Path, lane: str, lock: Path, tool: str, cache: Path, triple: str) -> str | None:
    """The cached program directory each lane reports without installing, relative to the cache."""
    if lane == "python":
        try:
            return str(tools.cached(tools.load_lock(lock), tool, cache, target=triple).relative_to(cache))
        except tools.ToolError:
            return None
    result = subprocess.run(
        [str(xsh), str(xsh_product.ROOT / xsh_product.XSH / "install.xsh"), "--", "tools", "cached", tool, "--lock", str(lock),
         "--cache", str(cache), "--target", triple],
        env={**os.environ, "XSH_MODULE_PATH": str(xsh_product.ROOT / xsh_product.XSH)},
        capture_output=True, text=True, timeout=30, check=False,
    )
    return str(Path(result.stdout.strip()).relative_to(cache)) if result.returncode == 0 else None


def compare_layouts(xsh: Path, directory: Path) -> int:
    triple = targets.native_target().triple
    count = 0
    for case in cases(triple):
        spec = tools.spec_for(case.tool)
        name = spec.asset_name(case.version, triple)
        archive_path = directory / "layouts" / "archives" / case.label.replace(" ", "-") / name
        archive_path.parent.mkdir(parents=True)
        build(archive_path, case.members)
        data = archive_path.read_bytes()
        tag = "release-layout"
        entry = {"repository": spec.repository, "tag": tag, "product": case.tool, "version": case.version,
                 "assets": {triple: {"name": name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}}}
        url = f"https://github.com/{spec.repository}/releases/download/{tag}/{name}"
        outcomes: list[tuple[str | None, str | None, dict[str, tuple[str, int, str]]]] = []
        for lane in ("python", "xsh"):
            lock, cache = lane_root(directory, case.label, lane)
            lock.write_text(json.dumps({"schema": 1, "tools": {case.tool: entry}}))
            if case.damaged:
                stale = cache / case.tool / entry["assets"][triple]["sha256"]
                stale.mkdir(parents=True)
                (stale / "partial").write_bytes(b"interrupted\n")
            if lane == "python":
                try:
                    with local_transport({url: archive_path}):
                        selected: Path | None = tools.install(lock, case.tool, cache, target=triple)
                except tools.ToolError:
                    selected = None
            else:
                result = subprocess.run(
                    [str(xsh), str(xsh_product.ROOT / "benchmarks/xsh/local_install.xsh"), "--", url, str(archive_path),
                     "tools", "install", case.tool, "--lock", str(lock), "--cache", str(cache), "--target", triple],
                    env={**os.environ, "XSH_MODULE_PATH": str(xsh_product.ROOT / xsh_product.XSH)},
                    capture_output=True, text=True, timeout=30, check=False,
                )
                reported = result.stdout if result.returncode == 0 else result.stderr
                if result.returncode not in (0, 1) or not reported or (result.returncode == 1 and result.stdout):
                    raise ValueError(f"{case.label}: XSH installer exited {result.returncode}: {result.stderr}")
                selected = Path(result.stdout.strip()) if result.returncode == 0 else None
            relative = str(selected.relative_to(cache)) if selected is not None else None
            if case.damaged and any(path.endswith("/partial") for path in snapshot(cache)):
                raise ValueError(f"{case.label}: install left the damaged entry in place")
            outcomes.append((relative, located(xsh, lane, lock, case.tool, cache, triple), snapshot(cache)))
        if outcomes[0] != outcomes[1]:
            raise ValueError(f"{case.label}: Python and XSH installs differ: {outcomes[0]!r} != {outcomes[1]!r}")
        if (outcomes[0][0] is not None) != case.succeeds or outcomes[0][0] != outcomes[0][1]:
            raise ValueError(f"{case.label}: expected success={case.succeeds}, got {outcomes[0][0]!r}")
        if not case.succeeds and any(path.count("/") > 0 for path in outcomes[0][2]):
            raise ValueError(f"{case.label}: a refused install left entries: {outcomes[0][2]!r}")
        count += 1
    return count + compare_ordered_install(xsh, directory, triple)


def compare_ordered_install(xsh: Path, directory: Path, triple: str) -> int:
    root = directory / "ordered-install"
    root.mkdir()

    def asset_pin(archive: Path) -> dict[str, str | int]:
        data = archive.read_bytes()
        return {"name": archive.name, "size": len(data), "sha256": hashlib.sha256(data).hexdigest()}

    entries = {}
    fixtures = {}
    urls = {}
    for name in ("rg", "kache", "kache-engine", "fd"):
        spec = tools.spec_for(name)
        archive = root / spec.asset_name("", triple)
        build(archive, (Member(archive.name.removesuffix(".tar.xz"), data=PROGRAM + f"# {name}\n".encode()),
                        Member("notice", data=b"fixture\n")))
        urls[name] = f"https://github.com/{spec.repository}/releases/download/release-fixture/{archive.name}"
        fixtures[urls[name]] = archive
        entries[name] = {"repository": spec.repository, "product": name, "version": "", "tag": "release-fixture",
                         "assets": {triple: asset_pin(archive)}}
    lock = root / "tools.lock.json"
    lock.write_text(json.dumps({"schema": 1, "tools": entries}))
    key = tools.cache_key(lock, ["kache"], triple)
    programs = ["rg", "kache", "fd", "rg", "kache-engine", "kache"]
    module = xsh_product.ROOT / xsh_product.XSH
    adapter = xsh_product.ROOT / "benchmarks/xsh/local_install.xsh"
    env = {**os.environ, "XSH_MODULE_PATH": str(module)}
    env.pop("BUILDLIB_TEST_ENGINE_GATE", None)

    def arguments(cache: Path, names: list[str], lock_path: Path = lock) -> list[str]:
        return ["tools", "install", *names, "--lock", str(lock_path), "--cache", str(cache), "--target", triple]

    def run(cache: Path, names: list[str], responses: dict[str, Path], *, gate: Path | None = None,
            lock_path: Path = lock) -> subprocess.CompletedProcess[str]:
        transport = [item for url, archive in responses.items() for item in (url, str(archive))]
        execution_env = env if gate is None else {**env, "BUILDLIB_TEST_ENGINE_GATE": str(gate)}
        return subprocess.run([str(xsh), str(adapter), "--", *transport, *arguments(cache, names, lock_path)],
                              env=execution_env, capture_output=True, text=True, timeout=30, check=False)

    def relative_output(stdout: str, cache: Path) -> list[Path]:
        return [Path(line).relative_to(cache) for line in stdout.splitlines()]

    python_cache = root / "python"
    stdout = io.StringIO()
    requests: list[str] = []
    with local_transport(fixtures, requests), contextlib.redirect_stdout(stdout):
        if python_main(arguments(python_cache, programs)) != 0:
            raise ValueError("Python failed to install the ordered fixture")
    expected = relative_output(stdout.getvalue(), python_cache)
    if requests != [urls[name] for name in ("rg", "kache", "kache-engine", "fd", "kache-engine")]:
        raise ValueError(f"Python fetched the ordered assets unexpectedly: {requests}")
    cache = root / "cold"
    cold = run(cache, programs, fixtures)
    pair = cache / "kache" / key
    names = ["kache", "kache-engine"]
    if (cold.returncode != 0 or relative_output(cold.stdout, cache) != expected or
            snapshot(cache) != snapshot(python_cache) or sorted(p.name for p in pair.iterdir()) != [tools.MANIFEST_NAME, *names] or
            located(xsh, "xsh", lock, "kache", cache, triple) != str(expected[1])):
        raise ValueError(f"ordered install differs from Python: {cold!r}")
    for name in names:
        program = pair / name
        if program.is_symlink() or not program.is_file() or not os.access(program, os.X_OK):
            raise ValueError(f"cold Kache publication contains an invalid executable: {program}")

    restored = root / "restored"
    shutil.copytree(python_cache, restored, symlinks=True)
    before = snapshot(restored)
    identity = (restored / "kache" / key).stat().st_ino
    warm = run(restored, programs, {})
    if (warm.returncode != 0 or relative_output(warm.stdout, restored) != expected or snapshot(restored) != before or
            (restored / "kache" / key).stat().st_ino != identity or
            located(xsh, "xsh", lock, "kache", restored, triple) != str(expected[1])):
        raise ValueError(f"restored Python cache failed the offline XSH install: {warm!r}")

    engine_asset = fixtures[urls["kache-engine"]]
    engine_bytes = engine_asset.read_bytes()
    for kind, data, message in (("size", engine_bytes[:-1], "bytes, pinned"),
                                ("digest", bytes([engine_bytes[0] ^ 1]) + engine_bytes[1:], "served sha256")):
        invalid = root / f"wrong-{kind}.tar.xz"
        invalid.write_bytes(data)
        cache = root / f"failed-{kind}"
        failed = run(cache, ["rg", "kache", "fd"], {**fixtures, urls["kache-engine"]: invalid})
        if (failed.returncode != 1 or message not in failed.stderr or engine_asset.name not in failed.stderr or
                relative_output(failed.stdout, cache) != expected[:1] or list((cache / "kache").iterdir()) or
                (cache / "fd").exists()):
            raise ValueError(f"second asset {kind} failure left unexpected output or cache entries: {failed!r}")

    engine_stem = engine_asset.name.removesuffix(".tar.xz")
    for defect, members in (
        ("missing", (Member("notice", data=b"no engine\n"),)),
        ("linked", (Member(engine_stem, "symlink", link="real-engine"), Member("real-engine", data=PROGRAM, mode=0o755))),
    ):
        invalid = root / f"{defect}-program" / engine_asset.name
        invalid.parent.mkdir()
        build(invalid, members)
        invalid_lock = root / f"{defect}-program.json"
        invalid_lock.write_text(json.dumps({"schema": 1, "tools": {
            **entries, "kache-engine": {**entries["kache-engine"], "assets": {triple: asset_pin(invalid)}},
        }}))
        cache = root / f"failed-{defect}-executable"
        failed = run(cache, ["kache"], {**fixtures, urls["kache-engine"]: invalid}, lock_path=invalid_lock)
        if (failed.returncode != 1 or failed.stdout or f"missing executable {engine_stem}" not in failed.stderr or
                list((cache / "kache").iterdir())):
            raise ValueError(f"verified engine archive with a {defect} program was published: {failed!r}")

    different_release = root / "different-release.json"
    different_release.write_text(json.dumps({"schema": 1, "tools": {
        **entries, "kache-engine": {**entries["kache-engine"], "tag": "release-different"},
    }}))
    cache = root / "mismatched"
    failed = run(cache, ["kache"], {}, lock_path=different_release)
    if (failed.returncode != 1 or failed.stdout or "same release tag" not in failed.stderr or cache.exists()):
        raise ValueError(f"inconsistent Kache lock reached the installer: {failed!r}")

    outside = root / "external"
    outside.write_bytes(PROGRAM)
    outside.chmod(0o755)
    for damage in ("missing", "not-executable", "escaping"):
        cache = root / damage
        shutil.copytree(python_cache, cache, symlinks=True)
        executable = cache / "kache" / key / "kache-engine"
        if damage == "not-executable":
            executable.chmod(0o644)
        else:
            executable.unlink()
            if damage == "escaping":
                executable.symlink_to(outside)
        if (located(xsh, "python", lock, "kache", cache, triple) is not None or
                located(xsh, "xsh", lock, "kache", cache, triple) is not None):
            raise ValueError(f"cached lookup accepted a corrupt restored Kache cache: {damage}")
        repaired = run(cache, ["kache"], fixtures)
        if repaired.returncode != 0 or snapshot(cache) != snapshot(python_cache) or outside.read_bytes() != PROGRAM:
            raise ValueError(f"install did not repair a corrupt restored Kache cache: {repaired!r}")

    cache = root / "concurrent"
    gate = root / "gate"
    gate.mkdir()
    pair = cache / "kache" / key
    with ThreadPoolExecutor(max_workers=2) as pool:
        installs = [pool.submit(run, cache, ["kache"], fixtures, gate=gate) for _ in range(2)]
        try:
            deadline = time.monotonic() + 5
            while not list(gate.iterdir()) and time.monotonic() < deadline:
                time.sleep(0.01)
            if len(list(gate.iterdir())) != 1 or pair.exists():
                raise ValueError("Kache installation was published before the fetch gate opened")
        finally:
            (gate / "release").touch()
        for install in installs:
            result = install.result()
            if result.returncode != 0 or result.stdout.splitlines() != [str(pair)]:
                raise ValueError(f"concurrent Kache writer failed: {result!r}")
    if list((cache / "kache").iterdir()) != [pair] or snapshot(pair) != snapshot(python_cache / "kache" / key):
        raise ValueError("concurrent Kache publication left unexpected entries")
    if len(list(gate.iterdir())) != 2:
        raise ValueError("concurrent Kache installation fetched the engine twice")
    return 11

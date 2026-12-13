"""Reuse preparation assets to verify tool layout and cache publication semantics."""

import hashlib
import json
import os
import shutil
import stat
import sys
import tarfile
from dataclasses import asdict, dataclass, replace
from pathlib import Path

from input_fixtures import Identity, publication, rejection
from prepare_contract import TOOL_NAMES, write_json
from prepare_fixtures import Asset, File, create_tool_asset, expected_manifest
from workloads import HERE, Graph, Project, readiness_report, sha256

from buildlib import targets, tools

STATES = ("cold", "warm", "partial", "changed", "readiness", "kache")
INSTALL_ROWS = {f"install-layouts-{state}": state for state in STATES}
PAIR = ("kache", "kache-engine")
CACHE_FAILURES = frozenset({"missing-program", "removed-mode", "external-program"})
FAILURES = {
    "missing-program": ("ToolError", "missing or not executable"),
    "removed-mode": ("ToolError", "missing or not executable"),
    "external-program": ("ToolError", "missing or not executable"),
    "traversal": ("ToolError", "unsafe archive member path"),
    "second-asset": ("FetchError", "no URL served the pinned bytes"),
}


@dataclass(frozen=True)
class Installation:
    name: str
    digest: str
    bin_dir: str
    files: dict[str, File]
    links: dict[str, str]

    @property
    def relative(self) -> Path:
        return Path(self.name) / self.digest


@dataclass(frozen=True)
class Layouts:
    target: str
    original: tuple[Asset, ...]
    alternate: Asset
    pair: tuple[Asset, Asset]
    unsafe: Asset

    def assets(self, state: str) -> tuple[Asset, ...]:
        if state in {"kache", "second-asset"}:
            return self.pair
        if state == "changed":
            return (self.alternate, *self.original[1:])
        if state == "traversal":
            return (self.unsafe,)
        return self.original


def create_layouts(root: Path, probe: Path, *, reduced: bool) -> Layouts:
    root.mkdir()
    target = targets.native_target().triple
    data = probe.read_bytes()
    scale = {"count": 12, "size": 192 * 1024, "link_count": 4} if reduced else {}
    original = tuple(create_tool_asset(root, data, name, target, **scale) for name in TOOL_NAMES)
    alternate = create_tool_asset(root, data, TOOL_NAMES[0], target, 2, **scale)
    pair = tuple(create_tool_asset(root, data, name, target, **scale) for name in PAIR)
    first = original[0]
    invalid = root / "unsafe.tar.xz"
    with tarfile.open(invalid, "w:xz", preset=0) as archive:
        archive.addfile(tarfile.TarInfo("../outside"))
    unsafe = replace(first, archive=invalid, pin=replace(first.pin, size=invalid.stat().st_size, sha256=sha256(invalid)))
    return Layouts(target, original, alternate, (pair[0], pair[1]), unsafe)


def installations(assets: tuple[Asset, ...]) -> tuple[Installation, ...]:
    if tuple(asset.name for asset in assets) == PAIR:
        pins = [{"tool": asset.name, **asdict(asset.pin)} for asset in assets]
        digest = hashlib.sha256(json.dumps(pins, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        return (Installation(PAIR[0], digest, ".", {asset.name: asset.files[asset.name] for asset in assets}, {}),)
    return tuple(Installation(asset.name, asset.pin.sha256, asset.bin_dir, asset.files, asset.links) for asset in assets)


def inventory(root: Path) -> dict[str, File | str | None]:
    result: dict[str, File | str | None] = {}
    for path in root.rglob("*"):
        info = path.lstat()
        if stat.S_ISLNK(info.st_mode):
            value = os.readlink(path)
        elif stat.S_ISDIR(info.st_mode):
            value = None
        elif stat.S_ISREG(info.st_mode):
            value = File(sha256(path), info.st_size, stat.S_IMODE(info.st_mode))
        else:
            raise ValueError(f"unexpected entry type: {path}")
        result[path.relative_to(root).as_posix()] = value
    return result


def expected_inventory(items: tuple[Installation, ...]) -> dict[str, File | str | None]:
    expected: dict[str, File | str | None] = {}
    for item in items:
        manifest = {tools.MANIFEST_NAME: expected_manifest(item.files, item.links)}
        for relative, value in (item.files | item.links | manifest).items():
            path = item.relative / relative
            expected[path.as_posix()] = value
            expected.update(dict.fromkeys(parent.as_posix() for parent in path.parents if parent != Path(".")))
    return expected


class InstallState:
    def __init__(self, project: Project, fixtures: Layouts, state: str):
        self.project = project
        self.fixtures = fixtures
        self.state = state
        self.cache = Path(project.env["XDG_CACHE_HOME"]) / "laputa-tools"
        self.template = project.state / "install-template"
        self.assets = fixtures.assets(state)
        self.selected = installations(self.assets)
        self.initial = installations(fixtures.original[:self.initial_count])
        self.untouched: dict[Path, Identity] = {}
        self.graph = Graph({asset.name: () for asset in self.assets}, jobs=4)
        if state == "readiness":
            config = f'[project]\njobs = 4\ntools = {json.dumps([asset.name for asset in self.assets])}\n'
            config += '[project.env]\nSHOOTOUT_MARK = "project"\n[profiles.dev]\n'
            config += f'checks = {json.dumps(list(self.graph.nodes))}\n'
            for asset, item in zip(self.assets, self.selected, strict=True):
                program = tools.spec_for(asset.name).programs[0]
                wanted = self.cache / item.relative / item.bin_dir / program
                check = 'test "$(command -v "$1")" = "$2" && exec "$1" "$3" "$4" "$5"'
                argv = ["/bin/sh", "-c", check, "probe", program, str(wanted), f"mark-{asset.name}", str(project.root), "ok"]
                config += f'[checks.{asset.name}]\ncommand = {json.dumps(argv)}\ntimeout = 10\n'
            project.config.write_text(config)
        self.configure()

    @property
    def initial_count(self) -> int:
        if self.state in {"warm", "changed", "readiness"}:
            return len(TOOL_NAMES)
        return 3 if self.state == "partial" else 1 if self.state in CACHE_FAILURES else 0

    def configure(self, *, setup: bool = False) -> None:
        assets = self.fixtures.original[:self.initial_count] if setup else self.assets
        entries = {}
        for asset in assets:
            spec = tools.spec_for(asset.name)
            entries[asset.name] = {"product": spec.product, "repository": spec.repository,
                                   "tag": asset.url.split("/")[-2], "version": "1.2.3" if spec.versioned else "",
                                   "assets": {self.fixtures.target: asdict(asset.pin)}}
        write_json(self.project.lock, {"schema": 1, "tools": entries})
        write_json(self.project.root / "transport.json", {
            asset.url: None if self.state == "second-asset" and asset.name == PAIR[1] else str(asset.archive)
            for asset in assets
        })

    def command(self, *, setup: bool = False, cached: bool = False) -> tuple[str, ...]:
        if self.state == "readiness" and not setup:
            return sys.executable, "-m", "buildlib", "check", "dev", "--json"
        names = (item.name for item in (self.initial if setup else self.selected))
        return (sys.executable, str(HERE / "install_driver.py"), str(self.template if setup else self.cache),
                self.fixtures.target, *(("--cached",) if cached else ()), *names)

    def validate_setup(self, stdout: str, status: int) -> dict[str, object]:
        requests = [asset.url for asset in self.fixtures.original[:self.initial_count]]
        return self.validate_install(self.template, self.initial, requests, stdout, status)

    def reset(self) -> None:
        if self.cache.exists():
            shutil.rmtree(self.cache)
        if self.initial:
            shutil.copytree(self.template, self.cache, symlinks=True)
        else:
            self.cache.mkdir()
        for marker in self.project.root.glob("mark-*"):
            marker.unlink()
        self.untouched = {path: publication(path) for item in self.initial
                          for path in ((self.cache / item.relative), *(self.cache / item.relative).rglob("*"))}

    def validate_install(self, root: Path, items: tuple[Installation, ...], requests: list[str],
                         stdout: str, status: int) -> dict[str, object]:
        expected = {"tools": {item.name: (item.relative / item.bin_dir).as_posix() for item in items},
                    "requests": requests}
        if status or json.loads(stdout) != expected:
            raise ValueError("wrong installed paths or tool request order")
        if root == self.template and inventory(root) != expected_inventory(items):
            raise ValueError("wrong initial installation payload")
        return expected

    def validate(self, stdout: str, status: int) -> dict[str, object]:
        combined = {item.relative: item for item in (*self.initial, *self.selected)}
        if inventory(self.cache) != expected_inventory(tuple(combined.values())):
            raise ValueError("wrong installed entries, modes, links or bytes")
        if any(publication(path) != expected for path, expected in self.untouched.items()):
            raise ValueError("existing installation was republished")
        self.project.check_leftovers()
        if self.state == "readiness":
            ready = readiness_report(self.project, self.graph, stdout, status)
            if {path.name for path in self.project.root.glob("mark-*")} != {f"mark-{name}" for name in ready}:
                raise ValueError("readiness did not execute each selected tool")
            return {"checks": ready}
        preinstalled = {item.relative for item in self.initial}
        if self.state == "kache":
            requests = [asset.url for asset in self.assets]
        else:
            requests = [asset.url for asset, item in zip(self.assets, self.selected, strict=True)
                        if item.relative not in preinstalled]
        return self.validate_install(self.cache, self.selected, requests, stdout, status)

    def poison_cache(self) -> dict[str, File | str | None]:
        item = self.initial[0]
        program = self.cache / item.relative / item.bin_dir / tools.spec_for(item.name).programs[0]
        if self.state == "removed-mode":
            program.chmod(0o644)
        else:
            program.unlink()
            if self.state == "external-program":
                program.symlink_to(self.project.probe)
        return inventory(self.cache)

    def rejected(self, before: dict[str, File | str | None], stderr: str, status: int) -> str:
        kind = rejection(*FAILURES[self.state], stderr, status)
        expected = before if self.state in CACHE_FAILURES else {self.selected[0].name: None}
        if inventory(self.cache) != expected or (self.project.root / "outside").exists():
            raise ValueError("failure published or altered an installation")
        self.project.check_leftovers()
        return kind

"""State setup and independent output oracle for repeated preparation."""

import json
import os
import shlex
import shutil
import stat
import sys
from dataclasses import dataclass, field
from pathlib import Path

from prepare_contract import INPUT_COUNT, PASS_COUNT, TOOL_NAMES
from prepare_fixtures import STATES, Asset, Fixtures, Source, expected_manifest
from workloads import HERE, Project, sha256

from buildlib import targets, tools

ROWS = {f"prepare-repeat-{shape}-{state}": (shape, state)
        for shape in ("loop", "session") for state in STATES}
SWITCH = "target-switch"


def snapshot(root: Path) -> dict[Path, tuple[int, int, int]]:
    result = {}
    for directory in ("sources", "tools"):
        for path in (root / directory).rglob("*"):
            info = path.lstat()
            result[path] = (info.st_dev, info.st_ino, 0 if stat.S_ISDIR(info.st_mode) else info.st_mtime_ns)
    return result


def source_path(item: Source) -> Path:
    return Path("sources") / item.digest / item.url.rsplit("/", 1)[1]


def asset_root(item: Asset) -> Path:
    return Path("tools") / item.name / item.pin.sha256


def expect_file(path: Path, digest: str, size: int, mode: int) -> None:
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or (info.st_size, stat.S_IMODE(info.st_mode)) != (size, mode) or sha256(path) != digest:
        raise ValueError(f"wrong payload or mode: {path}")


def inventory(root: Path) -> set[Path]:
    return {path.relative_to(root) for folder in ("sources", "tools") for path in (root / folder).rglob("*")}


@dataclass
class Preparation:
    project: Project
    fixtures: Fixtures
    state: str
    shape: str
    target: str = field(default_factory=lambda: targets.native_target().triple)
    identities: dict[Path, tuple[int, int, int]] = field(default_factory=dict, init=False)

    @property
    def initial_target(self) -> str:
        return next(t for t in sorted(targets.TARGETS) if t != self.target) if self.state == SWITCH else self.target

    @property
    def root(self) -> Path:
        return self.project.root / "prepare"

    @property
    def template(self) -> Path:
        return self.project.state / "prepared-template"

    def initial_counts(self) -> tuple[int, int]:
        if self.state == "cold":
            return 0, 0
        if self.state == "sources-only":
            return INPUT_COUNT, 0
        if self.state == "partial":
            return INPUT_COUNT - 6, len(TOOL_NAMES) - 2
        return INPUT_COUNT, len(TOOL_NAMES)

    def command(self, *, setup: bool = False, audit: bool = False) -> tuple[str, ...]:
        root = self.template if setup else self.root
        target = self.initial_target if setup else self.target
        argv = (sys.executable, str(HERE / "prepare_driver.py"), str(root), target, str(self.fixtures.transport))
        if audit:
            argv = (*argv, "--audit")
        if setup:
            sources, tools = self.initial_counts()
            return (*argv, "--pass-number", "1", "--source-limit", str(sources), "--tool-limit", str(tools))
        if self.shape == "loop":
            return argv
        commands = [shlex.join((*argv, "--pass-number", str(number))) for number in range(1, PASS_COUNT + 1)]
        return ("/bin/sh", "-c", " && ".join([*commands[:-1], f"exec {commands[-1]}"]))

    def setup_template(self) -> None:
        (self.template / "receipts").mkdir(parents=True)
        self.fixtures.locks(self.template, "cold")

    def reset(self) -> None:
        if self.root.exists():
            shutil.rmtree(self.root)
        shutil.copytree(self.template, self.root, symlinks=True, ignore=shutil.ignore_patterns("receipts"))
        self.fixtures.locks(self.root, self.state)
        (self.root / "receipts").mkdir()
        self.identities = snapshot(self.root)

    def expectations(self) -> tuple[tuple[Source, ...], tuple[Asset, ...], tuple[Source, ...], tuple[Asset, ...]]:
        input_count, tool_count = self.initial_counts()
        return (self.fixtures.selected(self.target, changed=self.state == "changed-source"),
                self.fixtures.selected_tools(self.target, changed=self.state == "changed-tool"),
                self.fixtures.selected(self.initial_target)[:input_count],
                self.fixtures.selected_tools(self.initial_target)[:tool_count])

    def receipt(self) -> dict[str, object]:
        selected, installed, _, _ = self.expectations()
        return {"target": self.target,
                "inputs": [{"name": item.name, "path": source_path(item).as_posix(), "sha256": item.digest}
                           for item in selected],
                "tools": [{"name": item.name, "path": (asset_root(item) / item.bin_dir).as_posix(),
                           "sha256": item.pin.sha256} for item in installed]}

    def validate(self, stdout: str, status: int, *, audit: bool = False) -> dict[str, object]:
        if status or stdout:
            raise ValueError(f"prepare did not exit silently: {status}, {stdout!r}")
        self.project.check_leftovers()
        receipts = self.root / "receipts"
        numbers = range(1, PASS_COUNT + 1)
        expected_names = {f"{number}.json" for number in numbers}
        if audit:
            expected_names.update(f"audit-{number}.json" for number in numbers)
        if {p.name for p in receipts.iterdir()} != expected_names:
            raise ValueError("wrong preparation receipt inventory")
        want = self.receipt()
        for number in numbers:
            if json.loads((receipts / f"{number}.json").read_bytes()) != want:
                raise ValueError(f"wrong preparation receipt {number}")
        chosen_inputs, chosen_tools, initial_inputs, initial_tools = self.expectations()
        expected_paths = set()
        for item in (*chosen_inputs, *initial_inputs):
            path = source_path(item)
            expect_file(self.root / path, item.digest, item.size, 0o644)
            expected_paths.add(path)
        for item in (*chosen_tools, *initial_tools):
            asset = asset_root(item)
            manifest = {tools.MANIFEST_NAME: expected_manifest(item.files, item.links)}
            for relative, pin in (item.files | manifest).items():
                path = asset / relative
                expect_file(self.root / path, pin.digest, pin.size, pin.mode)
                expected_paths.add(path)
            for relative, target in item.links.items():
                path = asset / relative
                if os.readlink(self.root / path) != target or not (self.root / path).resolve(strict=True).is_relative_to(self.root / asset):
                    raise ValueError(f"wrong installed link: {path}")
                expected_paths.add(path)
        expected_paths.update(parent for path in tuple(expected_paths) for parent in path.parents if len(parent.parts) > 1)
        actual = inventory(self.root)
        if actual != expected_paths:
            raise ValueError(f"wrong cache inventory: extra={sorted(actual - expected_paths)}, missing={sorted(expected_paths - actual)}")
        after = snapshot(self.root)
        if any(after.get(path) != identity for path, identity in self.identities.items()):
            raise ValueError("preparation changed an untouched cache object")
        result: dict[str, object] = {"passes": PASS_COUNT, "receipt": want}
        if audit:
            result["audit"] = self.validate_audit(chosen_inputs, chosen_tools, initial_inputs, initial_tools)
        return result

    def validate_audit(
        self, chosen_inputs: tuple[Source, ...], chosen_tools: tuple[Asset, ...],
        initial_inputs: tuple[Source, ...], initial_tools: tuple[Asset, ...],
    ) -> list[object]:
        source_requests = [item.url for item in chosen_inputs if item not in initial_inputs]
        tool_requests = [item.url for item in chosen_tools if item not in initial_tools]
        evidence = []
        for number in range(1, PASS_COUNT + 1):
            row = json.loads((self.root / "receipts" / f"audit-{number}.json").read_bytes())
            cold = number == 1
            expected = {"load_sources": 1, "load_lock": 1, "receipt": 1,
                        "verify_file": len(chosen_inputs), "fetch_staged_input": len(tool_requests) if cold else 0,
                        "_extract": len(tool_requests) if cold else 0, "cached": len(chosen_tools)}
            if (row["requests"] != (source_requests + tool_requests if cold else [])
                    or {name: len(times) for name, times in row["operations_ns"].items()} != expected):
                raise ValueError(f"wrong transport/operation evidence in pass {number}: {row}")
            evidence.append(row)
        return evidence

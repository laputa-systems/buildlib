"""Concrete projects, fixtures, and controls for the pinned shootout."""

import hashlib
import io
import json
import os
import random
import shlex
import shutil
import stat
import sys
import tarfile
from dataclasses import dataclass
from pathlib import Path

from buildlib import targets

HERE = Path(__file__).resolve().parent
PYTHON = (sys.executable, "-m", "buildlib")
VERSION = "1.0.0"
TOOL = "rg"
MATRIX_SEED = 3728198


def sha256(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


@dataclass(frozen=True)
class Fixture:
    path: Path
    digest: str
    size: int
    files: dict[str, tuple[bytes, int]]


def archive(path: Path, probe: Path, *, large: bool = False, invalid: bool = False) -> Fixture:
    asset_program = f"{TOOL}-{targets.native_target().triple}"
    files = {TOOL: (probe.read_bytes(), 0o755)}
    if large:
        rng = random.Random(MATRIX_SEED)
        files.update({f"share/item-{index}": (rng.randbytes(256 * 1024), 0o644) for index in range(4)})
    members = {asset_program if name == TOOL else name: data for name, data in files.items()}
    if invalid:
        members["../archive-escape"] = (b"must not escape", 0o644)
    with tarfile.open(path, "w:xz", format=tarfile.USTAR_FORMAT) as output:
        for name, (data, mode) in sorted(members.items()):
            member = tarfile.TarInfo(name)
            member.size = len(data)
            member.mode = mode
            output.addfile(member, io.BytesIO(data))
    return Fixture(path, sha256(path), path.stat().st_size, files)


@dataclass(frozen=True)
class Graph:
    nodes: dict[str, tuple[str, ...]]
    jobs: int = 4
    failed: str = ""
    invalid: bool = False
    resource: bool = False

    def expected(self) -> dict[str, str]:
        if self.invalid:
            return {}
        result: dict[str, str] = {}
        for name, needs in self.nodes.items():
            if name == self.failed:
                result[name] = "failed"
            elif any(result[parent] != "passed" for parent in needs):
                result[name] = "blocked"
            else:
                result[name] = "passed"
        return result


SINGLE = Graph({"one": ()})
CHAIN = Graph({f"n{i:02}": (f"n{i - 1:02}",) if i else () for i in range(16)})
INDEPENDENT: dict[str, tuple[str, ...]] = {f"n{i:02}": () for i in range(16)}
DIAMOND = Graph({"root": (), "left": ("root",), "right": ("root",), "join": ("left", "right")})
READINESS = {
    "ready-one": SINGLE,
    "ready-chain-16": CHAIN,
    "ready-independent-16-j1": Graph(INDEPENDENT, jobs=1),
    "ready-independent-16-j4": Graph(INDEPENDENT),
    "ready-diamond": DIAMOND,
    "ready-installed": SINGLE,
}
GRAPH_CONTROLS = {
    "failed-root": Graph({**DIAMOND.nodes, "independent": ()}, failed="root"),
    "unknown-dependency": Graph({"good": (), "bad": ("missing",)}, invalid=True),
    "dependency-cycle": Graph({"good": (), "a": ("b",), "b": ("a",)}, invalid=True),
    "resource-exclusion": Graph({f"n{i}": () for i in range(4)}, resource=True),
}


class Project:
    def __init__(self, root: Path, lane: str, mise: Path, source: Path, probe: Path):
        self.root = root
        self.lane = lane
        self.mise = mise
        self.probe = probe
        self.is_mise = lane == "mise"
        self.config = root / ("mise.toml" if self.is_mise else "buildlib.toml")
        self.lock = root / "tools.lock.json"
        self.env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        if not self.is_mise:
            self.env["PYTHONPATH"] = str(source / "src")
        self.state = root.parent / f"{root.name}-state"
        for key in ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME", "TMPDIR"):
            path = self.state / key.lower()
            path.mkdir(parents=True)
            self.env[key] = str(path)
        root.mkdir()
        self.global_config = self.state / "global.toml"
        self.system_config = self.state / "system.toml"
        self.downloads = self.state / "downloads"
        if self.is_mise:
            for suffix in ("CONFIG", "DATA", "CACHE", "STATE"):
                path = self.state / f"mise-{suffix.lower()}"
                path.mkdir()
                self.env[f"MISE_{suffix}_DIR"] = str(path)
            self.global_config.touch()
            self.system_config.touch()
            self.env.update(
                MISE_AUTO_INSTALL="0",
                MISE_EXEC_AUTO_INSTALL="0",
                MISE_NOT_FOUND_AUTO_INSTALL="0",
                MISE_TASK_RUN_AUTO_INSTALL="0",
                MISE_CEILING_PATHS=str(root.parent),
                MISE_GLOBAL_CONFIG_FILE=str(self.global_config),
                MISE_SYSTEM_CONFIG_FILE=str(self.system_config),
                MISE_OFFLINE="1",
                MISE_SELF_UPDATE_AUTO="0",
                MISE_TRUSTED_CONFIG_PATHS=os.pathsep.join(map(str, (root, self.global_config, self.system_config))),
                MISE_DOWNLOADS_DIR=str(self.downloads),
                MISE_YES="0",
            )

    def tool_config(self, fixture: Fixture, incoming: Path) -> str:
        triple = targets.native_target().triple
        program = f"{TOOL}-{triple}"
        if self.is_mise:
            return (
                f'\n[tools."http:{TOOL}"]\nversion = "{VERSION}"\n'
                f'url = {json.dumps(incoming.as_uri())}\nchecksum = "sha256:{fixture.digest}"\n'
                f'size = "{fixture.size}"\nformat = "tar.xz"\nstrip_components = 0\n'
                f'bin_path = "."\nrename_exe = {{ "{program}" = "{TOOL}" }}\nshared_extraction = false\n'
            )
        self.lock.write_text(json.dumps({"schema": 1, "tools": {TOOL: {
            "repository": f"laputa-systems/{TOOL}", "tag": "release-shootout", "product": TOOL, "version": "",
            "assets": {triple: {"name": f"{program}.tar.xz", "size": fixture.size, "sha256": fixture.digest}},
        }}}))
        return f'tools = ["{TOOL}"]\n'

    def readiness(self, graph: Graph, *, installed: bool, markers: bool) -> tuple[str, ...]:
        if self.is_mise:
            text = f'[settings]\njobs = {graph.jobs}\n\n[env]\nSHOOTOUT_MARK = "project"\n'
            command = (str(self.mise), "doctor", "project", "--json")
        else:
            text = f'[project]\njobs = {graph.jobs}\n'
            if installed:
                text += f'tools = ["{TOOL}"]\n'
            text += f'[project.env]\nSHOOTOUT_MARK = "project"\n[profiles.dev]\nchecks = {json.dumps(list(graph.nodes))}\n'
            command = (*PYTHON, "check", "dev", "--json")
        for name, needs in graph.nodes.items():
            argv = [TOOL if installed else str(self.probe)]
            if markers:
                flag = "resource" if graph.resource else "fail" if name == graph.failed else "ok"
                argv += [f"mark-{name}", str(self.root), flag, *(f"mark-{parent}" for parent in needs)]
            shell_code = f"exec {shlex.join(argv)}"
            if self.is_mise:
                text += (
                    f'[doctor.checks.{name}]\nshell = "/bin/sh -c"\nrun = {json.dumps(shell_code)}\n'
                    f'depends = {json.dumps(needs)}\ntimeout = "10s"\n'
                )
            else:
                argv = argv if self.lane.endswith("-direct") else ["/bin/sh", "-c", shell_code]
                text += f'[checks.{name}]\ncommand = {json.dumps(argv)}\nneeds = {json.dumps(needs)}\ntimeout = 10\n'
                if graph.resource:
                    text += 'resources = ["shared"]\n'
        self.config.write_text(text)
        return command

    def install(self, fixture: Fixture, incoming: Path, *, cached: bool) -> tuple[str, ...]:
        config = self.tool_config(fixture, incoming)
        if self.is_mise:
            self.config.write_text(config)
            return str(self.mise), "install"
        args = ("tools", "install", TOOL, "--lock", str(self.lock))
        if cached:
            return *PYTHON, *args
        release_url = f"https://github.com/laputa-systems/{TOOL}/releases/download/release-shootout/{TOOL}-{targets.native_target().triple}.tar.xz"
        return sys.executable, str(HERE / "local_transport.py"), release_url, str(incoming), *args

    @property
    def install_root(self) -> Path:
        if self.is_mise:
            return Path(self.env["MISE_DATA_DIR"]) / "installs"
        return Path(self.env["XDG_CACHE_HOME"]) / "laputa-tools"

    def reset_install(self) -> None:
        paths = [self.install_root]
        if self.is_mise:
            paths += [self.downloads, Path(self.env["MISE_DATA_DIR"]) / "downloads",
                      Path(self.env["MISE_DATA_DIR"]) / "http-tarballs", Path(self.env["MISE_CACHE_DIR"])]
        for path in paths:
            if path.exists():
                shutil.rmtree(path)

    def installed_program(self, fixture: Fixture) -> Path:
        if self.is_mise:
            candidates = [path for path in self.install_root.rglob(TOOL) if path.is_file()]
            if len(candidates) != 1:
                raise ValueError(f"wanted one installed {TOOL}, got {candidates}")
            program, = candidates
        else:
            program = self.install_root / TOOL / fixture.digest / TOOL
        directory = program.parent
        actual = {
            path.relative_to(directory).as_posix() for path in directory.rglob("*")
            if path.is_file() and path.name not in {".mise.backend", ".mise.toml"}
        }
        if actual != fixture.files.keys():
            raise ValueError(f"wrong installed payload layout: {sorted(actual)}")
        for name, (data, mode) in fixture.files.items():
            path = directory / name
            if path.is_symlink() or path.read_bytes() != data or stat.S_IMODE(path.stat().st_mode) != mode:
                raise ValueError(f"wrong installed bytes or mode: {path}")
        return program


def validate_graph(project: Project, graph: Graph, output: str, status: int, expected_program: Path) -> dict[str, str]:
    report = json.loads(output)
    if project.is_mise:
        names = {"pass": "passed", "fail": "failed", "blocked": "blocked"}
        actual = {row["name"]: names[row["status"]] for row in report["checks"]}
        diagnostic = report["errors"]
    else:
        actual = {row["name"]: row["state"] for row in report["results"]}
        diagnostic = report.get("error")
    expected = graph.expected()
    rows = report["checks" if project.is_mise else "results"]
    if (len(rows) != len(actual) or actual != expected or status != int(graph.invalid or bool(graph.failed))
            or bool(diagnostic) != graph.invalid):
        raise ValueError(f"wrong result for {project.root}: status={status}, report={report}")
    ran = {name for name, state in expected.items() if state != "blocked"}
    markers = {path.name.removeprefix("mark-"): path for path in project.root.glob("mark-*")}
    if markers.keys() != ran:
        raise ValueError(f"wanted {sorted(ran)} to run; markers: {sorted(markers)}")
    for marker in markers.values():
        if Path(marker.read_text().strip()).resolve() != expected_program.resolve():
            raise ValueError(f"{marker} recorded the wrong executable: {marker.read_text()!r}")
    return expected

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
from buildlib.tools import MANIFEST_NAME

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
    def __init__(self, root: Path, lane: str, mise: Path | None, source: Path, probe: Path):
        self.root = root
        self.lane = lane
        self.mise = mise
        self.probe = probe
        self.is_mise = lane == "mise"
        if self.is_mise and mise is None:
            raise ValueError("mise lane requires a pinned binary")
        self.config = root / ("mise.toml" if self.is_mise else "buildlib.toml")
        self.lock = root / "tools.lock.json"
        self.env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
        if not self.is_mise and lane != "xsh":
            self.env["PYTHONPATH"] = str(source / "src")
        self.state = root.parent / f"{root.name}-state"
        self.registry = self.state / "fixture-sessions"
        self.env["SHOOTOUT_FIXTURE_SESSIONS"] = str(self.registry)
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
            backend = self.install_root / f"http-{TOOL}"
            program = backend / VERSION / TOOL
            aliases = {VERSION.split(".")[0], VERSION.rsplit(".", 1)[0], "latest"}
            if {path.name for path in backend.iterdir()} != aliases | {VERSION, ".mise.backend.toml"}:
                raise ValueError(f"unexpected mise install entries: {backend}")
            for alias in aliases:
                link = backend / alias
                if not link.is_symlink() or link.resolve(strict=True) != program.parent:
                    raise ValueError(f"wrong mise install alias: {link}")
        else:
            program = self.install_root / TOOL / fixture.digest / TOOL
            if set(program.parent.parent.iterdir()) != {program.parent}:
                raise ValueError("buildlib left a staged or unexpected installation")
        directory = program.parent
        if directory.resolve() != directory or not directory.is_relative_to(self.install_root):
            raise ValueError(f"installed payload is outside its expected directory: {directory}")
        actual = set()
        directories = {parent for name in fixture.files for parent in Path(name).parents if parent != Path(".")}
        for path in directory.rglob("*"):
            relative = path.relative_to(directory)
            if path.is_dir() and not path.is_symlink() and relative in directories:
                continue
            if self.is_mise and relative.as_posix() in {".mise.backend", ".mise.toml"} and not path.is_symlink() and path.is_file():
                continue
            if not self.is_mise and relative.as_posix() == MANIFEST_NAME and not path.is_symlink() and path.is_file():
                continue
            actual.add(relative.as_posix())
        if actual != fixture.files.keys():
            raise ValueError(f"wrong installed payload layout: {sorted(actual)}")
        for name, (data, mode) in fixture.files.items():
            path = directory / name
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != mode or path.read_bytes() != data:
                raise ValueError(f"wrong installed bytes or mode: {path}")
        return program

    def check_leftovers(self) -> None:
        paths = [*Path(self.env["TMPDIR"]).iterdir(), *self.root.glob("resource-active")]
        if self.is_mise:
            data = Path(self.env["MISE_DATA_DIR"])
            state = Path(self.env["MISE_STATE_DIR"])
            for parent in (self.downloads, data / "downloads", data / "http-tarballs", state / "incomplete-installs"):
                paths.extend(path for path in parent.rglob("*")
                             if (path.is_symlink() or not path.is_dir()) and path != parent / ".migrated")
        if paths:
            raise ValueError(f"unexpected temporary files or incomplete installation markers: {paths}")


def readiness_report(project: Project, graph: Graph, output: str, status: int) -> dict[str, str]:
    report = json.loads(output)
    if project.is_mise:
        names = {"pass": "passed", "fail": "failed", "blocked": "blocked"}
        actual = {row["name"]: names[row["status"]] for row in report["checks"]}
        diagnostic = report["errors"]
        if any(Path(row["source"]).resolve() != project.config for row in report["checks"]):
            raise ValueError("mise reported a different source config")
    else:
        actual = {row["name"]: row["state"] for row in report["results"]}
        diagnostic = report.get("error")
    expected = graph.expected()
    rows = report["checks" if project.is_mise else "results"]
    if (len(rows) != len(actual) or actual != expected or status != int(graph.invalid or bool(graph.failed))
            or bool(diagnostic) != graph.invalid):
        raise ValueError(f"wrong result for {project.root}: status={status}, report={report}")
    if not project.is_mise and not graph.invalid and (
        report["ready"] is not (not graph.failed)
        or Path(report["target"]["cwd"]).resolve() != project.root
        or report["profile"] != "dev"
        or report["operation"] != "check"
    ):
        raise ValueError("buildlib reported the wrong readiness, cwd, profile or operation")
    return expected


def validate_graph(project: Project, graph: Graph, output: str, status: int, expected_program: Path) -> dict[str, str]:
    expected = readiness_report(project, graph, output, status)
    ran = {name for name, state in expected.items() if state != "blocked"}
    markers = {path.name.removeprefix("mark-"): path for path in project.root.glob("mark-*")}
    if markers.keys() != ran:
        raise ValueError(f"wanted {sorted(ran)} to run; markers: {sorted(markers)}")
    for marker in markers.values():
        if Path(marker.read_text().strip()).resolve() != expected_program.resolve():
            raise ValueError(f"{marker} recorded the wrong executable: {marker.read_text()!r}")
    return expected

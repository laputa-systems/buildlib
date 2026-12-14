"""Real tool sets in their release layouts: warm resolution, warm setup, CI cache keys and a large install."""

import hashlib
import io
import json
import subprocess
import sys
import tarfile
from collections.abc import Callable
from dataclasses import dataclass
from functools import partial
from pathlib import Path
from typing import TYPE_CHECKING

from workloads import HERE, PYTHON
from xsh_product import INSTALL_ADAPTER, XSH

from buildlib import targets, tools

if TYPE_CHECKING:
    from shootout import Run, Shootout

# The selection laputa-systems/stuff installs into its owned-tools image.
TOOL_SET = ("cmake", "cpython", "fd", "ffmpeg-runtime", "git", "gluon", "jaq", "kache", "llvm", "mold", "oxish", "rg", "ssh")
# The selection stuff's CI hands to the setup action.
CACHE_KEY_TOOLS = ("cpython", "git", "kache")
RESOLVED_TOOL, RESOLVED_PROGRAM = "cpython", "python3"
LARGE_TOOL = "llvm"
VERSION = "1.0.0"
TAG = "release-shootout"
RESOLVE_ROW, SETUP_ROW, KEY_ROW, LARGE_ROW = "toolset-resolve", "toolset-install-warm", "cache-key", "large-install"
MATCHED_ROWS = (RESOLVE_ROW, SETUP_ROW, LARGE_ROW)
ROWS = (RESOLVE_ROW, SETUP_ROW, KEY_ROW, LARGE_ROW)
# The commands `bootstrap/buildlib-xsh` runs through an entry of their own; the rest use `install.xsh`.
XSH_ENTRIES = {"cache-key": "tools_cache_key.xsh", "cached": "tools_cached.xsh", "install": "tools_install.xsh"}
# mise takes over ten seconds per large install on a loaded host and has exceeded the default hang bound.
LARGE_TIMEOUT = 180.0


@dataclass(frozen=True)
class ToolArchive:
    tool: str
    path: Path
    name: str
    digest: str
    size: int
    files: dict[str, tuple[str, int]]

    @property
    def url(self) -> str:
        return f"https://github.com/{tools.spec_for(self.tool).repository}/releases/download/{TAG}/{self.name}"


def add_member(stream: tarfile.TarFile, name: str, data: bytes, mode: int) -> None:
    entry = tarfile.TarInfo(name)
    entry.size, entry.mode = len(data), mode
    stream.addfile(entry, io.BytesIO(data))


def build_archive(
    root: Path, tool: str, program: bytes, data_files: dict[str, bytes], *, preset: int,
) -> ToolArchive:
    spec = tools.spec_for(tool)
    triple = targets.native_target().triple
    version = VERSION if spec.versioned else ""
    name = spec.asset_name(version, triple)
    bare = spec.layout in {"bare", "bare-static"}
    stem = name.removesuffix(".tar.xz")
    programs = (spec.product,) if spec.layout == "bare-static" else spec.programs
    payload: dict[str, tuple[bytes, int]] = {
        (Path(spec.bin_dir) / item).as_posix(): (program, 0o755) for item in programs
    }
    payload.update({path: (data, 0o644) for path, data in data_files.items()})
    prefix = f"{tool}-{version}/" if spec.prefix == "top" else ""
    path = root / name
    with tarfile.open(path, "w:xz", format=tarfile.USTAR_FORMAT, preset=preset) as stream:
        for member, (data, mode) in sorted(payload.items()):
            add_member(stream, prefix + (stem if bare and member == tool else member), data, mode)
    return ToolArchive(tool, path, name, hashlib.sha256(path.read_bytes()).hexdigest(), path.stat().st_size,
                       {member: (hashlib.sha256(data).hexdigest(), mode) for member, (data, mode) in payload.items()})


def lock_document(archives: tuple[ToolArchive, ...]) -> str:
    triple = targets.native_target().triple
    entries = {}
    for item in archives:
        spec = tools.spec_for(item.tool)
        entries[item.tool] = {
            "repository": spec.repository, "product": item.tool, "tag": TAG,
            "version": VERSION if spec.versioned else "",
            "assets": {triple: {"name": item.name, "size": item.size, "sha256": item.digest}},
        }
    return json.dumps({"schema": 1, "tools": entries}, indent=2, sort_keys=True) + "\n"


def mise_config(archives: tuple[ToolArchive, ...]) -> str:
    text = ""
    for item in archives:
        spec = tools.spec_for(item.tool)
        text += (
            f'[tools."http:{item.tool}"]\nversion = "{VERSION}"\nurl = {json.dumps(item.path.as_uri())}\n'
            f'checksum = "sha256:{item.digest}"\nsize = "{item.size}"\nformat = "tar.xz"\n'
            f'strip_components = {int(spec.prefix == "top")}\nbin_path = {json.dumps(spec.bin_dir or ".")}\n'
            "shared_extraction = false\n"
        )
        if spec.layout in {"bare", "bare-static"} and item.tool in spec.programs:
            text += f'rename_exe = {{ "{item.name.removesuffix(".tar.xz")}" = "{item.tool}" }}\n'
    return text


class ToolSetProject:
    def __init__(self, shootout: Shootout, name: str, lane: str, archives: tuple[ToolArchive, ...]):
        self.shootout = shootout
        self.project = shootout.project(name, lane)
        self.archives = archives
        if self.project.is_mise:
            self.project.config.write_text(mise_config(archives))
        else:
            self.project.lock.write_text(lock_document(archives))

    def directory(self, item: ToolArchive) -> Path:
        spec = tools.spec_for(item.tool)
        if self.project.is_mise:
            return self.project.install_root / f"http-{item.tool}" / VERSION
        if item.tool != "kache":
            return self.project.install_root / item.tool / item.digest
        pair = [asdict_pin(entry) for entry in (item, *(a for a in self.archives if a.tool == "kache-engine"))]
        digest = hashlib.sha256(json.dumps(pair, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        assert spec.layout == "bare-static"
        return self.project.install_root / item.tool / digest

    def binary(self, item: ToolArchive) -> Path:
        return self.directory(item) / tools.spec_for(item.tool).bin_dir

    def command(self, *arguments: str) -> tuple[str, ...]:
        if self.project.lane == "xsh":
            xsh = self.shootout.xsh
            assert xsh is not None
            return xsh_argv(str(xsh.binary), xsh.source / XSH, arguments)
        return *PYTHON, *arguments

    def install_arguments(self, names: tuple[str, ...]) -> tuple[str, ...]:
        return ("tools", "install", *names, "--lock", str(self.project.lock))

    def populate(self, names: tuple[str, ...]) -> tuple[str, ...]:
        if self.project.is_mise:
            return str(self.project.mise), "install"
        wanted = {*names, *({"kache-engine"} if "kache" in names else ())}
        pairs = [value for item in self.archives if item.tool in wanted for value in (item.url, str(item.path))]
        if self.project.lane == "xsh":
            xsh = self.shootout.xsh
            assert xsh is not None
            self.project.env["XSH_MODULE_PATH"] = str(xsh.source / XSH)
            prefix = (str(xsh.binary), str(xsh.source / INSTALL_ADAPTER), "--")
        else:
            prefix = (sys.executable, str(HERE / "local_transport.py"))
        return *prefix, *pairs, *self.install_arguments(names)

    def verify_payloads(self, names: tuple[str, ...]) -> None:
        for item in self.archives:
            if item.tool not in names:
                continue
            root = self.directory(item)
            for member, (digest, mode) in item.files.items():
                installed = root / member
                if (hashlib.sha256(installed.read_bytes()).hexdigest() != digest
                        or installed.stat().st_mode & 0o777 != mode):
                    raise ValueError(f"wrong installed bytes or mode: {installed}")

    def identities(self, names: tuple[str, ...]) -> list[tuple[int, int]]:
        return [(info.st_ino, info.st_mtime_ns) for item in self.archives if item.tool in names
                for info in (self.directory(item).stat(),
                             *((self.directory(item) / member).stat() for member in item.files))]


def xsh_argv(binary: str, modules: Path, arguments: tuple[str, ...]) -> tuple[str, ...]:
    """The command the launcher runs for `tools …` arguments."""
    if entry := XSH_ENTRIES.get(arguments[1]):
        return binary, str(modules / entry), "--", "--", *arguments
    return binary, str(modules / "install.xsh"), "--", *arguments


def asdict_pin(item: ToolArchive) -> dict[str, object]:
    return {"tool": item.tool, "name": item.name, "size": item.size, "sha256": item.digest}


def successful(stdout: str, status: int) -> None:
    if status != 0:
        raise ValueError(f"lane exited {status}: {stdout!r}")


def resolve_oracle(state: ToolSetProject, item: ToolArchive, stdout: str, status: int) -> str:
    successful(stdout, status)
    wanted = state.binary(item)
    if state.project.is_mise:
        wanted /= RESOLVED_PROGRAM
    if Path(stdout.strip()).resolve() != wanted.resolve():
        raise ValueError(f"resolved {stdout.strip()!r}, not {wanted}")
    return str(wanted)


def setup_oracle(state: ToolSetProject, names: tuple[str, ...], before: list[tuple[int, int]], stdout: str,
                 status: int) -> int:
    successful(stdout, status)
    if not state.project.is_mise:
        expected = [str(state.binary(item)) for name in names for item in state.archives if item.tool == name]
        if stdout.splitlines() != expected:
            raise ValueError(f"wrong tool directories: {stdout!r}")
    if state.identities(names) != before:
        raise ValueError("a warm install replaced a payload entry")
    state.project.check_leftovers()
    return len(names)


def large_oracle(state: ToolSetProject, stdout: str, status: int) -> str:
    successful(stdout, status)
    state.verify_payloads((LARGE_TOOL,))
    state.project.check_leftovers()
    return "payload verified"


def key_oracle(expected: str, stdout: str, status: int) -> str:
    successful(stdout, status)
    if stdout != f"{expected}\n":
        raise ValueError(f"wrong cache key: {stdout!r}")
    return expected


def peak_oracle(state: ToolSetProject, report: Path, stdout: str, status: int) -> dict[str, int]:
    large_oracle(state, stdout, status)
    return {"peak_rss_bytes": int(report.read_text())}


def peak_rss_control(shootout: Shootout, state: ToolSetProject, run: Run, helper: Path, make_run: type[Run]) -> None:
    report = state.project.state / "peak-rss"
    wrapped = make_run((str(helper), str(report), *run.command), state.project, reset=True, timeout=LARGE_TIMEOUT)
    shootout.control(f"{LARGE_ROW}-peak-rss", wrapped, partial(peak_oracle, state, report))


def tool_archives(root: Path, probe: Path) -> tuple[ToolArchive, ...]:
    root.mkdir()
    program = probe.read_bytes()
    notes = {f"share/doc/note-{index:02}.txt": f"note {index}\n".encode() * 128 for index in range(24)}
    return tuple(build_archive(root, tool, program, notes if tools.spec_for(tool).prefix == "top" else {}, preset=1)
                 for tool in (*TOOL_SET, "kache-engine"))


def large_archive(root: Path, probe: Path, material: Path, *, reduced: bool) -> ToolArchive:
    """A toolchain-shaped payload: real machine code, so decompression costs what a release costs."""
    root.mkdir()
    code = material.read_bytes()
    files, total = (64, 2 << 20) if reduced else (1500, 96 << 20)
    length = total // files
    data = {}
    for index in range(files):
        start = (index * length) % (len(code) - length)
        data[f"lib/group-{index % 16:02}/part-{index:04}.bin"] = code[start:start + length]
    return build_archive(root, LARGE_TOOL, probe.read_bytes(), data, preset=6)


def toolset_runs(
    shootout: Shootout, selected: tuple[str, ...], lanes: Callable[[str], tuple[str, ...]],
    make_run: type[Run], *, compiler: str | None, reduced: bool,
) -> dict[str, list[Run]]:
    rows = [name for name in ROWS if name in selected]
    matrix: dict[str, list[Run]] = {name: [] for name in rows}
    if not rows:
        return matrix
    assert shootout.xsh is not None
    archives = tool_archives(shootout.workspace / "toolset-fixtures", shootout.probe)
    resolved = next(item for item in archives if item.tool == RESOLVED_TOOL)
    for name in rows:
        if name == LARGE_ROW:
            continue
        if name == KEY_ROW:
            lock = shootout.workspace / "cache-key.lock.json"
            lock.write_text(lock_document(archives))
            expected = tools.cache_key(lock, list(CACHE_KEY_TOOLS))
        for lane in lanes(name):
            state = ToolSetProject(shootout, name, lane, archives)
            project = state.project
            wanted = TOOL_SET if name == SETUP_ROW else (RESOLVED_TOOL,)
            if name != KEY_ROW:
                populate = make_run(state.populate(wanted), project)
                if not shootout.control(name, populate, successful):
                    continue
                state.verify_payloads(wanted)
            if name == KEY_ROW:
                command = state.command("tools", "cache-key", *CACHE_KEY_TOOLS, "--lock", str(project.lock))
                run = make_run(command, project, oracle=partial(key_oracle, expected), expected=expected,
                               initial_state="read-only")
            elif name == RESOLVE_ROW:
                if project.is_mise:
                    command = (str(project.mise), "which", RESOLVED_PROGRAM)
                elif lane == "xsh":
                    command = state.command("tools", "cached", RESOLVED_TOOL, "--lock", str(project.lock))
                else:
                    command = (sys.executable, str(HERE / "cached_driver.py"), str(project.lock), RESOLVED_TOOL)
                run = make_run(command, project, oracle=partial(resolve_oracle, state, resolved),
                               expected=str(state.binary(resolved)), initial_state="warm prepared")
            else:
                command = (str(project.mise), "install") if project.is_mise else state.command(
                    *state.install_arguments(TOOL_SET))
                run = make_run(command, project, oracle=partial(setup_oracle, state, TOOL_SET, state.identities(TOOL_SET)),
                               expected=list(TOOL_SET), initial_state="warm prepared")
            if shootout.control(name, run, run.oracle):
                matrix[name].append(run)
    if LARGE_ROW in matrix:
        archive = large_archive(shootout.workspace / "large-fixture", shootout.probe, shootout.xsh.binary,
                                reduced=reduced)
        assert compiler is not None
        helper = shootout.workspace / "peak-rss"
        subprocess.run([compiler, "-std=c11", "-O2", "-o", str(helper), str(HERE / "peak_rss.c")],
                       env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "TMPDIR": str(shootout.workspace)}, check=True)
        for lane in lanes(LARGE_ROW):
            state = ToolSetProject(shootout, LARGE_ROW, lane, (archive,))
            run = make_run(state.populate((LARGE_TOOL,)), state.project, reset=True,
                           oracle=partial(large_oracle, state),
                           expected={"files": len(archive.files), "archive_bytes": archive.size},
                           timeout=LARGE_TIMEOUT)
            if shootout.control(LARGE_ROW, run, run.oracle):
                matrix[LARGE_ROW].append(run)
                peak_rss_control(shootout, state, run, helper, make_run)
    return matrix

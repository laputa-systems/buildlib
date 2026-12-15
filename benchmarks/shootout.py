"""Measure the pinned offline buildlib/mise workload matrix in fresh processes."""

import argparse
import hashlib
import json
import math
import os
import platform
import random
import shutil
import signal
import statistics
import subprocess
import sys
import tempfile
from collections.abc import Callable, Mapping
from dataclasses import asdict, dataclass, replace
from functools import partial
from pathlib import Path
from typing import Literal, NotRequired, TypedDict

import binary_fixtures
import evidence
import guard
import host_gate
import input_fixtures
import install_layouts
import lane_process
import native_evidence
import readiness_matrix
import reconcile_workload
import release_workloads
import resources
import toolset_workloads
import xsh_install
import xsh_product
from input_driver import FETCH_ROWS, LOCK_ROWS
from lane_process import Observation
from prepare_fixtures import create_fixtures
from prepare_repeat import ROWS, SWITCH, Preparation
from release_contract import ASSEMBLY_ROW, TREE_ROWS
from resources import Resources
from resources import ci95 as ratio_ci95
from selection import BUILD_LIB_ONLY, INSTALLS, MATCHED, XSH_REGISTRY, XSH_SUPPORTED, describe, selection, xsh_lanes
from workloads import (
    GRAPH_CONTROLS,
    HERE,
    MATRIX_SEED,
    READINESS,
    TOOL,
    Fixture,
    Graph,
    Project,
    archive,
    readiness_report,
    sha256,
    validate_graph,
)

ROOT = HERE.parent
MINIMUM_PYTHON = (3, 15)
MISE_TAG = "v2026.12.2"
MISE_COMMIT = "0fcd81954543cce79e4777fda01ad3d32872efcf"
MISE_DIGESTS = {
    "linux-x64": "dac16fb5eb713f043378f016d1c0b62119e19023e6a469e56504f0f10cb1bab5",
    "linux-x64-musl": "7eda4e5dbf03d08c435a2dc1bc95c70a2f1e03575584bf3e6faa92afcfdf0fd4",
    "linux-arm64": "66c361edebb8c9d348db2772b6d585fbe1d8aaf28bf35786773a5fbe012420f7",
    "linux-arm64-musl": "d39df3a7e7f1afca7200fb930144022e44ba6b5b2cbe29eda18e240877ce4c3f",
    "macos-arm64": "9acf9d2f2ffcaef48f49be45367e0651a40e87ace707694e2e0f3ac1ad3199e1",
}
LANES = ("buildlib", "mise", "buildlib-direct")
CANDIDATE_LANES = ("candidate", "candidate-direct")
STARTUP_LANE = "python-startup"
REGRESSION_EXIT = 3
RESOURCE_USAGE = ("wait4 rusage of each lane process, including descendants it reaped; "
                  "maxrss_bytes is the lane's own peak on macOS and includes reaped descendants on Linux")
TIERS = {"edit": (0, 0), "change": (3, 3), "scenario": (30, 3), "full": (30, 3)}
IMPORT_CHECK = "import buildlib, importlib.util, json; print(json.dumps([buildlib.__file__, importlib.util.find_spec('buildlib.__main__').origin]))"


def emit(text: str) -> None:
    sys.stdout.write(f"{text}\n")


def write_json(path: Path, value: object) -> None:
    pending = path.with_suffix(".pending")
    try:
        pending.write_text(json.dumps(value, indent=2) + "\n")
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)


def append_json(path: Path, value: object) -> None:
    with path.open("a") as stream:
        stream.write(json.dumps(value) + "\n")


def output(*args: str, cwd: Path = ROOT) -> str:
    return subprocess.check_output(args, cwd=cwd, text=True).strip()


def mise_pin(binary: Path) -> dict[str, str]:
    machine = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "x64"}.get(platform.machine())
    system = {"Darwin": "macos", "Linux": "linux"}.get(platform.system())
    digest = sha256(binary)
    for asset in (f"{system}-{machine}", f"{system}-{machine}-musl"):
        if digest == MISE_DIGESTS.get(asset):
            return {"version": MISE_TAG, "source": MISE_COMMIT, "asset": f"mise-{MISE_TAG}-{asset}",
                    "sha256": digest, "executable": str(binary)}
    raise ValueError(f"{binary} does not match a pinned {MISE_TAG} binary for this host: {digest}")


def revision(source: Path, glob: str) -> dict[str, object]:
    files = sorted(source.glob(glob))
    return {
        "commit": output("git", "rev-parse", "HEAD", cwd=source),
        "dirty": output("git", "status", "--porcelain", "--untracked-files=all", cwd=source),
        "sha256": hashlib.sha256(json.dumps({
            str(file.relative_to(source)): sha256(file) for file in files if file.is_file()
        }).encode()).hexdigest(),
    }


def source_import(checkout: Path, cwd: Path, env: dict[str, str], registry: Path) -> list[str]:
    result = lane_process.execute((sys.executable, "-c", IMPORT_CHECK), cwd, env, registry)
    check_process(result)
    if result["status"] != 0:
        raise ValueError(f"cannot import buildlib from {checkout}: {result['stderr']}")
    paths = json.loads(result["stdout"])
    expected = [checkout / "src/buildlib" / name for name in ("__init__.py", "__main__.py")]
    if not isinstance(paths, list) or len(paths) != len(expected) or any(
        not isinstance(path, str) or Path(path).resolve() != wanted for path, wanted in zip(paths, expected, strict=True)
    ):
        raise ValueError(f"wrong buildlib import for {checkout}: {paths!r}")
    return [str(path) for path in paths]


type Oracle = Callable[[str, int], object]


def successful_exit(stdout: str, status: int) -> str:
    if status != 0 or stdout:
        raise ValueError(f"expected silent success, got exit {status} and stdout {stdout!r}")
    return "silent success"


def readiness_oracle(project: Project, graph: Graph, fixture: Fixture | None, stdout: str, status: int) -> dict[str, str]:
    project.check_leftovers()
    if fixture is not None:
        project.installed_program(fixture)
    return readiness_report(project, graph, stdout, status)


def install_oracle(
    project: Project, fixture: Fixture, reused: dict[str, tuple[int, int, int]] | None, stdout: str, status: int,
) -> str:
    if status != 0:
        raise ValueError(f"install exited {status}")
    program = project.installed_program(fixture)
    project.check_leftovers()
    if not project.is_mise and Path(stdout.strip()).resolve() != program.parent:
        raise ValueError(f"buildlib selected a different directory: {stdout!r}")
    if reused is not None and publication_identity(program, fixture) != reused:
        raise ValueError("cache hit replaced the executable or another payload entry")
    return str(program)


def publication_identity(program: Path, fixture: Fixture) -> dict[str, tuple[int, int, int]]:
    identity = {}
    for name in (".", *fixture.files):
        entry = (program.parent / name).stat()
        identity[name] = (entry.st_dev, entry.st_ino, entry.st_mtime_ns)
    return identity


@dataclass(frozen=True)
class Run:
    command: tuple[str, ...]
    project: Project
    reset: bool = False
    oracle: Oracle = successful_exit
    expected: object = "silent success"
    setup: Callable[[], None] | None = None
    initial_state: str | None = None
    timeout: float = lane_process.LANE_TIMEOUT

    @property
    def registry(self) -> Path:
        return self.project.registry

    def execute(self) -> Observation:
        if self.reset or self.setup is not None:
            try:
                if self.setup is not None:
                    self.setup()
                else:
                    self.project.reset_install()
            except OSError as error:
                return {"elapsed_ns": 0, "status": -1, "stdout": "", "stderr": f"reset failed: {error}"}
        return lane_process.execute(self.command, self.project.root, self.project.env, self.registry,
                                    timeout=self.timeout)

    def spec(self) -> dict[str, object]:
        project = self.project
        configs = [project.config, project.lock, project.global_config, project.system_config]
        return {"argv": self.command, "cwd": str(project.root), "environment": project.env,
                "cache_state": self.initial_state or ("empty application install" if self.reset else "warm prepared"),
                "expected": self.expected,
                "config_sha256": {str(path): sha256(path) for path in configs if path.exists()}}


class Shootout:
    def __init__(self, workspace: Path, mise: Path | None, source: Path, probe: Path, candidate: Path | None = None):
        self.workspace = workspace
        self.mise = mise
        self.source = source
        self.probe = probe
        self.candidate = candidate
        self.readiness_lanes = LANES if candidate is None else (*LANES, *CANDIDATE_LANES)
        self.matched_lanes = LANES[:2] if candidate is None else (*LANES[:2], CANDIDATE_LANES[0])
        self.incomplete: set[str] = set()
        self.unsafe = False
        self.imports: dict[Path, list[str]] = {}
        self.verify_imports = False
        self.xsh: xsh_product.Product | None = None

    def project(self, name: str, lane: str) -> Project:
        source = self.candidate if lane in CANDIDATE_LANES else self.source
        assert source is not None
        project = Project(self.workspace / name / lane, lane, self.mise, source, self.probe)
        if self.verify_imports and not project.is_mise and lane != "xsh" and not self.unsafe:
            self.imports[project.root] = source_import(source, project.root, project.env, project.registry)
        return project

    def control(
        self, name: str, run: Run, validate: Callable[[str, int], object], *, stream: Literal["stdout", "stderr"] = "stdout",
    ) -> bool:
        if self.unsafe:
            self.incomplete.add(name)
            return False
        result = run.execute()
        row: dict[str, object] = {"control": name, "lane": run.project.lane, **run.spec(), **result}
        try:
            check_process(result)
            row["outcome"] = validate(result[stream], result["status"])
        except (ValueError, KeyError, OSError, TypeError) as error:
            row["failure"] = str(error)
            self.incomplete.add(name)
        self.unsafe |= "cleanup_failure" in result
        append_json(self.workspace / "controls.jsonl", row)
        return "failure" not in row

    def containment_control(self) -> None:
        name = "stuck-grandchild"
        project = self.project(name, "buildlib")
        run = Run(("/bin/sh", "-c", '"$@"; exit $?', "probe", str(self.probe),
                   "--stuck-grandchild", str(project.registry)), project)
        result = lane_process.execute(run.command, project.root, project.env, run.registry, timeout=1)
        row: dict[str, object] = {"control": name, "lane": project.lane, **run.spec(), **result}
        if (result.get("process_failure") != "timeout (1 s)" or "cleanup_failure" in result
                or result["stdout"] != '{"ready":true}\n' or not run.registry.is_file()):
            row["failure"] = "expected timeout after the leader reported success, with verified child cleanup"
            self.incomplete.add(name)
        else:
            row["outcome"] = "detached child killed; forged success rejected"
        self.unsafe |= "cleanup_failure" in result
        append_json(self.workspace / "controls.jsonl", row)

    def readiness_control(self, name: str, project: Project, graph: Graph, fixture: Fixture | None) -> bool:
        program = self.probe if fixture is None else project.installed_program(fixture)
        config = project.config.read_text() if fixture is not None and project.is_mise else ""
        command = project.readiness(graph, installed=fixture is not None, markers=True)
        if config:
            project.config.write_text(project.config.read_text() + config)
        ok = self.control(name, Run(self.readiness_command(project, command), project),
                          lambda stdout, code: validate_graph(project, graph, stdout, code, program))
        for marker in project.root.glob("mark-*"):
            marker.unlink()
        return ok

    def successful_install(
        self, name: str, run: Run, fixture: Fixture, *, reused: dict[str, tuple[int, int, int]] | None = None,
    ) -> bool:
        return self.control(name, run, partial(install_oracle, run.project, fixture, reused))

    def readiness_command(self, project: Project, command: tuple[str, ...]) -> tuple[str, ...]:
        if project.lane == "xsh":
            assert self.xsh is not None
            return self.xsh.argv(("check", "dev", "--json"))
        return command

    def prepare_readiness_install(self, name: str, project: Project, fixture: Fixture) -> bool:
        command = project.install(fixture, fixture.path, cached=False)
        if project.lane == "xsh":
            project.env["PYTHONPATH"] = str(self.source / "src")
        try:
            return self.successful_install(name, Run(command, project), fixture)
        finally:
            if project.lane == "xsh":
                del project.env["PYTHONPATH"]

    def readiness_runs(self, fixture: Fixture | None, selected: tuple[str, ...] | None = None) -> dict[str, list[Run]]:
        matrix: dict[str, list[Run]] = {}
        for name, graph in READINESS.items():
            if selected is not None and name not in selected:
                continue
            installed = name == "ready-installed"
            runs = matrix[name] = []
            for lane in xsh_lanes(name) if self.xsh else self.readiness_lanes:
                project = self.project(name, lane)
                selected_fixture = fixture if installed else None
                mise_config = ""
                if installed:
                    assert fixture is not None
                    if not self.prepare_readiness_install(name, project, fixture):
                        continue
                    if project.is_mise:
                        mise_config = project.config.read_text()
                self.readiness_control(name, project, graph, selected_fixture)
                command = project.readiness(graph, installed=installed, markers=False)
                if mise_config:
                    project.config.write_text(project.config.read_text() + mise_config)
                runs.append(Run(self.readiness_command(project, command), project, oracle=partial(readiness_oracle, project, graph, selected_fixture),
                                expected={"checks": graph.expected(), "fixture": selected_fixture.digest if selected_fixture else None}))
        for name, graph in GRAPH_CONTROLS.items():
            for lane in ("buildlib", "xsh", "mise") if self.xsh else self.readiness_lanes:
                if graph.resource and lane == "mise":
                    continue
                self.readiness_control(name, self.project(name, lane), graph, None)
        return matrix

    def xsh_admission(self, project: Project, label: str) -> tuple[str, ...]:
        assert self.xsh is not None
        graph = READINESS["ready-one"]
        project.readiness(graph, installed=False, markers=True)
        command = self.xsh.argv(("check", "dev", "--json"))
        attribution = self.workspace / "attribution"
        attribution.mkdir()
        trace = attribution / "xsh-admission.trace"

        def verify(stdout: str, status: int) -> dict[str, object]:
            assert self.xsh is not None
            outcome = validate_graph(project, graph, stdout, status, self.probe)
            report = json.loads(stdout)
            report["results"][0]["state"] = "failed"
            try:
                readiness_oracle(project, graph, None, json.dumps(report), 0)
            except ValueError:
                pass
            else:
                raise ValueError("XSH oracle accepted a forged success")
            project.check_leftovers()
            return {"checks": outcome, "launch": self.xsh.verify_trace(trace, project.root, self.probe),
                    "forged_success": "rejected"}

        self.control(label, Run(self.xsh.traced(trace, command), project), verify)
        for marker in project.root.glob("mark-*"):
            marker.unlink()
        project.readiness(graph, installed=False, markers=False)
        return command

    def xsh_pilot_runs(self) -> dict[str, list[Run]]:
        name = "ready-one"
        graph = READINESS[name]
        runs = []
        for lane in xsh_lanes(name):
            project = self.project(name, lane)
            if lane == "xsh":
                command = self.xsh_admission(project, name)
            else:
                self.readiness_control(name, project, graph, None)
                command = project.readiness(graph, installed=False, markers=False)
            runs.append(Run(command, project, oracle=partial(readiness_oracle, project, graph, None),
                            expected={"checks": graph.expected(), "fixture": None}))
        return {name: runs}

    def rejected_install(self, name: str, fixture: Fixture, incoming: Path, diagnostics: tuple[str, str]) -> None:
        for lane in ("buildlib", "xsh", "mise") if self.xsh else self.matched_lanes:
            project = self.project(name, lane)
            run = Run(self.install_command(project, fixture, incoming, cached=False), project)
            diagnostic = diagnostics[int(project.is_mise)]
            if lane == "xsh" and name == "unsafe-member":
                diagnostic = "member"

            def validate(stderr: str, status: int, project: Project = project, diagnostic: str = diagnostic) -> str:
                usable = [p for p in project.install_root.rglob("*") if p.is_file() and os.access(p, os.X_OK)]
                if status <= 0 or diagnostic not in stderr or usable or list(self.workspace.rglob("archive-escape")):
                    raise ValueError(f"not safely rejected for {diagnostic!r}: exit={status}, executables={usable}")
                if not project.is_mise and any(project.install_root.glob(f"{TOOL}/*")):
                    raise ValueError("buildlib left a staged or published install")
                return diagnostic

            self.control(name, run, validate, stream="stderr")

    def install_command(
        self, project: Project, fixture: Fixture, incoming: Path, *, cached: bool,
    ) -> tuple[str, ...]:
        if project.lane == "xsh":
            assert self.xsh is not None
            return xsh_install.command(self.xsh.binary, self.xsh.source, project, fixture, incoming)
        return project.install(fixture, incoming, cached=cached)

    def xsh_install_admission(self, fixture: Fixture) -> None:
        assert self.xsh is not None
        label = "xsh-install-admission"
        product = self.xsh
        project = self.project(label, "xsh")
        command = self.install_command(project, fixture, fixture.path, cached=False)
        trace = self.workspace / "attribution" / f"{label}.trace"
        sources = product.source_digests(product.source, xsh_product.INSTALL_CLOSURE)

        def verify(stdout: str, status: int) -> dict[str, object]:
            program = install_oracle(project, fixture, None, stdout, status)
            return {"program": program, "launch": product.verify_trace(trace, project.root, None, sources=sources)}

        self.control(label, Run(product.traced(trace, command), project), verify)

    def xsh_install_variations(self, tiny: Fixture) -> None:
        assert self.xsh is not None
        for name, fixture in xsh_install.variations(self.workspace / "install-variations", self.probe).items():
            for lane in ("buildlib", "xsh"):
                project = self.project(name, lane)
                command = self.install_command(project, fixture, fixture.path, cached=False)

                def validate(stderr: str, status: int, project: Project = project) -> str:
                    directories = list(project.install_root.glob(f"{TOOL}/*"))
                    if status <= 0 or directories or list(self.workspace.rglob("archive-escape")):
                        raise ValueError(f"unsafe, unusable or conflicting archive published state: {status}, {directories}")
                    return "rejected without staged or published install"

                self.control(name, Run(command, project), validate, stream="stderr")
        label = "xsh-unknown-release-url"
        project = self.project(label, "xsh")
        command = xsh_install.command(self.xsh.binary, self.xsh.source, project, tiny, tiny.path, url="https://example.invalid/other")

        def rejected(stderr: str, status: int) -> str:
            if status != 1 or "unknown fixture URL" not in stderr or any(project.install_root.glob(f"{TOOL}/*")):
                raise ValueError("fixture transport accepted an undeclared URL or left staged state")
            return "undeclared URL rejected"

        self.control(label, Run(command, project), rejected, stream="stderr")

        label = "partial-bare-cache"
        for lane in ("buildlib", "xsh"):
            project = self.project(label, lane)
            command = self.install_command(project, tiny, tiny.path.with_suffix(".absent"), cached=False)
            directory = project.install_root / TOOL / tiny.digest
            directory.mkdir(parents=True)
            marker = directory / "prior-state"
            marker.write_text("preserve")

            def refetched(stderr: str, status: int, directory: Path = directory, marker: Path = marker) -> str:
                if status <= 0 or list(directory.iterdir()) != [marker] or marker.read_text() != "preserve":
                    raise ValueError("an unusable bare directory was accepted or lost without a verified replacement")
                return "unusable directory not accepted; preserved when the replacement cannot be fetched"

            self.control(label, Run(command, project), refetched, stream="stderr")

    def installation_runs(
        self, tiny: Fixture, large: Fixture | None, invalid: Fixture, selected: tuple[str, ...] | None = None,
    ) -> dict[str, list[Run]]:
        corrupt = tiny.path.with_name("corrupt.tar.xz")
        data = bytearray(tiny.path.read_bytes())
        data[len(data) // 2] ^= 1
        corrupt.write_bytes(data)
        truncated = tiny.path.with_name("truncated.tar.xz")
        truncated.write_bytes(tiny.path.read_bytes()[:-1])
        self.rejected_install("corrupt-same-size", tiny, corrupt, ("served sha256", "Checksum mismatch"))
        self.rejected_install("truncated", tiny, truncated, ("bytes, pinned", "Checksum mismatch"))
        self.rejected_install("wrong-size", replace(tiny, size=tiny.size + 1), tiny.path, ("bytes, pinned", "Size mismatch"))
        self.rejected_install("unsafe-member", invalid, invalid.path, ("unsafe archive member", "failed to extract tar"))
        if self.xsh is not None:
            self.xsh_install_admission(tiny)
            self.xsh_install_variations(tiny)
        matrix: dict[str, list[Run]] = {}
        for name, fixture, cached in (
            ("installed-cache-hit", tiny, True), ("local-fixture-install-tiny", tiny, False),
            ("local-fixture-install-1mib", large, False),
        ):
            if selected is not None and name not in selected:
                continue
            assert fixture is not None
            runs = matrix[name] = []
            for lane in xsh_lanes(name) if self.xsh else self.matched_lanes:
                project = self.project(name, lane)
                command = self.install_command(project, fixture, fixture.path, cached=False)
                if not self.successful_install(name, Run(command, project), fixture):
                    continue
                before = None
                if cached:
                    program = project.installed_program(fixture)
                    before = publication_identity(program, fixture)
                    unavailable = fixture.path.with_suffix(".unavailable")
                    fixture.path.rename(unavailable)
                    try:
                        command = self.install_command(project, fixture, fixture.path, cached=True)
                        if not self.successful_install(name, Run(command, project), fixture, reused=before):
                            continue
                    finally:
                        unavailable.rename(fixture.path)
                runs.append(Run(command, project, reset=not cached, oracle=partial(install_oracle, project, fixture, before),
                                expected={"fixture": fixture.digest, "reuse": before, "files": sorted(fixture.files)}))
        return matrix


def preparation_runs(shootout: Shootout, selected: tuple[str, ...], *, reduced: bool) -> dict[str, list[Run]]:
    fixtures = create_fixtures(shootout.workspace / "prepare-fixtures", shootout.probe, reduced=reduced)
    matrix: dict[str, list[Run]] = {name: [] for name in selected if name in ROWS}
    for name, pair in (*((name, ROWS[name]) for name in matrix), ("prepare-repeat-target-switch", ("loop", SWITCH))):
        shape, state = pair
        for lane in ("buildlib", "candidate"):
            project = shootout.project(name, lane)
            preparation = Preparation(project, fixtures, state, shape)
            preparation.setup_template()
            if preparation.initial_counts() != (0, 0) and not shootout.control(
                name, Run(preparation.command(setup=True), project), successful_exit,
            ):
                continue
            oracle = partial(preparation.validate, audit=True)
            if not shootout.control(name, Run(preparation.command(audit=True), project, setup=preparation.reset), oracle):
                continue
            if name in matrix:
                matrix[name].append(Run(preparation.command(), project, oracle=preparation.validate,
                                        expected=preparation.receipt(), setup=preparation.reset, initial_state=state))
    return matrix


def noop_runs(shootout: Shootout, selected: tuple[str, ...]) -> dict[str, list[Run]]:
    product = shootout.xsh
    rows = {name: [] for name in selected if name in reconcile_workload.NOOP_ROWS}
    for name, runs in rows.items():
        assert product is not None
        jobs = reconcile_workload.NOOP_ROWS[name]
        for lane in xsh_lanes(name):
            project = shootout.project(name, lane)
            journey = reconcile_workload.Journey(project, "noop")
            command = journey.command(product.binary if lane == "xsh" else None, product.source, jobs, repeat=False)
            run = Run(command, project, setup=journey.reset, oracle=partial(journey.validate, repeat=False),
                      expected=journey.expected(repeat=False), initial_state="converged")
            if shootout.control(name, run, run.oracle):
                runs.append(run)
    return rows


def reconciliation_runs(shootout: Shootout, selected: tuple[str, ...]) -> dict[str, list[Run]]:
    product = shootout.xsh
    rows = {name: [] for name in selected if name in reconcile_workload.ROWS}
    if not rows:
        return rows
    assert product is not None
    for name, runs in rows.items():
        jobs = reconcile_workload.ROWS[name]
        for lane in xsh_lanes(name):
            project = shootout.project(name, lane)
            journey = reconcile_workload.Journey(project, "normal")
            command = journey.command(product.binary if lane == "xsh" else None, product.source, jobs, repeat=True)
            run = Run(command, project, setup=journey.reset, oracle=partial(journey.validate, repeat=True),
                      expected=journey.expected(repeat=True), initial_state="reset then repeat")
            if shootout.control(name, run, run.oracle):
                runs.append(run)
    for variant in ("failure", "coordination"):
        for lane in ("buildlib", "xsh"):
            label = f"reconcile-{variant}"
            project = shootout.project(label, lane)
            journey = reconcile_workload.Journey(project, variant)
            command = journey.command(product.binary if lane == "xsh" else None, product.source, 4, repeat=False)
            validate = partial(journey.validate, repeat=False)
            shootout.control(label, Run(command, project, setup=journey.reset), validate)

    label = "xsh-reconcile-admission"
    project = shootout.project(label, "xsh")
    journey = reconcile_workload.Journey(project, "normal")
    command = journey.command(product.binary, product.source, 4, repeat=False)
    trace = shootout.workspace / "attribution" / f"{label}.trace"
    closure = product.source_digests(product.source, reconcile_workload.CLOSURE)

    def verify(stdout: str, status: int) -> dict[str, object]:
        receipts = journey.validate(stdout, status, repeat=False)
        forged = json.loads(stdout)
        forged["outcomes"].pop()
        try:
            journey.validate(json.dumps(forged), 0, repeat=False)
        except ValueError:
            pass
        else:
            raise ValueError("reconciliation oracle accepted a forged receipt")
        forged_state = journey.root / "forged-success"
        forged_state.touch()
        try:
            journey.validate(stdout, 0, repeat=False)
        except ValueError:
            pass
        else:
            raise ValueError("reconciliation oracle accepted a forged tree")
        finally:
            forged_state.unlink()
        return {"receipts": receipts, "launch": product.verify_trace(trace, project.root, None, sources=closure),
                "forged_success": "rejected"}

    shootout.control(label, Run(product.traced(trace, command), project, setup=journey.reset), verify)
    return rows


def extended_readiness_runs(shootout: Shootout, selected: tuple[str, ...], fixture: Fixture | None) -> dict[str, list[Run]]:
    matrix: dict[str, list[Run]] = {}
    for name in selected:
        graph = readiness_matrix.LAYERED.get(name) or readiness_matrix.CLOSURE.get(name)
        if graph is None:
            continue
        closure = name in readiness_matrix.CLOSURE
        matrix[name] = []
        for lane in (xsh_lanes(name) if shootout.xsh else
                     ("buildlib", "candidate") if closure else shootout.matched_lanes):
            project = shootout.project(name, lane)
            program = project.probe
            if closure:
                assert fixture is not None
                if not shootout.prepare_readiness_install(name, project, fixture):
                    continue
                program = project.installed_program(fixture)
                decoy = project.state / TOOL
                decoy.write_text("#!/bin/sh\nexit 1\n")
                decoy.chmod(0o755)
                project.env.update(PATH=f"{decoy.parent}:{project.env['PATH']}", SHOOTOUT_MARK="inherited",
                                   SHOOTOUT_INHERITED="inherited")
            control = readiness_matrix.configure(project, graph, closure=closure, control=True, intervals=True)
            oracle = partial(readiness_matrix.validate, project, graph)
            if not shootout.control(name, Run(shootout.readiness_command(project, control), project), partial(oracle, program=program, intervals=True)):
                continue
            for marker in project.root.glob("mark-*"):
                marker.unlink()
            command = readiness_matrix.configure(project, graph, closure=closure)
            matrix[name].append(Run(shootout.readiness_command(project, command), project, oracle=oracle, expected=graph.expected()))
    if matrix:
        extended_graph_controls(shootout, any(name in readiness_matrix.LAYERED for name in matrix))
    return matrix


def extended_graph_controls(shootout: Shootout, matched: bool) -> None:
    lanes = (("buildlib", "xsh", "mise") if matched else ("buildlib", "xsh")) if shootout.xsh else (
        shootout.matched_lanes if matched else ("buildlib", "candidate")
    )
    controls = GRAPH_CONTROLS | {"failed-root": Graph(readiness_matrix.NODES, failed="root-0")}
    for label, graph in controls.items():
        name = f"layered-{label}"
        for lane in lanes:
            if lane == "mise" and graph.resource:
                continue
            project = shootout.project(name, lane)
            command = readiness_matrix.configure(project, graph, control=True)
            shootout.control(name, Run(shootout.readiness_command(project, command), project),
                             partial(readiness_matrix.validate, project, graph, program=project.probe))
    for lane in lanes:
        project = shootout.project("changed-readiness-state", lane)
        graph = Graph({"state": ()})
        state = project.root / "ready-state"
        state.touch()
        command = readiness_matrix.configure(project, graph, stateful=True)
        run = Run(shootout.readiness_command(project, command), project)
        shootout.control("changed-readiness-state-before", run, partial(readiness_matrix.validate, project, graph, program=project.probe))
        (project.root / "mark-state").unlink(missing_ok=True)
        state.unlink()
        shootout.control("changed-readiness-state-after", run, partial(readiness_matrix.validate, project, replace(graph, failed="state")))
        if not project.is_mise and lane != "xsh":
            duplicate = Run((sys.executable, "-c", "from buildlib import dag; "
                             "task = dag.Task('same', (), lambda: dag.Probe(True), lambda: None, lambda: dag.Probe(True)); "
                             "dag.Graph([task, task])"), project)
            shootout.control("duplicate-task-name", duplicate, duplicate_task_error, stream="stderr")


def duplicate_task_error(stderr: str, status: int) -> str:
    expected = "buildlib.dag.GraphError: duplicate task name"
    if status != 1 or not stderr.rstrip().endswith(expected):
        raise ValueError(f"wrong duplicate task rejection: {status}, {stderr}")
    return expected


def native_runs(shootout: Shootout, selected: tuple[str, ...]) -> dict[str, list[Run]]:
    rows = {name: native_evidence.ROWS[name] for name in selected if name in native_evidence.ROWS}
    matrix: dict[str, list[Run]] = {name: [] for name in rows}
    for name, (size, jobs) in (*rows.items(), *((f"native-evidence-reject-{bad}", ("1k", 4)) for bad in native_evidence.NEGATIVES)):
        bad = name.removeprefix("native-evidence-reject-") if name not in matrix else ""
        for lane in ("buildlib", "candidate"):
            project = shootout.project(name, lane)
            command, expected = native_evidence.configure(project, size, jobs, bad)
            oracle = partial(native_evidence.validate, project, expected, jobs, bad=bad)
            run = Run(command, project, oracle=oracle, expected={"jobs": jobs, "bytes_per_native_check": native_evidence.SIZES[size]})
            if shootout.control(name, run, oracle) and not bad:
                matrix[name].append(run)
    return matrix


def release_runs(shootout: Shootout, selected: tuple[str, ...], *, reduced: bool) -> dict[str, list[Run]]:
    matrix: dict[str, list[Run]] = {}
    for name in selected:
        if name not in TREE_ROWS:
            continue
        matrix[name] = []
        layout, files = TREE_ROWS[name]
        root = shootout.workspace / name
        root.mkdir()
        source = root / "tree"
        expected = release_workloads.create_tree(source, layout, 32 if reduced else files, reduced=reduced)
        renamed = root / "renamed tree"
        release_workloads.repack_tree(source, renamed, expected)
        mutated = root / "changed tree"
        changed = release_workloads.repack_tree(source, mutated, expected, changed=True)
        for lane in ("buildlib", "candidate"):
            project = shootout.project(name, lane)
            output = project.root / "artifacts"
            run = partial(release_workloads.command, "tree")
            oracle = partial(release_workloads.validate_tree, output, expected)
            reset = partial(release_workloads.reset, project, output)
            if not shootout.control(name, Run(run(source, output, "--audit"), project),
                                    partial(oracle, extraction=project.root / "extract path with spaces")):
                continue
            digest = sha256(output / f"{release_workloads.TREE_NAME}.tar.xz")
            if not shootout.control(name, Run(run(renamed, output), project, setup=reset), partial(oracle, previous=digest)):
                continue
            if not shootout.control(name, Run(run(mutated, output), project, setup=reset),
                                    partial(release_workloads.validate_tree, output, changed, previous=digest, changed=True)):
                continue
            matrix[name].append(Run(run(source, output), project, oracle=oracle,
                                    expected={"members": len(expected) + 1}, setup=reset, initial_state="fresh output"))
    if ASSEMBLY_ROW in selected:
        matrix[ASSEMBLY_ROW] = assembly_runs(shootout)
    return matrix


def assembly_runs(shootout: Shootout) -> list[Run]:
    source = shootout.workspace / "assemblies"
    expected, total = release_workloads.create_assembly(source)
    runs = []
    for lane in ("buildlib", "candidate"):
        project = shootout.project(ASSEMBLY_ROW, lane)
        destination = project.root / "staging"
        command = release_workloads.command("assembly", source, destination)
        oracle = partial(release_workloads.validate_assembly, destination, expected, total)
        if shootout.control(ASSEMBLY_ROW, Run(command, project), oracle):
            runs.append(Run(command, project, oracle=oracle, expected=expected, initial_state="fresh staging",
                            setup=partial(release_workloads.reset, project, destination)))
        for variant in release_workloads.ASSEMBLY_FAILURES:
            name = f"{ASSEMBLY_ROW}-{variant}"
            rejected = shootout.project(name, lane)
            modified = rejected.root / "assets"
            output = rejected.root / "staging"
            release_workloads.assembly_failure(modified, output, source, variant)
            flags = ("--corrupt-copy",) if variant == "corrupt-copy" else ()
            run = Run(release_workloads.command("assembly", modified, output, *flags), rejected)
            shootout.control(name, run, partial(release_workloads.validate_rejection, output, variant), stream="stderr")
    return runs


def binary_tree_oracle(
    root: Path, expected: binary_fixtures.Receipt, files: dict[str, str], links: dict[str, str], stdout: str, status: int,
) -> dict[str, int]:
    if status or json.loads(stdout) != expected:
        raise ValueError("wrong binary discoveries, fields, ranges or normalized digests")
    directories = {str(parent) for name in files for parent in Path(name).parents if parent != Path(".")}
    if binary_fixtures.snapshot(root) != (files, links, directories):
        raise ValueError("binary source tree was modified")
    return {kind: len(rows) for kind, rows in expected.items()}


def binary_rejection(error_class: str, reason: str, stderr: str, status: int) -> str:
    if status != 1 or not stderr.startswith(f"{error_class}: ") or reason not in stderr:
        raise ValueError(f"wrong binary rejection: {status}, {stderr}")
    return reason


def codesign_oracle(stdout: str, status: int) -> dict[str, str]:
    expected = ({"status": "verified"} if sys.platform == "darwin" and shutil.which("codesign", path="/usr/bin:/bin")
                else {"status": "unavailable", "reason": "native macOS codesign required"})
    if status or json.loads(stdout) != expected:
        raise ValueError(f"wrong native signing result: {status}, {stdout}")
    return expected


def binary_runs(shootout: Shootout, *, reduced: bool) -> list[Run]:
    root = shootout.workspace / "binary-fixture"
    expected, files, links = binary_fixtures.create_tree(root, reduced=reduced)
    negatives = binary_fixtures.create_rejections(shootout.workspace / "binary-rejections")
    run = (sys.executable, str(HERE / "binary_driver.py"))
    command = (*run, "scan", str(root))
    audited = partial(binary_tree_oracle, root, expected, files, links)
    oracle = partial(binary_tree_oracle, root, binary_fixtures.without_ranges(expected), files, links)
    runs = []
    for lane in ("buildlib", "candidate"):
        name = binary_fixtures.ROW
        project = shootout.project(name, lane)
        if shootout.control(name, Run((*command, "--audit"), project), audited):
            runs.append(Run(command, project, oracle=oracle, expected={kind: len(rows) for kind, rows in expected.items()},
                            initial_state="read-only"))
        for variant, (path, reason) in negatives.items():
            operation, cls = ("macho", "MachOError") if variant == "load-command" else ("elf", "ELFError")
            rejection = Run((*run, operation, str(path)), project)
            shootout.control(f"{name}-{variant}", rejection, partial(binary_rejection, cls, reason), stream="stderr")
        probe = project.root / "signing-probe"
        if sys.platform == "darwin":
            shutil.copyfile(sys.executable, probe)
        shootout.control(f"{name}-codesign", Run((*run, "codesign", str(probe)), project), codesign_oracle)
    return runs


def input_runs(shootout: Shootout, selected: tuple[str, ...], *, reduced: bool) -> dict[str, list[Run]]:
    matrix: dict[str, list[Run]] = {}
    lock_rows = {name: count for name, count in LOCK_ROWS.items() if name in selected}
    fetch_rows = {name: state for name, state in FETCH_ROWS.items() if name in selected}
    if lock_rows:
        root = shootout.workspace / "catalogs"
        root.mkdir()
        bad_locks = {}
        for variant, reason in input_fixtures.CATALOG_FAILURES.items():
            path = root / f"{variant}.json"
            input_fixtures.create_catalog(path, max(lock_rows.values()), variant)
            bad_locks[variant] = (path, reason)
        for name, count in lock_rows.items():
            path = root / f"{name}.json"
            expected = input_fixtures.create_catalog(path, count)
            command = input_fixtures.command("lock", path, "--target", input_fixtures.TARGET)
            oracle = partial(input_fixtures.validate_catalog, expected, path)
            matrix[name] = []
            for lane in ("buildlib", "candidate"):
                project = shootout.project(name, lane)
                if shootout.control(name, Run((*command, "--audit"), project), partial(oracle, audit=True)):
                    matrix[name].append(Run(command, project, oracle=oracle, initial_state="read-only"))
                if count == max(lock_rows.values()):
                    for variant, (invalid, reason) in bad_locks.items():
                        reject = input_fixtures.command("lock", invalid, "--target", input_fixtures.TARGET)
                        shootout.control(f"{name}-{variant}", Run(reject, project),
                                         partial(input_fixtures.rejection, "LockError", reason), stream="stderr")
    if fetch_rows:
        objects, alternate = input_fixtures.create_objects(shootout.workspace / "fetch-objects", reduced=reduced)
        for name, state in fetch_rows.items():
            matrix[name] = []
            for lane in ("buildlib", "candidate"):
                project = shootout.project(name, lane)
                fixture = input_fixtures.FetchState(project.root, objects, alternate, state)
                command = input_fixtures.command("fetch", project.root)
                if shootout.control(name, Run((*command, "--audit"), project, setup=fixture.reset),
                                    partial(fixture.validate, audit=True)):
                    matrix[name].append(Run(command, project, oracle=fixture.validate, setup=fixture.reset, initial_state=state))
        for lane in ("buildlib", "candidate"):
            for variant in input_fixtures.FETCH_FAILURES:
                name = f"fetch-state-{variant}"
                project = shootout.project(name, lane)
                path, expected_link, before = input_fixtures.failed_fetch(project.root, objects[0], variant)
                command = input_fixtures.command("fetch", project.root, *(("--interrupt",) if variant == "interrupt" else ()))
                shootout.control(name, Run(command, project),
                                 partial(input_fixtures.validate_failed_fetch, path, expected_link, before, variant), stream="stderr")
    return matrix


def layout_runs(shootout: Shootout, selected: tuple[str, ...], *, reduced: bool) -> dict[str, list[Run]]:
    rows = {name: state for name, state in install_layouts.INSTALL_ROWS.items() if name in selected}
    if not rows:
        return {}
    fixtures = install_layouts.create_layouts(shootout.workspace / "install-fixtures", shootout.probe, reduced=reduced)
    matrix: dict[str, list[Run]] = {name: [] for name in rows}
    for name, state in (*rows.items(), *((f"install-layouts-{key}", key) for key in install_layouts.FAILURES)):
        for lane in ("buildlib", "candidate"):
            project = shootout.project(name, lane)
            fixture = install_layouts.InstallState(project, fixtures, state)
            if fixture.initial_count:
                fixture.configure(setup=True)
                if not shootout.control(name, Run(fixture.command(setup=True), project), fixture.validate_setup):
                    continue
                fixture.configure()
            if state in install_layouts.FAILURES:
                fixture.reset()
                before = fixture.poison_cache() if fixture.initial_count else {}
                shootout.control(name, Run(fixture.command(cached=bool(fixture.initial_count)), project),
                                 partial(fixture.rejected, before), stream="stderr")
            else:
                run = Run(fixture.command(), project, oracle=fixture.validate, setup=fixture.reset, initial_state=state)
                if shootout.control(name, run, fixture.validate):
                    matrix[name].append(run)
    return matrix


class Unscored(TypedDict):
    target: str
    failure: NotRequired[str]


class Comparison(Unscored, total=False):
    median_paired_buildlib_over_mise: float
    ratio_ci95: tuple[float, float]
    median_paired_added_ms: float
    lanes: dict[str, dict[str, float]]
    raw_median_paired_buildlib_over_mise: float
    raw_ratio_ci95: tuple[float, float]
    normalized_buildlib_ms: dict[str, float]
    candidate_vs_mise: Comparison
    median_paired_candidate_over_baseline: float
    candidate_over_baseline_ci95: tuple[float, float]
    median_paired_candidate_minus_baseline_ms: float
    candidate_vs_baseline_outcome: str
    xsh_over_buildlib: RawRatio
    xsh_over_mise: RawRatio
    resources: Resources


class RawRatio(TypedDict):
    median: float
    ci95: tuple[float, float]
    added_ms: float
    outcome: str


def lane_stats(data: list[int]) -> dict[str, float]:
    ordered = sorted(data)
    median = statistics.median(ordered)
    return {"median_ms": median / 1e6, "p95_ms": ordered[math.ceil(0.95 * len(ordered)) - 1] / 1e6,
            "mad_ms": statistics.median(abs(value - median) for value in ordered) / 1e6}


def comparison(pairs: list[dict[str, int]], buildlib_lane: str = "buildlib", *, raw_headline: bool = False) -> Comparison:
    net = [p[buildlib_lane] - p.get(STARTUP_LANE, 0) for p in pairs]
    elapsed_times = [p[buildlib_lane] for p in pairs] if raw_headline else net
    ratios = [elapsed / p["mise"] for elapsed, p in zip(elapsed_times, pairs, strict=True)]
    lo, hi = ratio_ci95(ratios)
    result: Comparison = {
        "median_paired_buildlib_over_mise": statistics.median(ratios),
        "ratio_ci95": (lo, hi),
        "median_paired_added_ms": statistics.median(elapsed - p["mise"] for elapsed, p in zip(elapsed_times, pairs, strict=True)) / 1e6,
        "lanes": {name: lane_stats([p[name] for p in pairs]) for name in pairs[0]},
        "target": "demonstrated" if hi <= 1.25 else "missed" if lo > 1.25 else "inconclusive",
    }
    if STARTUP_LANE in pairs[0]:
        raw = [p[buildlib_lane] / p["mise"] for p in pairs]
        result.update(raw_median_paired_buildlib_over_mise=statistics.median(raw),
                      raw_ratio_ci95=ratio_ci95(raw), normalized_buildlib_ms=lane_stats(net))
    return result


def startup_run(buildlib: Run) -> Run:
    return replace(buildlib, command=(buildlib.command[0], "-c", "pass"), reset=False,
                   oracle=successful_exit, expected="silent success")


def command_specs(runs: list[Run], *, xsh: bool = False) -> dict[str, dict[str, object]]:
    specs = {run.project.lane: run.spec() for run in runs}
    baseline = next((run for run in runs if run.project.lane == "buildlib"), None)
    if not xsh and baseline is not None and "mise" in specs:
        specs[STARTUP_LANE] = startup_run(baseline).spec()
    return specs


def score_pairs(
    workload: str, pairs: list[dict[str, int]], *, exploratory: bool, legacy: bool = False, xsh: bool = False,
) -> Comparison:
    first = pairs[0]
    if xsh:
        if any(pair.keys() != set(xsh_lanes(workload)) for pair in pairs):
            raise ValueError(f"wrong raw XSH lane set for {workload}")

        def ratio(reference: str, target: float) -> RawRatio:
            ratios = [pair["xsh"] / pair[reference] for pair in pairs]
            lo, hi = ratio_ci95(ratios)
            outcome = "inconclusive"
            if not exploratory:
                if reference == "mise":
                    outcome = "met" if hi <= target else "missed" if lo > target else "inconclusive"
                else:
                    outcome = "improvement" if hi < target else "regression" if lo > target else "inconclusive"
            return {"median": statistics.median(ratios), "ci95": (lo, hi),
                    "added_ms": statistics.median(pair["xsh"] - pair[reference] for pair in pairs) / 1e6,
                    "outcome": outcome}

        stats: Comparison = {
            "target": "exploratory" if exploratory else "not applicable",
            "lanes": {lane: lane_stats([pair[lane] for pair in pairs]) for lane in first},
            "xsh_over_buildlib": ratio("buildlib", 1.0),
        }
        if "mise" in first:
            stats["xsh_over_mise"] = ratio("mise", 1.25)
            if not exploratory:
                stats["target"] = stats["xsh_over_mise"]["outcome"]
        return stats
    if "mise" not in first:
        ratios = [pair["candidate"] / pair["buildlib"] for pair in pairs]
        lo, hi = ratio_ci95(ratios)
        stats: Comparison = {
            "target": "baseline/candidate", "median_paired_candidate_over_baseline": statistics.median(ratios),
            "candidate_over_baseline_ci95": (lo, hi),
            "lanes": {lane: lane_stats([pair[lane] for pair in pairs]) for lane in first},
        }
    else:
        raw_headline = workload in readiness_matrix.LAYERED
        stats = comparison(pairs, raw_headline=raw_headline)
        if "candidate" in first:
            stats["candidate_vs_mise"] = comparison(pairs, "candidate", raw_headline=raw_headline)
    if not legacy and "candidate" in first:
        ratios = [pair["candidate"] / pair["buildlib"] for pair in pairs]
        lo, hi = stats.get("candidate_over_baseline_ci95") or ratio_ci95(ratios)
        stats.update(
            median_paired_candidate_over_baseline=statistics.median(ratios),
            candidate_over_baseline_ci95=(lo, hi),
            median_paired_candidate_minus_baseline_ms=statistics.median(
                pair["candidate"] - pair["buildlib"] for pair in pairs
            ) / 1e6,
            candidate_vs_baseline_outcome="improvement" if hi < 1 else "regression" if lo > 1 else "inconclusive",
        )
    if exploratory:
        stats["target"] = "exploratory"
        if "candidate_vs_mise" in stats:
            stats["candidate_vs_mise"]["target"] = "exploratory"
        if "candidate_vs_baseline_outcome" in stats:
            stats["candidate_vs_baseline_outcome"] = "inconclusive"
    return stats


def measure(shootout: Shootout, matrix: dict[str, list[Run]], samples: int, warmups: int) -> dict[str, Comparison]:
    rng = random.Random(MATRIX_SEED)
    summary: dict[str, Comparison] = {}
    failed_shared_controls = shootout.incomplete - matrix.keys()
    for workload, runs in matrix.items():
        if workload in shootout.incomplete or failed_shared_controls or shootout.unsafe:
            summary[workload] = {"target": "incomplete"}
            continue
        buildlib_only = workload in BUILD_LIB_ONLY
        expected = xsh_lanes(workload) if shootout.xsh else ("buildlib", "candidate") if buildlib_only else (
            shootout.readiness_lanes if workload in READINESS else shootout.matched_lanes
        )
        actual = [run.project.lane for run in runs]
        if sorted(actual) != sorted(expected):
            shootout.incomplete.add(workload)
            summary[workload] = {"target": "incomplete", "failure": f"expected lanes {expected}, got {actual}"}
            continue
        pairs = []
        usage_pairs: list[dict[str, lane_process.Usage]] = []
        valid = True
        paired_runs = [(run.project.lane, run) for run in runs]
        if not buildlib_only and not shootout.xsh:
            baseline = next(run for run in runs if run.project.lane == "buildlib")
            paired_runs.append((STARTUP_LANE, startup_run(baseline)))
        for block in range(-warmups, samples):
            order = rng.sample(paired_runs, k=len(paired_runs))
            pair = {}
            usage = {}
            for position, (lane, run) in enumerate(order):
                result = run.execute()
                validation: dict[str, object]
                try:
                    check_process(result)
                    if result["status"] != 0:
                        raise ValueError(f"lane exited {result['status']}")
                    validation = {"outcome": run.oracle(result["stdout"], result["status"])}
                except (ValueError, KeyError, OSError, TypeError, RuntimeError) as error:
                    validation = {"failure": str(error)}
                append_json(shootout.workspace / "samples.jsonl", {"workload": workload, "block": block,
                            "warmup": block < 0, "position": position, "lane": lane, **result, "validation": validation})
                valid &= "failure" not in validation
                if "cleanup_failure" in result:
                    shootout.unsafe = True
                    break
                pair[lane] = result["elapsed_ns"]
                if "usage" in result:
                    usage[lane] = result["usage"]
            if shootout.unsafe:
                break
            if block >= 0:
                pairs.append(pair)
                usage_pairs.append(usage)
        if valid:
            exploratory = samples < 30 or warmups < 3
            summary[workload] = score_pairs(workload, pairs, exploratory=exploratory, xsh=shootout.xsh is not None)
            if all(usage.keys() == pair.keys() for usage, pair in zip(usage_pairs, pairs, strict=True)):
                summary[workload]["resources"] = resources.summarize(usage_pairs, decided=not exploratory)
        else:
            shootout.incomplete.add(workload)
            summary[workload] = {"target": "incomplete"}
    return summary


def check_process(result: Observation) -> None:
    failure = result.get("cleanup_failure") or result.get("process_failure")
    if failure is not None:
        raise ValueError(failure)


def prepare_workspace(root: Path) -> Path:
    work = (root / ".work").resolve()
    (work / "tmp").mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix="shootout-", dir=work))


def comparison_sources(args: argparse.Namespace) -> tuple[Path, Path | None, str]:
    if args.baseline_source and args.candidate:
        raise ValueError("--candidate cannot be combined with --baseline-source")
    source = Path(args.baseline_source or args.source).resolve(strict=True)
    extra = args.source if args.baseline_source else args.candidate
    candidate = Path(extra).resolve(strict=True) if extra is not None else None
    if candidate is None and args.allow_aa:
        raise ValueError("--allow-aa requires two contenders")
    for checkout in (source, candidate):
        if checkout is not None and not (checkout / "src/buildlib/__main__.py").is_file():
            raise ValueError(f"{checkout} is not a buildlib checkout")
    if candidate is None:
        return source, None, "single"
    same_tree = (source / "src/buildlib").samefile(candidate / "src/buildlib")
    if same_tree and not args.allow_aa:
        raise ValueError("baseline and candidate resolve to the same runtime tree; use --allow-aa for a labelled self-check")
    return source, candidate, "A/A" if (same_tree and args.allow_aa) else "paired"


def diagnostic_summary(summary: dict[str, Comparison], status: str) -> None:
    for row in summary.values():
        if "lanes" not in row:
            continue
        row["target"] = status
        if "candidate_vs_mise" in row:
            row["candidate_vs_mise"]["target"] = status
        if "candidate_vs_baseline_outcome" in row:
            row["candidate_vs_baseline_outcome"] = "inconclusive"
        for name in ("xsh_over_buildlib", "xsh_over_mise"):
            if name in row:
                row[name]["outcome"] = "inconclusive"
        if "cpu_candidate_over_baseline" in row.get("resources", {}):
            row["resources"]["cpu_candidate_over_baseline"]["outcome"] = "inconclusive"


def run(
    args: argparse.Namespace, isolation: dict[str, object], selected: tuple[str, ...], skipped: dict[str, str],
) -> int:
    lane_process.adopt_orphans()
    matched = any(name in MATCHED for name in selected)
    prep = any(name in ROWS for name in selected)
    closure = any(name in readiness_matrix.CLOSURE for name in selected)
    mise = args.mise.resolve(strict=True) if matched else None
    pin = None
    if mise is not None:
        pin = mise_pin(mise)
        if not os.access(mise, os.X_OK):
            raise ValueError(f"mise is not executable: {mise}")
    source, candidate, kind = comparison_sources(args)
    xsh = None
    if args.xsh is not None:
        xsh = xsh_product.Product.admit(args.xsh, args.xsh_source, args.xsh_provenance)
        kind = "xsh-raw"
    if any(name in BUILD_LIB_ONLY for name in selected) and candidate is None and xsh is None:
        raise ValueError("buildlib-only workloads need --baseline-source and --source")
    baseline_revision = revision(source, "src/buildlib/*.py")
    if xsh is not None and (
        baseline_revision["commit"] != xsh_product.PYTHON_REFERENCE
        or output("git", "status", "--porcelain", "--untracked-files=all", "--", "src/buildlib", cwd=source)
    ):
        raise ValueError(f"XSH mode requires the unchanged Python reference {xsh_product.PYTHON_REFERENCE}")
    candidate_revision = revision(candidate, "src/buildlib/*.py") if candidate is not None else None
    if candidate_revision is not None and baseline_revision["sha256"] == candidate_revision["sha256"]:
        if not args.allow_aa:
            raise ValueError("baseline and candidate have identical runtime sources; use --allow-aa for a labelled self-check")
        kind = "A/A"
    elif args.allow_aa:
        raise ValueError("--allow-aa requires identical runtime sources")
    layouts = any(name in install_layouts.INSTALL_ROWS for name in selected)
    reconciles = bool((reconcile_workload.ROWS.keys() | reconcile_workload.NOOP_ROWS.keys()) & set(selected))
    toolsets = bool(set(toolset_workloads.ROWS) & set(selected))
    uses_probe = matched or prep or closure or layouts or reconciles or toolsets or any(name in native_evidence.ROWS for name in selected)
    cc = shutil.which(args.cc) if uses_probe else None
    if uses_probe and cc is None:
        raise ValueError(f"native probe compiler not found: {args.cc}")
    work = ROOT / ".work"
    disk = shutil.disk_usage(work if work.exists() else ROOT)
    required_bytes = ((32 if "local-fixture-install-1mib" in selected else 8) +
                      (256 if prep else 0) + (512 if any(name in TREE_ROWS or name == ASSEMBLY_ROW for name in selected) else 0)
                      + (32 if binary_fixtures.ROW in selected else 0)
                      + (512 if toolset_workloads.LARGE_ROW in selected else 0)
                      + (128 if layouts else 0) + (96 if any(name in FETCH_ROWS for name in selected) else 0)
                      ) * 1024 * 1024
    if disk.free < required_bytes:
        raise ValueError(f"insufficient free space in {work}: need {required_bytes} bytes, have {disk.free}")
    workspace = prepare_workspace(ROOT)
    emit(f"Results: {workspace}")
    probe = workspace / "probe"
    probe_info = None
    if cc is not None:
        compile_argv = [cc, "-std=c11", "-O2", "-o", str(probe), str(HERE / "probe.c")]
        compiler_env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "TMPDIR": str(workspace.parent / "tmp")}
        subprocess.run(compile_argv, env=compiler_env, check=True)
        probe_info = {"argv": compile_argv, "compiler": output(cc, "--version").splitlines()[0], "sha256": sha256(probe)}
    installs = any(name in INSTALLS for name in selected)
    tiny = archive(workspace / "tiny.tar.xz", probe) if installs or closure or "ready-installed" in selected else None
    large = archive(workspace / "1mib.tar.xz", probe, large=True) if "local-fixture-install-1mib" in selected else None
    invalid = archive(workspace / "invalid.tar.xz", probe, invalid=True) if installs else None
    shootout = Shootout(workspace, mise, source, probe, candidate)
    shootout.xsh = xsh
    shootout.verify_imports = True
    if uses_probe:
        shootout.containment_control()
    if xsh is not None:
        matrix = shootout.xsh_pilot_runs() if "ready-one" in selected else {}
        if "ready-one" not in selected:
            shootout.xsh_admission(shootout.project("xsh-source-admission", "xsh"), "xsh-source-admission")
        others = tuple(name for name in selected if name != "ready-one")
        if any(name in READINESS for name in others):
            matrix.update(shootout.readiness_runs(tiny, others))
    else:
        matrix = shootout.readiness_runs(tiny, selected) if any(name in READINESS for name in selected) else {}
    if installs:
        assert tiny is not None
        assert invalid is not None
        matrix.update(shootout.installation_runs(tiny, large, invalid, selected))
    if prep:
        matrix.update(preparation_runs(shootout, selected, reduced=args.tier == "edit"))
    matrix.update(extended_readiness_runs(shootout, selected, tiny))
    matrix.update(reconciliation_runs(shootout, selected))
    matrix.update(noop_runs(shootout, selected))
    matrix.update(toolset_workloads.toolset_runs(shootout, selected, xsh_lanes, Run, compiler=cc,
                                                 reduced=args.tier == "edit"))
    if any(name in native_evidence.ROWS for name in selected):
        matrix.update(native_runs(shootout, selected))
    matrix.update(release_runs(shootout, selected, reduced=args.tier == "edit"))
    if binary_fixtures.ROW in selected:
        matrix[binary_fixtures.ROW] = binary_runs(shootout, reduced=args.tier == "edit")
    matrix.update(input_runs(shootout, selected, reduced=args.tier == "edit"))
    matrix.update(layout_runs(shootout, selected, reduced=args.tier == "edit"))
    if pin is not None:
        pin["banner"] = output(str(mise), "--version")
    cpu = Path("/proc/cpuinfo")
    provenance = {
        "buildlib": baseline_revision, "harness": revision(ROOT, "benchmarks/*.py"),
        "fixture_generator": {"probe_c_sha256": sha256(HERE / "probe.c"), "seed": MATRIX_SEED},
        "summary_version": 5 if xsh else 2,
        "resource_usage": RESOURCE_USAGE,
        **({"candidate": candidate_revision} if candidate_revision is not None else {}),
        **({"xsh": {"runtime": xsh.runtime, "executable": str(xsh.binary),
                    "application": {"commit": output("git", "rev-parse", "HEAD", cwd=xsh.source),
                                    "checkout": str(xsh.source), "closure": xsh.sources,
                                    **({"install_closure": xsh.source_digests(xsh.source, xsh_product.INSTALL_CLOSURE)}
                                       if installs else {}),
                                    **({"reconcile_closure": xsh.source_digests(xsh.source, reconcile_workload.CLOSURE)}
                                       if reconciles else {}),
                                    "modules": xsh.source_digests(xsh.source, tuple(
                                        path.relative_to(xsh.source) for path in sorted((xsh.source / xsh_product.XSH).rglob("*.xsh"))
                                    ))},
                    "support": describe(tuple(XSH_REGISTRY), xsh=True)},
            "invocation": [sys.executable, *sys.argv]} if xsh else {}),
        "comparison_kind": kind, "selection": describe(selected, xsh=xsh is not None), "skipped": skipped, "tier": args.tier,
        "free_space": {"available_bytes": disk.free, "required_bytes": required_bytes},
        "mise": pin, "python": {"version": sys.version, "build": platform.python_build(),
                                "executable": sys.executable, "sha256": sha256(Path(sys.executable)),
                                "provenance": args.python_provenance},
        "host": {"platform": platform.platform(), "machine": platform.machine(), "libc": platform.libc_ver(),
                 "cpu": cpu.read_text().split("\n\n")[0] if cpu.exists() else output("sysctl", "-n", "machdep.cpu.brand_string"),
                 "logical_cpus": os.cpu_count(), "details": args.host_details},
        "network_guard": isolation, "seed": MATRIX_SEED, "samples": args.samples, "warmups": args.warmups,
        "controls_only": args.controls_only,
        "probe": probe_info,
        "fixtures": [{"path": str(f.path), "size": f.size, "sha256": f.digest} for f in (tiny, large, invalid) if f is not None],
        "readiness": {name: asdict(READINESS[name]) for name in selected if name in READINESS},
        "scoring": {"xsh": "paired raw elapsed, no startup subtraction"} if xsh else {
                    "ready-layered": "raw buildlib divided by raw mise; Python startup is diagnostic",
                    "original_matched": "paired buildlib minus bare Python startup, divided by unadjusted mise",
                    "buildlib_only": "raw candidate divided by raw buildlib"},
        "commands": {name: command_specs(runs, xsh=xsh is not None) for name, runs in matrix.items()},
        "imported_buildlib": {str(path): imports for path, imports in shootout.imports.items()},
    }
    if prep:
        manifest = workspace / "prepare-fixtures/manifest.json"
        provenance["prepare_fixture_manifest"] = {"path": str(manifest), "sha256": sha256(manifest)}
    write_json(workspace / "provenance.json", provenance)
    failed_shared_controls = shootout.incomplete - matrix.keys()
    summary: dict[str, Comparison]
    if args.controls_only or failed_shared_controls:
        summary = {name: {"target": "incomplete" if failed_shared_controls or name in shootout.incomplete else "not measured"}
                   for name in matrix}
    else:
        before = host_gate.observe(sys.platform, args.perf_gate)
        provenance["perf_gate"] = {"before": before}
        write_json(workspace / "provenance.json", provenance)
        summary = measure(shootout, matrix, args.samples, args.warmups)
        after = host_gate.observe(sys.platform, args.perf_gate, after=True)
        statuses = [before["status"], after["status"]]
        validity = "busy" if "busy" in statuses else "unavailable" if "unavailable" in statuses else "valid"
        provenance["perf_gate"] = {"before": before, "after": after, "status": validity}
        write_json(workspace / "provenance.json", provenance)
        if validity != "valid":
            emit(f"Host check: {validity}; timings are diagnostic only")
        if validity == "busy":
            diagnostic_summary(summary, "inconclusive")
        elif validity == "unavailable" or kind == "A/A" or args.tier == "change":
            diagnostic_summary(summary, "exploratory")
    write_json(workspace / "summary.json", {
        "workloads": summary, "failed_controls": sorted(shootout.incomplete), "comparison_kind": kind,
        "perf_gate": provenance.get("perf_gate"), "skipped": skipped,
    })
    for name, row in summary.items():
        result = row["target"]
        ci = "raw CI" if name in readiness_matrix.LAYERED else "normalized CI"
        if "xsh_over_buildlib" in row:
            stats = row["xsh_over_buildlib"]
            result += f": raw XSH/Python {stats['median']:.3f} (CI {stats['ci95']})"
            if "xsh_over_mise" in row:
                stats = row["xsh_over_mise"]
                result += f", raw XSH/mise {stats['median']:.3f} (CI {stats['ci95']})"
        elif "lanes" in row and "mise" not in row["lanes"]:
            result += (f": baseline {row['lanes']['buildlib']['median_ms']:.3f} ms, candidate "
                       f"{row['lanes']['candidate']['median_ms']:.3f} ms; paired candidate/baseline "
                       f"{row['median_paired_candidate_over_baseline']:.3f} (CI {row['candidate_over_baseline_ci95']})")
        elif "lanes" in row:
            b, m = (row["lanes"][lane]["median_ms"] for lane in LANES[:2])
            net = row["normalized_buildlib_ms"]["median_ms"]
            result += (f": median buildlib {b:.3f} ms raw / {net:.3f} ms net, mise {m:.3f} ms; "
                       f"raw ratio {row['raw_median_paired_buildlib_over_mise']:.3f}, {ci} {row['ratio_ci95']}")
        emit(f"{name}: {result}")
        if "candidate_vs_mise" in row:
            stats = row["candidate_vs_mise"]
            candidate_ms = stats["lanes"]["candidate"]["median_ms"]
            net = stats["normalized_buildlib_ms"]["median_ms"]
            emit(f"{name} candidate: {stats['target']}: median {candidate_ms:.3f} ms raw / {net:.3f} ms net; "
                 f"raw ratio {stats['raw_median_paired_buildlib_over_mise']:.3f}, {ci} {stats['ratio_ci95']}")
        if "candidate_vs_baseline_outcome" in row:
            emit(f"{name} candidate vs baseline: {row['candidate_vs_baseline_outcome']}; "
                 f"paired ratio {row['median_paired_candidate_over_baseline']:.3f} "
                 f"(CI {row['candidate_over_baseline_ci95']}); "
                 f"paired delta {row['median_paired_candidate_minus_baseline_ms']:+.3f} ms")
        if "resources" in row:
            usage = row["resources"]
            lanes = ", ".join(f"{lane} cpu {stats['cpu_median_ms']:.3f} ms, peak RSS {stats['maxrss_median_bytes'] / 2**20:.1f} MiB"
                              for lane, stats in usage["lanes"].items())
            emit(f"{name} resources: {lanes}")
            if "cpu_candidate_over_baseline" in usage:
                cpu = usage["cpu_candidate_over_baseline"]
                emit(f"{name} candidate vs baseline cpu: {cpu['outcome']}; paired ratio {cpu['median']:.3f} (CI {cpu['ci95']})")
    if shootout.incomplete:
        emit(f"Incomplete: {', '.join(sorted(shootout.incomplete))}; see controls.jsonl and samples.jsonl")
        return 1
    return gate(summary, args.fail_on_regression)


def gate(workloads: Mapping[str, Mapping[str, object]], enabled: bool) -> int:
    found = resources.regressions(workloads)
    if found:
        emit(f"Regression beyond spread and {resources.REGRESSION_MARGIN:.2f}x: {'; '.join(found)}")
    return REGRESSION_EXIT if enabled and found else 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        epilog="Ctrl-C stops the active lane, retains completed observations and exits by SIGINT (130). "
               "A second Ctrl-C forces exit. Reruns use fresh workspaces.",
    )
    parser.add_argument("--mise", type=Path, help=f"official standalone mise {MISE_TAG} binary")
    parser.add_argument("--source", type=Path, default=ROOT, help="candidate checkout if --baseline-source is given")
    parser.add_argument("--baseline-source", type=Path, help="interleave this baseline with --source and mise")
    parser.add_argument("--candidate", type=Path, help="legacy second-contender option; prefer --baseline-source with --source")
    parser.add_argument("--allow-aa", action="store_true", help="label identical runtime sources as an A/A self-check")
    parser.add_argument("--xsh", type=Path, help="pinned XSH runtime executable")
    parser.add_argument("--xsh-source", type=Path, help="checkout containing the XSH application")
    parser.add_argument("--xsh-provenance", type=Path, help="pinned XSH runtime build and digest manifest")
    parser.add_argument("--cc", default="cc", help="native C compiler for the quiet child")
    parser.add_argument("--python-provenance", help="interpreter distribution and build/release")
    parser.add_argument("--host-details", help="host virtualization, emulation and loader details")
    parser.add_argument("--tier", choices=TIERS, default="scenario", help="run policy (default: scenario)")
    parser.add_argument("--samples", type=int, help="override retained blocks per workload")
    parser.add_argument("--warmups", type=int, help="override excluded blocks per workload")
    parser.add_argument("--perf-gate", help="optional host-load gate executable instead of the built-in check")
    parser.add_argument("--controls-only", action="store_true", help="run semantic controls without collecting timings")
    parser.add_argument("--list", action="store_true", help="print workload registry without running anything")
    parser.add_argument("--summarize", type=Path, metavar="BUNDLE", help="verify and replay a retained result bundle")
    parser.add_argument("--fail-on-regression", action="store_true",
                        help=f"exit {REGRESSION_EXIT} when a decided candidate/baseline elapsed or CPU ratio regresses")
    parser.add_argument("--dry-run", action="store_true", help="print the selected plan without generating fixtures")
    parser.add_argument("--workloads", help="comma-separated workload names or areas")
    parser.add_argument("--skip", action="append", default=[], metavar="NAME=REASON", help="exclude a selected row with a reason")
    args = parser.parse_args()
    if sys.version_info < MINIMUM_PYTHON:
        parser.error("requires Python 3.15 or later")
    if args.summarize is not None:
        try:
            payload = evidence.replay(args.summarize, score_pairs)
            emit(json.dumps(payload, indent=2))
            if payload["failed_controls"]:
                return 1
            return gate(payload["workloads"], args.fail_on_regression)
        except (OSError, ValueError, KeyError, TypeError) as error:
            sys.stderr.write(f"shootout replay: {error}\n")
            return 1
    xsh_options = (args.xsh, args.xsh_source, args.xsh_provenance)
    xsh = any(xsh_options)
    if xsh and not all(xsh_options):
        parser.error("XSH mode requires --xsh, --xsh-source and --xsh-provenance together")
    if xsh and (args.baseline_source or args.candidate or args.allow_aa):
        parser.error("XSH mode uses --source as the Python reference and cannot use Python pairing options")
    try:
        selected, skipped = selection(args.workloads, args.skip, listing=args.list, xsh=xsh)
    except ValueError as error:
        parser.error(str(error))
    if args.tier == "full" and args.workloads is None and not args.list:
        parser.error("full tier requires an explicit --workloads selection")
    samples, warmups = TIERS[args.tier]
    args.samples = samples if args.samples is None else args.samples
    args.warmups = warmups if args.warmups is None else args.warmups
    args.controls_only |= args.tier == "edit"
    if args.samples < int(not args.controls_only) or args.warmups < 0:
        parser.error("need positive samples and non-negative warmups")
    if xsh and not args.list and (unsupported := set(selected) - XSH_SUPPORTED):
        parser.error(f"workloads without XSH support: {', '.join(sorted(unsupported))}")
    if args.list or args.dry_run:
        emit(json.dumps({"workloads": describe(selected, xsh=xsh), "skipped": skipped, "tier": args.tier,
                         "samples": args.samples, "warmups": args.warmups, "controls_only": args.controls_only}, indent=2))
        return 0
    if not args.python_provenance or not args.host_details:
        parser.error("selected workloads require --python-provenance and --host-details")
    if not args.mise and any(name in MATCHED for name in selected):
        parser.error("selected matched workloads require --mise")
    encoded = os.environ.pop("SHOOTOUT_GUARD", "")
    try:
        if encoded:
            signal.signal(signal.SIGTERM, interrupt)
            return run(args, guard.verify(encoded), selected, skipped)
        return guard.enter(sys.argv)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.stderr.write(f"shootout: {error}\n")
        return 1
    except KeyboardInterrupt as error:
        if encoded:
            sys.stderr.write("shootout: interrupted; completed observations retained\n")
        signum = error.args[0] if error.args else signal.SIGINT
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)
        raise


def interrupt(signum: int, _frame: object) -> None:
    signal.signal(signum, signal.SIG_DFL)
    raise KeyboardInterrupt(signum)


if __name__ == "__main__":
    sys.exit(main())

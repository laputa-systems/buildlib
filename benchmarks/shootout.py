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
import time
from collections.abc import Callable
from dataclasses import asdict, dataclass, replace
from pathlib import Path
from typing import Literal, TypedDict

import guard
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


class Observation(TypedDict):
    elapsed_ns: int
    status: int
    stdout: str
    stderr: str


@dataclass(frozen=True)
class Run:
    command: tuple[str, ...]
    project: Project
    reset: bool = False

    def execute(self) -> Observation:
        if self.reset:
            self.project.reset_install()
        start = time.perf_counter_ns()
        try:
            result = subprocess.run(self.command, cwd=self.project.root, env=self.project.env,
                                    capture_output=True, timeout=60, check=False)
        except subprocess.TimeoutExpired:
            return {"elapsed_ns": time.perf_counter_ns() - start, "status": -1, "stdout": "", "stderr": "timeout (60 s)"}
        except OSError as error:
            return {"elapsed_ns": time.perf_counter_ns() - start, "status": -1, "stdout": "", "stderr": str(error)}
        elapsed = time.perf_counter_ns() - start
        return {"elapsed_ns": elapsed, "status": result.returncode, "stdout": result.stdout.decode(errors="replace"),
                "stderr": result.stderr.decode(errors="replace")}

    def spec(self) -> dict[str, object]:
        project = self.project
        configs = [project.config, project.lock, project.global_config, project.system_config]
        return {"argv": self.command, "cwd": str(project.root), "environment": project.env,
                "cache_state": "empty application install" if self.reset else "warm prepared",
                "config_sha256": {str(path): sha256(path) for path in configs if path.exists()}}


class Shootout:
    def __init__(self, workspace: Path, mise: Path, source: Path, probe: Path, candidate: Path | None = None):
        self.workspace = workspace
        self.mise = mise
        self.source = source
        self.probe = probe
        self.candidate = candidate
        self.readiness_lanes = LANES if candidate is None else (*LANES, *CANDIDATE_LANES)
        self.matched_lanes = LANES[:2] if candidate is None else (*LANES[:2], CANDIDATE_LANES[0])
        self.incomplete: set[str] = set()

    def project(self, name: str, lane: str) -> Project:
        source = self.candidate if lane in CANDIDATE_LANES else self.source
        assert source is not None
        return Project(self.workspace / name / lane, lane, self.mise, source, self.probe)

    def control(
        self, name: str, run: Run, validate: Callable[[str, int], object], *, stream: Literal["stdout", "stderr"] = "stdout",
    ) -> bool:
        result = run.execute()
        row: dict[str, object] = {"control": name, "lane": run.project.lane, **run.spec(), **result}
        try:
            row["outcome"] = validate(result[stream], result["status"])
        except (ValueError, KeyError, OSError, TypeError) as error:
            row["failure"] = str(error)
            self.incomplete.add(name)
        append_json(self.workspace / "controls.jsonl", row)
        return "failure" not in row

    def readiness_control(self, name: str, project: Project, graph: Graph, fixture: Fixture | None) -> bool:
        program = self.probe if fixture is None else project.installed_program(fixture)
        config = project.config.read_text() if fixture is not None and project.is_mise else ""
        command = project.readiness(graph, installed=fixture is not None, markers=True)
        if config:
            project.config.write_text(project.config.read_text() + config)
        ok = self.control(name, Run(command, project),
                          lambda stdout, code: validate_graph(project, graph, stdout, code, program))
        for marker in project.root.glob("mark-*"):
            marker.unlink()
        return ok

    def successful_install(
        self, name: str, run: Run, fixture: Fixture, *, reused: os.stat_result | None = None,
    ) -> bool:
        project = run.project

        def validate(stdout: str, status: int) -> str:
            if status != 0:
                raise ValueError(f"install exited {status}")
            program = project.installed_program(fixture)
            if not project.is_mise and Path(stdout.strip()).resolve() != program.parent.resolve():
                raise ValueError(f"buildlib selected a different directory: {stdout!r}")
            if reused is not None:
                after = program.stat()
                if (reused.st_ino, reused.st_mtime_ns) != (after.st_ino, after.st_mtime_ns):
                    raise ValueError("cache hit replaced the executable")
            return str(program)

        return self.control(name, run, validate)

    def readiness_runs(self, fixture: Fixture) -> dict[str, list[Run]]:
        matrix: dict[str, list[Run]] = {}
        for name, graph in READINESS.items():
            installed = name == "ready-installed"
            runs = matrix[name] = []
            for lane in self.readiness_lanes:
                project = self.project(name, lane)
                selected_fixture = fixture if installed else None
                mise_config = ""
                if installed:
                    install = Run(project.install(fixture, fixture.path, cached=False), project)
                    if not self.successful_install(name, install, fixture):
                        continue
                    if project.is_mise:
                        mise_config = project.config.read_text()
                self.readiness_control(name, project, graph, selected_fixture)
                command = project.readiness(graph, installed=installed, markers=False)
                if mise_config:
                    project.config.write_text(project.config.read_text() + mise_config)
                runs.append(Run(command, project))
        for name, graph in GRAPH_CONTROLS.items():
            for lane in self.matched_lanes:
                if graph.resource and lane == "mise":
                    continue
                self.readiness_control(name, self.project(name, lane), graph, None)
        return matrix

    def rejected_install(self, name: str, fixture: Fixture, incoming: Path, diagnostics: tuple[str, str]) -> None:
        for lane in self.matched_lanes:
            project = self.project(name, lane)
            run = Run(project.install(fixture, incoming, cached=False), project)
            diagnostic = diagnostics[int(project.is_mise)]

            def validate(stderr: str, status: int, project: Project = project, diagnostic: str = diagnostic) -> str:
                usable = [p for p in project.install_root.rglob("*") if p.is_file() and os.access(p, os.X_OK)]
                if status <= 0 or diagnostic not in stderr or usable or list(self.workspace.rglob("archive-escape")):
                    raise ValueError(f"not safely rejected for {diagnostic!r}: exit={status}, executables={usable}")
                if not project.is_mise and any(project.install_root.glob(f"{TOOL}/*")):
                    raise ValueError("buildlib left a staged or published install")
                return diagnostic

            self.control(name, run, validate, stream="stderr")

    def installation_runs(self, tiny: Fixture, large: Fixture, invalid: Fixture) -> dict[str, list[Run]]:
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
        matrix: dict[str, list[Run]] = {}
        for name, fixture, cached in (
            ("installed-cache-hit", tiny, True), ("local-fixture-install-tiny", tiny, False),
            ("local-fixture-install-1mib", large, False),
        ):
            runs = matrix[name] = []
            for lane in self.matched_lanes:
                project = self.project(name, lane)
                command = project.install(fixture, fixture.path, cached=False)
                if not self.successful_install(name, Run(command, project), fixture):
                    continue
                if cached:
                    program = project.installed_program(fixture)
                    before = program.stat()
                    unavailable = fixture.path.with_suffix(".unavailable")
                    fixture.path.rename(unavailable)
                    try:
                        command = project.install(fixture, fixture.path, cached=True)
                        if not self.successful_install(name, Run(command, project), fixture, reused=before):
                            continue
                    finally:
                        unavailable.rename(fixture.path)
                runs.append(Run(command, project, reset=not cached))
        return matrix


class Unscored(TypedDict):
    target: str


class Comparison(Unscored, total=False):
    median_paired_buildlib_over_mise: float
    ratio_ci95: tuple[float, float]
    median_paired_added_ms: float
    lanes: dict[str, dict[str, float]]
    raw_median_paired_buildlib_over_mise: float
    raw_ratio_ci95: tuple[float, float]
    normalized_buildlib_ms: dict[str, float]
    candidate_vs_mise: Comparison


def ratio_ci95(ratios: list[float]) -> tuple[float, float]:
    rng = random.Random(MATRIX_SEED)
    boot = sorted(statistics.median(rng.choices(ratios, k=len(ratios))) for _ in range(10_000))
    return boot[249], boot[9749]


def lane_stats(data: list[int]) -> dict[str, float]:
    ordered = sorted(data)
    median = statistics.median(ordered)
    return {"median_ms": median / 1e6, "p95_ms": ordered[math.ceil(0.95 * len(ordered)) - 1] / 1e6,
            "mad_ms": statistics.median(abs(value - median) for value in ordered) / 1e6}


def comparison(pairs: list[dict[str, int]], buildlib_lane: str = "buildlib") -> Comparison:
    net = [p[buildlib_lane] - p.get(STARTUP_LANE, 0) for p in pairs]
    ratios = [elapsed / p["mise"] for elapsed, p in zip(net, pairs, strict=True)]
    lo, hi = ratio_ci95(ratios)
    result: Comparison = {
        "median_paired_buildlib_over_mise": statistics.median(ratios),
        "ratio_ci95": (lo, hi),
        "median_paired_added_ms": statistics.median(elapsed - p["mise"] for elapsed, p in zip(net, pairs, strict=True)) / 1e6,
        "lanes": {name: lane_stats([p[name] for p in pairs]) for name in pairs[0]},
        "target": "demonstrated" if hi <= 1.25 else "missed" if lo > 1.25 else "inconclusive",
    }
    if STARTUP_LANE in pairs[0]:
        raw = [p[buildlib_lane] / p["mise"] for p in pairs]
        result.update(raw_median_paired_buildlib_over_mise=statistics.median(raw),
                      raw_ratio_ci95=ratio_ci95(raw), normalized_buildlib_ms=lane_stats(net))
    return result


def startup_run(buildlib: Run) -> Run:
    return replace(buildlib, command=(buildlib.command[0], "-c", "pass"), reset=False)


def command_specs(runs: list[Run]) -> dict[str, dict[str, object]]:
    specs = {run.project.lane: run.spec() for run in runs}
    baseline = next((run for run in runs if run.project.lane == "buildlib"), None)
    if baseline is not None:
        specs[STARTUP_LANE] = startup_run(baseline).spec()
    return specs


def measure(shootout: Shootout, matrix: dict[str, list[Run]], samples: int, warmups: int) -> dict[str, Comparison]:
    rng = random.Random(MATRIX_SEED)
    summary: dict[str, Comparison] = {}
    failed_shared_controls = shootout.incomplete - matrix.keys()
    for workload, runs in matrix.items():
        if not runs or workload in shootout.incomplete or failed_shared_controls:
            summary[workload] = {"target": "incomplete"}
            continue
        pairs = []
        valid = True
        baseline = next(run for run in runs if run.project.lane == "buildlib")
        paired_runs = [(run.project.lane, run) for run in runs]
        paired_runs.append((STARTUP_LANE, startup_run(baseline)))
        for block in range(-warmups, samples):
            order = rng.sample(paired_runs, k=len(paired_runs))
            pair = {}
            for position, (lane, run) in enumerate(order):
                result = run.execute()
                append_json(shootout.workspace / "samples.jsonl", {"workload": workload, "block": block,
                            "warmup": block < 0, "position": position, "lane": lane, **result})
                valid &= result["status"] == 0
                pair[lane] = result["elapsed_ns"]
            if block >= 0:
                pairs.append(pair)
        if valid:
            stats = comparison(pairs)
            if shootout.candidate is not None:
                stats["candidate_vs_mise"] = comparison(pairs, CANDIDATE_LANES[0])
            if samples < 30 or warmups < 3:
                stats["target"] = "exploratory"
                if "candidate_vs_mise" in stats:
                    stats["candidate_vs_mise"]["target"] = "exploratory"
            summary[workload] = stats
        else:
            shootout.incomplete.add(workload)
            summary[workload] = {"target": "incomplete"}
    return summary


def prepare_workspace(root: Path) -> Path:
    work = (root / ".work").resolve()
    (work / "tmp").mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix="shootout-", dir=work))


def measure_startup(workspace: Path, ready_one: list[Run], samples: int, warmups: int) -> dict[str, object]:
    buildlib, mise = ready_one[:2]
    startup = startup_run(buildlib)
    runs = {"python": startup, "mise": mise}
    write_json(workspace / "startup-commands.json", {lane: run.spec() for lane, run in runs.items()})
    rng = random.Random(MATRIX_SEED)
    pairs = []
    valid = True
    for block in range(-warmups, samples):
        elapsed = {}
        for position, lane in enumerate(rng.sample(tuple(runs), k=len(runs))):
            result = runs[lane].execute()
            append_json(workspace / "startup-samples.jsonl", {
                "block": block, "warmup": block < 0, "position": position, "lane": lane, **result,
            })
            valid &= result["status"] == 0
            elapsed[lane] = result["elapsed_ns"]
        if block >= 0:
            pairs.append(elapsed)
    if not valid:
        return {"status": "incomplete"}
    headroom = [(1.25 * pair["mise"] - pair["python"]) / 1e6 for pair in pairs]
    return {
        "status": "complete", "median_paired_headroom_ms": statistics.median(headroom),
        "blocks_over_budget": sum(ms < 0 for ms in headroom),
        "lanes": comparison(pairs, "python")["lanes"],
    }


def run(args: argparse.Namespace, isolation: dict[str, object]) -> int:
    mise = args.mise.resolve(strict=True)
    pin = mise_pin(mise)
    source = args.source.resolve(strict=True)
    candidate = args.candidate.resolve(strict=True) if args.candidate is not None else None
    for checkout in (source, candidate):
        if checkout is not None and not (checkout / "src/buildlib/__main__.py").is_file():
            raise ValueError(f"{checkout} is not a buildlib checkout")
    workspace = prepare_workspace(ROOT)
    sys.stdout.write(f"Results: {workspace}\n")
    sys.stdout.flush()
    cc = shutil.which(args.cc)
    if not cc:
        raise ValueError(f"native probe compiler not found: {args.cc}")
    probe = workspace / "probe"
    compile_argv = [cc, "-std=c11", "-O2", "-o", str(probe), str(HERE / "probe.c")]
    compiler_env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "TMPDIR": str(workspace.parent / "tmp")}
    subprocess.run(compile_argv, env=compiler_env, check=True)
    tiny = archive(workspace / "tiny.tar.xz", probe)
    large = archive(workspace / "1mib.tar.xz", probe, large=True)
    invalid = archive(workspace / "invalid.tar.xz", probe, invalid=True)
    shootout = Shootout(workspace, mise, source, probe, candidate)
    matrix = shootout.readiness_runs(tiny) | shootout.installation_runs(tiny, large, invalid)
    pin["banner"] = output(str(mise), "--version")
    cpu = Path("/proc/cpuinfo")
    gate = None if args.controls_only else shutil.which(args.perf_gate)
    write_json(workspace / "provenance.json", {
        "buildlib": revision(source, "src/buildlib/*.py"), "harness": revision(ROOT, "benchmarks/*"),
        **({"candidate": revision(candidate, "src/buildlib/*.py")} if candidate is not None else {}),
        "mise": pin, "python": {"version": sys.version, "build": platform.python_build(),
                                "executable": sys.executable, "sha256": sha256(Path(sys.executable)),
                                "provenance": args.python_provenance},
        "host": {"platform": platform.platform(), "machine": platform.machine(), "libc": platform.libc_ver(),
                 "cpu": cpu.read_text().split("\n\n")[0] if cpu.exists() else output("sysctl", "-n", "machdep.cpu.brand_string"),
                 "logical_cpus": os.cpu_count(), "details": args.host_details},
        "network_guard": isolation, "seed": MATRIX_SEED, "samples": args.samples, "warmups": args.warmups,
        "controls_only": args.controls_only, "startup": args.startup,
        "perf_gate": {"path": gate, "sha256": sha256(Path(gate))} if gate else None,
        "probe": {"argv": compile_argv, "compiler": output(cc, "--version").splitlines()[0], "sha256": sha256(probe)},
        "fixtures": [{"path": str(f.path), "size": f.size, "sha256": f.digest} for f in (tiny, large, invalid)],
        "readiness": {name: asdict(graph) for name, graph in READINESS.items()},
        "scoring": "paired buildlib minus bare Python startup, divided by unadjusted mise",
        "commands": {name: command_specs(runs) for name, runs in matrix.items()},
    })
    failed_shared_controls = shootout.incomplete - matrix.keys()
    summary: dict[str, Comparison]
    startup = None
    if args.controls_only or failed_shared_controls:
        summary = {name: {"target": "incomplete" if failed_shared_controls or name in shootout.incomplete else "not measured"}
                   for name in matrix}
    else:
        if not gate:
            raise ValueError("perf-gate-ready unavailable; controls retained")
        if (status := subprocess.call([gate])) != 0:
            detail = "host busy" if status == 75 else f"perf-gate-ready exited {status}"
            raise ValueError(f"perf gate deferred: {detail}; controls retained")
        summary = measure(shootout, matrix, args.samples, args.warmups)
        if args.startup and "ready-one" not in shootout.incomplete:
            startup = measure_startup(workspace, matrix["ready-one"], args.samples, args.warmups)
        if subprocess.call([gate, "-1"]) != 0:
            write_json(workspace / "discarded-summary.json", summary)
            if startup is not None:
                write_json(workspace / "startup-discarded-summary.json", startup)
            raise ValueError("perf gate deferred: host busy during the measurement; samples retained for diagnosis only")
    if startup is not None:
        write_json(workspace / "startup-summary.json", startup)
        if startup["status"] != "complete":
            shootout.incomplete.add("startup")
    write_json(workspace / "summary.json", {"workloads": summary, "failed_controls": sorted(shootout.incomplete)})
    for name, row in summary.items():
        result = row["target"]
        if "lanes" in row:
            b, m = (row["lanes"][lane]["median_ms"] for lane in LANES[:2])
            net = row["normalized_buildlib_ms"]["median_ms"]
            result += (f": median buildlib {b:.3f} ms raw / {net:.3f} ms net, mise {m:.3f} ms; "
                       f"raw ratio {row['raw_median_paired_buildlib_over_mise']:.3f}, normalized CI {row['ratio_ci95']}")
        emit(f"{name}: {result}")
        if "candidate_vs_mise" in row:
            stats = row["candidate_vs_mise"]
            candidate_ms = stats["lanes"]["candidate"]["median_ms"]
            net = stats["normalized_buildlib_ms"]["median_ms"]
            emit(f"{name} candidate: {stats['target']}: median {candidate_ms:.3f} ms raw / {net:.3f} ms net; "
                 f"raw ratio {stats['raw_median_paired_buildlib_over_mise']:.3f}, normalized CI {stats['ratio_ci95']}")
    if shootout.incomplete:
        emit(f"Incomplete: {', '.join(sorted(shootout.incomplete))}; see controls.jsonl and samples.jsonl")
    return int(bool(shootout.incomplete))


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, epilog="Ctrl-C stops the run and keeps completed observations; rerun in a fresh workspace.",
    )
    parser.add_argument("--mise", type=Path, required=True, help=f"official standalone mise {MISE_TAG} binary")
    parser.add_argument("--source", type=Path, default=ROOT, help="buildlib checkout; defaults to this checkout")
    parser.add_argument("--candidate", type=Path, help="interleave a second buildlib checkout against the same mise lane")
    parser.add_argument("--cc", default="cc", help="native C compiler for the quiet child")
    parser.add_argument("--python-provenance", required=True, help="interpreter distribution and build/release")
    parser.add_argument("--host-details", required=True, help="host virtualization, emulation and loader details")
    parser.add_argument("--samples", type=int, default=30, help="retained pairs per workload (default: 30)")
    parser.add_argument("--warmups", type=int, default=3, help="excluded pairs per workload (default: 3)")
    parser.add_argument("--perf-gate", default="perf-gate-ready", help="path to the host-load gate")
    parser.add_argument("--controls-only", action="store_true", help="run semantic controls without collecting timings")
    parser.add_argument("--startup", action="store_true", help="also pair bare Python startup with mise ready-one")
    args = parser.parse_args()
    if sys.version_info < MINIMUM_PYTHON:
        parser.error("requires Python 3.15 or later")
    if args.samples < 1 or args.warmups < 0:
        parser.error("need positive samples and non-negative warmups")
    if args.controls_only and args.startup:
        parser.error("--startup requires timing (omit --controls-only)")
    encoded = os.environ.pop("SHOOTOUT_GUARD", "")
    try:
        if encoded:
            return run(args, guard.verify(encoded))
        return guard.enter(sys.argv)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.stderr.write(f"shootout: {error}\n")
        return 1
    except KeyboardInterrupt:
        if encoded:
            sys.stderr.write("shootout: interrupted; completed observations retained\n")
        signal.signal(signal.SIGINT, signal.SIG_DFL)
        os.kill(os.getpid(), signal.SIGINT)
        raise


if __name__ == "__main__":
    sys.exit(main())

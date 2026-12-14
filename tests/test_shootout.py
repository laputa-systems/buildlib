import argparse
import json
import runpy
import socket
import subprocess
import sys
from pathlib import Path

import pytest

BENCHMARKS = Path(__file__).resolve().parents[1] / "benchmarks"


def test_shootout_workspace_uses_physical_path(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    work = tmp_path / "scratch"
    work.mkdir()
    (tmp_path / ".work").symlink_to(work, target_is_directory=True)
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    prepare_workspace = runpy.run_path(str(BENCHMARKS / "shootout.py"))["prepare_workspace"]

    workspace = prepare_workspace(tmp_path)

    assert workspace.parent == work.resolve()
    assert (workspace.parent / "tmp").is_dir()


def test_shootout_cache_removal_reports_failure_and_continues(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    archive = tmp_path / "fixture.tar.xz"
    archive.write_bytes(b"fixture")
    payload = b"probe"
    fixture = code["Fixture"](archive, "a" * 64, archive.stat().st_size, {"rg": (payload, 0o755)})
    shootout = code["Shootout"](tmp_path, tmp_path / "mise", tmp_path, tmp_path / "probe")
    monkeypatch.setattr(shootout, "rejected_install", lambda *args: None)

    def execute(run):
        project = run.project
        if project.is_mise:
            backend = project.install_root / "http-rg"
            install = backend / "1.0.0"
        else:
            install = project.install_root / "rg" / fixture.digest
        program = install / "rg"
        if not archive.exists():
            program.unlink()
        else:
            install.mkdir(parents=True)
            if project.is_mise:
                (backend / ".mise.backend.toml").touch()
                for alias in ("1", "1.0", "latest"):
                    (backend / alias).symlink_to(install.name)
            program.write_bytes(payload)
            program.chmod(0o755)
        return {"elapsed_ns": 1, "status": 0, "stdout": str(install), "stderr": ""}

    monkeypatch.setattr(code["Run"], "execute", execute)

    matrix = shootout.installation_runs(fixture, fixture, fixture)

    assert archive.read_bytes() == b"fixture"
    assert shootout.incomplete == {"installed-cache-hit"}
    assert len(matrix["local-fixture-install-1mib"]) == 2
    rows = [json.loads(line) for line in (tmp_path / "controls.jsonl").read_text().splitlines()]
    assert {row["lane"] for row in rows if "failure" in row} == {"buildlib", "mise"}


def test_shootout_guard_rejects_reachable_host_canary():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        port = str(listener.getsockname()[1])
        result = subprocess.run(
            [sys.executable, str(BENCHMARKS / "guard.py"), "", port],
            check=False, capture_output=True, text=True, timeout=5,
        )
    assert result.returncode != 0
    assert "network guard allowed connection to the host canary" in result.stderr


def test_xsh_registry_preserves_historical_rows_and_marks_scope(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    registry = runpy.run_path(str(BENCHMARKS / "selection.py"))
    previous = registry["REGISTRY"]
    expanded = registry["XSH_REGISTRY"]
    assert len(previous) == 50
    assert expanded.keys() - previous.keys() == {
        "reconcile-library-j1", "reconcile-library-j4", "reconcile-noop-j1", "reconcile-noop-j4",
        "toolset-resolve", "toolset-install-warm", "cache-key", "large-install",
    }
    rows = registry["describe"](tuple(expanded), xsh=True)
    assert rows["ready-one"]["required_lanes"] == ("buildlib", "xsh", "mise")
    assert rows["ready-one"]["contenders"]["xsh"] == "supported"
    assert rows["reconcile-library-j4"]["required_lanes"] == ("buildlib", "xsh")
    assert rows["reconcile-library-j4"]["contenders"]["xsh"] == "supported"
    assert rows["reconcile-library-j4"]["contenders"]["buildlib"] == "supported"
    assert rows["ready-closure-j4"]["contenders"]["xsh"] == "supported"
    assert rows["ready-closure-j4"]["required_lanes"] == ("buildlib", "xsh")
    assert rows["toolset-resolve"]["required_lanes"] == ("buildlib", "xsh", "mise")
    assert rows["cache-key"]["required_lanes"] == ("buildlib", "xsh")
    assert rows["installed-cache-hit"]["contenders"]["xsh"] == "supported"
    assert rows["installed-cache-hit"]["required_lanes"] == ("buildlib", "xsh", "mise")
    assert sum(row["contenders"]["xsh"] == "outside the scoped port" for row in rows.values()) == 37


@pytest.mark.parametrize("candidate", [False, True])
def test_xsh_preflight_rejects_unsupported_rows_and_python_pairing(candidate: bool):
    args = ["--candidate", "."] if candidate else ["--workloads", "binary-tree"]
    result = subprocess.run([
        sys.executable, str(BENCHMARKS / "shootout.py"), "--xsh", "xsh", "--xsh-source", ".",
        "--xsh-provenance", "runtime.json", "--dry-run", *args,
    ], capture_output=True, text=True, check=False, timeout=5)

    assert result.returncode == 2
    assert ("cannot use Python pairing options" if candidate else "workloads without XSH support") in result.stderr


def test_xsh_admission_rejects_wrong_runtime_and_import(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    module = runpy.run_path(str(BENCHMARKS / "xsh_product.py"))
    runtime = tmp_path / "runtime.json"
    binary = Path(sys.executable).resolve()
    probe = tmp_path / "probe"
    digest = module["sha256"](binary)
    record = {"source": "0" * 40, "build": "test", "target": "test", "linkage": "test", "patch": None,
              "sha256": {"xsh": digest, "xsht": digest}}
    runtime.write_text(json.dumps(record))
    with pytest.raises(ValueError, match="pinned runtime source"):
        module["runtime_identity"](binary, runtime)
    (shipped,) = module["shipped_sources"]()
    record["source"] = shipped
    runtime.write_text(json.dumps(record))
    assert module["runtime_identity"](binary, runtime)["source"] == shipped
    record["source"] = module["pinned_source"]()
    record["sha256"]["xsh"] = "0" * 64
    runtime.write_text(json.dumps(record))
    with pytest.raises(ValueError, match="pinned xsh product digest"):
        module["runtime_identity"](binary, runtime)

    entry = tmp_path / "buildlib.xsh"
    imported = tmp_path / "readiness.xsh"
    wrong = tmp_path / "different.xsh"
    for path in (entry, imported, wrong):
        path.touch()
    product = module["Product"](binary, tmp_path, {}, {
        entry.name: module["sha256"](entry), imported.name: module["sha256"](imported),
    }, module["Tracer"](Path("strace"), interposer=False))
    trace = tmp_path / "launch.strace"
    trace.write_text(f'1 execve("{binary}", [], []) = 0\n'
                     f'1 open("{entry}", O_RDONLY) = 3\n'
                     f'1 openat(AT_FDCWD, "{wrong}", O_RDONLY) = 4\n'
                     f'2 execve("/bin/sh", [], []) = 0\n2 execve("{probe}", [], []) = 0\n')
    with pytest.raises(ValueError, match="different source closure"):
        product.verify_trace(trace, tmp_path, probe)


def test_macos_launch_observer_checks_closure_and_chain(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    module = runpy.run_path(str(BENCHMARKS / "xsh_product.py"))
    binary = Path(sys.executable).resolve()
    entry = tmp_path / "buildlib.xsh"
    entry.touch()
    product = module["Product"](binary, tmp_path, {}, {entry.name: module["sha256"](entry)},
                                module["Tracer"](tmp_path / "launch_trace.dylib", interposer=True))
    trace = tmp_path / "launch.trace"
    lines = [f"image {binary}", f"open {entry}", f"open {entry}", "open /etc/hosts",
             "exec /usr/local/bin/sh", "exec-failed /usr/local/bin/sh", "exec /bin/sh"]
    trace.write_text("\n".join(lines) + "\n")
    result = product.verify_trace(trace, tmp_path, tmp_path / "probe")
    assert result["exec"] == [str(binary), "/bin/sh"]
    assert "SIP" in result["unobserved"]

    trace.write_text("\n".join([*lines, f"image {binary}"]) + "\n")
    with pytest.raises(ValueError, match="different process chain"):
        product.verify_trace(trace, tmp_path, tmp_path / "probe")
    trace.write_text("\n".join([*lines, f"spawn {binary}", f"image {binary}"]) + "\n")
    with pytest.raises(ValueError, match="different process chain"):
        product.verify_trace(trace, tmp_path, tmp_path / "probe")
    trace.write_text("\n".join([*lines, f"open {tmp_path / 'other.xsh'}"]).replace(f"open {entry}", "open /etc/hosts") + "\n")
    (tmp_path / "other.xsh").touch()
    with pytest.raises(ValueError, match="different source closure"):
        product.verify_trace(trace, tmp_path, tmp_path / "probe")


def test_shootout_scores_median_of_paired_ratios(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    compare = runpy.run_path(str(BENCHMARKS / "shootout.py"))["comparison"]
    pairs = [
        {"buildlib": 110, "mise": 100},
        {"buildlib": 200, "mise": 200},
        {"buildlib": 390, "mise": 300},
    ]
    result = compare(pairs)
    assert result["median_paired_buildlib_over_mise"] == 1.10
    assert result["ratio_ci95"] == (1.0, 1.30)
    assert result["target"] == "inconclusive"
    assert compare([{"buildlib": 125, "mise": 100}])["target"] == "demonstrated"
    assert compare([{"buildlib": 126, "mise": 100}])["target"] == "missed"


@pytest.mark.parametrize("failed_lane", [None, "candidate", "python-startup"])
def test_shootout_interleaves_candidate_with_baseline_and_mise(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, failed_lane: str | None,
):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    baseline, candidate = tmp_path / "baseline", tmp_path / "candidate"
    shootout = code["Shootout"](tmp_path, tmp_path / "mise", baseline, tmp_path / "probe", candidate)
    workload = "ready-one"
    graph = code["READINESS"][workload]
    durations = {"buildlib": 200, "candidate": 120, "mise": 100, "buildlib-direct": 190, "candidate-direct": 110,
                 "python-startup": 14}

    def execute(run):
        lane = "python-startup" if run.command == (sys.executable, "-c", "pass") else run.project.lane
        return {"elapsed_ns": durations[lane], "status": int(lane == failed_lane), "stdout": "", "stderr": ""}

    monkeypatch.setattr(code["Run"], "execute", execute)
    runs = {}
    for lane in shootout.readiness_lanes:
        project = shootout.project(workload, lane)
        runs[lane] = code["Run"](project.readiness(graph, installed=False, markers=False), project)
    assert runs["buildlib"].project.env["PYTHONPATH"] == str(baseline / "src")
    assert runs["candidate"].project.env["PYTHONPATH"] == str(candidate / "src")
    for lane in ("buildlib", "candidate"):
        assert '"/bin/sh", "-c"' in runs[lane].project.config.read_text()
        assert '"/bin/sh", "-c"' not in runs[f"{lane}-direct"].project.config.read_text()

    result = code["measure"](shootout, {workload: list(runs.values())}, 2, 1)[workload]

    rows = [json.loads(line) for line in (tmp_path / "samples.jsonl").read_text().splitlines()]
    for block in (-1, 0, 1):
        block_rows = [row for row in rows if row["block"] == block]
        assert [row["position"] for row in block_rows] == list(range(6))
        assert {row["lane"] for row in block_rows} == durations.keys()
    if failed_lane:
        assert result == {"target": "incomplete"}
        assert shootout.incomplete == {workload}
    else:
        assert result["raw_median_paired_buildlib_over_mise"] == 2
        assert result["median_paired_buildlib_over_mise"] == 1.86
        assert result["candidate_vs_mise"]["raw_median_paired_buildlib_over_mise"] == 1.2
        assert result["candidate_vs_mise"]["median_paired_buildlib_over_mise"] == 1.06
        assert result["candidate_vs_mise"]["target"] == "exploratory"


def test_shootout_scores_target_after_subtracting_startup_within_each_pair(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    compare = runpy.run_path(str(BENCHMARKS / "shootout.py"))["comparison"]
    result = compare([
        {"buildlib": 155_000_000, "mise": 100_000_000, "python-startup": 30_000_000},
        {"buildlib": 80_000_000, "mise": 50_000_000, "python-startup": 20_000_000},
    ])
    assert result["raw_ratio_ci95"] == (1.55, 1.60)
    assert result["ratio_ci95"] == (1.2, 1.25)
    assert result["target"] == "demonstrated"
    assert result["lanes"]["buildlib"]["median_ms"] == 117.5
    assert result["normalized_buildlib_ms"]["median_ms"] == 92.5


@pytest.mark.parametrize("invalid_lanes", [(), ("buildlib",), ("buildlib", "mise", "buildlib")])
def test_shootout_does_not_time_missing_or_duplicate_lanes(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, invalid_lanes: tuple[str, ...],
):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    shootout = code["Shootout"](tmp_path, tmp_path / "mise", tmp_path, tmp_path / "probe")
    by_lane = {lane: code["Run"](("unused",), shootout.project("ready-one", lane)) for lane in set(invalid_lanes)}
    runs = [by_lane[lane] for lane in invalid_lanes]

    summary = code["measure"](shootout, {"ready-one": runs}, 30, 3)

    assert summary["ready-one"]["target"] == "incomplete"
    assert "expected lanes" in summary["ready-one"]["failure"]
    assert shootout.incomplete == {"ready-one"}
    assert not (tmp_path / "samples.jsonl").exists()


@pytest.mark.parametrize("bad_report", ["{", "duplicate", "missing"])
def test_shootout_rejects_exit_zero_wrong_readiness(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, bad_report: str,
):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    shootout = code["Shootout"](tmp_path, tmp_path / "mise", tmp_path, tmp_path / "probe")
    monkeypatch.setattr(shootout, "readiness_control", lambda *args: True)
    runs = shootout.readiness_runs(None, ("ready-one",))["ready-one"]

    def execute(run):
        row = {"name": "one", "state": "passed"}
        if run.project.is_mise:
            report = {"checks": [{"name": "one", "status": "pass", "source": str(run.project.config)}], "errors": []}
        else:
            report = {"results": [row], "ready": True, "target": {"cwd": str(run.project.root)},
                      "profile": "dev", "operation": "check"}
        stdout = "" if run.command == (sys.executable, "-c", "pass") else json.dumps(report)
        if run.project.lane == "buildlib-direct":
            stdout = "{" if bad_report == "{" else json.dumps({**report, "results": [row, row] if bad_report == "duplicate" else []})
        return {"elapsed_ns": 1, "status": 0, "stdout": stdout, "stderr": ""}

    monkeypatch.setattr(code["Run"], "execute", execute)
    result = code["measure"](shootout, {"ready-one": runs}, 1, 1)
    rows = [json.loads(line) for line in (tmp_path / "samples.jsonl").read_text().splitlines()]
    assert result == {"ready-one": {"target": "incomplete"}}
    assert len(rows) == 8
    assert {row["warmup"] for row in rows if "failure" in row["validation"]} == {True, False}
    assert {row["lane"] for row in rows if "failure" in row["validation"]} == {"buildlib-direct"}


def test_install_oracle_rejects_damaged_payload(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    project = code["Project"](tmp_path / "lane", "buildlib", tmp_path / "mise", tmp_path, tmp_path / "probe")
    fixture = code["Fixture"](tmp_path / "archive", "a" * 64, 5, {"rg": (b"probe", 0o755)})
    install = project.install_root / "rg" / fixture.digest
    install.mkdir(parents=True)
    program = install / "rg"
    program.write_bytes(b"probe")
    program.chmod(0o755)
    assert code["install_oracle"](project, fixture, None, str(install), 0) == str(program)
    leftover = install.parent / "staging"
    leftover.mkdir()
    with pytest.raises(ValueError, match="left a staged"):
        code["install_oracle"](project, fixture, None, str(install), 0)
    leftover.rmdir()
    program.write_bytes(b"corrupt")
    with pytest.raises(ValueError, match="wrong installed bytes"):
        code["install_oracle"](project, fixture, None, str(install), 0)


def test_lane_rejects_forged_success_after_timeout(tmp_path: Path):
    process = runpy.run_path(str(BENCHMARKS / "lane_process.py"))
    registry = tmp_path / "sessions"
    command = (
        sys.executable, "-c",
        "import os, signal, sys\n"
        "if os.fork() == 0:\n"
        "    os.setsid()\n"
        "    with open(sys.argv[1], 'w') as stream:\n"
        "        print(os.getpid(), os.getsid(0), file=stream)\n"
        "    signal.pause()\n"
        "print('success', flush=True)\n",
        str(registry),
    )

    row = process["execute"](command, tmp_path, {}, registry, timeout=1)

    assert row["stdout"] == "success\n"
    assert row["process_failure"] == "timeout (1 s)"
    assert "cleanup_failure" not in row
    assert registry.is_file()
    assert not process["live_owned_groups"]({int(registry.read_text().split()[1])}, 1)


def test_lane_bounds_combined_output(tmp_path: Path):
    process = runpy.run_path(str(BENCHMARKS / "lane_process.py"))
    row = process["execute"](
        (sys.executable, "-c", "import os; os.write(1, b'a' * 63); os.write(2, b'b' * 63)"),
        tmp_path, {}, tmp_path / "sessions", limit=64,
    )
    assert row["process_failure"] == "lane exceeded captured output limit"
    assert len(row["stdout"]) + len(row["stderr"]) <= 64


def test_lane_usage_counts_reaped_descendants(tmp_path: Path):
    process = runpy.run_path(str(BENCHMARKS / "lane_process.py"))
    burn = f"{sys.executable} -c 'import time; end = time.process_time() + 0.2\nwhile time.process_time() < end: pass'"
    row = process["execute"](("/bin/sh", "-c", f"{burn}; {burn}"), tmp_path, {}, tmp_path / "sessions")
    assert row["status"] == 0
    assert row["usage"]["user_ns"] + row["usage"]["system_ns"] >= 400_000_000


def test_lane_usage_reports_own_peak_rss(tmp_path: Path):
    process = runpy.run_path(str(BENCHMARKS / "lane_process.py"))
    row = process["execute"]((sys.executable, "-c", "block = bytearray(96 * 2**20)"), tmp_path, {}, tmp_path / "sessions")
    assert row["status"] == 0
    assert row["usage"]["maxrss_bytes"] >= 96 * 2**20


def test_lane_without_exit_has_no_usage(tmp_path: Path):
    process = runpy.run_path(str(BENCHMARKS / "lane_process.py"))
    row = process["execute"]((sys.executable, "-c", "import time; time.sleep(5)"), tmp_path, {}, tmp_path / "sessions",
                             timeout=0.2)
    assert row["process_failure"] == "timeout (0.2 s)"
    assert "usage" not in row


@pytest.mark.parametrize("names", ["", "ready-one,", "made-up", ","])
def test_selection_refuses_invalid_names(names: str):
    root = BENCHMARKS.parent
    result = subprocess.run(
        (sys.executable, str(BENCHMARKS / "shootout.py"), "--dry-run", "--workloads", names),
        cwd=root, capture_output=True, text=True, check=False,
    )
    assert result.returncode == 2
    assert "unknown workload or area" in result.stderr
    assert not result.stdout


def test_source_preflight_refuses_wrong_import(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    real = BENCHMARKS.parent
    env = {"PYTHONPATH": str(real / "src")}
    assert code["source_import"](real, tmp_path, env, tmp_path / "sessions")[0] == str(real / "src/buildlib/__init__.py")
    with pytest.raises(ValueError, match="wrong buildlib import"):
        code["source_import"](tmp_path, tmp_path, env, tmp_path / "sessions")


def test_a_a_source_requires_label(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    root = BENCHMARKS.parent
    args = argparse.Namespace(source=root, baseline_source=root, candidate=None, allow_aa=False)
    with pytest.raises(ValueError, match="same runtime tree"):
        code["comparison_sources"](args)
    args.allow_aa = True
    assert code["comparison_sources"](args) == (root, root, "A/A")


@pytest.mark.parametrize(("load", "expected"), [(0.5, "valid"), (2.0, "busy"), (float("nan"), "unavailable")])
def test_local_gate_uses_allocated_cpus(monkeypatch: pytest.MonkeyPatch, load: float, expected: str):
    gate = runpy.run_path(str(BENCHMARKS / "host_gate.py"))
    monkeypatch.setattr(gate["os"], "getloadavg", lambda: (load, 0, 0))
    monkeypatch.setattr(gate["os"], "process_cpu_count", lambda: 8)
    monkeypatch.setitem(gate["observe"].__globals__, "linux_quota", lambda: 1)

    evidence = gate["observe"]("linux", None)
    assert evidence["status"] == expected
    if expected != "unavailable":
        assert evidence["allocated_cpus"] == 1

import hashlib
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
        install = project.install_root / "rg" / fixture.digest
        program = install / "rg"
        if not archive.exists():
            program.unlink()
        else:
            install.mkdir(parents=True)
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


@pytest.mark.parametrize("status", [0, 1])
def test_startup_budget_keeps_separate_paired_samples(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, status: int):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    code = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    shootout = code["Shootout"](tmp_path, tmp_path / "mise", tmp_path, tmp_path / "probe")
    graph = code["READINESS"]["ready-one"]
    runs = []
    for lane in shootout.readiness_lanes:
        project = shootout.project("ready-one", lane)
        runs.append(code["Run"](project.readiness(graph, installed=False, markers=False), project))

    def execute(run):
        if run.project.lane == "buildlib":
            assert run.command == (sys.executable, "-c", "pass")
            elapsed = 1_100_000
        else:
            assert run.project.lane == "mise"
            assert run.command == runs[1].command
            elapsed = 1_000_000
        return {"elapsed_ns": elapsed, "status": status, "stdout": "", "stderr": ""}

    monkeypatch.setattr(code["Run"], "execute", execute)
    result = code["measure_startup"](tmp_path, runs, 2, 1)

    rows = [json.loads(line) for line in (tmp_path / "startup-samples.jsonl").read_text().splitlines()]
    assert len(rows) == 6
    for block in (-1, 0, 1):
        pair = [row for row in rows if row["block"] == block]
        assert [row["position"] for row in pair] == [0, 1]
        assert {row["lane"] for row in pair} == {"python", "mise"}
        assert all(row["warmup"] == (block < 0) and row["status"] == status for row in pair)
    assert not (tmp_path / "samples.jsonl").exists()
    if status:
        assert result == {"status": "incomplete"}
    else:
        assert result["status"] == "complete"
        assert result["median_paired_headroom_ms"] == 0.15
        assert result["blocks_over_budget"] == 0


def test_ci_asset_cache_checks_digest(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    acquire = runpy.run_path(str(BENCHMARKS / "ci.py"))["acquire"]
    upstream, cached = tmp_path / "upstream", tmp_path / "cached"
    upstream.write_bytes(b"pinned")
    digest = hashlib.sha256(b"pinned").hexdigest()
    cached.write_bytes(b"corrupt")

    acquire(upstream.as_uri(), cached, digest)
    assert cached.read_bytes() == b"pinned"
    upstream.write_bytes(b"not pinned")
    acquire(upstream.as_uri(), cached, digest)
    cached.unlink()
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        acquire(upstream.as_uri(), cached, digest)
    assert not cached.exists()

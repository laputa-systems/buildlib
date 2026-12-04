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

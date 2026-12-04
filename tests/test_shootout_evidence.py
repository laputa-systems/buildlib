import json
import runpy
import subprocess
from pathlib import Path
from typing import NoReturn

import pytest

BENCHMARKS = Path(__file__).resolve().parents[1] / "benchmarks"
RESULTS = BENCHMARKS / "results"


def test_all_retained_workloads_replay_offline(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    harness = runpy.run_path(str(BENCHMARKS / "shootout.py"))
    selection = runpy.run_path(str(BENCHMARKS / "selection.py"))

    def no_process(*args: object, **kwargs: object) -> NoReturn:
        pytest.fail(f"evidence replay launched a process: {args!r} {kwargs!r}")

    monkeypatch.setattr(subprocess, "Popen", no_process)
    catalog = json.loads((RESULTS / "registry.json").read_bytes())["workloads"]
    assert catalog == json.loads(json.dumps(selection["describe"](tuple(selection["REGISTRY"]))))
    covered = set()
    xsh_only = set()
    bundles = sorted(path.parent for path in RESULTS.glob("*/SHA256SUMS"))
    assert {bundle.name for bundle in bundles} >= {"x4-scenario-macos", "x4-pre-optimization-macos"}
    for bundle in bundles:
        result = harness["evidence"].replay(bundle, harness["score_pairs"])
        assert result["failed_controls"] == []
        assert result["workloads"]
        if bundle.name != "p2-vm":
            rows = result["workloads"].keys()
            covered.update(rows & catalog.keys())
            if result.get("comparison_kind") == "xsh-raw":
                xsh_only.update(rows - catalog.keys())
            else:
                assert rows <= catalog.keys()
    assert covered == catalog.keys()
    assert xsh_only == selection["XSH_REGISTRY"].keys() - catalog.keys()


def test_checksum_checked_before_replay(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    module = runpy.run_path(str(BENCHMARKS / "evidence.py"))
    (tmp_path / "SHA256SUMS").write_text("0  summary.json\n")
    (tmp_path / "summary.json").write_text("{}\n")
    with pytest.raises(ValueError, match=r"checksum mismatch: summary\.json"):
        module["replay"](tmp_path, lambda *args, **kwargs: pytest.fail("scored corrupt evidence"))


def test_new_scoring_reports_raw_baseline_delta_separately(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    score = runpy.run_path(str(BENCHMARKS / "shootout.py"))["score_pairs"]
    pair = {"buildlib": 80_000_000, "candidate": 90_000_000, "mise": 16_000_000, "python-startup": 12_000_000}
    summary = score("ready-one", [pair] * 30, exploratory=False)
    assert summary["candidate_vs_baseline_outcome"] == "regression"
    assert summary["median_paired_candidate_minus_baseline_ms"] == 10
    assert summary["median_paired_candidate_over_baseline"] == 1.125
    assert summary["candidate_vs_mise"]["target"] == "missed"


def test_xsh_raw_scoring_requires_exact_lanes_and_never_subtracts_startup(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    score = runpy.run_path(str(BENCHMARKS / "shootout.py"))["score_pairs"]
    pair = {"buildlib": 80_000_000, "xsh": 18_000_000, "mise": 16_000_000}
    summary = score("ready-one", [pair] * 30, exploratory=False, xsh=True)
    assert summary["xsh_over_buildlib"]["median"] == 0.225
    assert summary["xsh_over_mise"]["median"] == 1.125
    assert summary["xsh_over_mise"]["added_ms"] == 2
    assert summary["target"] == "met"
    for malformed in ({"buildlib": 80, "xsh": 18}, pair | {"python-startup": 12}):
        with pytest.raises(ValueError, match="wrong raw XSH lane set"):
            score("ready-one", [malformed], exploratory=False, xsh=True)

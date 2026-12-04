import importlib
import json
import tomllib
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def modules(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(ROOT / "benchmarks"))
    return tuple(vars(importlib.import_module(name)) for name in ("readiness_matrix", "native_evidence", "selection"))


def test_layered_and_closure_use_the_same_dependencies(modules, tmp_path: Path):
    matrix, _, selection = modules
    graph = matrix["LAYERED"]["ready-layered-j4"]
    project = matrix["Project"](tmp_path / "project", "buildlib", None, ROOT, tmp_path / "probe")
    matrix["configure"](project, graph, closure=True)
    config = tomllib.loads(project.config.read_text())
    leaves = config["profiles"]["dev"]["checks"]
    assert set(leaves) == {f"leaf-{index}" for index in range(8)}
    seen: set[str] = set()
    while leaves:
        name = leaves.pop()
        if name not in seen:
            seen.add(name)
            leaves.extend(config["checks"][name]["needs"])
    assert seen == graph.nodes.keys()
    assert len(config["checks"].keys() - seen) == 208
    assert "ready-layered-j4" in selection["MATCHED"]
    assert "ready-closure-j4" in selection["BUILD_LIB_ONLY"]


def test_missing_or_altered_native_evidence_is_rejected(modules, tmp_path: Path):
    _, native, _ = modules
    project = native["Project"](tmp_path / "project", "buildlib", None, ROOT, tmp_path / "probe")
    _, evidence = native["configure"](project, "48k", 4)
    assert (project.root / "native-0.json").stat().st_size == 48 * 1024
    assert len(evidence["native-0"]["checks"]) == 64
    report = {"ready": True, "profile": "dev", "operation": "check", "target": {"cwd": str(project.root)},
              "results": [{"name": name, "state": "passed", "native": evidence.get(name),
                           "evidence": "local passed"} for name in native["NODES"]]}
    native["validate"](project, evidence, 4, json.dumps(report), 0)
    report["results"][0]["native"] = None
    with pytest.raises(ValueError, match="missing, changed, or unexpected native evidence"):
        native["validate"](project, evidence, 4, json.dumps(report), 0)

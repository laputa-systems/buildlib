import importlib
import json
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def workloads(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(ROOT / "benchmarks"))
    return tuple(vars(importlib.import_module(name)) for name in ("binary_fixtures", "binary_driver", "shootout"))


def test_binary_tree_detects_normalization_error_and_mutation(workloads, tmp_path: Path):
    fixtures, driver, harness = workloads
    expected, files, links = fixtures["create_tree"](tmp_path, reduced=True)
    assert len(files) == 64
    scan = driver["scan"](tmp_path, audit=True)
    oracle = harness["binary_tree_oracle"]
    assert oracle(tmp_path, expected, files, links, json.dumps(scan), 0) == {"elf": 8, "macho": 8}
    elf = next(iter(scan["elf"].values()))
    original = elf["sha256"]
    elf["sha256"] = "0" * 64
    with pytest.raises(ValueError, match="wrong binary discoveries"):
        oracle(tmp_path, expected, files, links, json.dumps(scan), 0)
    elf["sha256"] = original
    first_path = tmp_path / next(iter(files))
    first_path.write_bytes(b"mutated")
    with pytest.raises(ValueError, match="source tree was modified"):
        oracle(tmp_path, expected, files, links, json.dumps(scan), 0)

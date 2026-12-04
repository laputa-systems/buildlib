import importlib
import json
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture(scope="module")
def driver(tmp_path_factory: pytest.TempPathFactory):
    with pytest.MonkeyPatch.context() as patch:
        patch.syspath_prepend(str(ROOT / "benchmarks"))
        prepare_fixtures = importlib.import_module("prepare_fixtures")
        prepare_repeat = importlib.import_module("prepare_repeat")
        root = tmp_path_factory.mktemp("prepare")
        probe = root / "probe"
        probe.write_bytes(b"fixture executable")
        fixtures = vars(prepare_fixtures)["create_fixtures"](root / "fixtures", probe, reduced=True)
        yield prepare_repeat, fixtures, probe


@pytest.mark.parametrize(("shape", "state", "initial_requests"), [
    ("loop", "cold", 25), ("session", "warm", 0), ("loop", "sources-only", 5),
    ("session", "partial", 8), ("loop", "changed-source", 1),
    ("session", "changed-tool", 1), ("loop", "target-switch", 13),
])
def test_repeated_preparation(driver, tmp_path: Path, shape: str, state: str, initial_requests: int):
    module, fixtures, probe = driver
    project = vars(module)["Project"](tmp_path / "project", "buildlib", None, ROOT, probe)
    preparation = vars(module)["Preparation"](project, fixtures, state, shape)
    preparation.setup_template()

    def invoke(command):
        return subprocess.run(command, cwd=project.root, env=project.env, capture_output=True, text=True, timeout=30, check=True)

    invoke(preparation.command(setup=True))
    preparation.reset()
    result = invoke(preparation.command(audit=True))
    preparation.validate(result.stdout, result.returncode, audit=True)
    receipts = preparation.root / "receipts"
    assert [len(json.loads((receipts / f"audit-{n}.json").read_bytes())["requests"]) for n in range(1, 5)] == [
        initial_requests, 0, 0, 0,
    ]
    (receipts / "4.json").unlink()
    with pytest.raises(ValueError, match="receipt inventory"):
        preparation.validate(result.stdout, result.returncode, audit=True)

import importlib
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def inputs(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(ROOT / "benchmarks"))
    return vars(importlib.import_module("input_fixtures"))


def invoke(command, root: Path):
    return subprocess.run(command, cwd=root, capture_output=True, text=True, timeout=30, check=False)


def test_catalog_receipt_and_late_rejections(tmp_path: Path, inputs):
    path = tmp_path / "catalog.json"
    expected = inputs["create_catalog"](path, 32)
    command = inputs["command"]("lock", path, "--target", inputs["TARGET"])
    result = invoke(command, tmp_path)
    assert inputs["validate_catalog"](expected, path, result.stdout, result.returncode)["lookups"] == 64
    for variant, error in inputs["CATALOG_FAILURES"].items():
        inputs["create_catalog"](path, 32, variant)
        result = invoke(command, tmp_path)
        assert inputs["rejection"]("LockError", error, result.stderr, result.returncode) == "LockError"


@pytest.mark.parametrize(("state", "requests"), [("warm", 0), ("corrupt", 4), ("changed", 1), ("fallback", 28)])
def test_fetch_repair_and_retained_identity(tmp_path: Path, inputs, state: str, requests: int):
    objects, alternate = inputs["create_objects"](tmp_path / "objects", reduced=True)
    fixture = inputs["FetchState"](tmp_path, objects, alternate, state)
    fixture.reset()
    result = invoke(inputs["command"]("fetch", tmp_path, "--audit"), tmp_path)
    evidence = fixture.validate(result.stdout, result.returncode, audit=True)
    assert len(evidence["requests"]) == requests
    if state == "warm":
        assert sum(size for _, size in evidence["verified"]) == evidence["payload_bytes"]
        assert evidence["transported_bytes"] == 0
        path = fixture.destination / objects[0].name
        data = path.read_bytes()
        path.unlink()
        path.write_bytes(data)
        with pytest.raises(ValueError, match="publication changed"):
            fixture.validate(result.stdout, result.returncode, audit=True)


@pytest.mark.parametrize("variant", ["wrong-mirrors", "oversized", "symlink", "interrupt"])
def test_failed_fetch_does_not_publish(tmp_path: Path, inputs, variant: str):
    objects, _ = inputs["create_objects"](tmp_path / "objects", reduced=True)
    path, expected, before = inputs["failed_fetch"](tmp_path, objects[0], variant)
    flags = ["--interrupt"] if variant == "interrupt" else []
    result = invoke(inputs["command"]("fetch", tmp_path, *flags), tmp_path)
    inputs["validate_failed_fetch"](path, expected, before, variant, result.stderr, result.returncode)


@pytest.mark.parametrize("state", ["partial", "changed", "kache", "removed-mode", "traversal", "second-asset"])
def test_layouts_use_real_install_and_cache_checks(tmp_path: Path, inputs, state: str):
    module = vars(importlib.import_module("install_layouts"))
    probe = tmp_path / "probe"
    probe.write_bytes(b"fixture executable")
    project = module["Project"](tmp_path / "project", "buildlib", None, ROOT, probe)
    assets = module["create_layouts"](tmp_path / "assets", probe, reduced=True)
    fixture = module["InstallState"](project, assets, state)
    if fixture.initial_count:
        fixture.configure(setup=True)
        run = invoke(fixture.command(setup=True), project.root)
        fixture.validate_setup(run.stdout, run.returncode)
        fixture.configure()
    fixture.reset()
    if state in module["FAILURES"]:
        before = fixture.poison_cache() if fixture.initial_count else {}
        run = invoke(fixture.command(cached=bool(fixture.initial_count)), project.root)
        fixture.rejected(before, run.stderr, run.returncode)
    else:
        run = invoke(fixture.command(), project.root)
        assert fixture.validate(run.stdout, run.returncode)["tools"]

import importlib
import sys
from pathlib import Path
from types import ModuleType

import pytest

BENCHMARKS = Path(__file__).resolve().parents[1] / "benchmarks"


@pytest.fixture
def xsh_check(monkeypatch: pytest.MonkeyPatch) -> ModuleType:
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    monkeypatch.delitem(sys.modules, "xsh_check", raising=False)
    return importlib.import_module("xsh_check")


def test_all_area_runs_every_area_once(xsh_check: ModuleType) -> None:
    combined = xsh_check.area_plan("all")
    parts = [xsh_check.area_plan(area) for area in xsh_check.AREAS]

    for field in ("native_tests", "entries", "install_entries", "steps"):
        expected = {item for part in parts for item in getattr(part, field)}
        assert set(getattr(combined, field)) == expected
        assert len(getattr(combined, field)) == len(expected)
    assert set(combined.steps) == set(xsh_check.STEPS)
    assert "examples/reconcile.xsh" in combined.entries
    assert "install.xsh" in combined.install_entries


def test_every_planned_step_reaches_its_comparison(
    xsh_check: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path,
) -> None:
    called: list[str] = []
    for name in ("compare_pilot", "compare_lifecycle", "compare_readiness", "compare_cached",
                 "compare_parallel_interrupt", "compare_install", "compare_layouts", "compare_reconciliation",
                 "compare_scheduling", "compare_consumer_tools", "compare_library"):
        monkeypatch.setattr(xsh_check, name, lambda *args, name=name: called.append(name) or "")

    for step in xsh_check.area_plan("all").steps:
        xsh_check.run_step(step, tmp_path / "xsh", tmp_path, {})

    assert called == ["compare_pilot", "compare_lifecycle", "compare_readiness", "compare_cached",
                      "compare_parallel_interrupt", "compare_install", "compare_layouts", "compare_reconciliation",
                      "compare_scheduling", "compare_consumer_tools", "compare_library"]
    with pytest.raises(ValueError, match="unknown XSH area"):
        xsh_check.area_plan("everything")


def test_library_area_runs_every_shared_behavior_suite(xsh_check: ModuleType) -> None:
    tests = Path(__file__).resolve().parent
    shared = {path.name for path in tests.glob("test_xsh_*.py") if "\nfrom xsh_library import" in path.read_text()}
    assert shared == set(xsh_check.LIBRARY_TESTS)
    modules = BENCHMARKS.parent / "src/buildlib/xsh"
    assert all((modules / name).is_file() for name in xsh_check.LIBRARY_MODULES)

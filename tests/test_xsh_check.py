import hashlib
import importlib
import json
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


def test_zxsh_selection_reports_executed_tools_and_keeps_every_step(
    xsh_check: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.chdir(tmp_path)
    tools = tmp_path / "bin"
    tools.mkdir()
    log = tmp_path / "calls"
    checker = tools / "zxsht"
    checker.write_text('#!/bin/sh\nprintf "%s %s\\n" "$XSH_BIN" "$1" >> "$LOG"\n')
    checker.chmod(0o755)
    interpreter = tools / "zxsh"
    interpreter.write_text("#!/bin/sh\nexit 1\n")
    interpreter.chmod(0o755)
    monkeypatch.setenv("LOG", str(log))
    monkeypatch.setattr(sys, "argv", ["benchmarks/xsh_check.py", "--runtime", "zxsh", "--xsh", "./bin/zxsh",
                                      "--xsht", "./bin/zxsht", "--area", "all"])
    calls: list[tuple[str, Path]] = []

    def record(step: str, xsh: Path, directory: Path, env: dict[str, str]) -> str:
        calls.append((step, xsh))
        return step

    monkeypatch.setattr(xsh_check, "run_step", record)
    assert xsh_check.main() == 0
    assert calls == [(step, interpreter) for step in xsh_check.STEPS]
    assert log.read_text().splitlines() == [f"{interpreter} {op}" for op in ("check", "test", "check")]
    assert json.loads(capsys.readouterr().out.splitlines()[0]) == {
        "runtime": "zxsh",
        "paths": {"zxsh": str(interpreter), "zxsht": str(checker)},
        "sha256": {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in (interpreter, checker)},
    }


def test_zxsh_rejects_swapped_rust_and_aliased_tools(
    xsh_check: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    interpreter, checker = tmp_path / "zxsh", tmp_path / "zxsht"
    rust = tmp_path / "xsh"
    for binary in (interpreter, checker, rust):
        binary.write_text("#!/bin/sh\nexit 1\n")
        binary.chmod(0o755)

    def refuse(xsh: Path, xsht: Path, diagnostic: str) -> None:
        monkeypatch.setattr(sys, "argv", ["xsh_check.py", "--runtime", "zxsh", "--xsh", str(xsh),
                                          "--xsht", str(xsht), "--area", "pilot"])
        assert xsh_check.main() == 1
        output = capsys.readouterr()
        assert not output.out
        assert diagnostic in output.err

    refuse(checker, interpreter, "named zxsh")
    refuse(rust, checker, "named zxsh")
    checker.unlink()
    checker.symlink_to(rust)
    refuse(interpreter, checker, "named zxsht")
    checker.unlink()
    checker.hardlink_to(interpreter)
    refuse(interpreter, checker, "distinct files")


def test_rust_provenance_is_mandatory_and_exclusive(
    xsh_check: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    argv = ["xsh_check.py", "--xsh", sys.executable, "--xsht", sys.executable, "--area", "pilot"]
    record = tmp_path / "runtime.json"
    for options, diagnostic in (
        ([], "--provenance is required"),
        (["--runtime", "zxsh", "--provenance", str(record)], "--provenance cannot be used"),
        (["--runtime", "rust", "--runtime", "zxsh"], "specify --runtime only once"),
    ):
        monkeypatch.setattr(sys, "argv", [*argv, *options])
        with pytest.raises(SystemExit) as error:
            xsh_check.main()
        assert error.value.code == 2
        assert diagnostic in capsys.readouterr().err
    digest = hashlib.sha256(Path(sys.executable).read_bytes()).hexdigest()
    monkeypatch.setattr(sys, "argv", [*argv, "--provenance", str(record)])
    for tool in ("xsh", "xsht"):
        digests = dict.fromkeys(("xsh", "xsht"), digest)
        digests[tool] = "0" * 64
        record.write_text(json.dumps({"source": xsh_check.xsh_product.pinned_source(), "target": "test",
                                      "build": "test", "linkage": "test", "patch": None, "sha256": digests}))
        assert xsh_check.main() == 1
        assert f"pinned {tool} product digest" in capsys.readouterr().err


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

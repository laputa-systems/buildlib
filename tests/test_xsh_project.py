"""The readiness behavior tests, run against the XSH ``buildlib.xsh`` entry point.

``test_project`` drives ``python -m buildlib``; the fixture rewrites that invocation, so every
assertion there applies to the XSH command unchanged.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any

import pytest

import test_project
from buildlib import project
from test_project import *  # noqa: F403
from xsh_library import ROOT, XSH, call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_project")]

PYTHON_ONLY = {
    "test_cli_defers_unused_imports": "measures Python imports",
    "test_parallel_readiness_does_not_import_futures": "measures Python imports",
    "test_main_restores_signal_handlers": "calls the Python CLI in process",
}
MODULES = ROOT / "src/buildlib/xsh"


def translated(argv: list[str], options: dict[str, Any]) -> tuple[list[str], dict[str, Any]]:
    if argv[:3] != [sys.executable, "-m", "buildlib"]:
        return argv, options
    assert XSH is not None
    environment = dict(options.get("env") or test_project.os.environ)
    environment["XSH_MODULE_PATH"] = str(MODULES)
    environment["XSH_PREPARED_CACHE"] = "off"
    return [XSH, str(MODULES / "buildlib.xsh"), "--", *argv[3:]], {**options, "env": environment}


def run_translated(argv: list[str], **options: Any) -> subprocess.CompletedProcess[Any]:
    command, options = translated(argv, options)
    return subprocess.run(command, check=False, **options)


def open_translated(argv: list[str], **options: Any) -> subprocess.Popen[Any]:
    command, options = translated(argv, options)
    return subprocess.Popen(command, **options)


def native_result(output: bytes, level: str, operation: str) -> tuple[bool, dict[str, object]]:
    judged: list[Any] = call("native", output.decode(), level, operation)["value"]
    return bool(judged[0]), dict(judged[1])


@pytest.fixture
def xsh_project(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if reason := PYTHON_ONLY.get(request.node.originalname):
        pytest.skip(reason)
    monkeypatch.setattr(test_project, "subprocess", SimpleNamespace(
        run=run_translated, Popen=open_translated, PIPE=subprocess.PIPE, DEVNULL=subprocess.DEVNULL))
    monkeypatch.setattr(project, "native_result", native_result)


NATIVE_REPORT: dict[str, Any] = {
    "operation": "read", "target": {"registry": "cargo", "bucket": None},
    "checks": [{"name": "auth", "status": "pass", "target": "", "hint": ""}],
    "evidence": {"public_read": "pass"}, "ready": True, "observed_at": 1.5,
}


@pytest.mark.parametrize(
    "change",
    [
        {}, {"extra": 1}, {"operation": "other"}, {"target": {}}, {"target": {"a": "b\nc"}},
        {"target": {str(index): "" for index in range(17)}}, {"checks": []},
        {"checks": [*NATIVE_REPORT["checks"], *NATIVE_REPORT["checks"]]},
        {"checks": [{**NATIVE_REPORT["checks"][0], "status": "warn"}]},
        {"checks": [{**NATIVE_REPORT["checks"][0], "name": ""}]},
        {"checks": [{**NATIVE_REPORT["checks"][0], "hint": "x" * 1025}]},
        {"checks": [{**NATIVE_REPORT["checks"][0], "hint": "é" * 1024}]},
        {"evidence": []}, {"evidence": {"public_read": "fail"}}, {"ready": "yes"}, {"observed_at": True},
    ],
)
def test_xsh_native_judgement_matches_python(change: dict[str, Any]) -> None:
    output = json.dumps({**NATIVE_REPORT, **change}).encode()
    assert native_result(output, "public_read", "read") == PYTHON_NATIVE_RESULT(output, "public_read", "read")


NATIVE_CHECK = ('kind = "native"\nnative_operation = "read"\nlevel = "public_read"\n')


def test_xsh_native_checks_run_without_a_usable_tmpdir(tmp_path: Path) -> None:
    (tmp_path / "native.json").write_text(json.dumps(NATIVE_REPORT))
    test_project.config(tmp_path, '[checks.first]\ncommand = ["/bin/cat", "native.json"]\n' + NATIVE_CHECK)
    result = run_translated([sys.executable, "-m", "buildlib", "check", "test", "--json"], cwd=tmp_path,
                            env={**test_project.os.environ, "TMPDIR": str(tmp_path / "missing")},
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr


def test_xsh_a_failed_run_stops_the_checks_still_running(tmp_path: Path) -> None:
    scratch = tmp_path / "scratch"
    scratch.mkdir()
    test_project.config(
        tmp_path,
        '[checks.first]\ncommand = ["/bin/sh", "-c", "echo $$ > sleeper.pid; exec sleep 30"]\n'
        # Removing the reporter's own capture makes the runner fail while the sleeper runs.
        '[checks.second]\ncommand = ["/bin/sh", "-c", "sleep 1; rm -f scratch/* scratch/.[!.]*; sleep 2"]\n'
        + NATIVE_CHECK,
        '"first", "second"',
    )
    result = run_translated([sys.executable, "-m", "buildlib", "check", "test", "--json"], cwd=tmp_path,
                            env={**test_project.os.environ, "TMPDIR": str(scratch)}, capture_output=True, text=True)
    assert result.returncode != 0
    with pytest.raises(ProcessLookupError):
        test_project.os.kill(int((tmp_path / "sleeper.pid").read_text()), 0)


@pytest.mark.parametrize(("command", "message"), [
    (["exec", "--require", "test"], "exec requires -- followed by a command"),
    (["exec", "--require", "test", "--"], "exec requires -- followed by a command"),
    (["exec", "--require=test", "--", "missing-program-for-buildlib"], "missing-program-for-buildlib"),
])
def test_xsh_exec_refusals(tmp_path: Path, command: list[str], message: str) -> None:
    test_project.config(tmp_path, '[checks.first]\ncommand = ["/bin/sh", "-c", ":"]\n')
    result = run_translated([sys.executable, "-m", "buildlib", *command], cwd=tmp_path, capture_output=True, text=True)
    assert result.returncode == 1
    assert result.stderr.startswith("buildlib: ")
    assert message in result.stderr
    assert result.stdout == ""


def test_xsh_native_pass_publishes_target_and_leaves_no_capture(tmp_path: Path) -> None:
    (tmp_path / "native.json").write_text(json.dumps(NATIVE_REPORT))
    test_project.config(tmp_path, '[checks.first]\ncommand = ["/bin/cat", "native.json"]\n'
                        'kind = "native"\nnative_operation = "read"\nlevel = "public_read"\n')
    scratch = tmp_path / "scratch"
    scratch.mkdir()
    result = run_translated([sys.executable, "-m", "buildlib", "check", "test", "--json"], cwd=tmp_path,
                            env={**test_project.os.environ, "TMPDIR": str(scratch)}, capture_output=True, text=True)
    assert result.returncode == 0, result.stdout + result.stderr
    row = json.loads(result.stdout)["results"][0]
    assert row["evidence"] == "public_read passed"
    assert row["native"] == {"checks": NATIVE_REPORT["checks"], "target": NATIVE_REPORT["target"]}
    assert list(scratch.iterdir()) == []


def test_xsh_native_reporter_leaving_a_writer_is_not_ready(tmp_path: Path) -> None:
    test_project.config(tmp_path, '[checks.first]\ncommand = ["/bin/sh", "-c", "sleep 5 &"]\n'
                        'kind = "native"\nnative_operation = "read"\nlevel = "public_read"\n')
    result = run_translated([sys.executable, "-m", "buildlib", "check", "test", "--json"], cwd=tmp_path,
                            capture_output=True, text=True)
    assert result.returncode == 1
    assert json.loads(result.stdout)["results"][0]["evidence"] == "output remained open"


@pytest.mark.parametrize(("entry", "arguments"), [
    ("buildlib.xsh", []), ("buildlib.xsh", ["--help"]),
    ("install.xsh", []), ("install.xsh", ["--help"]), ("install.xsh", ["tools"]), ("install.xsh", ["tools", "--help"]),
    *(("install.xsh", ["tools", action, "--help"])
      for action in ("lock", "install", "cached", "receipt", "cache-key", "verify", "repair")),
])
def test_xsh_help_exits_zero_on_stdout(entry: str, arguments: list[str]) -> None:
    assert XSH is not None
    result = subprocess.run([XSH, str(MODULES / entry), "--", *arguments], capture_output=True, text=True, check=False,
                            env={"XSH_MODULE_PATH": str(MODULES), "PATH": "/usr/bin:/bin"})
    assert (result.returncode, result.stderr) == (0, ""), result.stdout
    assert result.stdout.startswith("usage: ")


PYTHON_NATIVE_RESULT = project.native_result

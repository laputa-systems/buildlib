import json
import os
import re
import signal
import subprocess
import sys
import threading
from collections.abc import Callable
from datetime import datetime, timedelta
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import pytest

from buildlib import dag, project, targets, tools


@pytest.mark.parametrize("value", [None, "tool", ("tool",), ["tool", 1], [""]])
def test_strings_rejects_non_lists_and_invalid_members(value: object) -> None:
    with pytest.raises(project.ProjectError, match=r"^command must be a list of nonempty strings$"):
        project.strings(value, "command")


def test_strings_preserves_order_and_handles_empty_lists() -> None:
    assert project.strings(["b", "a", "b"], "command", empty=False) == ("b", "a", "b")
    assert project.strings([], "command") == ()
    with pytest.raises(project.ProjectError, match=r"^command must not be empty$"):
        project.strings([], "command", empty=False)


def write_config(
    root: Path, *, project_config: str = "", profile: str = 'checks = ["compile"]',
    checks: str = 'command = ["cc", "test.c"]',
) -> None:
    (root / "buildlib.toml").write_text(
        f"[project]\n{project_config}\n[profiles.dev]\n{profile}\n[checks.compile]\n{checks}\n",
    )


def test_load_returns_defaults_and_explicit_check_attributes(tmp_path: Path) -> None:
    write_config(tmp_path, project_config='jobs = 1\nlock = "alternate.json"\nenv = { X = "" }',
                 profile='checks = ["compile", "verify"]', checks="""
command = ["cc", "test.c"]
resources = ["compiler", "compiler"]
timeout = 3600
hint = "review build flags"
[checks.verify]
command = ["verify"]
needs = ["compile"]
kind = "native"
level = "public_read"
native_operation = "verify-build"
""")
    settings, checks, selected = project.load(tmp_path, "dev")
    assert settings == {"jobs": 1, "lock": "alternate.json", "env": {"X": ""}}
    assert selected == ["compile", "verify"]
    assert checks == {
        "compile": project.Check(
            "compile", ("cc", "test.c"), (), frozenset({"compiler"}),
            3600.0, "review build flags", "local", "command", "",
        ),
        "verify": project.Check(
            "verify", ("verify",), ("compile",), frozenset(),
            30.0, "", "public_read", "native", "verify-build",
        ),
    }
    assert all(isinstance(check.timeout, float) for check in checks.values())


def test_load_accepts_subsecond_deadlines(tmp_path: Path) -> None:
    write_config(tmp_path, checks='command = ["cc"]\ntimeout = 0.25')
    assert project.load(tmp_path, "dev")[1]["compile"].timeout == 0.25


def test_load_looks_up_canonical_config_filename(tmp_path: Path) -> None:
    write_config(tmp_path)
    with patch.object(Path, "open", autospec=True, side_effect=Path.open) as open_config:
        project.load(tmp_path, "dev")
    open_config.assert_called_once_with(tmp_path / "buildlib.toml", "rb")


@pytest.mark.parametrize(("contents", "message"), [
    ('[project]\n[profiles.dev]\nchecks=["compile"]', "buildlib.toml requires only project, profiles and checks tables"),
    ('[unexpected]\n[project]\n[profiles.dev]\nchecks=["compile"]\n[checks.compile]\ncommand=["cc"]',
     "buildlib.toml requires only project, profiles and checks tables"),
    ('project=1\n[profiles.dev]\nchecks=["compile"]\n[checks.compile]\ncommand=["cc"]', "unknown project key"),
    ('[project]\n[profiles]\ndev=1\n[checks.compile]\ncommand=["cc"]', "profile must contain only checks"),
    ('[project]\n[profiles.dev]\nchecks=["compile"]\n[checks]\ncompile=1', "compile: unknown check key"),
    ('[project]\n[profiles.dev]\nchecks=["compile"]\nchecks = 1', "invalid or missing buildlib.toml or profile"),
])
def test_load_rejects_invalid_top_level_structure(tmp_path: Path, contents: str, message: str) -> None:
    (tmp_path / "buildlib.toml").write_text(contents)
    with pytest.raises(project.ProjectError, match=f"^{re.escape(message)}$"):
        project.load(tmp_path, "dev")


@pytest.mark.parametrize(("section", "value", "message"), [
    ("project_config", "unexpected = true", "unknown project key"),
    ("profile", 'checks = ["compile"]\nextra = true', "profile must contain only checks"),
    ("profile", "checks = []", "profile checks must not be empty"),
    ("profile", 'checks = "compile"', "profile checks must be a list of nonempty strings"),
    ("checks", 'command = ["cc"]\nextra = 2', "compile: unknown check key"),
    ("checks", "command = []", "command must not be empty"),
    ("checks", 'command = ["cc"]\nneeds = [false]', "needs must be a list of nonempty strings"),
    ("checks", 'command = ["cc"]\nresources = ""', "resources must be a list of nonempty strings"),
    *[("checks", f'command = ["cc"]\ntimeout = {value}', "compile: timeout must be between 0 and 3600 seconds")
      for value in ("0", "-0.01", "3600.01", "true", '"10"')],
    *[("checks", f'command = ["cc"]\n{value}', "compile: invalid hint, level, or kind")
      for value in ('hint = 1', 'level = 1', 'level = ""', 'kind = "other"', 'kind = "native"',
                    'kind = "native"\nnative_operation = 1')],
])
def test_load_rejects_invalid_fields(tmp_path: Path, section: str, value: str, message: str) -> None:
    write_config(tmp_path, **{section: value})
    with pytest.raises(project.ProjectError, match=f"^{re.escape(message)}$"):
        project.load(tmp_path, "dev")


def test_load_wraps_missing_files_and_profiles(tmp_path: Path) -> None:
    for contents in (None, "", 'command = ["cc"]'):
        if contents is not None:
            write_config(tmp_path, checks=contents)
        with pytest.raises(project.ProjectError, match=r"^invalid or missing buildlib\.toml or profile$"):
            project.load(tmp_path, "not-defined")


@pytest.mark.parametrize("overrides", [
    [], {1: "value"}, {"": "value"}, {"9NAME": "x"}, {"BAD=NAME": "x"}, {"X\nY": "x"},
    {"PATH": "/reserved"}, {"VALID": 7}, {"VALID": "nul\0byte"},
])
def test_environment_rejects_invalid_overrides(tmp_path: Path, overrides: object) -> None:
    with pytest.raises(project.ProjectError, match=r"^project env must contain valid environment names and string values; PATH is reserved$"):
        project.environment(tmp_path, {"env": overrides})


@pytest.mark.parametrize("lock", ["", 1])
def test_environment_rejects_invalid_tool_lock(tmp_path: Path, lock: object) -> None:
    with pytest.raises(project.ProjectError, match=r"^invalid tool lock$"):
        project.environment(tmp_path, {"tools": ["ninja"], "lock": lock})


def test_environment_identifies_invalid_tool_names(tmp_path: Path) -> None:
    with pytest.raises(project.ProjectError, match=r"^project tools must be a list of nonempty strings$"):
        project.environment(tmp_path, {"tools": [""]})


def test_environment_keeps_host_path_and_applies_overrides(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("PATH", "/host")
    monkeypatch.setenv("BUILD_MODE", "development")
    assert project.environment(tmp_path, {"lock": 1}) == dict(os.environ)
    env = project.environment(tmp_path, {"tools": [], "env": {"BUILD_MODE": "release", "_extra9": ""}})
    assert env == dict(os.environ, BUILD_MODE="release", _extra9="")
    assert os.environ["BUILD_MODE"] == "development"


@pytest.mark.parametrize(("variable", "path"), [
    ("XDG_CACHE_HOME", "/xdg-cache"), ("HOME", "/host-home"),
    ("HOME", ""), ("XDG_CACHE_HOME", ""),
])
def test_environment_uses_selected_lock_and_prepends_cached_tools(
    variable: str, path: str, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    if path:
        monkeypatch.setenv("PATH", "/host")
    else:
        monkeypatch.delenv("PATH", raising=False)
    monkeypatch.delenv("XDG_CACHE_HOME", raising=False)
    monkeypatch.delenv("HOME", raising=False)
    monkeypatch.setattr(Path, "home", classmethod(lambda _cls: tmp_path / "home"))
    lock = object()
    if variable == "XDG_CACHE_HOME" and path:
        base = Path(path)
    elif variable == "HOME" and path:
        base = Path(path) / ".cache"
    else:
        base = tmp_path / "home" / ".cache"

    lock_name = "workspace.lock.json" if path else "tools.lock.json"

    def load_lock(path: Path) -> object:
        assert path == tmp_path / lock_name
        return lock

    def cached(loaded: object, name: str, cache: Path) -> Path:
        assert loaded is lock
        assert cache == base / "laputa-tools"
        return cache / name / "bin"

    monkeypatch.setattr(tools, "load_lock", load_lock)
    monkeypatch.setattr(tools, "cached", cached)
    settings: dict[str, object] = {"tools": ["z", "a"], "env": {variable: path}}
    if path:
        settings["lock"] = lock_name
    env = project.environment(tmp_path, settings)
    assert env["PATH"].split(os.pathsep) == [
        str(base / "laputa-tools" / "z" / "bin"), str(base / "laputa-tools" / "a" / "bin"), "/host" if path else "",
    ]
    assert env[variable] == path


def native_report() -> dict[str, object]:
    return {
        "operation": "publish",
        "target": {"registry": None, "token": "public"},
        "checks": [{"name": "access", "status": "pass", "target": "", "hint": ""}],
        "evidence": {"public_read": "pass", "write": "unverified"},
        "ready": True,
        "observed_at": 1.5,
    }


@pytest.mark.parametrize(("key", "value"), [
    ("operation", "another-operation"),
    ("target", []), ("target", {}), ("target", {str(i): "public" for i in range(17)}),
    ("target", {"x" * 1025: "public"}), ("target", {"\x1f": "public"}),
    ("target", {"key": 1}), ("target", {"key": "\x1f"}),
    ("checks", {}), ("checks", []), ("checks", [None]), ("checks", [{"name": "access"}]),
    ("checks", [{"name": "access", "status": "yes", "target": "", "hint": ""}]),
    ("checks", [{"name": "", "status": "pass", "target": "", "hint": ""}]),
    ("checks", [{"name": 1, "status": "pass", "target": "", "hint": ""}]),
    ("checks", [{"name": "access", "status": "pass", "target": 1, "hint": ""}]),
    ("checks", [{"name": "access", "status": "pass", "target": "", "hint": 1}]),
    ("checks", [{"name": "access", "status": "pass", "target": "", "hint": ""}] * 2),
    ("checks", [{"name": str(i), "status": "pass", "target": "", "hint": ""} for i in range(65)]),
    ("evidence", []), ("observed_at", "1"), ("observed_at", True), ("unexpected", ""),
])
def test_native_rejects_malformed_reports(key: str, value: object) -> None:
    data = native_report()
    data[key] = value
    assert project.native_result(json.dumps(data).encode(), "public_read", "publish") == (False, {})


@pytest.mark.parametrize("output", [b"[", b"[]", b"\xff", b"{}"])
def test_native_rejects_invalid_output(output: bytes) -> None:
    assert project.native_result(output, "public_read", "publish") == (False, {})


@pytest.mark.parametrize(("status", "ready", "level", "accepted"), [
    ("pass", True, "public_read", True), ("pass", False, "public_read", False),
    ("pass", 1, "public_read", False), ("pass", True, "write", False),
    ("pass", True, "missing", False), ("fail", True, "public_read", False),
    ("skipped", True, "public_read", False),
])
def test_native_readiness_preserves_valid_public_reports(status: str, ready: object, level: str, accepted: bool) -> None:
    data = native_report()
    data["ready"] = ready
    data["target"] = {str(i): " " * 1024 for i in range(16)}
    data["checks"] = [{"name": str(i), "status": status, "target": "", "hint": ""} for i in range(64)]
    assert project.native_result(json.dumps(data).encode(), level, "publish") == (
        accepted, {"target": data["target"], "checks": data["checks"]},
    )


@pytest.mark.parametrize("jobs", ["true", "0", "65", '"4"', "1.5"])
def test_check_rejects_invalid_jobs(tmp_path: Path, jobs: str) -> None:
    write_config(tmp_path, project_config=f"jobs = {jobs}")
    with pytest.raises(project.ProjectError, match=r"^jobs must be between 1 and 64$"):
        project.check(tmp_path, "dev", "check")


def test_check_reports_readiness_failures_and_closed_dependencies(tmp_path: Path) -> None:
    write_config(tmp_path, project_config="jobs = 64", profile='checks = ["publish", "lint"]', checks=f"""
command = [{json.dumps(sys.executable)}, "-c", "raise SystemExit(3)"]
hint = "fix compile"
[checks.publish]
command = [{json.dumps(sys.executable)}, "-c", "from pathlib import Path; Path('published').touch()"]
needs = ["compile"]
[checks.lint]
command = [{json.dumps(sys.executable)}, "-c", "pass"]
""")
    report, env = project.check(tmp_path, "dev", "exec")
    assert env == dict(os.environ)
    observed = datetime.fromisoformat(str(report.pop("observed_at")))
    assert observed.utcoffset() == timedelta(0)
    rows = report.pop("results")
    assert isinstance(rows, list)
    assert {row["name"] for row in rows} == {"compile", "publish", "lint"}
    for row in rows:
        duration = row.pop("duration_seconds")
        assert isinstance(duration, float)
        assert 0 <= duration < 30
        if row["state"] == "blocked":
            assert duration == 0.0
    assert sorted(rows, key=lambda row: row["name"]) == [
        {"name": "compile", "state": "failed", "root": ["compile"], "prerequisites": [],
         "hint": "fix compile", "level": "local", "evidence": "failed", "native": None},
        {"name": "lint", "state": "passed", "root": [], "prerequisites": [],
         "hint": "", "level": "local", "evidence": "passed", "native": None},
        {"name": "publish", "state": "blocked", "root": ["compile"], "prerequisites": ["compile"],
         "hint": "", "level": "local", "evidence": "prerequisite failed", "native": None},
    ]
    assert report == {
        "profile": "dev", "operation": "exec", "ready": False,
        "target": {"cwd": str(tmp_path), "tool_target": targets.native_target().triple},
    }
    assert not (tmp_path / "published").exists()


def test_check_passes_default_parallelism_and_resource_exclusions_to_graph(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    write_config(tmp_path, checks='command = ["cc"]\nresources = ["compiler"]')
    actual_environment = project.environment
    actual_graph_run = dag.Graph._run
    clock = iter((1.0, 1.12567))

    def environment(root: Path, settings: dict[str, object]) -> dict[str, str]:
        assert root == tmp_path
        return actual_environment(root, settings)

    def run(graph: dag.Graph, jobs: int | None, *, inline_single: bool) -> list[dag.Result]:
        assert jobs == 4
        assert graph.tasks["compile"].resources == frozenset({"compiler"})
        assert inline_single is True
        return actual_graph_run(graph, jobs, inline_single=inline_single)

    monkeypatch.setattr(project, "environment", environment)
    monkeypatch.setattr(project, "run_process", lambda *_args: (0, b"", "passed"))
    monkeypatch.setattr(project, "time", SimpleNamespace(monotonic=lambda: next(clock)))
    monkeypatch.setattr(dag.Graph, "_run", run)
    report, _ = project.check(tmp_path, "dev", "check")
    assert report["results"] == [{
        "name": "compile", "state": "passed", "root": [], "prerequisites": [],
        "hint": "", "level": "local", "evidence": "passed", "duration_seconds": 0.126, "native": None,
    }]


@pytest.mark.parametrize(("code", "evidence", "ready"), [
    (0, "pass", True), (1, "pass", False), (0, "unverified", False),
])
def test_check_native_readiness_requires_evidence_and_success(
    code: int, evidence: str, ready: bool, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    data = native_report()
    data["evidence"] = {"public_read": evidence}
    write_config(tmp_path, project_config="jobs = 1", checks="""
command = ["verify", "staged"]
kind = "native"
level = "public_read"
native_operation = "publish"
timeout = 5
""")

    def run(command: tuple[str, ...], cwd: Path, env: dict[str, str], timeout: float, native: bool) -> tuple[int, bytes, str]:
        assert (command, cwd, env, timeout, native) == (("verify", "staged"), tmp_path, dict(os.environ), 5.0, True)
        return code, json.dumps(data).encode(), "passed" if code == 0 else "failed"

    monkeypatch.setattr(project, "run_process", run)
    report, _ = project.check(tmp_path, "dev", "check")
    assert report["ready"] is ready
    rows = report["results"]
    assert isinstance(rows, list)
    assert len(rows) == 1
    row = rows[0]
    assert row["native"] == {"target": data["target"], "checks": data["checks"]}
    assert row["evidence"] == ("public_read passed" if ready else "native evidence not ready")
    assert row["state"] == ("passed" if ready else "failed")


@pytest.mark.parametrize(("native", "exit_code", "output", "detail"), [
    (False, 0, b"", "passed"), (True, 3, b"report", "failed"), (True, 0, b"report", "passed"),
])
def test_run_process_returns_status_and_only_native_stdout(
    native: bool, exit_code: int, output: bytes, detail: str, tmp_path: Path,
) -> None:
    code = (
        "import os, sys; assert os.getenv('RUN_TEST') == 'yes'; "
        "assert os.getcwd() == sys.argv[1]; assert sys.stdin.read() == ''; "
        f"print('report', end=''); print('private', file=sys.stderr); sys.exit({exit_code})"
    )
    command = (sys.executable, "-c", code, str(tmp_path.resolve()))
    assert project.run_process(command, tmp_path, dict(os.environ, RUN_TEST="yes"), 5.0, native) == (
        exit_code, output, detail,
    )


def test_run_process_handles_interruption_unavailability_timeout_and_output_limit(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    event = threading.Event()
    monkeypatch.setattr(project, "cancelled", event)
    env = dict(os.environ)
    missing = (str(tmp_path / "missing-command"),)
    event.set()
    assert project.run_process(missing, tmp_path, env, 1, False) == (None, b"", "interrupted")
    event.clear()
    assert project.run_process(missing, tmp_path, env, 1, False) == (None, b"", "unavailable")
    slow = (sys.executable, "-c", "import time; time.sleep(0.4)")
    assert project.run_process(slow, tmp_path, env, 0.05, False) == (None, b"", "timed out")
    for length in (65536, 65537):
        command = (sys.executable, "-c", f"import os; os.write(1, b'a' * {length})")
        result = project.run_process(command, tmp_path, env, 3, True)
        expected = (0, b"a" * length, "passed") if length == 65536 else (None, b"", "output exceeded limit")
        assert result == expected


@pytest.mark.parametrize(("mode", "native", "detail", "waits", "joins"), [
    ("exit", False, "passed", [0.1], []),
    ("timeout", True, "timed out", [None], [1]),
    ("interrupt", True, "interrupted", [0.1, None], [1]),
    ("overflow", True, "output exceeded limit", [0.1, None], [1]),
    ("pipe open", True, "output remained open", [0.1], [0.1, 1]),
])
def test_run_process_polls_cancellation_and_bounds_pipe_cleanup(
    mode: str, native: bool, detail: str, waits: list[float | None], joins: list[float],
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    pid = 123
    fd = 8
    event = threading.Event()
    observed_waits: list[float | None] = []
    observed_joins: list[float] = []
    shutdown: list[tuple[int, int]] = []
    readers: list[bool] = []
    clock = iter((10.0, 15.0 if mode == "timeout" else 10.0, 10.0))

    class Child:
        stdout = SimpleNamespace(fileno=lambda: fd)

        def __init__(self, pid: int) -> None:
            self.pid = pid

        def wait(self, timeout: float | None = None) -> int:
            observed_waits.append(timeout)
            if timeout is not None and mode in ("interrupt", "overflow"):
                if mode == "interrupt":
                    event.set()
                else:
                    readers_target[0]()
                raise subprocess.TimeoutExpired("child", timeout)
            return 0

    readers_target: list[Callable[[], None]] = []

    class Reader:
        def __init__(self, *, target: Callable[[], None], daemon: bool = False) -> None:
            readers.append(daemon)
            readers_target.append(target)

        def start(self) -> None:
            pass

        def join(self, timeout: float) -> None:
            observed_joins.append(timeout)

        def is_alive(self) -> bool:
            return mode == "pipe open"

    def popen(command: tuple[str, ...], **kwargs: object) -> Child:
        assert command == ("child",)
        assert kwargs == {
            "cwd": tmp_path, "env": {}, "stdin": subprocess.DEVNULL,
            "stdout": subprocess.PIPE if native else subprocess.DEVNULL,
            "stderr": subprocess.DEVNULL, "start_new_session": True,
        }
        return Child(pid)

    chunks = iter([b"x" * 4096] * 16 + [b"x", b""])

    def read(descriptor: int, amount: int) -> bytes:
        assert (descriptor, amount) == (fd, 4096)
        return next(chunks)

    monkeypatch.setattr(project, "cancelled", event)
    monkeypatch.setattr(project, "time", SimpleNamespace(monotonic=lambda: next(clock)))
    monkeypatch.setattr(project, "threading", SimpleNamespace(Event=threading.Event, Thread=Reader))
    monkeypatch.setattr(project, "os", SimpleNamespace(killpg=lambda pg, sig: shutdown.append((pg, sig)), read=read))
    monkeypatch.setattr(project, "subprocess", SimpleNamespace(
        Popen=popen, DEVNULL=subprocess.DEVNULL, PIPE=subprocess.PIPE, TimeoutExpired=subprocess.TimeoutExpired,
    ))
    assert project.run_process(("child",), tmp_path, {}, 5.0, native) == (
        0 if mode == "exit" else None, b"", detail,
    )
    assert observed_waits == waits
    assert observed_joins == joins
    assert shutdown == [(pid, signal.SIGKILL)]
    assert readers == ([True] if native else [])


def test_run_process_does_not_expire_before_short_deadline(tmp_path: Path) -> None:
    assert project.run_process((sys.executable, "-c", "pass"), tmp_path, dict(os.environ), 0.75, False) == (
        0, b"", "passed",
    )

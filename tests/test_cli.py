import argparse
import json
import os
import signal
import sys
from collections.abc import Callable
from datetime import datetime, timedelta
from pathlib import Path
from types import FrameType
from unittest.mock import patch

import pytest

from buildlib import __main__ as cli
from buildlib import project, targets, tools


@pytest.mark.parametrize("args", [[], ["--help"]])
def test_root_help(args: list[str], capsys: pytest.CaptureFixture[str]) -> None:
    if args:
        with pytest.raises(SystemExit) as error:
            cli.main(args)
        assert error.value.code == 0
    else:
        assert cli.main(args) == 0
    output = capsys.readouterr()
    assert output.err == ""
    for line in (
        "usage: buildlib", "Commands:", "usage: buildlib tools lock",
        "usage: buildlib tools install", "usage: buildlib tools cache-key",
        "usage: buildlib check", "usage: buildlib exec",
        "--lock: lock file path", "TOOL", "profile: readiness profile",
        "Example: buildlib exec --require dev -- make test", "Maintained by Joshua Li:",
    ):
        assert line in output.out


def test_root_help_formats_option_aliases_with_the_supplied_formatter() -> None:
    parser = cli.CommandParser(prog="buildlib")
    status = parser.add_subparsers().add_parser("status")
    status.add_argument("-v", "--verbose", action="store_true", help="show detail")

    formatter = argparse.HelpFormatter("custom-help")
    formatter.add_text("Custom preface.")
    text = parser.format_help(formatter)

    assert "Custom preface." in text
    assert "  -v, --verbose: show detail\n" in text


def test_tools_help_uses_process_arguments(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setattr(sys, "argv", ["buildlib", "tools"])
    assert cli.main() == 0
    output = capsys.readouterr()
    assert output.err == ""
    assert output.out.startswith("usage: buildlib tools ")
    assert "Commands:" not in output.out
    for action in ("lock", "install", "cache-key"):
        assert action in output.out


@pytest.mark.parametrize(("args", "message"), [
    (["check", "dev"], "the following arguments are required: --json"),
    (["exec"], "the following arguments are required: --require"),
    (["unknown"], "invalid choice"),
])
def test_invalid_cli_usage(
    args: list[str], message: str, capsys: pytest.CaptureFixture[str],
) -> None:
    with pytest.raises(SystemExit) as error:
        cli.main(args)
    assert error.value.code == 2
    output = capsys.readouterr()
    assert output.out == ""
    assert message in output.err


@pytest.mark.parametrize("argv", [
    ["check", "--help"],
    ["check", "dev", "--json", "--unknown"],
    ["check", "dev"],
    ["exec", "--help"],
    ["exec"],
    ["tools", "--help"],
    ["tools", "invalid"],
    ["tools", "install", "--help"],
    ["tools", "install", "gluon"],
    ["tools", "install", "gluon", "--lock", "tools.lock.json", "--unknown"],
])
def test_selected_cli_help_and_errors_match_full_parser(
    argv: list[str], capsys: pytest.CaptureFixture[str],
) -> None:
    full, _ = cli._parser([])
    with pytest.raises(SystemExit) as expected:
        full.parse_args(argv)
    output = capsys.readouterr()
    with pytest.raises(SystemExit) as actual:
        cli.main(argv)
    assert actual.value.code == expected.value.code
    assert capsys.readouterr() == output


@pytest.mark.parametrize(("argv", "omitted"), [
    (["check", "--help"], {"--require", "--tag"}),
    (["exec", "--help"], {"--json", "--tag"}),
    (["tools", "install", "--help"], {"--json", "--require"}),
])
def test_cli_skips_unrelated_option_construction(
    argv: list[str], omitted: set[str], monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(sys, "argv", ["buildlib", *argv])
    with (
        patch.object(argparse.ArgumentParser, "add_argument", autospec=True,
                     side_effect=argparse.ArgumentParser.add_argument) as add_argument,
        pytest.raises(SystemExit) as error,
    ):
        cli.main()
    assert error.value.code == 0
    registered = {option for call in add_argument.call_args_list for option in call.args[1:]}
    assert registered & {"--json", "--require", "--tag"} == {"--json", "--require", "--tag"} - omitted


@pytest.mark.parametrize("argv", [[], ["--"], ["tool", "arg"]])
def test_exec_requires_separator_and_command(
    argv: list[str], monkeypatch: pytest.MonkeyPatch, tmp_path: Path, capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.chdir(tmp_path)
    assert cli.main(["exec", "--require", "dev", *argv]) == 1
    assert capsys.readouterr() == ("", "buildlib: exec requires -- followed by a command\n")


@pytest.mark.parametrize(("operation", "ready", "argv"), [
    ("check", True, []), ("check", False, []), ("exec", True, ["tool"]),
    ("exec", True, ["tool", "arg"]), ("exec", False, ["tool", "arg"]),
])
def test_readiness_cli_dispatch(
    operation: str, ready: bool, argv: list[str], tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    report: dict[str, object] = {"ready": ready, "results": [{"name": "compile"}]}
    env = {"MODE": "checked"}
    launched: list[tuple[str, list[str], dict[str, str]]] = []

    def check(root: Path, profile: str, requested: str) -> tuple[dict[str, object], dict[str, str]]:
        assert (root, profile, requested) == (tmp_path.resolve(), "dev", operation)
        assert not project.cancelled.is_set()
        return report, env

    def execvpe(file: str, args: list[str], environment: dict[str, str]) -> None:
        launched.append((file, args, environment))

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(project, "cancelled", type(project.cancelled)())
    project.cancelled.set()
    monkeypatch.setattr(project, "check", check)
    monkeypatch.setattr(os, "execvpe", execvpe)
    args = ["check", "dev", "--json"] if operation == "check" else ["exec", "--require", "dev", "--", *argv]
    assert cli.main(args) == (0 if ready else 1)
    output = capsys.readouterr()
    assert output.err == ""
    if operation == "exec" and ready:
        assert output.out == ""
        assert launched == [("tool", argv, env)]
    else:
        assert json.loads(output.out) == report
        assert not launched


@pytest.mark.parametrize(("exception", "cause", "hint"), [
    (tools.ToolError("install ninja"), "tool unavailable", "install ninja"),
    (targets.UnsupportedTargetError("foreign"), "unsupported target", "Run on a supported target."),
    (project.ProjectError("broken"), "invalid configuration", "Check buildlib.toml, the profile, and the tool lock."),
])
@pytest.mark.parametrize("supported", [True, False])
def test_check_failure_report(
    exception: Exception, cause: str, hint: str, supported: bool, tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    native = targets.native_target()

    def check(*_args: object) -> None:
        raise exception

    def native_target() -> targets.Target:
        if not supported:
            raise targets.UnsupportedTargetError("foreign")
        return native

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(project, "check", check)
    monkeypatch.setattr(targets, "native_target", native_target)
    assert cli.main(["check", "dev", "--json"]) == 1
    output = capsys.readouterr()
    assert output.err == ""
    report = json.loads(output.out)
    observed = datetime.fromisoformat(report.pop("observed_at"))
    assert observed.utcoffset() == timedelta(0)
    assert report == {
        "profile": "dev", "operation": "check",
        "target": {"cwd": str(tmp_path.resolve()), "tool_target": native.triple if supported else None},
        "ready": False, "results": [], "error": {"cause": cause, "hint": hint},
    }


@pytest.mark.parametrize("repeat", [False, True])
def test_interrupt_stops_checks_and_preserves_signal_exit(
    repeat: bool, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capfd: pytest.CaptureFixture[str],
) -> None:
    type Handler = Callable[[int, FrameType | None], object] | signal.Handlers
    handlers: dict[int, Handler] = {signal.SIGINT: signal.default_int_handler, signal.SIGTERM: signal.SIG_DFL}
    kills: list[int] = []

    def install(signum: int, handler: Handler) -> Handler:
        previous = handlers[signum]
        handlers[signum] = handler
        return previous

    def kill(pid: int, signum: int) -> None:
        assert pid == os.getpid()
        assert handlers[signum] == signal.SIG_DFL
        kills.append(signum)

    def check(*_args: object) -> tuple[dict[str, bool], dict[str, str]]:
        interrupt = handlers[signal.SIGINT]
        assert callable(interrupt)
        interrupt(signal.SIGINT, None)
        assert project.cancelled.is_set()
        if repeat:
            terminate = handlers[signal.SIGTERM]
            assert callable(terminate)
            terminate(signal.SIGTERM, None)
        return {"ready": False}, {}

    monkeypatch.chdir(tmp_path)
    monkeypatch.setattr(project, "cancelled", type(project.cancelled)())
    monkeypatch.setattr(project, "check", check)
    monkeypatch.setattr(signal, "signal", install)
    monkeypatch.setattr(os, "kill", kill)
    assert cli.main(["check", "dev", "--json"]) == 1
    assert kills == ([signal.SIGTERM, signal.SIGINT] if repeat else [signal.SIGINT])
    output = capfd.readouterr()
    assert output.err == "buildlib: interrupted; stopping checks\n" * (2 if repeat else 1)
    assert json.loads(output.out) == {"ready": False}

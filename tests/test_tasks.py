"""The XSH task runner: Buildlib's `lint` and `clean`, and the guarantees every catalog gets.

`scripts/tasks.xsh` acts on the checkout it lives in, so each test runs a copy of it.
"""

from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import pytest

from test_xsh_entries import seeded_launcher
from xsh_library import ROOT, XSH, needs_xsh

DRIVER = ROOT / "tests/xsh_drivers/tasks_driver.xsh"
OUTPUTS = ("build", "dist", ".pytest_cache", ".ruff_cache")
RUFF = ["run", "--locked", "ruff", "check"]
TY = ["run", "--locked", "ty", "check"]

# Stands in for uv: records its argv, cwd and one inherited variable, and fails where told to.
FAKE_UV = f"""#!{sys.executable}
import json, os, sys
with open(os.environ["CALLS"], "a") as calls:
    calls.write(json.dumps([sys.argv[1:], os.getcwd(), os.environ.get("INHERITED")]) + "\\n")
print("out", sys.argv[3], flush=True)
print("err", sys.argv[3], file=sys.stderr)
sys.exit(int(os.environ.get("EXIT_" + sys.argv[3].upper(), 0)))
"""


class Repository:
    def __init__(self, base: Path) -> None:
        self.base = base
        self.root = base / "repo"
        shutil.copytree(ROOT / "src/buildlib/xsh", self.root / "src/buildlib/xsh")
        (self.root / "scripts").mkdir()
        for name in ("tasks.xsh", "xsht-config.ini"):
            shutil.copy(ROOT / "scripts" / name, self.root / "scripts" / name)
        self.bin = base / "bin"
        self.bin.mkdir()
        self.calls = base / "calls"
        self.install_uv(FAKE_UV)
        self.env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "CALLS": str(self.calls),
                    "TMPDIR": str(base), "INHERITED": "as given"}
        self.env.pop("XSH_MODULE_PATH", None)

    def install_uv(self, script: str) -> None:
        uv = self.bin / "uv"
        uv.write_text(script)
        uv.chmod(0o755)

    def command(self, *arguments: str) -> list[str]:
        assert XSH is not None
        return [XSH, str(self.root / "scripts/tasks.xsh"), "--", *arguments]

    def tasks(self, *arguments: str, cwd: Path | None = None, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(self.command(*arguments), cwd=cwd or self.root, env={**self.env, **env},
                              capture_output=True, text=True, check=False, timeout=60)

    def ran(self) -> list[list[Any]]:
        return [json.loads(line) for line in self.calls.read_text().splitlines()] if self.calls.exists() else []

    def build_outputs(self) -> None:
        for name in OUTPUTS:
            (self.root / name / "deep").mkdir(parents=True)
            (self.root / name / "deep/file").write_text(name)

    def surviving(self) -> list[str]:
        return [name for name in OUTPUTS if (self.root / name / "deep/file").exists()]


@pytest.fixture
def repo(tmp_path: Path) -> Repository:
    return Repository(tmp_path)


def scenario(tmp_path: Path, name: str, *arguments: str) -> subprocess.CompletedProcess[str]:
    assert XSH is not None
    return subprocess.run([XSH, str(DRIVER), "--", name, str(tmp_path), *arguments], cwd=tmp_path,
                          env={**os.environ, "XSH_MODULE_PATH": str(ROOT / "src/buildlib/xsh"), "TMPDIR": str(tmp_path)},
                          capture_output=True, text=True, check=False, timeout=60)


@needs_xsh
def test_tasks_lists_each_task_with_its_arguments_effects_and_resources(repo: Repository) -> None:
    result = repo.tasks("tasks", "--json")

    jobs = {"name": "jobs", "type": "int", "default": 1, "minimum": 1, "maximum": 64}
    assert (result.returncode, result.stderr) == (0, "")
    assert json.loads(result.stdout) == {"tasks": [
        {"name": "lint", "summary": "ruff check, then ty check", "arguments": [jobs],
         "effects": ["write", "network"], "resources": ["uv-environment"]},
        {"name": "clean", "summary": "remove root build outputs and tool caches", "arguments": [jobs],
         "effects": ["delete"], "resources": ["build-outputs"]},
    ]}


@needs_xsh
def test_plan_prints_the_ordered_steps_and_runs_nothing(repo: Repository) -> None:
    repo.build_outputs()

    lint = repo.tasks("plan", "lint", "--json", "--jobs", "4")
    clean = repo.tasks("plan", "--json", "clean")

    def step(name: str, needs: list[str], tool: list[str]) -> dict[str, Any]:
        return {"name": name, "needs": needs, "resources": ["uv-environment"], "effects": ["write", "network"],
                "argv": ["uv", *tool], "removes": []}

    assert (lint.returncode, lint.stderr, clean.returncode, clean.stderr) == (0, "", 0, "")
    assert json.loads(lint.stdout) == {"task": "lint", "arguments": {"jobs": 4},
                                       "steps": [step("ruff", [], RUFF), step("ty", ["ruff"], TY)]}
    removed = [f"./{name}" for name in OUTPUTS]
    assert json.loads(clean.stdout) == {"task": "clean", "arguments": {"jobs": 1}, "steps": [
        {"name": "build-outputs", "needs": [], "resources": ["build-outputs"], "effects": ["delete"],
         "argv": ["rm", "-rf", "--", *removed], "removes": removed}]}
    assert repo.ran() == []
    assert repo.surviving() == list(OUTPUTS)


@needs_xsh
def test_plan_leaves_a_sentinel_action_unrun(tmp_path: Path) -> None:
    planned = scenario(tmp_path, "sentinel", "plan", "go", "--json")
    assert planned.returncode == 0, planned.stderr
    assert not (tmp_path / "acted").exists()

    assert scenario(tmp_path, "sentinel", "run", "go").returncode == 0
    assert (tmp_path / "acted").exists()


@needs_xsh
@pytest.mark.parametrize("jobs", ["1", "4"])
def test_lint_runs_both_commands_in_order_from_the_root_with_the_callers_environment(repo: Repository, jobs: str) -> None:
    result = repo.tasks("run", "lint", "--jobs", jobs, cwd=repo.root / "scripts")

    assert result.returncode == 0, result.stderr
    assert repo.ran() == [[RUFF, str(repo.root), "as given"], [TY, str(repo.root), "as given"]]
    assert result.stdout == "uv run --locked ruff check\nout ruff\nuv run --locked ty check\nout ty\n"
    assert result.stderr == "err ruff\nerr ty\n"


@needs_xsh
def test_a_failing_lint_command_stops_the_next_and_sets_the_status(repo: Repository) -> None:
    first = repo.tasks("run", "lint", "--jobs", "4", EXIT_RUFF="3")

    assert (first.returncode, first.stderr) == (3, "err ruff\n")
    assert [argv for argv, _, _ in repo.ran()] == [RUFF]

    repo.calls.unlink()
    second = repo.tasks("run", "lint", EXIT_TY="4")

    assert second.returncode == 4
    assert [argv for argv, _, _ in repo.ran()] == [RUFF, TY]


@needs_xsh
def test_a_program_that_cannot_start_is_status_127(repo: Repository) -> None:
    (repo.bin / "uv").unlink()

    result = repo.tasks("run", "lint", PATH=str(repo.bin))

    assert result.returncode == 127
    assert result.stderr == "buildlib: cannot run uv\n"


@needs_xsh
def test_a_step_killed_by_a_signal_reports_128_plus_the_signal(tmp_path: Path) -> None:
    assert scenario(tmp_path, "killed", "run", "go").returncode == 128 + signal.SIGKILL


@needs_xsh
@pytest.mark.parametrize("jobs", ["1", "4"])
def test_a_failure_blocks_its_dependents_only_and_the_first_in_plan_order_sets_the_status(tmp_path: Path, jobs: str) -> None:
    planned = json.loads(scenario(tmp_path, "branches", "plan", "go", "--json").stdout)

    result = scenario(tmp_path, "branches", "run", "go", "--jobs", jobs)

    failing = [step["name"] for step in planned["steps"] if step["name"] in ("broken", "other")]
    assert result.returncode == {"broken": 5, "other": 6}[failing[0]]
    assert sorted((tmp_path / "ran").read_text().split()) == ["broken", "healthy", "other"]


@needs_xsh
@pytest.mark.parametrize(("name", "overlapped"), [("shared-resource", False), ("separate-resources", True)])
def test_only_steps_sharing_a_resource_are_kept_apart(tmp_path: Path, name: str, overlapped: bool) -> None:
    result = scenario(tmp_path, name, "run", "go", "--jobs", "2")

    assert result.returncode == 0, result.stderr
    assert (tmp_path / "overlapped").exists() == overlapped


@needs_xsh
@pytest.mark.parametrize(("arguments", "status", "message"), [
    (["plan", "nope", "--json"], 2, "unknown task 'nope'"),
    (["run", "go", "--jobs", "0"], 2, "jobs must be between 1 and 64"),
    (["run", "go", "--jobs", "65"], 2, "jobs must be between 1 and 64"),
    (["run", "go", "--jobs", "many"], 2, "expects Int"),
    (["run", "go", "extra"], 2, "unexpected positional argument"),
    (["run", "go", "--json"], 2, "usage:"),
    (["plan", "go"], 2, "usage:"),
])
def test_bad_arguments_are_refused_before_anything_runs(tmp_path: Path, arguments: list[str], status: int,
                                                        message: str) -> None:
    result = scenario(tmp_path, "sentinel", *arguments)

    assert result.returncode == status
    assert message in result.stderr
    assert not (tmp_path / "acted").exists()


@needs_xsh
@pytest.mark.parametrize(("name", "message"), [
    ("unselected-cycle", "task dependency cycle"),
    ("unselected-missing", "missing task prerequisites: gone"),
    ("duplicate-resource", "resource names must be distinct"),
    ("no-program", "argv needs a program"),
])
def test_a_bad_declaration_anywhere_in_the_catalog_refuses_plan_and_run(tmp_path: Path, name: str, message: str) -> None:
    for arguments in (["plan", "go", "--json"], ["run", "go"]):
        result = scenario(tmp_path, name, *arguments)

        assert result.returncode == 1
        assert message in result.stderr
        assert result.stdout == ""
    assert not (tmp_path / "acted").exists()


@needs_xsh
def test_clean_removes_exactly_the_build_outputs_and_accepts_missing_ones(repo: Repository) -> None:
    repo.build_outputs()
    (repo.root / "kept").write_text("kept")

    result = repo.tasks("run", "clean", cwd=repo.base)

    assert (result.returncode, result.stderr) == (0, "")
    assert result.stdout == "rm -rf -- ./build ./dist ./.pytest_cache ./.ruff_cache\n"
    assert [name for name in OUTPUTS if (repo.root / name).exists()] == []
    assert (repo.root / "kept").read_text() == "kept"
    assert repo.tasks("run", "clean").returncode == 0


@needs_xsh
def test_clean_removes_a_link_inside_an_output_without_touching_its_target(repo: Repository) -> None:
    outside = repo.base / "outside"
    outside.mkdir()
    (outside / "precious").write_text("precious")
    (repo.root / "build").mkdir()
    (repo.root / "build/to-directory").symlink_to(outside)
    (repo.root / "build/to-file").symlink_to(outside / "precious")

    assert repo.tasks("run", "clean").returncode == 0

    assert not (repo.root / "build").exists()
    assert (outside / "precious").read_text() == "precious"


@needs_xsh
@pytest.mark.parametrize("kind", ["outside", "inside", "dangling", "file"])
def test_clean_deletes_nothing_when_one_path_is_not_a_local_directory(repo: Repository, kind: str) -> None:
    repo.build_outputs()
    outside = repo.base / "outside"
    outside.mkdir()
    (outside / "precious").write_text("precious")
    shutil.rmtree(repo.root / "dist")
    bad = repo.root / "dist"
    if kind == "file":
        bad.write_text("a file")
    else:
        bad.symlink_to({"outside": outside, "inside": repo.root / "scripts", "dangling": repo.base / "gone"}[kind])

    result = repo.tasks("run", "clean")

    assert (result.returncode, result.stdout) == (1, "")
    assert result.stderr == "buildlib: ./dist must be a local build directory\n"
    assert repo.surviving() == ["build", ".pytest_cache", ".ruff_cache"]
    assert bad.is_symlink() or bad.read_text() == "a file"
    assert (outside / "precious").read_text() == "precious"
    assert (repo.root / "scripts/tasks.xsh").exists()


@needs_xsh
def test_a_path_an_earlier_step_turns_into_a_link_is_refused_before_it_is_removed(tmp_path: Path) -> None:
    root = tmp_path / "root"
    root.mkdir()
    (tmp_path / "outside/inner").mkdir(parents=True)

    result = scenario(root, "linked-later", "run", "go")

    assert result.returncode == 1, result.stderr
    assert result.stderr == "buildlib: ./link/inner passes through a symlink\n"
    assert (tmp_path / "outside/inner").is_dir()


@needs_xsh
@pytest.mark.parametrize(("name", "message"), [
    ("parent-escape", "../outside must name a path inside the repository"),
    ("absolute-escape", "/kept must name a path inside the repository"),
    ("root-itself", "./. must name a path inside the repository"),
    ("linked-parent", "./link/inner passes through a symlink"),
    ("two-removals", "./bad must be a local build directory"),
])
def test_one_unsafe_removal_path_stops_the_run_before_any_deletion(tmp_path: Path, name: str, message: str) -> None:
    root = tmp_path / "root"
    (root / "kept").mkdir(parents=True)
    (tmp_path / "outside/inner").mkdir(parents=True)
    (root / "link").symlink_to(tmp_path / "outside")
    (root / "bad").write_text("a file")

    result = scenario(root, name, "run", "go")

    assert result.returncode == 1, result.stderr
    assert message in result.stderr
    assert (root / "kept").is_dir()
    assert (tmp_path / "outside/inner").is_dir()
    assert not (root / "acted").exists()


def gone(pid: int) -> bool:
    """Whether the process leaves the process table; its new parent reaps it shortly after it dies."""
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.005)
    return False


@needs_xsh
@pytest.mark.parametrize("sent", [signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM], ids=lambda s: s.name)
def test_an_interrupt_stops_the_running_step_starts_no_other_and_is_reported(repo: Repository, sent: signal.Signals) -> None:
    started = repo.base / "pid"
    repo.install_uv(f'#!/bin/sh\necho "$3" >>"$CALLS"\nsleep 30 &\necho $! >"{started}"\nwait\n')
    with subprocess.Popen(repo.command("run", "lint"), env=repo.env, start_new_session=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as runner:
        try:
            deadline = time.monotonic() + 20
            while not (started.exists() and started.read_text().endswith("\n")):
                assert runner.poll() is None, "the runner exited before its step started"
                assert time.monotonic() < deadline, "the step did not start"
                time.sleep(0.005)
            runner.send_signal(sent)
            _, errors = runner.communicate(timeout=20)
        finally:
            runner.kill()
    assert runner.returncode == -sent
    assert errors == f"buildlib: interrupted by {sent.name}\n"
    assert repo.calls.read_text() == "ruff\n"
    assert gone(int(started.read_text()))
    assert list(repo.base.glob(".buildlib-tasks.*")) == []


@pytest.mark.parametrize("command", ["tasks", "plan", "run"])
def test_launcher_runs_the_repository_task_script(tmp_path: Path, command: str) -> None:
    launcher, _, env = seeded_launcher(tmp_path)

    ran = subprocess.run([launcher, command, "lint"], env=env, capture_output=True, text=True, check=True)

    assert ran.stdout.splitlines() == [str(tmp_path / "scripts/tasks.xsh"), "--", command, "lint"]

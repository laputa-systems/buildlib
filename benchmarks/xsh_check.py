"""Run native and differential checks with pinned Rust XSH or a local zxsh candidate."""

import argparse
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Any
from urllib.parse import quote

import reconcile_workload
import xsh_install
import xsh_product
from consumer_tools_check import compare as compare_consumer_tools
from shootout import install_oracle, publication_identity
from workloads import Project, archive, sha256
from xsh_layouts import compare_layouts

from buildlib import targets

TRUE = next(path for path in (Path("/usr/bin/true"), Path("/bin/true")) if path.exists())
FALSE = TRUE.with_name("false")


def drop_observed_at(report: dict[str, Any]) -> None:
    observed = datetime.fromisoformat(report.pop("observed_at"))
    if abs((datetime.now(UTC) - observed).total_seconds()) > 60:
        raise ValueError(f"report observed_at is not the current UTC time: {observed.isoformat()}")


def compare_pilot(xsh: Path, directory: Path, env: dict[str, str]) -> None:
    root = xsh_product.ROOT
    project = Project(directory / "project", "xsh", None, root, TRUE)
    for program in (
        'test "$PILOT_SELECTED" = "exact bytes" && test "$PWD" = "$1" && ! read line',
        "printf hidden; printf hidden >&2; exit 7",
    ):
        argv = ["/bin/sh", "-c", program, "check", str(project.root)]
        project.config.write_text(
            '[project]\njobs = 1\n[project.env]\nPILOT_SELECTED = "exact bytes"\n'
            '[profiles.alternate]\nchecks = ["different"]\n[checks.different]\n'
            f"command = {json.dumps(argv)}\nneeds = []\ntimeout = 3\n"
        )
        args = ["check", "alternate", "--json"]
        commands = ([sys.executable, "-m", "buildlib", *args],
                    [str(xsh), str(root / xsh_product.ENTRY), "--", *args])
        results = []
        for command in commands:
            result = subprocess.run(command, cwd=project.root, env=env | project.env,
                                    capture_output=True, timeout=15, check=False)
            if result.stderr:
                raise ValueError(f"{command[0]}: {result.stderr.decode(errors='replace')}")
            report = json.loads(result.stdout)
            drop_observed_at(report)
            for row in report["results"]:
                del row["duration_seconds"]
            results.append((result.returncode, report))
        if results[0] != results[1]:
            raise ValueError(f"pilot differential mismatch: {results!r}")
        project.check_leftovers()


def readiness_report(command: list[str], cwd: Path, env: dict[str, str]) -> tuple[int, dict[str, Any]]:
    result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, timeout=15, check=False)
    if result.stderr:
        raise ValueError(f"unexpected readiness stderr: {result.stderr!r}")
    report = json.loads(result.stdout)
    drop_observed_at(report)
    for row in report["results"]:
        del row["duration_seconds"]
    return result.returncode, report


def compare_readiness(xsh: Path, cwd: Path, env: dict[str, str]) -> int:
    args = ["check", "dev", "--json"]
    python = [sys.executable, "-m", "buildlib", *args]
    contender = [str(xsh), str(xsh_product.ROOT / xsh_product.ENTRY), "--", *args]
    config = cwd / "buildlib.toml"
    base = '[project]\n[profiles.dev]\nchecks=["join","solo"]\n[profiles.other]\nchecks=["outside"]\n'
    job = f'command=["{TRUE}"]\n'
    graph = (
        '[checks.join]\nneeds=["failed","pass"]\nhint="fix inputs"\n' + job
        + '[checks.solo]\n' + job
        + '[checks.pass]\n' + job
        + f'[checks.failed]\ncommand=["{FALSE}"]\nlevel="custom"\n'
        + '[checks.outside]\ncommand=["/bin/sh","-c","touch ran-outside"]\n'
    )
    cases = [base + graph, base + graph.replace("failed", "zeta").replace("solo", "alpha"),
             base + graph + 'needs=["join-missing"]\n',
             base + graph + 'needs=["outside"]\n',
             base.replace('"join","solo"', '""') + graph,
             base.replace('"join","solo"', '') + graph,
             base.replace('profiles.dev', 'profiles.absent') + graph,
             base.replace('[project]', '[project]\njobs=true') + graph,
             base.replace('[project]', '[project]\njobs=65') + graph,
             base.replace('[project]', '[project]\nunknown=true') + graph,
             base.replace('[project]', '[project.env]\nPATH="/bin"') + graph,
             base.replace('[project]', '[project.env]\n"bad-name"="value"') + graph,
             base.replace('[project]', '[project.env]\nBAD="\\u0000"') + graph,
             base.replace('[project]', '[project.env]\nBAD=3') + graph,
             base + graph + 'unknown=true\n',
             base + graph + 'timeout=0\n',
             base + graph + 'timeout=true\n',
             base + graph + 'timeout=0.75\n',
             base + graph + '[malformed\n']
    for index, source in enumerate(cases):
        config.write_text(source)
        expected = readiness_report(python, cwd, env)
        actual = readiness_report(contender, cwd, env)
        if expected != actual:
            raise ValueError(f"readiness case {index}: Python={expected!r}, XSH={actual!r}")
        if (cwd / "ran-outside").exists():
            raise ValueError(f"readiness case {index}: unselected check ran")
    return len(cases) + compare_native(python, contender, cwd, env) + compare_exec(python, contender, cwd, env)


def compare_native(python: list[str], contender: list[str], cwd: Path, env: dict[str, str]) -> int:
    report = {"operation": "sample", "target": {"registry": "cargo", "bucket": None},
              "checks": [{"name": "auth", "status": "pass", "target": "", "hint": ""}],
              "evidence": {"local": "pass"}, "ready": True, "observed_at": 1}
    reports = [report, {**report, "ready": False}, {**report, "operation": "other"},
               {**report, "checks": [{**report["checks"][0], "status": "skipped"}]}]
    config = cwd / "buildlib.toml"
    config.write_text('[project]\n[profiles.dev]\nchecks=["native"]\n[checks.native]\n'
                      'command=["/bin/cat","native.json"]\nkind="native"\nnative_operation="sample"\n')
    for index, document in enumerate(reports):
        (cwd / "native.json").write_text(json.dumps(document))
        expected = readiness_report(python, cwd, env)
        actual = readiness_report(contender, cwd, env)
        if expected != actual:
            raise ValueError(f"native case {index}: Python={expected!r}, XSH={actual!r}")
    (cwd / "native.json").unlink()
    return len(reports)


def compare_exec(python: list[str], contender: list[str], cwd: Path, env: dict[str, str]) -> int:
    config = cwd / "buildlib.toml"
    ready = f'[project]\n[project.env]\nPROBE="seen"\n[profiles.dev]\nchecks=["one"]\n[checks.one]\ncommand=["{TRUE}"]\n'
    cases = [(ready, ["--", "/bin/sh", "-c", 'printf "%s %s" "$PROBE" "$PWD"; exit 7']),
             (ready, []),
             (ready, ["--", "/nonexistent-buildlib-command"]),
             (ready.replace(str(TRUE), str(FALSE)), ["--", "/bin/sh", "-c", "touch ran-anyway"])]
    for index, (source, command) in enumerate(cases):
        config.write_text(source)
        outcomes = []
        for entry in (python[:-3], contender[:-3]):
            result = subprocess.run([*entry, "exec", "--require", "dev", *command], cwd=cwd, env=env,
                                    capture_output=True, timeout=15, check=False)
            output: Any = result.stdout
            if output.startswith(b"{"):
                output = json.loads(output)
                drop_observed_at(output)
                for row in output["results"]:
                    del row["duration_seconds"]
            outcomes.append((result.returncode, output, result.stderr.startswith(b"buildlib: ")))
        if outcomes[0] != outcomes[1]:
            raise ValueError(f"exec case {index}: Python={outcomes[0]!r}, XSH={outcomes[1]!r}")
        if (cwd / "ran-anyway").exists():
            raise ValueError("exec ran its command after a failed check")
    return len(cases)


def compare_cached(xsh: Path, cwd: Path, env: dict[str, str]) -> int:
    triple = targets.native_target().triple
    digest = "d" * 64
    lock = {"schema": 1, "tools": {"rg": {"repository": "laputa-systems/rg", "product": "rg", "tag": "probe",
            "version": "", "assets": {triple: {"name": f"rg-{triple}.tar.xz", "size": 1, "sha256": digest}}}}}
    (cwd / "custom.lock").write_text(json.dumps(lock))
    (cwd / "buildlib.toml").write_text(
        '[project]\ntools=["rg"]\nlock="custom.lock"\n[project.env]\nXDG_CACHE_HOME="cache path"\n'
        '[profiles.dev]\nchecks=["one"]\n[checks.one]\ncommand=["rg"]\n'
    )
    args = ["check", "dev", "--json"]
    python = [sys.executable, "-m", "buildlib", *args]
    contender = [str(xsh), str(xsh_product.ROOT / xsh_product.ENTRY), "--", *args]
    payload = cwd / "cache path" / "laputa-tools" / "rg" / digest
    decoy = cwd / "rg"
    decoy.write_text("#!/bin/sh\nexit 3\n")
    decoy.chmod(0o755)
    env = dict(env, PATH=f"{cwd}:{env['PATH']}")
    program = payload / "rg"
    for state in ("absent", "nonexecutable", "escaped", "valid"):
        if state == "nonexecutable":
            payload.mkdir(parents=True)
            program.write_text("#!/bin/sh\nexit 0\n")
        if state == "escaped":
            program.unlink()
            program.symlink_to(decoy)
        if state == "valid":
            program.unlink()
            program.write_text("#!/bin/sh\nexit 0\n")
            program.chmod(0o755)
        expected = readiness_report(python, cwd, env)
        actual = readiness_report(contender, cwd, env)
        if expected != actual or actual[0] != int(state != "valid"):
            raise ValueError(f"cache {state}: Python={expected!r}, XSH={actual!r}")
        if state == "absent" and (cwd / "cache path").exists():
            raise ValueError("readiness created a missing cache")
    return 4


def child_is_live(pid: int) -> bool:
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True,
                           text=True, timeout=5, check=False).stdout.strip()
    return bool(state and not state.startswith("Z"))


def compare_lifecycle(xsh: Path, directory: Path, env: dict[str, str]) -> None:
    root = xsh_product.ROOT
    for event in (None, "timeout", signal.SIGINT, signal.SIGTERM, "queued INT+TERM"):
        for tool in ("Python", "XSH"):
            marker = directory / "child"
            marker.unlink(missing_ok=True)
            shell = 'sleep 20 & printf "%s\\n" "$!" > "$1"; ' + ("exit 0" if event is None else "wait")
            argv = ["/bin/sh", "-c", shell, "lifecycle", str(marker)]
            timeout = 1 if event == "timeout" else 10
            (directory / "buildlib.toml").write_text(
                '[project]\njobs = 1\n[project.env]\n[profiles.lifecycle]\nchecks = ["child"]\n'
                f"[checks.child]\ncommand = {json.dumps(argv)}\nneeds = []\ntimeout = {timeout}\n"
            )
            args = ["check", "lifecycle", "--json"]
            command = ([sys.executable, "-m", "buildlib", *args] if tool == "Python" else
                       [str(xsh), str(root / xsh_product.ENTRY), "--", *args])
            with subprocess.Popen(command, cwd=directory, env=env, start_new_session=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
                pid = None
                try:
                    deadline = time.monotonic() + 5
                    while not (marker.exists() and marker.stat().st_size):
                        if process.poll() is not None or time.monotonic() >= deadline:
                            raise ValueError(f"{tool} {event}: check did not start")
                        time.sleep(0.005)
                    pid = int(marker.read_text())
                    if isinstance(event, signal.Signals):
                        process.send_signal(event)
                    elif event == "queued INT+TERM":
                        process.send_signal(signal.SIGSTOP)
                        if not os.WIFSTOPPED(os.waitpid(process.pid, os.WUNTRACED)[1]):
                            raise ValueError(f"{tool}: could not queue signals before dispatch")
                        process.send_signal(signal.SIGINT)
                        process.send_signal(signal.SIGTERM)
                        process.send_signal(signal.SIGCONT)
                    output, errors = process.communicate(timeout=5)
                    if isinstance(event, signal.Signals) or event == "queued INT+TERM":
                        status = -event if isinstance(event, signal.Signals) else -signal.SIGTERM
                        expected = (status, b"", b"buildlib: interrupted; stopping checks\n")
                        actual = (process.returncode, output, errors)
                    else:
                        expected = (1, "timed out", b"") if event == "timeout" else (0, "passed", b"")
                        actual = (process.returncode, json.loads(output)["results"][0]["evidence"], errors)
                    require_cleanup = event != "queued INT+TERM" or tool == "XSH"
                    if actual != expected or (require_cleanup and child_is_live(pid)):
                        raise ValueError(f"{tool} {event}: lifecycle mismatch, expected {expected!r}, got {actual!r}")
                finally:
                    if process.poll() is None:
                        process.kill()
                    if pid is not None and child_is_live(pid):
                        try:
                            os.kill(pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass


def compare_parallel_interrupt(xsh: Path, directory: Path, env: dict[str, str]) -> None:
    commands = {
        "Python": [sys.executable, "-m", "buildlib", "check", "parallel", "--json"],
        "XSH": [str(xsh), str(xsh_product.ROOT / xsh_product.ENTRY), "--", "check", "parallel", "--json"],
    }
    markers = [directory / f"active-{index}" for index in range(4)]
    source = '[project]\njobs=4\n[profiles.parallel]\nchecks=["a","b","c","d","queued"]\n'
    for name, marker in zip("abcd", markers, strict=True):
        argv = ["/bin/sh", "-c", 'sleep 20 & echo "$!" > "$1"; wait', "parallel", str(marker)]
        source += f"[checks.{name}]\ncommand={json.dumps(argv)}\n"
    source += '[checks.queued]\nneeds=["a"]\ncommand=["/bin/sh","-c","touch ran-queued"]\n'
    (directory / "buildlib.toml").write_text(source)
    for tool, argv in commands.items():
        for marker in markers:
            marker.unlink(missing_ok=True)
        with subprocess.Popen(argv, cwd=directory, env=env, start_new_session=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
            try:
                deadline = time.monotonic() + 5
                while not all(marker.exists() and marker.stat().st_size for marker in markers):
                    if process.poll() is not None or time.monotonic() >= deadline:
                        raise ValueError(f"{tool}: four concurrent checks did not start")
                    time.sleep(0.005)
                process.send_signal(signal.SIGTERM)
                stdout, stderr = process.communicate(timeout=5)
                if (process.returncode, stdout, stderr) != (
                    -signal.SIGTERM, b"", b"buildlib: interrupted; stopping checks\n",
                ) or any(child_is_live(int(marker.read_text())) for marker in markers) or (directory / "ran-queued").exists():
                    raise ValueError(f"{tool}: parallel interrupt left work or returned the wrong status")
            finally:
                if process.poll() is None:
                    process.kill()
                for marker in markers:
                    if marker.exists() and (pid := marker.read_text().strip()) and child_is_live(int(pid)):
                        try:
                            os.kill(int(pid), signal.SIGKILL)
                        except ProcessLookupError:
                            pass


def compare_install(xsh: Path, directory: Path) -> int:
    root = xsh_product.ROOT
    fixtures = [
        archive(directory / "tiny.tar.xz", TRUE),
        archive(directory / "large.tar.xz", TRUE, large=True),
    ]
    for index, fixture in enumerate(fixtures):
        for lane in ("buildlib", "xsh"):
            project = Project(directory / f"install-{index}-{lane}", lane, None, root, TRUE)
            if lane == "xsh":
                command = xsh_install.command(xsh, root, project, fixture, fixture.path)
            else:
                command = project.install(fixture, fixture.path, cached=False)
            result = subprocess.run(command, cwd=project.root, env=project.env, capture_output=True,
                                    text=True, check=True, timeout=15)
            program = Path(install_oracle(project, fixture, None, result.stdout, result.returncode))
            identity = publication_identity(program, fixture)
            command = ((str(xsh), str(root / xsh_product.XSH / "install.xsh"), "--", *command[5:]) if lane == "xsh"
                       else project.install(fixture, directory / "absent.tar.xz", cached=True))
            result = subprocess.run(command, cwd=project.root, env=project.env, capture_output=True,
                                    text=True, check=True, timeout=15)
            install_oracle(project, fixture, identity, result.stdout, result.returncode)
            if lane == "xsh":
                cached = (*command[:4], "cached", *command[5:])
                result = subprocess.run(cached, cwd=project.root, env=project.env, capture_output=True,
                                        text=True, check=True, timeout=15)
                install_oracle(project, fixture, identity, result.stdout, result.returncode)
                program.chmod(0o644)
                result = subprocess.run(cached, cwd=project.root, env=project.env, capture_output=True,
                                        text=True, check=False, timeout=15)
                if result.returncode != 1 or result.stdout or "not executable" not in result.stderr:
                    raise ValueError(f"XSH cached accepted a non-executable program: {result!r}")

    fixture = fixtures[0]
    project = Project(directory / "escaped-tag", "xsh", None, root, TRUE)
    triple = targets.native_target().triple
    tag = "release/sub +#é"
    url = f"https://github.com/laputa-systems/rg/releases/download/{quote(tag)}/rg-{triple}.tar.xz"
    command = xsh_install.command(xsh, root, project, fixture, fixture.path, url=url)
    lock = json.loads(project.lock.read_text())
    lock["tools"]["rg"]["tag"] = tag
    project.lock.write_text(json.dumps(lock))
    result = subprocess.run(command, cwd=project.root, env=project.env, capture_output=True,
                            text=True, check=True, timeout=15)
    install_oracle(project, fixture, None, result.stdout, result.returncode)
    project.reset_install()
    command = xsh_install.command(xsh, root, project, replace(fixture, size=fixture.size + 1), fixture.path)
    result = subprocess.run(command, cwd=project.root, env=project.env, capture_output=True,
                            text=True, timeout=15, check=False)
    if result.returncode != 1 or "bytes, pinned" not in result.stderr or any(project.install_root.glob("rg/*")):
        raise ValueError(f"XSH accepted a wrong-size asset or did not clean up: {result!r}")
    return 10


def compare_reconciliation(xsh: Path, directory: Path) -> int:
    root = xsh_product.ROOT
    cases = (("normal", 1, True), ("normal", 4, True), ("failure", 4, False), ("coordination", 4, False))
    for variant, jobs, repeat in cases:
        for lane in ("buildlib", "xsh"):
            project = Project(directory / f"reconcile-{variant}-{jobs}-{lane}", lane, None, root, TRUE)
            journey = reconcile_workload.Journey(project, variant)
            journey.reset()
            command = journey.command(xsh if lane == "xsh" else None, root, jobs, repeat=repeat)
            result = subprocess.run(command, cwd=project.root, env=project.env, capture_output=True,
                                    text=True, check=False, timeout=15)
            try:
                journey.validate(result.stdout, result.returncode, repeat=repeat)
            except ValueError as error:
                raise ValueError(f"{variant} with {lane}: {error}: {result.stderr.strip()}") from error
    return len(cases)


def compare_scheduling(xsh: Path, directory: Path) -> str:
    """Require XSH to fill a freed worker slot as Python's rolling dispatch does.

    Two slots: ``first`` fails at once and ``a-waiting`` waits for ``z-release``. Both runtimes must
    start ``z-release`` in the slot ``first`` frees, so all three tasks apply with the same receipt.
    """
    root = xsh_product.ROOT
    receipts = {}
    for lane in ("buildlib", "xsh"):
        project = Project(directory / f"scheduling-{lane}", lane, None, root, TRUE)
        journey = reconcile_workload.Journey(project, "rolling")
        journey.reset()
        result = subprocess.run(journey.command(xsh if lane == "xsh" else None, root, 2, repeat=False),
                                cwd=project.root, env=project.env, capture_output=True, text=True,
                                check=False, timeout=15)
        try:
            receipts[lane] = journey.validate(result.stdout, result.returncode, repeat=False)[0]
        except ValueError as error:
            raise ValueError(f"rolling journey with {lane}: {error}: {result.stderr.strip()}") from error
    if receipts["xsh"] != receipts["buildlib"]:
        raise ValueError(f"XSH rolling journey {receipts['xsh']!r} differs from Python {receipts['buildlib']!r}")
    return "XSH rolling dispatch matches Python (freed slot runs the next ready task)"


AREAS = ("pilot", "readiness", "install", "reconcile", "consumer-tools", "library")
LIBRARY_MODULES = ("elf_file.xsh", "hashing.xsh", "http_status.xsh", "image_bytes.xsh", "lock_text.xsh", "locks.xsh",
                   "macho_file.xsh", "python_json.xsh", "release_assets.xsh",
                   "safe_extract.xsh", "targets.xsh", "tool_lock.xsh")
LIBRARY_TESTS = ("test_xsh_archive.py", "test_xsh_elf.py", "test_xsh_entries.py", "test_xsh_hashing.py", "test_xsh_locks.py", "test_xsh_macho.py",
                 "test_xsh_project.py",
                 "test_xsh_release.py", "test_xsh_targets.py",
                 "test_xsh_tool_lock.py")
PILOT_TESTS = ("readiness_test.xsh::test_buildlib_pilot_reads_and_executes_configuration",)
GRAPH_TESTS = (
    "check_graph_test.xsh::test_validation_sees_unselected_missing_prerequisites_and_cycles",
    "check_graph_test.xsh::test_selection_preserves_first_discovery_and_topological_waves",
    "check_graph_test.xsh::test_graph_diagnostics_match_buildlib_dag",
    "check_graph_test.xsh::test_inspection_probes_without_applying",
    "check_graph_test.xsh::test_outcomes_keep_states_and_details",
    "check_graph_test.xsh::test_failures_block_dependents_with_ordered_prerequisites",
    "check_graph_test.xsh::test_selection_excludes_unrelated_tasks_and_applies_nothing_past_a_failure",
    "check_graph_test.xsh::test_reconciling_tasks_apply_even_when_current",
    "check_graph_test.xsh::test_one_worker_starts_the_most_depended_on_task_first",
    "check_graph_test.xsh::test_a_waiting_task_does_not_delay_independent_ready_work",
    "check_graph_test.xsh::test_shared_resources_exclude_each_other_while_others_run",
)
STEPS = ("pilot", "lifecycle", "readiness", "cached", "parallel-interrupt", "install", "layouts", "reconcile", "scheduling", "consumer-tools",
         "library")


@dataclass(frozen=True)
class Plan:
    """Native tests, checked entry files, and differential steps for one or more areas."""

    native_tests: tuple[str, ...]
    entries: tuple[str, ...]
    install_entries: tuple[str, ...]
    steps: tuple[str, ...]


def area_plan(area: str) -> Plan:
    if area == "all":
        parts = [area_plan(name) for name in AREAS]

        def union(field: str) -> tuple[str, ...]:
            return tuple(dict.fromkeys(item for part in parts for item in getattr(part, field)))

        steps = set(union("steps"))
        return Plan(union("native_tests"), union("entries"), union("install_entries"),
                    tuple(step for step in STEPS if step in steps))
    if area not in AREAS:
        raise ValueError(f"unknown XSH area {area!r}")
    if area == "consumer-tools":
        return Plan((), (), ("install.xsh", "../../../benchmarks/xsh/http_install.xsh"), (area,))
    if area == "library":
        return Plan((), LIBRARY_MODULES, (), (area,))
    graph = area in ("readiness", "reconcile")
    steps = ["pilot", "lifecycle"]
    if graph:
        steps += ["readiness", "cached", "parallel-interrupt"]
    if area == "install":
        steps += ["install", "layouts", "cached"]
    if area == "reconcile":
        steps += ["reconcile", "scheduling"]
    return Plan(
        native_tests=PILOT_TESTS + (GRAPH_TESTS if graph else ()),
        entries=("buildlib.xsh", *(("examples/reconcile.xsh",) if area == "reconcile" else ())),
        install_entries=("install.xsh", "tools_cache_key.xsh", "tools_cached.xsh", "tools_install.xsh",
                         "../../../benchmarks/xsh/local_install.xsh") if area == "install" else (),
        steps=tuple(step for step in STEPS if step in steps),
    )


def compare_library(xsh: Path, env: dict[str, str]) -> str:
    """Run the Python library's behavior tests against the XSH library modules."""
    tests = [str(xsh_product.ROOT / "tests" / name) for name in LIBRARY_TESTS]
    subprocess.run([sys.executable, "-m", "pytest", "-q", "-p", "no:cacheprovider", *tests],
                   cwd=xsh_product.ROOT, env={**env, "XSH_LIBRARY": str(xsh)}, timeout=600, check=True)
    return f"XSH library behavior tests passed ({len(tests)} files)"


def run_step(step: str, xsh: Path, directory: Path, env: dict[str, str]) -> str:
    if step == "pilot":
        compare_pilot(xsh, directory, env)
        return "XSH pilot differential checks passed (2 cases)"
    if step == "lifecycle":
        compare_lifecycle(xsh, directory, env)
        return "XSH lifecycle differential checks passed (5 cases)"
    if step == "readiness":
        return f"XSH readiness differential checks passed ({compare_readiness(xsh, directory, env)} cases)"
    if step == "cached":
        return f"XSH cached-tool differential checks passed ({compare_cached(xsh, directory, env)} cases)"
    if step == "parallel-interrupt":
        compare_parallel_interrupt(xsh, directory, env)
        return "XSH parallel interruption check passed (4 running checks)"
    if step == "install":
        return f"XSH install differential checks passed ({compare_install(xsh, directory)} cases)"
    if step == "layouts":
        return f"XSH layout differential checks passed ({compare_layouts(xsh, directory)} cases)"
    if step == "reconcile":
        return f"XSH reconciliation differential checks passed ({compare_reconciliation(xsh, directory)} journeys)"
    if step == "scheduling":
        return compare_scheduling(xsh, directory)
    if step == "consumer-tools":
        return compare_consumer_tools(xsh, directory)
    if step == "library":
        return compare_library(xsh, env)
    raise ValueError(f"unknown XSH check step {step!r}")


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, allow_abbrev=False,
        epilog="Example: PYTHONPATH=src python benchmarks/xsh_check.py --runtime zxsh "
               "--xsh ./bin/zxsh --xsht ./bin/zxsht --area all",
    )
    parser.add_argument("--runtime", choices=("rust", "zxsh"), action="append",
                        help="validate pinned Rust XSH (default) or use distinct files named zxsh and zxsht")
    parser.add_argument("--xsh", required=True, type=Path, help="interpreter executable")
    parser.add_argument("--xsht", required=True, type=Path, help="checker and native test executable")
    parser.add_argument("--provenance", type=Path, help="required for Rust XSH only")
    parser.add_argument("--area", choices=(*AREAS, "all"), required=True, help="checks to run")
    args = parser.parse_args()
    if args.runtime and len(args.runtime) > 1:
        parser.error("specify --runtime only once")
    runtime = args.runtime[0] if args.runtime else "rust"
    if runtime == "rust" and args.provenance is None:
        parser.error("--provenance is required for Rust XSH")
    if runtime == "zxsh" and args.provenance is not None:
        parser.error("--provenance cannot be used with --runtime zxsh")
    try:
        plan = area_plan(args.area)
        xsh = args.xsh.resolve(strict=True)
        xsht = args.xsht.resolve(strict=True)
        if runtime == "rust":
            xsh_product.runtime_identity(xsh, args.provenance)
            xsh_product.runtime_identity(xsht, args.provenance, tool="xsht")
        else:
            tools = {"zxsh": xsh, "zxsht": xsht}
            for name, binary in tools.items():
                if binary.name != name:
                    raise ValueError(f"expected a resolved executable named {name}, got {binary}")
                if not binary.is_file() or not os.access(binary, os.X_OK):
                    raise ValueError(f"{name} is not an executable file: {binary}")
            if xsh.samefile(xsht):
                raise ValueError("zxsh and zxsht must be distinct files")
            identity = {
                "runtime": runtime,
                "paths": {name: str(binary) for name, binary in tools.items()},
                "sha256": {name: sha256(binary) for name, binary in tools.items()},
            }
            sys.stdout.write(json.dumps(identity) + "\n")
            sys.stdout.flush()
        root = xsh_product.ROOT
        env = {**os.environ, "PYTHONPATH": str(root / "src"), "XSH_BIN": str(xsh)}
        env.pop("XSH_MODULE_PATH", None)
        test_files = sorted({item.split("::")[0] for item in plan.native_tests})
        commands = []
        if plan.entries or test_files:
            commands.append((env, [xsht, "check", *plan.entries, *test_files]))
        if plan.native_tests:
            commands.append((env, [xsht, "test", *(part for item in plan.native_tests for part in ("--exact-id", f"./{item}"))]))
        if plan.install_entries:
            commands.append(({**env, "XSH_MODULE_PATH": str(root / xsh_product.XSH)}, [xsht, "check", *plan.install_entries]))
        for command_env, command in commands:
            subprocess.run(command, cwd=root / xsh_product.XSH, env=command_env, timeout=60, check=True)
        temporary = root / ".work/tmp"
        temporary.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="xsh-check-", dir=temporary) as directory:
            for step in plan.steps:
                sys.stdout.write(run_step(step, xsh, Path(directory), env) + "\n")
                sys.stdout.flush()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.stderr.write(f"test-xsh: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

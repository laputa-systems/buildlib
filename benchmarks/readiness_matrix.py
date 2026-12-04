"""Layered readiness graphs, closure selection, and their independent oracles."""

import json
import shlex
from pathlib import Path

from workloads import PYTHON, TOOL, Graph, Project, readiness_report

ROOTS = {f"root-{i}": () for i in range(8)}
MIDDLE = {f"step-{i}-{j}": (f"root-{i}",) for i in range(8) for j in range(3)}
JOINS = {f"join-{i}": tuple(f"step-{i}-{j}" for j in range(3)) for i in range(8)}
LEAVES = {f"leaf-{i}": (f"join-{i}", f"join-{(i + 1) % 8}") for i in range(8)}
NODES = ROOTS | MIDDLE | JOINS | LEAVES
LAYERED = {f"ready-layered-j{jobs}": Graph(NODES, jobs=jobs) for jobs in (1, 4)}
CLOSURE = {f"ready-closure-j{jobs}": Graph(NODES, jobs=jobs) for jobs in (1, 4)}
EXTRAS = tuple(f"unselected-{i:03}" for i in range(208))


def configure(
    project: Project, graph: Graph, *, closure: bool = False, control: bool = False, intervals: bool = False,
    stateful: bool = False,
) -> tuple[str, ...]:
    if project.is_mise:
        text = f'[settings]\njobs = {graph.jobs}\n[env]\nSHOOTOUT_MARK = "project"\n'
        command = (str(project.mise), "doctor", "project", "--json")
    else:
        text = f'[project]\njobs = {graph.jobs}\n'
        if closure:
            text += f'tools = ["{TOOL}"]\n'
        text += '[project.env]\nSHOOTOUT_MARK = "project"\n'
        chosen = list(LEAVES) if closure else list(graph.nodes)
        text += f'[profiles.dev]\nchecks = {json.dumps(chosen)}\n'
        if closure:
            text += f'[profiles.other]\nchecks = {json.dumps(EXTRAS[:104])}\n'
            text += f'[profiles.all]\nchecks = {json.dumps(EXTRAS)}\n'
            for name in EXTRAS:
                text += f'[checks.{name}]\ncommand = ["/bin/sh", "-c", "touch ran-unselected; exit 1"]\n'
        command = (*PYTHON, "check", "dev", "--json")
    for name, needs in graph.nodes.items():
        flag = ("state" if stateful else "resource" if graph.resource else "fail" if name == graph.failed
                else "interval" if intervals else "ok" if control else "verify")
        argv = [TOOL if closure else str(project.probe), f"mark-{name}", str(project.root), flag]
        if control:
            argv.extend(f"mark-{parent}" for parent in needs)
        shell = f"exec {shlex.join(argv)}"
        if closure:
            shell = f'test "$SHOOTOUT_INHERITED" = inherited && {shell}'
        if project.is_mise:
            text += (f'[doctor.checks.{name}]\nshell = "/bin/sh -c"\nrun = {json.dumps(shell)}\n'
                     f'depends = {json.dumps(needs)}\ntimeout = "10s"\n')
        else:
            text += (f'[checks.{name}]\ncommand = {json.dumps(["/bin/sh", "-c", shell])}\n'
                     f'needs = {json.dumps(needs)}\ntimeout = 10\n')
            if graph.resource:
                text += 'resources = ["shared"]\n'
    project.config.write_text(text)
    return command


def validate(
    project: Project, graph: Graph, stdout: str, status: int, *,
    program: Path | None = None, intervals: bool = False,
) -> dict[str, object]:
    project.check_leftovers()
    if (project.root / "ran-unselected").exists():
        raise ValueError("an unrelated check ran")
    checks = readiness_report(project, graph, stdout, status)
    report = json.loads(stdout)
    if not project.is_mise and graph.failed:
        for row in report["results"]:
            name = row["name"]
            roots = [graph.failed] if checks[name] != "passed" else []
            prerequisites = [dep for dep in graph.nodes[name] if checks[dep] != "passed"]
            if row["root"] != roots or row["prerequisites"] != prerequisites:
                raise ValueError(f"wrong failure propagation for {name}: {row}")
    if program is None:
        return {"checks": checks}
    markers = {file.name.removeprefix("mark-"): file for file in project.root.glob("mark-*")}
    if markers.keys() != {name for name, state in checks.items() if state != "blocked"}:
        raise ValueError(f"unexpected check execution: {sorted(markers)}")
    spans: dict[str, tuple[int, int]] = {}
    for name, file in markers.items():
        exe, *times = file.read_text().splitlines()
        if Path(exe).resolve() != program.resolve():
            raise ValueError(f"wrong executable for {name}: {exe}")
        if intervals:
            start, finish = map(int, times[0].split())
            spans[name] = start, finish
    result: dict[str, object] = {"checks": checks, "executed_once": sorted(markers)}
    if intervals:
        for name, (start, finish) in spans.items():
            if start >= finish or any(spans[dep][1] > start for dep in graph.nodes[name]):
                raise ValueError(f"wrong prerequisite order or interval for {name}")
        events = sorted(event for start, finish in spans.values() for event in ((start, 1), (finish, -1)))
        active = maximum = 0
        for _, delta in events:
            active += delta
            maximum = max(active, maximum)
        if not 1 <= maximum <= graph.jobs:
            raise ValueError(f"concurrency {maximum} exceeds jobs={graph.jobs}")
        result["max_concurrency"] = maximum
    return result

"""Readiness checks in a resolved project tool environment."""

from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import threading
import time
import tomllib
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import cast

from . import dag, targets

cancelled = threading.Event()


class ProjectError(ValueError):
    pass


@dataclass(frozen=True)
class Check:
    name: str
    command: tuple[str, ...]
    needs: tuple[str, ...]
    resources: frozenset[str]
    timeout: float
    hint: str
    level: str
    kind: str
    native_operation: str


def strings(value: object, label: str, *, empty: bool = True) -> tuple[str, ...]:
    if not isinstance(value, list) or any(not isinstance(item, str) or not item for item in value):
        raise ProjectError(f'{label} must be a list of nonempty strings')
    if not empty and not value:
        raise ProjectError(f'{label} must not be empty')
    return tuple(cast(list[str], value))


def run_process(command: tuple[str, ...], cwd: Path, env: dict[str, str], timeout: float, native: bool) -> tuple[int | None, bytes, str]:
    if cancelled.is_set():
        return None, b'', 'interrupted'
    try:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE if native else subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return None, b'', 'unavailable'
    output = bytearray()
    overflow = threading.Event()

    def read_output() -> None:
        assert process.stdout is not None
        while chunk := os.read(process.stdout.fileno(), 4096):
            if len(output) + len(chunk) > 65536:
                overflow.set()
                return
            output.extend(chunk)

    reader = threading.Thread(target=read_output, daemon=True) if native else None
    if reader:
        reader.start()
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if cancelled.is_set() or overflow.is_set() or remaining <= 0:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
            if reader:
                reader.join(timeout=1)
            if cancelled.is_set():
                return None, b'', 'interrupted'
            return None, b'', 'output exceeded limit' if overflow.is_set() else 'timed out'
        try:
            code = process.wait(timeout=min(remaining, 0.1))
            break
        except subprocess.TimeoutExpired:
            pass
    if reader:
        reader.join(timeout=0.1)
        if reader.is_alive():
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            reader.join(timeout=1)
            return None, b'', 'output remained open'
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    if overflow.is_set():
        return None, b'', 'output exceeded limit'
    return code, bytes(output), 'passed' if code == 0 else 'failed'


def load(root: Path, profile: str) -> tuple[dict[str, object], dict[str, Check], list[str]]:
    try:
        with (root / 'buildlib.toml').open('rb') as stream:
            config = tomllib.load(stream)
        if set(config) != {'project', 'profiles', 'checks'}:
            raise ProjectError('buildlib.toml requires only project, profiles and checks tables')
        project = config['project']
        profiles = config['profiles']
        raw_checks = config['checks']
        if not isinstance(project, dict) or set(project) - {'tools', 'lock', 'jobs', 'env'}:
            raise ProjectError('unknown project key')
        for value in profiles.values():
            if not isinstance(value, dict) or set(value) != {'checks'}:
                raise ProjectError('profile must contain only checks')
        selected = strings(profiles[profile]['checks'], 'profile checks', empty=False)
        checks: dict[str, Check] = {}
        for name, value in raw_checks.items():
            if not isinstance(value, dict) or set(value) - {'command', 'needs', 'resources', 'timeout', 'hint', 'level', 'kind', 'native_operation'}:
                raise ProjectError(f'{name}: unknown check key')
            timeout = value.get('timeout', 30)
            if isinstance(timeout, bool) or not isinstance(timeout, (int, float)) or not 0 < timeout <= 3600:
                raise ProjectError(f'{name}: timeout must be between 0 and 3600 seconds')
            hint = value.get('hint', '')
            level = value.get('level', 'local')
            kind = value.get('kind', 'command')
            native_operation = value.get('native_operation', '')
            if not isinstance(hint, str) or not isinstance(level, str) or not level or kind not in ('command', 'native') or (kind == 'native' and (not isinstance(native_operation, str) or not native_operation)):
                raise ProjectError(f'{name}: invalid hint, level, or kind')
            checks[name] = Check(name, strings(value['command'], 'command', empty=False),
                                 strings(value.get('needs', []), 'needs'),
                                 frozenset(strings(value.get('resources', []), 'resources')),
                                 float(timeout), hint, level, kind, native_operation)
        if not isinstance(project, dict):
            raise ProjectError('project must be a table')
        return cast(dict[str, object], project), checks, list(selected)
    except (OSError, tomllib.TOMLDecodeError, KeyError, TypeError, AttributeError) as exc:
        raise ProjectError('invalid or missing buildlib.toml or profile') from exc


def environment(root: Path, project: dict[str, object]) -> dict[str, str]:
    names = strings(project.get('tools', []), 'project tools')
    env = dict(os.environ)
    overrides = project.get('env', {})
    if not isinstance(overrides, dict) or any(
        not isinstance(key, str) or re.fullmatch(r'[A-Za-z_][A-Za-z0-9_]*', key) is None
        or key == 'PATH' or not isinstance(value, str) or '\0' in value
        for key, value in overrides.items()
    ):
        raise ProjectError('project env must contain valid environment names and string values; PATH is reserved')
    env.update(overrides)
    if names:
        lock_name = project.get('lock', 'tools.lock.json')
        if not isinstance(lock_name, str) or not lock_name:
            raise ProjectError('invalid tool lock')
        from . import tools

        lock = tools.load_lock(root / lock_name)
        cache_home = env.get('XDG_CACHE_HOME') or str(Path(env.get('HOME') or str(Path.home())) / '.cache')
        cache = Path(cache_home) / 'laputa-tools'
        directories = [str(tools.cached(lock, name, cache)) for name in names]
        env['PATH'] = os.pathsep.join([*directories, env.get('PATH', '')])
    return env


def native_result(output: bytes, level: str, operation: str) -> tuple[bool, dict[str, object]]:
    try:
        data = json.loads(output)
        if not isinstance(data, dict) or set(data) != {"operation", "target", "checks", "evidence", "ready", "observed_at"}:
            return False, {}
        target = data["target"]
        if data["operation"] != operation or not isinstance(target, dict) or not target or len(target) > 16:
            return False, {}
        def public(value: object) -> bool:
            return isinstance(value, str) and len(value) <= 1024 and all(ord(c) >= 32 for c in value)
        if any(not public(key) or not (value is None or public(value)) for key, value in target.items()):
            return False, {}
        checks = data["checks"]
        if not isinstance(checks, list) or not 0 < len(checks) <= 64:
            return False, {}
        names = set()
        for item in checks:
            if not isinstance(item, dict) or set(item) != {"name", "status", "target", "hint"}:
                return False, {}
            if not public(item["name"]) or not item["name"] or item["name"] in names or item["status"] not in ("pass", "fail", "skipped"):
                return False, {}
            if not public(item["target"]) or not public(item["hint"]):
                return False, {}
            names.add(item["name"])
        evidence = data["evidence"]
        if not isinstance(evidence, dict) or not isinstance(data["observed_at"], (int, float)) or isinstance(data["observed_at"], bool):
            return False, {}
        ready = data["ready"] is True and all(item["status"] == "pass" for item in checks) and evidence.get(level) == "pass"
        return bool(ready), {"target": target, "checks": checks}
    except (ValueError, UnicodeDecodeError, TypeError):
        return False, {}


def check(root: Path, profile: str, operation: str) -> tuple[dict[str, object], dict[str, str]]:
    project, checks, selected = load(root, profile)
    env = environment(root, project)
    jobs = project.get('jobs', 4)
    if isinstance(jobs, bool) or not isinstance(jobs, int) or not 1 <= jobs <= 64:
        raise ProjectError('jobs must be between 1 and 64')
    evidence: dict[str, tuple[str, float]] = {}
    native_reports: dict[str, dict[str, object]] = {}

    def execute(item: Check) -> dag.Probe:
        started = time.monotonic()
        code, output, detail = run_process(item.command, root, env, item.timeout, item.kind == 'native')
        if item.kind == 'native' and code is not None:
            ready, native = native_result(output, item.level, item.native_operation)
            native_reports[item.name] = native
            if code != 0 or not ready:
                detail = 'native evidence not ready'
                code = None
            else:
                detail = f'{item.level} passed'
        evidence[item.name] = (detail, round(time.monotonic() - started, 3))
        return dag.Probe(code == 0, detail, conflict=code != 0)

    tasks = [dag.Task(item.name, item.needs, lambda item=item: execute(item), lambda: None,
                      lambda: dag.Probe(True), item.resources) for item in checks.values()]
    graph = dag.Graph(tasks).select(selected)
    results = graph._run(jobs, inline_single=True)
    rows = []
    roots: dict[str, set[str]] = {}
    for result in results:
        item = checks[result.name]
        failed_needs = [name for name in item.needs if roots[name]]
        roots[item.name] = ({item.name} if result.state == 'failed' else
                            set().union(*(roots[name] for name in failed_needs)))
        detail, duration = evidence.get(result.name, ('prerequisite failed', 0.0))
        rows.append({'name': item.name, 'state': 'passed' if result.state == 'current' else result.state,
                     'root': sorted(roots[item.name]), 'prerequisites': failed_needs,
                     'hint': item.hint, 'level': item.level,
                     'evidence': detail, 'duration_seconds': duration, 'native': native_reports.get(item.name)})
    report = {'profile': profile, 'operation': operation, 'observed_at': datetime.now(UTC).isoformat(),
              'target': {'cwd': str(root), 'tool_target': targets.native_target().triple},
              'ready': bool(rows) and all(row['state'] == 'passed' for row in rows), 'results': rows}
    return report, env

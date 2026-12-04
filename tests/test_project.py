import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

import pytest


def run(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    return subprocess.run([sys.executable, '-m', 'buildlib', *args], cwd=root, env=env, text=True, capture_output=True)


def config(root: Path, checks: str, selected: str = '"first"') -> None:
    (root / 'buildlib.toml').write_text('[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [' + selected + ']\n' + checks)


@pytest.mark.parametrize(("args", "extra"), [
    (["--help"], ("buildlib.project", "buildlib.dag")),
    (["check", "test", "--json"], ()),
])
def test_cli_defers_unused_imports(tmp_path: Path, args: list[str], extra: tuple[str, ...]) -> None:
    config(tmp_path, '[checks.first]\ncommand = ["/bin/sh", "-c", ":"]\n')
    skipped = ("buildlib.tools", "buildlib.locks", "ssl", "tarfile", "urllib.request", *extra)
    env = os.environ | {"PYTHONPATH": str(Path(__file__).resolve().parents[1] / 'src')}
    result = subprocess.run(
        [sys.executable, "-X", "importtime", "-m", "buildlib", *args],
        cwd=tmp_path, env=env, capture_output=True, text=True,
    )
    assert result.returncode == 0, result.stderr
    imported = {line.rsplit("|", 1)[-1].strip() for line in result.stderr.splitlines() if line.startswith("import time:")}
    assert not imported.intersection(skipped)
    if args[0] == "check":
        assert json.loads(result.stdout)["ready"]
        assert "concurrent.futures" not in imported


def test_parallel_readiness_does_not_import_futures(tmp_path: Path) -> None:
    config(tmp_path, '[checks.first]\ncommand = ["/bin/sh", "-c", ":"]\n'
           '[checks.second]\ncommand = ["/bin/sh", "-c", ":"]\n', '"first", "second"')
    env = os.environ | {"PYTHONPATH": str(Path(__file__).resolve().parents[1] / "src")}
    result = subprocess.run(
        [sys.executable, "-X", "importtime", "-m", "buildlib", "check", "test", "--json"],
        cwd=tmp_path, env=env, capture_output=True, text=True,
    )
    assert result.returncode == 0, result.stderr
    assert [row["name"] for row in json.loads(result.stdout)["results"]] == ["first", "second"]
    assert "concurrent.futures" not in result.stderr


def test_exec_requires_success_in_same_directory_and_environment(tmp_path: Path) -> None:
    config(tmp_path, '''[project.env]
RUSTUP_AUTO_INSTALL = "0"
[checks.first]
command = ["python3", "-c", "import os; assert os.getcwd() == os.environ['EXPECTED'] and os.environ['RUSTUP_AUTO_INSTALL'] == '0'"]
timeout = 3
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    env['EXPECTED'] = str(tmp_path)
    env['RUSTUP_AUTO_INSTALL'] = '1'
    result = subprocess.run([sys.executable, '-m', 'buildlib', 'exec', '--require', 'test', '--', 'python3', '-c', "import os; assert os.environ['RUSTUP_AUTO_INSTALL'] == '0'; print(os.getcwd())"], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert result.returncode == 0
    assert result.stdout.strip() == str(tmp_path)


def test_invalid_project_environment_blocks_checks_and_command(tmp_path: Path) -> None:
    for entry in ('env = "secret-value"', '[project.env]\nPATH = "secret-value"',
                  '[project.env]\n"BAD=KEY" = "secret-value"',
                  '[project.env]\nEMPTY = 1', '[project.env]\nEMPTY = "\\u0000"',
                  '[project.env.nested]\nKEY = "secret-value"'):
        (tmp_path / 'buildlib.toml').write_text('''[project]
''' + entry + '''
[profiles.test]
checks = ["first"]
[checks.first]
command = ["python3", "-c", "open('checked', 'w').close()"]
''')
        result = run(tmp_path, 'exec', '--require', 'test', '--', 'python3', '-c', "open('executed', 'w').close()")
        assert result.returncode == 1
        assert 'secret-value' not in result.stdout + result.stderr
        assert not (tmp_path / 'checked').exists()
        assert not (tmp_path / 'executed').exists()
        checked = run(tmp_path, 'check', 'test', '--json')
        assert checked.returncode == 1
        assert json.loads(checked.stdout)['error']['cause'] == 'invalid configuration'
        assert 'secret-value' not in checked.stdout + checked.stderr


def test_failure_blocks_dependent_and_redacts_output(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "print('sensitive-value'); raise SystemExit(1)"]
timeout = 3
hint = "fix first"
[checks.second]
command = ["python3", "-c", "raise SystemExit(0)"]
needs = ["first"]
timeout = 3
''', '"second"')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    assert 'sensitive-value' not in result.stdout + result.stderr
    data = json.loads(result.stdout)
    assert not data['ready']
    assert [item['state'] for item in data['results']] == ['failed', 'blocked']
    assert data['results'][0]['hint'] == 'fix first'


def test_empty_profile_fails_closed(tmp_path: Path) -> None:
    config(tmp_path, '', '')
    assert run(tmp_path, 'check', 'test', '--json').returncode != 0


def test_timeout_terminates_process_group(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import time; time.sleep(30)"]
timeout = 0.1
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    assert json.loads(result.stdout)['results'][0]['evidence'] == 'timed out'


def test_native_skipped_checks_cannot_pass(tmp_path: Path) -> None:
    from buildlib.project import native_result

    data = {'operation': 'publish-cargo', 'target': {'registry': 'cargo', 'bucket': 'bucket'},
            'checks': [{'name': name, 'status': 'pass', 'target': '', 'hint': ''} for name in ('config', 'platform', 'coordinator', 'gateway')],
            'evidence': {'authenticated_read': 'pass', 'planning': 'unverified', 'write': 'unverified', 'roundtrip': 'unverified'},
            'ready': True, 'observed_at': 1}
    assert native_result(json.dumps(data).encode(), 'authenticated_read', 'publish-cargo')[0]
    data['checks'][2]['status'] = 'skipped'
    assert not native_result(json.dumps(data).encode(), 'authenticated_read', 'publish-cargo')[0]


def test_failed_check_does_not_execute_command(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "raise SystemExit(1)"]
''')
    result = run(tmp_path, 'exec', '--require', 'test', '--', 'python3', '-c', "open('executed', 'w').close()")
    assert result.returncode == 1
    assert not (tmp_path / 'executed').exists()


def test_empty_native_output_is_not_readiness(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "pass"]
kind = "native"
native_operation = "example"
level = "public_read"
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1


def test_native_failure_reports_public_cause_and_target(tmp_path: Path) -> None:
    payload = {'operation': 'publish-cargo', 'target': {'registry': 'cargo', 'bucket': 'packages'},
               'checks': [{'name': 'auth', 'status': 'fail', 'target': 'packages', 'hint': 'configure credentials'}],
               'evidence': {'authenticated_read': 'fail'}, 'ready': False, 'observed_at': 1}
    (tmp_path / 'native.json').write_text(json.dumps(payload))
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import pathlib; print(pathlib.Path('native.json').read_text()); raise SystemExit(1)"]
kind = "native"
native_operation = "publish-cargo"
level = "authenticated_read"
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    native = json.loads(result.stdout)['results'][0]['native']
    assert native['target']['bucket'] == 'packages'
    assert native['checks'][0]['hint'] == 'configure credentials'


def test_interrupt_stops_running_check(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import pathlib,time; pathlib.Path('started').touch(); time.sleep(30)"]
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    process = subprocess.Popen([sys.executable, '-m', 'buildlib', 'check', 'test', '--json'], cwd=tmp_path, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 5
        while not (tmp_path / 'started').exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (tmp_path / 'started').exists()
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=3) == -signal.SIGTERM
        assert process.stderr is not None
        assert process.stderr.read().decode() == 'buildlib: interrupted; stopping checks\n'
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def test_timeout_kills_descendants(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import subprocess,time; subprocess.Popen(['python3','-c',\"import pathlib,time; time.sleep(0.8); pathlib.Path('escaped').touch()\"]); time.sleep(30)"]
timeout = 0.2
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    time.sleep(1)
    assert not (tmp_path / 'escaped').exists()


def test_failure_roots_and_direct_prerequisites(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "raise SystemExit(1)"]
[checks.second]
command = ["python3", "-c", "raise SystemExit(1)"]
[checks.middle]
command = ["python3", "-c", "pass"]
needs = ["first"]
[checks.last]
command = ["python3", "-c", "pass"]
needs = ["middle", "second"]
''', '"last"')
    result = run(tmp_path, 'check', 'test', '--json')
    rows = {row['name']: row for row in json.loads(result.stdout)['results']}
    assert rows['middle']['root'] == ['first']
    assert rows['middle']['prerequisites'] == ['first']
    assert rows['last']['root'] == ['first', 'second']
    assert rows['last']['prerequisites'] == ['middle', 'second']


def test_invalid_configuration_returns_json(tmp_path: Path) -> None:
    result = run(tmp_path, 'check', 'missing', '--json')
    assert result.returncode == 1
    assert json.loads(result.stdout)['error']['hint']
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "pass"]
need = ["missing"]
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    assert json.loads(result.stdout)['error']['cause'] == 'invalid configuration'


def test_native_timeout_preserves_cause(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import time; time.sleep(30)"]
timeout = 0.1
kind = "native"
native_operation = "example"
level = "public_read"
''')
    result = run(tmp_path, 'check', 'test', '--json')
    assert json.loads(result.stdout)['results'][0]['evidence'] == 'timed out'


def test_main_restores_signal_handlers(tmp_path: Path) -> None:
    from buildlib.__main__ import main

    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "pass"]
''')
    old = Path.cwd()
    before = {sig: signal.getsignal(sig) for sig in (signal.SIGINT, signal.SIGTERM)}
    try:
        os.chdir(tmp_path)
        assert main(['check', 'test', '--json']) == 0
    finally:
        os.chdir(old)
    assert {sig: signal.getsignal(sig) for sig in before} == before


def test_exec_command_receives_sigterm(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "pass"]
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    process = subprocess.Popen([sys.executable, '-m', 'buildlib', 'exec', '--require', 'test', '--', 'python3', '-c', "import pathlib,time; pathlib.Path('launched').touch(); time.sleep(30)"], cwd=tmp_path, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 5
        while not (tmp_path / 'launched').exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (tmp_path / 'launched').exists()
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=3) == -signal.SIGTERM
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()


def test_missing_locked_tool_reports_json_without_install(tmp_path: Path) -> None:
    (tmp_path / 'tools.lock.json').write_text((Path(__file__).parent / 'fixtures/tools.lock.json').read_text())
    (tmp_path / 'buildlib.toml').write_text('''[project]
tools = ["gluon"]
[profiles.test]
checks = ["first"]
[checks.first]
command = ["python3", "-c", "pass"]
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    env['XDG_CACHE_HOME'] = str(tmp_path / 'cache')
    result = subprocess.run([sys.executable, '-m', 'buildlib', 'check', 'test', '--json'], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert result.returncode == 1
    data = json.loads(result.stdout)
    assert data['error']['cause'] == 'tool unavailable'
    assert data['target']['tool_target']
    assert not (tmp_path / 'cache').exists()


def test_native_unavailable_and_overflow_preserve_cause(tmp_path: Path) -> None:
    for command, cause in (("['missing-readiness-command']", 'unavailable'),
                           ("['python3', '-c', \"print('x' * 70000)\"]", 'output exceeded limit')):
        config(tmp_path, f'''[checks.first]
command = {command}
kind = "native"
native_operation = "example"
level = "public_read"
''')
        result = run(tmp_path, 'check', 'test', '--json')
        assert json.loads(result.stdout)['results'][0]['evidence'] == cause


def test_live_native_reporter_stops_at_first_excess_byte(tmp_path: Path) -> None:
    config(tmp_path, """[checks.first]
command = ["python3", "-c", "import os, pathlib, time; os.write(1, b'x' * 65537); time.sleep(1); pathlib.Path('continued').touch(); time.sleep(30)"]
kind = "native"
native_operation = "example"
level = "public_read"
timeout = 2
""")
    result = run(tmp_path, 'check', 'test', '--json')
    assert result.returncode == 1
    assert json.loads(result.stdout)['results'][0]['evidence'] == 'output exceeded limit'
    assert not (tmp_path / 'continued').exists()


@pytest.mark.parametrize('cache_variable', ['XDG_CACHE_HOME', 'HOME'])
def test_locked_tool_precedes_path_for_check_and_exec(tmp_path: Path, cache_variable: str) -> None:
    from buildlib import targets, tools

    lock_path = tmp_path / 'tools.lock.json'
    lock_path.write_text((Path(__file__).parent / 'fixtures/tools.lock.json').read_text())
    lock = tools.load_lock(lock_path)
    digest = lock.entry('gluon').asset_for(targets.native_target().triple).sha256
    cache_home = tmp_path / 'cache'
    cache_root = cache_home if cache_variable == 'XDG_CACHE_HOME' else cache_home / '.cache'
    tool_dir = cache_root / 'laputa-tools' / 'gluon' / digest
    tool_dir.mkdir(parents=True)
    conflicting = tmp_path / 'conflict'
    conflicting.mkdir()
    for directory, content in ((tool_dir, 'locked'), (conflicting, 'wrong')):
        command = directory / 'ninja'
        command.write_text(f'#!/bin/sh\nprintf "{content}\\n"\n')
        command.chmod(0o755)
    for name in ('gluon-build', 'meson'):
        program = tool_dir / name
        program.write_text('#!/bin/sh\nexit 0\n')
        program.chmod(0o755)
    (tmp_path / 'buildlib.toml').write_text('''[project]
tools = ["gluon"]
[project.env]
''' + cache_variable + ' = ' + json.dumps(str(cache_home)) + '''
[profiles.test]
checks = ["first"]
[checks.first]
command = ["python3", "-c", "import subprocess; assert subprocess.check_output(['ninja'], text=True).strip() == 'locked'"]
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    env.pop('XDG_CACHE_HOME', None)
    env[cache_variable] = str(tmp_path / 'wrong-cache')
    env['PATH'] = str(conflicting) + os.pathsep + env['PATH']
    command = [sys.executable, '-m', 'buildlib']
    checked = subprocess.run([*command, 'check', 'test', '--json'], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert checked.returncode == 0
    assert json.loads(checked.stdout)['ready']
    executed = subprocess.run([*command, 'exec', '--require', 'test', '--', 'ninja'], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert executed.returncode == 0
    assert executed.stdout.strip() == 'locked'

import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path


def run(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    return subprocess.run([sys.executable, '-m', 'buildlib', *args], cwd=root, env=env, text=True, capture_output=True)


def config(root: Path, checks: str, selected: str = '"first"') -> None:
    (root / 'buildlib.toml').write_text('[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [' + selected + ']\n' + checks)


def test_exec_requires_success_in_same_directory_and_environment(tmp_path: Path) -> None:
    config(tmp_path, '''[checks.first]
command = ["python3", "-c", "import os; assert os.getcwd() == os.environ['EXPECTED']"]
timeout = 3
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    env['EXPECTED'] = str(tmp_path)
    result = subprocess.run([sys.executable, '-m', 'buildlib', 'exec', '--require', 'test', '--', 'python3', '-c', 'import os; print(os.getcwd())'], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert result.returncode == 0
    assert result.stdout.strip() == str(tmp_path)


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
    process = subprocess.Popen([sys.executable, '-m', 'buildlib', 'check', 'test', '--json'], cwd=tmp_path, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        deadline = time.monotonic() + 5
        while not (tmp_path / 'started').exists() and time.monotonic() < deadline:
            time.sleep(0.01)
        assert (tmp_path / 'started').exists()
        process.send_signal(signal.SIGTERM)
        assert process.wait(timeout=3) == -signal.SIGTERM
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

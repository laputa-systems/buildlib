import os
import subprocess
import sys
from pathlib import Path

import pytest

from buildlib import targets, tools


@pytest.mark.parametrize('mode', ['missing', 'nonexecutable'])
@pytest.mark.parametrize('args', [('check', 'test', '--json'), ('exec', '--require', 'test', '--', 'ninja')])
def test_broken_gluon_cache_blocks_check_and_exec(tmp_path: Path, mode: str, args: tuple[str, ...]) -> None:
    lock_path = tmp_path / 'tools.lock.json'
    lock_path.write_text((Path(__file__).parent / 'fixtures/tools.lock.json').read_text())
    lock = tools.load_lock(lock_path)
    digest = lock.entry('gluon').asset_for(targets.native_target().triple).sha256
    tool_dir = tmp_path / 'cache/laputa-tools/gluon' / digest
    tool_dir.mkdir(parents=True)
    for name in ('gluon-build', 'meson'):
        path = tool_dir / name
        path.write_text('#!/bin/sh\nexit 0\n')
        path.chmod(0o755)
    if mode == 'nonexecutable':
        (tool_dir / 'ninja').write_text('#!/bin/sh\nexit 0\n')
    host = tmp_path / 'host'
    host.mkdir()
    (host / 'ninja').write_text('#!/bin/sh\nexit 0\n')
    (host / 'ninja').chmod(0o755)
    (tmp_path / 'buildlib.toml').write_text('''[project]
tools = ["gluon"]
[profiles.test]
checks = ["first"]
[checks.first]
command = ["ninja"]
''')
    env = os.environ.copy()
    env['PYTHONPATH'] = str(Path(__file__).resolve().parents[1] / 'src')
    env['XDG_CACHE_HOME'] = str(tmp_path / 'cache')
    env['PATH'] = str(host) + os.pathsep + env['PATH']
    command = [sys.executable, '-m', 'buildlib']
    result = subprocess.run([*command, *args], cwd=tmp_path, env=env, text=True, capture_output=True)
    assert result.returncode == 1
    assert 'ninja' in result.stdout + result.stderr
    assert str(tool_dir) in result.stdout + result.stderr
    assert 'install' in result.stdout + result.stderr

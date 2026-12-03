import os
import subprocess
import sys
from dataclasses import replace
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


@pytest.mark.parametrize('location', ['program', 'program_dir'])
def test_cached_rejects_symlinks_outside_installation(tmp_path: Path, location: str) -> None:
    lock_path = tmp_path / 'tools.lock.json'
    lock_path.write_text((Path(__file__).parent / 'fixtures/tools.lock.json').read_text())
    lock = tools.load_lock(lock_path)
    tool = 'gluon' if location == 'program' else 'cmake'
    if tool == 'cmake':
        lock = tools.ToolsLock(lock.path, {'cmake': replace(lock.entry('gluon'), tool='cmake')})
    digest = lock.entry(tool).asset_for(targets.native_target().triple).sha256
    root = tmp_path / 'cache' / tool / digest
    root.mkdir(parents=True)
    host = tmp_path / 'host'
    host.mkdir()
    names = ('gluon-build', 'meson', 'ninja') if tool == 'gluon' else ('cmake',)
    for name in names:
        program = host / name
        program.write_text('#!/bin/sh\nexit 0\n')
        program.chmod(0o755)
        if location == 'program':
            (root / name).symlink_to(program)
    if location == 'program_dir':
        (root / 'bin').symlink_to(host, target_is_directory=True)
    with pytest.raises(tools.ToolError):
        tools.cached(lock, tool, tmp_path / 'cache')


def test_cached_accepts_internal_program_symlink(tmp_path: Path) -> None:
    lock_path = tmp_path / 'tools.lock.json'
    lock_path.write_text((Path(__file__).parent / 'fixtures/tools.lock.json').read_text())
    lock = tools.load_lock(lock_path)
    digest = lock.entry('gluon').asset_for(targets.native_target().triple).sha256
    root = tmp_path / 'cache/gluon' / digest
    root.mkdir(parents=True)
    program = root / 'gluon-build'
    program.write_text('#!/bin/sh\nexit 0\n')
    program.chmod(0o755)
    for name in ('meson', 'ninja'):
        (root / name).symlink_to('gluon-build')
    assert tools.cached(lock, 'gluon', tmp_path / 'cache') == root


@pytest.mark.parametrize(('tool', 'directory', 'program'), [
    ('ssh', '', 'ssh'),
    ('llvm-dev', 'bin', 'llvm-config'),
])
def test_cached_resolves_producer_product_layout(tmp_path: Path, tool: str, directory: str, program: str) -> None:
    fixture = tools.load_lock(Path(__file__).parent / 'fixtures/tools.lock.json')
    entry = replace(fixture.entry('gluon'), tool=tool)
    lock = tools.ToolsLock(tmp_path / 'tools.lock.json', {tool: entry})
    root = tmp_path / 'cache' / tool / entry.asset_for(targets.native_target().triple).sha256
    bindir = root / directory
    bindir.mkdir(parents=True)
    command = bindir / program
    command.write_text('#!/bin/sh\nexit 0\n')
    command.chmod(0o755)
    assert tools.cached(lock, tool, tmp_path / 'cache') == bindir

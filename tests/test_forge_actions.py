"""The forge-restore and forge-save composite actions, run through their scripts with runner files."""

import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
CONFIGURE = ROOT / "forge-restore" / "configure"
VERIFY = ROOT / "forge-save" / "verify"
CACHE_ACTION = "actions/cache/{}@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0"
INPUT_HASH = "c0ffee"
PREFIX = "forge-build-Linux-X64-x86_64-unknown-linux-musl-"


@dataclass(frozen=True)
class Runner:
    root: Path
    workspace: Path
    temp: Path
    env_file: Path
    output: Path
    links: Path
    payload: Path

    def run(self, script: Path, **overrides: str) -> subprocess.CompletedProcess[str]:
        env = {
            "PATH": f"{self.links}:{os.environ['PATH']}",
            "GITHUB_JOB": "build",
            "GITHUB_SHA": "abc123",
            "GITHUB_WORKSPACE": str(self.workspace),
            "GITHUB_ENV": str(self.env_file),
            "GITHUB_OUTPUT": str(self.output),
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
            "RUNNER_TEMP": str(self.temp),
            "FORGE_TARGET": "x86_64-unknown-linux-musl",
            "FORGE_ENV_FILE": ".github/forge.env",
            "FORGE_INPUT_HASH": INPUT_HASH,
            "FORGE_CONTAINER": "false",
            **overrides,
        }
        return subprocess.run([str(script)], env=env, capture_output=True, text=True, check=False)

    def settings(self, text: str) -> None:
        (self.workspace / ".github" / "forge.env").write_text(text)


@pytest.fixture
def runner(tmp_path: Path) -> Runner:
    workspace = tmp_path / "workspace"
    (workspace / ".github").mkdir(parents=True)
    temp = tmp_path / "temp"
    temp.mkdir()
    # setup publishes the archive's top-level directory; PATH may reach bin/forge through a link.
    payload = tmp_path / "laputa-tools" / "forge" / ("a" * 64)
    (payload / "bin").mkdir(parents=True)
    (payload / "lib").mkdir()
    # The action resolves symlinks, and macOS temporary directories sit under one.
    payload = payload.resolve()
    forge = payload / "bin" / "forge"
    forge.write_text("#!/bin/sh\nexit 0\n")
    forge.chmod(0o755)
    (payload / "lib" / "librustc_codegen_forge.so").write_bytes(b"backend")
    links = tmp_path / "links"
    links.mkdir()
    (links / "forge").symlink_to(forge)
    env_file = tmp_path / "github_env"
    output = tmp_path / "github_output"
    env_file.write_text("")
    output.write_text("")
    selected = Runner(tmp_path, workspace, temp, env_file, output, links, payload)
    selected.settings("")
    return selected


def outputs(path: Path) -> dict[str, str]:
    return dict(line.split("=", 1) for line in path.read_text().splitlines())


def test_restore_exports_settings_store_home_and_resolved_backend(runner: Runner) -> None:
    runner.settings("# Settings that change Forge output.\n\nFORGE_OPT_LEVEL=3\n  # indented comment\nFORGE_FLAGS=a=b c\n")
    result = runner.run(CONFIGURE)
    assert result.returncode == 0, result.stdout + result.stderr
    store = runner.temp / "forge-store"
    home = runner.temp / "forge-home"
    assert runner.env_file.read_text() == (
        "FORGE_OPT_LEVEL=3\n"
        "FORGE_FLAGS=a=b c\n"
        f"FORGE_STORE={store}\n"
        f"FORGE_HOME={home}\n"
        f"FORGE_BACKEND={runner.payload / 'lib' / 'librustc_codegen_forge.so'}\n"
    )
    assert home.is_dir()
    assert outputs(runner.output) == {
        "key": f"{PREFIX}{INPUT_HASH}-abc123",
        "scope": f"{PREFIX}{INPUT_HASH}-",
        "prefix": PREFIX,
        "store": str(store),
    }


def test_restore_accepts_a_file_without_settings_or_final_newline(runner: Runner) -> None:
    runner.settings("FORGE_OPT_LEVEL=3")
    assert runner.run(CONFIGURE).returncode == 0
    assert runner.env_file.read_text().splitlines()[0] == "FORGE_OPT_LEVEL=3"
    runner.env_file.write_text("")
    runner.settings("# nothing yet\n")
    assert runner.run(CONFIGURE).returncode == 0
    assert runner.env_file.read_text().startswith("FORGE_STORE=")


def test_restore_selects_the_dylib_on_macos(runner: Runner) -> None:
    (runner.payload / "lib" / "librustc_codegen_forge.dylib").write_bytes(b"backend")
    (runner.payload / "lib" / "librustc_codegen_forge.so").unlink()
    result = runner.run(CONFIGURE, RUNNER_OS="macOS", RUNNER_ARCH="ARM64", FORGE_TARGET="aarch64-apple-darwin")
    assert result.returncode == 0, result.stdout + result.stderr
    assert f"FORGE_BACKEND={runner.payload / 'lib' / 'librustc_codegen_forge.dylib'}\n" in runner.env_file.read_text()
    assert outputs(runner.output)["key"] == f"forge-build-macOS-ARM64-aarch64-apple-darwin-{INPUT_HASH}-abc123"


@pytest.mark.parametrize(
    ("text", "message"),
    [
        ("FORGE_STORE=/elsewhere\n", ".github/forge.env:1: forge-restore sets FORGE_STORE itself"),
        ("# x\nFORGE_HOME=/elsewhere\n", ".github/forge.env:2: forge-restore sets FORGE_HOME itself"),
        ("FORGE_BACKEND=/lib.so\n", ".github/forge.env:1: forge-restore sets FORGE_BACKEND itself"),
        ("RUSTFLAGS=-Copt-level=3\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        ("forge_opt=1\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        ("FORGE_OPT\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        ("export FORGE_OPT=1\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        (" FORGE_OPT=1\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        ("FORGE_OPT<<EOF\n", ".github/forge.env:1: expected FORGE_NAME=value"),
        ("FORGE_OPT=1\r\n", ".github/forge.env:1: carriage return; save the file with LF line endings"),
        ("FORGE_OPT=1\nFORGE_OPT=2\n", ".github/forge.env:2: FORGE_OPT is already set on line 1"),
    ],
)
def test_restore_rejects_settings_it_cannot_export(runner: Runner, text: str, message: str) -> None:
    runner.settings(text)
    result = runner.run(CONFIGURE)
    assert result.returncode == 1
    assert result.stdout == f"::error::{message}\n"
    assert runner.env_file.read_text() == ""
    assert runner.output.read_text() == ""


@pytest.mark.parametrize(
    ("overrides", "message"),
    [
        ({"FORGE_TARGET": "x86_64 linux"}, "invalid forge target"),
        ({"FORGE_TARGET": ""}, "invalid forge target"),
        ({"FORGE_ENV_FILE": "/etc/forge.env"}, "env-file must be a relative path inside the workspace: /etc/forge.env"),
        ({"FORGE_ENV_FILE": "../forge.env"}, "env-file must be a relative path inside the workspace: ../forge.env"),
        ({"FORGE_ENV_FILE": "a/../../forge.env"},
         "env-file must be a relative path inside the workspace: a/../../forge.env"),
        ({"FORGE_ENV_FILE": "forge.env"},
         "env-file forge.env does not exist; create it, even empty, so the cache key covers the Forge settings"),
        ({"FORGE_INPUT_HASH": ""}, "hashFiles found none of the cache key inputs"),
    ],
)
def test_restore_rejects_inputs(runner: Runner, overrides: dict[str, str], message: str) -> None:
    result = runner.run(CONFIGURE, **overrides)
    assert result.returncode == 1
    assert result.stdout == f"::error::{message}\n"
    assert runner.env_file.read_text() == ""


def test_restore_requires_forge_and_its_backend(runner: Runner) -> None:
    (runner.payload / "lib" / "librustc_codegen_forge.so").unlink()
    result = runner.run(CONFIGURE)
    assert result.returncode == 1
    backend = runner.payload / "lib" / "librustc_codegen_forge.so"
    assert result.stdout == (
        f"::error::{backend} is missing beside {runner.payload / 'bin' / 'forge'}; "
        "install forge with laputa-systems/buildlib/setup first\n"
    )
    (runner.links / "forge").unlink()
    result = runner.run(CONFIGURE, PATH=f"{runner.links}:/usr/bin:/bin")
    assert result.returncode == 1
    assert result.stdout == "::error::forge is not on PATH; install forge with laputa-systems/buildlib/setup first\n"
    assert runner.env_file.read_text() == ""


def test_save_requires_output_in_the_store(runner: Runner) -> None:
    store = runner.temp / "forge-store"
    result = runner.run(VERIFY)
    assert result.returncode == 1
    assert result.stdout == f"::error::Forge store {store} is missing; run forge-restore before the build\n"
    (store / "units").mkdir(parents=True)
    (store / "units" / "empty").write_bytes(b"")
    result = runner.run(VERIFY)
    assert result.returncode == 1
    assert result.stdout == f"::error::Forge stored no build output in {store}\n"
    (store / "units" / "unit").write_bytes(b"object")
    result = runner.run(VERIFY)
    assert result.returncode == 0, result.stdout + result.stderr
    assert outputs(runner.output) == {"path": str(store)}


def test_save_rejects_an_unknown_container_value(runner: Runner) -> None:
    result = runner.run(VERIFY, FORGE_CONTAINER="yes")
    assert result.returncode == 1
    assert result.stdout == "::error::container must be true or false\n"


def test_restore_action_keys_on_the_lock_inputs_and_env_file() -> None:
    action = (ROOT / "forge-restore" / "action.yml").read_text()
    assert (
        "FORGE_INPUT_HASH: ${{ hashFiles('Cargo.lock', 'rust-toolchain.toml', '.github/tools.lock.json', "
        "inputs.env-file) }}"
    ) in action
    assert "default: .github/forge.env\n" in action
    assert f"uses: {CACHE_ACTION.format('restore')}\n" in action
    assert (
        "        restore-keys: |\n"
        "          ${{ steps.keys.outputs.scope }}\n"
        "          ${{ steps.keys.outputs.prefix }}\n"
    ) in action
    assert '"$GITHUB_ACTION_PATH/configure"' in action
    assert os.access(CONFIGURE, os.X_OK)


def test_save_action_skips_exact_hits_with_the_pinned_cache() -> None:
    action = (ROOT / "forge-save" / "action.yml").read_text()
    assert f"      if: inputs.cache-hit != 'true'\n      uses: {CACHE_ACTION.format('save')}\n" in action
    assert '"$GITHUB_ACTION_PATH/verify"' in action
    assert os.access(VERIFY, os.X_OK)

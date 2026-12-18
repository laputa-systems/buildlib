"""The lock generation behavior tests, run against the XSH ``tool_lock`` module."""

from __future__ import annotations

import json
import subprocess
from pathlib import Path
from typing import Any

import pytest

from buildlib import locks, tools
from test_tools import (
    FakeGitHub,
    flat_archive,
    github,
    lock_for,
    test_lock_entry_for_a_linux_only_tool_names_a_missing_linux_target,
    test_lock_entry_from_sha256sums_fixture,
    test_lock_entry_mold_special_case,
    test_lock_entry_mold_tar_xz_release,
    test_lock_entry_refuses_a_release_that_leaves_out_a_target,
    test_lock_entry_rejects_bad_releases,
    test_lock_entry_std_versioned_and_dev_product_isolation,
    test_write_lock_adds_and_replaces,
)
from xsh_library import ROOT, XSH, call, needs_xsh

__all__ = [
    "github",
    "test_lock_entry_for_a_linux_only_tool_names_a_missing_linux_target",
    "test_lock_entry_from_sha256sums_fixture",
    "test_lock_entry_mold_special_case",
    "test_lock_entry_mold_tar_xz_release",
    "test_lock_entry_refuses_a_release_that_leaves_out_a_target",
    "test_lock_entry_rejects_bad_releases",
    "test_lock_entry_std_versioned_and_dev_product_isolation",
    "test_write_lock_adds_and_replaces",
]

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_tool_lock")]

PYTHON_LOCK_ENTRY = tools.lock_entry
PYTHON_WRITE_LOCK = tools.write_lock


def reply(answer: dict[str, Any]) -> Any:
    if "lock_error" in answer:
        raise locks.LockError(*answer["lock_error"].split(": ", 1))
    if "tool_error" in answer:
        raise tools.ToolError(answer["tool_error"])
    assert "value" in answer, answer
    return answer["value"]


@pytest.fixture
def xsh_tool_lock(
    request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch, tmp_path_factory: pytest.TempPathFactory
) -> None:
    served = tmp_path_factory.mktemp("releases") / "served.json"

    def lock_entry(tool: str, tag: str) -> tools.ToolEntry:
        fake: FakeGitHub = request.getfixturevalue("github")
        served.write_text(json.dumps({path: data.decode() for path, data in fake.files.items()}))
        monkeypatch.setenv("FAKE_RELEASES", str(served))
        entry = reply(call("tool_lock", "lock_entry", tool, tag))
        assets = {triple: tools.AssetPin(**pin) for triple, pin in entry.pop("assets").items()}
        return tools.ToolEntry(tool=tool, assets=assets, **entry)

    def write_lock(path: Path | str, entry: tools.ToolEntry) -> tools.ToolsLock:
        reply(call("tool_lock", "write_lock", str(path), entry.tool, json.dumps(entry.as_dict())))
        return tools.load_lock(path)

    monkeypatch.setattr(tools, "lock_entry", lock_entry)
    monkeypatch.setattr(tools, "write_lock", write_lock)


def test_xsh_lock_file_is_byte_identical_to_python(tmp_path: Path) -> None:
    ours, oracle = tmp_path / "xsh" / "tools.lock.json", tmp_path / "python" / "tools.lock.json"
    for tool, tag in (("rg", "té"), ("fd", "t2"), ("rg", "t3")):
        entry = lock_for(tool, tag, "aarch64-apple-darwin", flat_archive(tool))
        tools.write_lock(ours, entry)
        PYTHON_WRITE_LOCK(oracle, entry)
        assert ours.read_bytes() == oracle.read_bytes()
    assert ours.stat().st_mode & 0o777 == 0o644


def test_xsh_write_lock_keeps_an_invalid_lock(tmp_path: Path) -> None:
    path = tmp_path / "tools.lock.json"
    path.write_text('{"schema": 2, "tools": {}}')
    with pytest.raises(locks.LockError, match="schema must be 1, found 2"):
        tools.write_lock(path, lock_for("rg", "t1", "aarch64-apple-darwin", flat_archive()))
    assert path.read_text() == '{"schema": 2, "tools": {}}'


@pytest.mark.parametrize(
    ("sums", "api"),
    [
        ("{d}  rg-aarch64-apple-darwin.tar.xz\n{d}  rg-aarch64-apple-darwin.tar.xz\n", "{{}}"),
        ("{d}  rg-aarch64-apple-darwin.tar.xz\n", '{{"assets": []}}'),
    ],
)
def test_xsh_release_refusals_match_python(github: FakeGitHub, sums: str, api: str) -> None:
    spec = tools.spec_for("rg")
    github.files[f"/{spec.repository}/releases/download/t1/SHA256SUMS"] = sums.format(d="0" * 64).encode()
    github.files[f"/repos/{spec.repository}/releases/tags/t1"] = api.format().encode()
    with pytest.raises((locks.LockError, tools.ToolError)) as oracle:
        PYTHON_LOCK_ENTRY("rg", "t1")
    with pytest.raises(type(oracle.value)) as ours:
        tools.lock_entry("rg", "t1")
    assert str(ours.value).split(": ", 2)[-1] == str(oracle.value).split(": ", 2)[-1]


def test_xsh_cli_reports_an_unknown_tool(tmp_path: Path) -> None:
    assert XSH is not None
    modules = ROOT / "src/buildlib/xsh"
    result = subprocess.run(
        [XSH, str(modules / "install.xsh"), "--", "tools", "lock", "nope", "--tag", "t1"],
        cwd=tmp_path, env={"XSH_MODULE_PATH": str(modules), "PATH": "/usr/bin:/bin"},
        capture_output=True, text=True, check=False,
    )
    assert result.returncode == 1
    assert result.stderr.startswith("buildlib: unknown tool 'nope' (known: ['ast-grep'")
    assert not (tmp_path / "tools.lock.json").exists()

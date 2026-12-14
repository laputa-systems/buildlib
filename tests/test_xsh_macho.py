"""The Mach-O behavior tests, run against the XSH ``macho_file`` module."""

from __future__ import annotations

import base64
import os
from pathlib import Path

import pytest

from buildlib import macho
from test_macho import *  # noqa: F403
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_macho")]

PYTHON_ONLY = {
    "test_signature_process_contract_and_output_precedence": "patches subprocess.run; covered by the XSH variant below",
    "test_normalization_refuses_metadata_that_outgrows_read_snapshot": "patches signature_metadata_ranges",
    "test_read_header_wraps_unreadable_image_with_original_cause": "asserts Python's __cause__ chain",
}


def reply(operation: str, path: Path):
    answer = call("macho", operation, str(path))
    if "unreadable" in answer:
        raise macho.MachOError(answer["unreadable"])
    return answer["value"]


def header(path: Path) -> macho.MachOHeader:
    return macho.MachOHeader(path=path, **reply("read_header", path))


def build_version(path: Path) -> macho.BuildVersion | None:
    value = reply("build_version", path)
    return None if value is None else macho.BuildVersion(**value)


def load_commands(path: Path) -> list[macho.LoadCommand]:
    return [macho.LoadCommand(item["cmd"], base64.b64decode(item["payload"]), item["offset"])
            for item in reply("load_commands", path)]


def signature_status(path: Path) -> tuple[bool, str]:
    value = reply("signature_status", path)
    valid, detail = value["valid"], value["detail"]
    assert isinstance(valid, bool)
    assert isinstance(detail, str)
    return valid, detail


@pytest.fixture
def xsh_macho(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if reason := PYTHON_ONLY.get(request.node.originalname):
        pytest.skip(reason)
    for name in ("inspect", "dylib_id", "dependencies", "rpaths", "is_macho"):
        monkeypatch.setattr(macho, name, lambda path, name=name: reply(name, path))
    monkeypatch.setattr(macho, "read_header", header)
    monkeypatch.setattr(macho, "build_version", build_version)
    monkeypatch.setattr(macho, "load_commands", load_commands)
    monkeypatch.setattr(macho, "signature_status", signature_status)
    monkeypatch.setattr(macho, "signature_metadata_ranges",
                        lambda path: [(item["offset"], item["size"])
                                      for item in reply("signature_metadata_ranges", path)])
    monkeypatch.setattr(macho, "normalized_bytes", lambda path: base64.b64decode(reply("normalized_bytes", path)))
    monkeypatch.setattr(macho, "find_machos", lambda root: [Path(found) for found in reply("find_machos", root)])


@pytest.mark.parametrize(
    ("status", "stderr", "stdout", "expected"),
    [(0, " valid \n", "ignored", (True, "valid")),
     (7, " failed \n", "ignored", (False, "failed")),
     (0, "", " fallback \n", (True, "fallback")),
     (9, "", "", (False, ""))],
)
def test_xsh_signature_arguments_and_output_precedence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, status: int, stderr: str, stdout: str,
    expected: tuple[bool, str],
) -> None:
    script = tmp_path / "codesign"
    script.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$X_TEST_ARGV"\nprintf "%s" "$X_TEST_STDOUT"\n'
                      'printf "%s" "$X_TEST_STDERR" >&2\nexit "$X_TEST_STATUS"\n')
    script.chmod(0o700)
    monkeypatch.setenv("PATH", f"{tmp_path}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("X_TEST_ARGV", str(tmp_path / "argv"))
    monkeypatch.setenv("X_TEST_STATUS", str(status))
    monkeypatch.setenv("X_TEST_STDERR", stderr)
    monkeypatch.setenv("X_TEST_STDOUT", stdout)
    path = tmp_path / "image with spaces"
    path.write_bytes(b"owned fixture")
    assert signature_status(path) == expected
    assert (tmp_path / "argv").read_text().splitlines() == ["--verify", "--strict", str(path)]

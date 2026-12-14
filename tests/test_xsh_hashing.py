"""The hashing behavior tests, run against the XSH ``hashing`` module."""

from __future__ import annotations

from pathlib import Path

import pytest

from buildlib import hashing
from test_hashing import *  # noqa: F403
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_hashing")]


def digest_file(path: Path) -> tuple[str, int]:
    value = call("hashing", "digest_file", str(path))["value"]
    sha256, size = value["sha256"], value["size"]
    assert isinstance(sha256, str)
    assert isinstance(size, int)
    return sha256, size


def is_sha256(value: object) -> bool:
    if not isinstance(value, str):
        pytest.skip("the XSH signature takes Str, so the checker rejects other types")
    accepted = call("hashing", "is_sha256", value)["value"]
    assert isinstance(accepted, bool)
    return accepted


@pytest.fixture
def xsh_hashing(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if request.node.originalname == "test_digest_streams_a_file_in_bounded_reads":
        pytest.skip("observes Python's read sizes; XSH hashes in the runtime")
    monkeypatch.setattr(hashing, "digest_file", digest_file)
    monkeypatch.setattr(hashing, "sha256_file", lambda path: call("hashing", "sha256_file", str(path))["value"])
    monkeypatch.setattr(hashing, "is_sha256", is_sha256)

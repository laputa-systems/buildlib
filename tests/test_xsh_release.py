"""The release asset behavior tests, run against the XSH ``release_assets`` module."""

from __future__ import annotations

import json
import lzma
import os
from collections.abc import Mapping
from pathlib import Path
from typing import Any

import pytest

from buildlib import release, targets
from test_release import *  # noqa: F403
from test_release import EPOCH, make_tree
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_release")]

PYTHON_ONLY = {
    "test_manifest_name_and_body_use_the_same_product": "passes a Mapping that changes while read",
    "test_manifest_reports_non_string_keys_exactly": "XSH map keys are Str, so the state is unrepresentable",
    "test_checksum_assets_visit_unsafe_names_in_filesystem_byte_order": "substitutes os.fsencode in-process",
}
PYTHON_BUILD = release.build_manifest
PYTHON_CREATE = release.create_archive


def reply(operation: str, *arguments: str) -> Any:
    answer = call("release", operation, *arguments)
    if "release_error" in answer:
        raise release.ReleaseError(answer["release_error"])
    if "unsupported" in answer:
        raise targets.UnsupportedTargetError(answer["unsupported"])
    return answer["value"]


def build_manifest(*, extra: Mapping[str, Any] | None = None, **required: str) -> dict[str, Any]:
    extra = {} if extra is None else extra
    if not all(isinstance(key, str) for key in extra):
        pytest.skip("XSH map keys are Str, so the state is unrepresentable")
    return json.loads(reply("build_manifest", json.dumps({**required, "extra": extra})))


def create_archive(source: Path | str, archive: Path | str, *, mtime: int, prefix: str | None = None) -> Path:
    return Path(reply("create_archive", str(source), str(archive), json.dumps({"mtime": mtime, "prefix": prefix})))


@pytest.fixture
def xsh_release(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if reason := PYTHON_ONLY.get(request.node.originalname):
        pytest.skip(reason)
    for name in ("archive_name", "manifest_name"):
        monkeypatch.setattr(release, name,
                            lambda product, version, target, name=name: reply(name, product, version, target))
    monkeypatch.setattr(release, "build_manifest", build_manifest)
    monkeypatch.setattr(release, "write_manifest", lambda directory, manifest: Path(
        reply("write_manifest", str(directory), json.dumps(dict(manifest)))))
    monkeypatch.setattr(release, "create_archive", create_archive)
    monkeypatch.setattr(release, "write_sha256sums",
                        lambda directory: Path(reply("write_sha256sums", str(directory))))
    monkeypatch.setattr(release, "verify_sha256sums",
                        lambda directory: reply("verify_sha256sums", str(directory)))


def test_xsh_manifest_text_matches_python(tmp_path: Path) -> None:
    extra: Any = {"z": ["caf\u00e9 \U0001f600 \x7f \x00 \\ \"", 1.5, -0.25, 1.5e-7, 1e300, {}, [], None, True],
             "a": {"b": {"d": 1, "c": 2}}}
    required = {"product": "p", "version": "1", "target": "x86_64-unknown-linux-musl",
                "source_revision": "a" * 40, "sources_lock_sha256": "b" * 64}
    ours = reply("build_manifest", json.dumps({**required, "extra": extra}))
    assert ours == json.dumps(PYTHON_BUILD(**required, extra=extra), indent=2) + "\n"


def test_xsh_checksums_refuse_a_name_that_is_not_utf8(tmp_path: Path) -> None:
    Path(os.fsdecode(os.fsencode(tmp_path) + b"/bad-\xff")).write_bytes(b"x")
    with pytest.raises(release.ReleaseError, match="cannot be listed"):
        release.write_sha256sums(tmp_path)


@pytest.mark.parametrize(("prefix", "mtime"), [(None, 0), ("python", EPOCH), ("p", 8**11 + 5)])
def test_xsh_tar_stream_is_byte_identical_to_python(tmp_path: Path, prefix: str | None, mtime: int) -> None:
    tree = make_tree(tmp_path / "tree")
    (tree / "café").write_bytes(b"non-ascii name" * 100)
    (tree / "long-link").symlink_to("target-" * 20)
    (tree / "empty-file").write_bytes(b"")
    (tree / "block").write_bytes(b"x" * 512)
    ours = create_archive(tree, tmp_path / "xsh.tar.xz", mtime=mtime, prefix=prefix)
    oracle = PYTHON_CREATE(tree, tmp_path / "python.tar.xz", mtime=mtime, prefix=prefix)
    assert lzma.decompress(ours.read_bytes()) == lzma.decompress(oracle.read_bytes())

"""The extraction behavior tests, run against the XSH ``safe_extract`` module."""

from __future__ import annotations

import json
import stat
import tarfile
from collections.abc import Callable, Sequence
from pathlib import Path

import pytest

from buildlib import archive
from test_archive import *  # noqa: F403
from test_archive import fresh, pax_symlink, tar_link, write_tar, write_zip
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_extract")]

PYTHON_ONLY = {
    "test_descriptor_extraction_refuses_existing_absolute_parent_link": "extracts into a Python directory descriptor",
    "test_rejects_nul_bytes_that_pax_headers_can_carry": "XSH paths cannot hold NUL; see the XSH variant below",
}


def run(operation: str, source: Path | str, destination: Path | str) -> list[archive.Member]:
    answer = call("extract", operation, str(source), str(destination))
    if "unsafe" in answer:
        raise archive.ArchiveError(answer["unsafe"])
    return [archive.Member(**value) for line in str(answer["stderr"]).splitlines() if line.startswith("members ")
            for value in json.loads(line.removeprefix("members "))]


def extract(source: Path | str, destination: Path | str, *,
            accept: Callable[[Sequence[archive.Member]], None] | None = None) -> None:
    if accept is not None:
        accept(run("list", source, destination))
    run("extract", source, destination)


@pytest.fixture
def xsh_extract(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if reason := PYTHON_ONLY.get(request.node.originalname):
        pytest.skip(reason)
    monkeypatch.setattr(archive, "extract", extract)


@pytest.mark.parametrize(("name", "linkname"), [("a\0b", "c"), ("a", "c\0d")])
def test_xsh_refuses_nul_bytes_that_pax_headers_can_carry(tmp_path: Path, name: str, linkname: str) -> None:
    source = tmp_path / "nul.tar"
    with tarfile.open(source, "w", format=tarfile.PAX_FORMAT) as tar:
        tar.addfile(pax_symlink(name, linkname))
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match=r"nul\.tar: not a readable tar archive: .*NUL"):
        extract(source, destination)
    assert list(destination.iterdir()) == []


def test_xsh_refuses_to_write_through_a_link_already_in_the_destination(tmp_path: Path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    destination = fresh(tmp_path)
    (destination / "out").symlink_to(outside, target_is_directory=True)
    source = write_tar(tmp_path / "a.tar", [("out/file", b"x", 0o644)])
    with pytest.raises(archive.ArchiveError, match=r"a\.tar: member path escapes the root: 'out/file'"):
        extract(source, destination)
    assert list(outside.iterdir()) == []


def test_xsh_creates_a_destination_whose_parents_are_missing(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar", [("dir/file", b"x", 0o755)])
    destination = tmp_path / "new" / "deeper"
    extract(source, destination)
    assert (destination / "dir/file").read_bytes() == b"x"
    assert stat.S_IMODE((destination / "dir/file").stat().st_mode) == 0o755
    assert sorted(path.name for path in destination.parent.iterdir()) == ["deeper"]


@pytest.mark.parametrize(
    "entries",
    [
        [("a", b"first", 0o644), tar_link("b", "a", tarfile.LNKTYPE), ("a", b"second", 0o644)],
        [("a", b"first", 0o644), tar_link("b", "a", tarfile.LNKTYPE), tar_link("a", "c")],
        [tar_link("a", "t"), ("a", b"through", 0o644), tar_link("a", "u")],
    ],
)
def test_xsh_refuses_to_read_a_member_that_is_later_replaced(
    tmp_path: Path, entries: list[tarfile.TarInfo | tuple[str, bytes, int]]
) -> None:
    source = write_tar(tmp_path / "a.tar", entries)
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match=r"a\.tar: a replaced member is read before its replacement"):
        extract(source, destination)
    assert list(destination.iterdir()) == []


@pytest.mark.parametrize("entry", [("caf\udce9", b"x", 0o644), tar_link("link", "caf\udce9")])
def test_xsh_refuses_tar_names_that_are_not_utf8(
    tmp_path: Path, entry: tarfile.TarInfo | tuple[str, bytes, int]
) -> None:
    source = write_tar(tmp_path / "a.tar", [entry])
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match=r"a\.tar: member name is not UTF-8"):
        extract(source, destination)
    assert list(destination.iterdir()) == []


def test_xsh_refuses_zip_names_that_are_not_utf8(tmp_path: Path) -> None:
    source = write_zip(tmp_path / "a.zip", [("cafX", b"x", 0)])
    source.write_bytes(source.read_bytes().replace(b"cafX", b"caf\x82"))
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match=r"a\.zip: member name is not UTF-8"):
        extract(source, destination)
    assert list(destination.iterdir()) == []

"""The extraction behavior tests, run against the XSH ``safe_extract`` module."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tarfile
from collections.abc import Callable, Sequence
from pathlib import Path

import pytest

from buildlib import archive
from test_archive import *  # noqa: F403
from test_archive import directory, fresh, pax_symlink, tar_link, write_tar, write_zip
from xsh_library import ROOT, XSH, call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_extract")]

PYTHON_ONLY = {
    "test_descriptor_extraction_keeps_a_link_through_an_absolute_link_it_may_follow":
        "extracts into a Python directory descriptor",
    "test_a_failed_removal_does_not_stop_the_others": "fails a removal inside the Python process",
    "test_descriptor_extraction_refuses_existing_absolute_parent_link": "extracts into a Python directory descriptor",
    "test_descriptor_extraction_refuses_chained_symlinks": "extracts into a Python directory descriptor",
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


@pytest.mark.parametrize(
    ("entries", "message"),
    [
        ([("a", b"A", 0o644), tar_link("a", "a", tarfile.LNKTYPE)], "a hardlink names itself: 'a'"),
        ([("a", b"A", 0o644), directory("a")], "a member is both a directory and not: 'a'"),
        ([directory("a"), ("a", b"A", 0o644)], "a member is both a directory and not: 'a'"),
    ],
)
def test_xsh_refuses_names_it_cannot_reproduce(
    tmp_path: Path, entries: list[tarfile.TarInfo | tuple[str, bytes, int]], message: str
) -> None:
    source = write_tar(tmp_path / "a.tar", entries)
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match=message):
        extract(source, destination)
    assert list(destination.iterdir()) == []


@pytest.mark.parametrize(("name", "kind"), [("l", tarfile.SYMTYPE), ("d", tarfile.DIRTYPE), ("x/", tarfile.REGTYPE)])
def test_xsh_refuses_a_header_that_would_hide_data(tmp_path: Path, name: str, kind: bytes) -> None:
    info = tarfile.TarInfo(name)
    info.type, info.linkname = kind, "t" if kind == tarfile.SYMTYPE else ""
    hidden = tarfile.TarInfo("hidden")
    hidden.size = 5
    payload = hidden.tobuf(format=tarfile.USTAR_FORMAT) + b"HIDDN".ljust(512, b"\0")
    info.size = len(payload)
    source = tmp_path / "a.tar"
    source.write_bytes(info.tobuf(format=tarfile.USTAR_FORMAT) + payload + bytes(1024))
    destination = fresh(tmp_path)
    with pytest.raises(archive.ArchiveError, match="a header that is not a file carries data"):
        extract(source, destination)
    assert list(destination.iterdir()) == []


def test_xsh_refuses_to_write_a_replaced_member_through_a_destination_link(tmp_path: Path) -> None:
    destination = fresh(tmp_path)
    (destination / "other").write_bytes(b"old")
    (destination / "f").symlink_to("other")
    source = write_tar(tmp_path / "a.tar", [("f", b"new", 0o644), tar_link("f", "keep")])
    with pytest.raises(archive.ArchiveError, match="a replaced member would be written through a link: 'f'"):
        extract(source, destination)
    assert (destination / "other").read_bytes() == b"old"


def test_xsh_removes_its_staging_tree_when_a_path_is_too_long(tmp_path: Path) -> None:
    destination = fresh(tmp_path)
    # Fits under the destination and not under the longer name of the staging tree.
    room = os.pathconf(tmp_path, "PC_PATH_MAX") - 6 - len(os.fsencode(destination))
    parts = ["d" * 99] * (room // 100)
    parts[-1] += "d" * (room % 100)
    # Read-only directories on both sides of the long path must still be removed.
    locked = [directory(name) for name in ("a", "b", "y", "z")]
    for info in locked:
        info.mode = 0o500
    held = [(f"{info.name}/f", b"x", 0o644) for info in locked]
    source = write_tar(tmp_path / "a.tar", [*locked, *held, ("/".join(parts), b"x", 0o644)])
    with pytest.raises(OSError, match="Errno 36"):
        extract(source, destination)
    assert sorted(path.name for path in tmp_path.iterdir()) == ["a.tar", "out"]


def test_xsh_extracts_into_a_mount_point(tmp_path: Path) -> None:
    mounted = ["unshare", "-rm", "sh", "-c", 'mount -t tmpfs tmpfs "$1" && shift && exec "$@"', "sh"]
    destination = fresh(tmp_path)
    probe = subprocess.run([*mounted, str(destination), "true"], capture_output=True, check=False)
    if probe.returncode != 0:
        pytest.skip("needs an unprivileged mount namespace")
    source = write_tar(tmp_path / "a.tar", [("f", b"payload", 0o644)])
    assert XSH is not None
    script = 'mount -t tmpfs tmpfs "$1" && "$2" "$3" -- extract "$4" "$1" >/dev/null && cat "$1/f"'
    result = subprocess.run(
        ["unshare", "-rm", "sh", "-c", script, "sh", str(destination), XSH,
         str(ROOT / "tests/xsh_drivers/extract_driver.xsh"), str(source)],
        env={**os.environ, "XSH_MODULE_PATH": str(ROOT / "src/buildlib/xsh")},
        capture_output=True, check=False, timeout=60,
    )
    assert result.stdout == b"payload", result.stderr


def test_xsh_judges_links_that_fan_out_without_following_each_path(tmp_path: Path) -> None:
    # Following every branch would take 2**45 steps.
    links = [tar_link("l0", ".")] + [tar_link(f"l{n}", f"l{n - 1}/l{n - 1}") for n in range(1, 46)]
    source = write_tar(tmp_path / "a.tar", links)
    with pytest.raises(archive.ArchiveError, match="archive link escapes the root through another link"):
        extract(source, fresh(tmp_path))


def test_xsh_refuses_a_replaced_member_reached_by_another_name(tmp_path: Path) -> None:
    destination = fresh(tmp_path)
    (destination / "d2").mkdir()
    (destination / "d1").symlink_to("d2")
    entries = [("d2/f", b"A", 0o644), ("d1/f", b"B", 0o644), tar_link("d1/f", "d2/f", tarfile.LNKTYPE)]
    source = write_tar(tmp_path / "a.tar", entries)
    with pytest.raises(archive.ArchiveError, match="a replaced member would be written through a link: 'd1/f'"):
        extract(source, destination)

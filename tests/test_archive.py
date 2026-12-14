from __future__ import annotations

import errno
import io
import os
import resource
import stat
import tarfile
import zipfile
from collections.abc import Sequence
from pathlib import Path

import pytest

from buildlib import _dirpath, archive
from buildlib.archive import ArchiveError, Member


def write_tar(path: Path, entries: Sequence[tarfile.TarInfo | tuple[str, bytes, int]]) -> Path:
    with tarfile.open(path, "w:gz") as tar:
        for entry in entries:
            if isinstance(entry, tarfile.TarInfo):
                tar.addfile(entry)
                continue
            name, data, mode = entry
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), mode
            tar.addfile(info, io.BytesIO(data))
    return path


def tar_link(name: str, linkname: str, kind: bytes = tarfile.SYMTYPE) -> tarfile.TarInfo:
    info = tarfile.TarInfo(name)
    info.type, info.linkname = kind, linkname
    return info


def directory(name: str) -> tarfile.TarInfo:
    info = tarfile.TarInfo(name)
    info.type, info.mode = tarfile.DIRTYPE, 0o700
    return info


def pax_symlink(name: str, linkname: str) -> tarfile.TarInfo:
    info = tar_link("placeholder", "placeholder")
    info.pax_headers = {"path": name, "linkpath": linkname}
    return info


def write_zip(path: Path, entries: list[tuple[str, bytes, int]]) -> Path:
    with zipfile.ZipFile(path, "w") as bundle:
        for name, data, unix in entries:
            info = zipfile.ZipInfo(name)
            info.external_attr = unix << 16 if unix else 0x20  # DOS archive bit: no Unix mode
            bundle.writestr(info, data)
    return path


def fresh(tmp_path: Path) -> Path:
    destination = tmp_path / "out"
    destination.mkdir(parents=True)
    return destination


def test_extracts_tar_files_links_and_hardlink_copies(tmp_path: Path) -> None:
    source = write_tar(
        tmp_path / "a.tar.gz",
        [
            directory("pkg/bin/"),
            ("./pkg//bin/tool", b"#!/bin/sh\n", 0o4755),
            ("pkg/data", b"payload", 0),
            tar_link("pkg/lib", "bin/tool"),
            tar_link("pkg/copy", "pkg/bin/tool", tarfile.LNKTYPE),
        ],
    )
    destination = fresh(tmp_path)
    seen: list[Member] = []
    archive.extract(source, destination, accept=seen.extend)
    assert seen == [
        Member("pkg/bin", "directory", 0, 0),
        Member("pkg/bin/tool", "file", 10, 0o4755 & 0o777),
        Member("pkg/data", "file", 7, 0o644),
        Member("pkg/lib", "symlink", 0, 0, "bin/tool"),
        Member("pkg/copy", "hardlink", 0, 0, "pkg/bin/tool"),
    ]
    tool = destination / "pkg/bin/tool"
    assert stat.S_IMODE(tool.stat().st_mode) == 0o755
    assert stat.S_IMODE((destination / "pkg/data").stat().st_mode) == 0o644
    assert os.readlink(destination / "pkg/lib") == "bin/tool"
    copy = destination / "pkg/copy"
    assert copy.read_bytes() == b"#!/bin/sh\n"
    assert not copy.is_symlink()
    assert copy.stat().st_ino != tool.stat().st_ino
    assert stat.S_IMODE(copy.stat().st_mode) == 0o755


def test_extracts_zip_files_directories_and_symlinks(tmp_path: Path) -> None:
    source = write_zip(
        tmp_path / "a.zip",
        [
            ("pkg/", b"", stat.S_IFDIR | 0o755),
            ("pkg/bin/tool", b"binary", stat.S_IFREG | 0o750),
            ("pkg/plain", b"x", 0),
            ("pkg/current", b"bin/tool", stat.S_IFLNK | 0o777),
        ],
    )
    destination = fresh(tmp_path)
    seen: list[Member] = []
    archive.extract(source, destination, accept=seen.extend)
    assert seen == [
        Member("pkg", "directory", 0, 0),
        Member("pkg/bin/tool", "file", 6, 0o750),
        Member("pkg/plain", "file", 1, 0o644),
        Member("pkg/current", "symlink", 0, 0, "bin/tool"),
    ]
    assert stat.S_IMODE((destination / "pkg/bin/tool").stat().st_mode) == 0o750
    assert os.readlink(destination / "pkg/current") == "bin/tool"
    assert (destination / "pkg/current").read_bytes() == b"binary"


def test_accept_sees_every_member_before_any_write(tmp_path: Path) -> None:
    class RefusedError(Exception):
        pass

    def refuse(members: Sequence[Member]) -> None:
        assert [member.name for member in members] == ["a", "b"]
        assert not any(destination.iterdir())
        raise RefusedError

    for source in (
        write_tar(tmp_path / "a.tar.gz", [("a", b"1", 0o644), ("b", b"2", 0o644)]),
        write_zip(tmp_path / "a.zip", [("a", b"1", 0), ("b", b"2", 0)]),
    ):
        destination = fresh(tmp_path / f"{source.name}.d")
        with pytest.raises(RefusedError):
            archive.extract(source, destination, accept=refuse)


def test_rejects_unsafe_zip_paths_and_links(tmp_path: Path) -> None:
    cases = {
        "../evil": ("unsafe archive member path: '../evil'", b"x", 0),
        "/abs": ("unsafe archive member path: '/abs'", b"x", 0),
        "up": ("archive link escapes the root: '../x'", b"../x", stat.S_IFLNK | 0o777),
        "root": ("unsafe archive link target: '/etc'", b"/etc", stat.S_IFLNK | 0o777),
        "fifo": ("a.zip: unsupported member type '0o10000' in 'fifo'", b"", stat.S_IFIFO | 0o644),
    }
    for name, (message, data, unix) in cases.items():
        source = write_zip(tmp_path / "a.zip", [(name, data, unix)])
        with pytest.raises(ArchiveError) as raised:
            archive.extract(source, fresh(tmp_path / name.strip("./")))
        assert str(raised.value) == message


def test_rejects_hardlinks_without_an_earlier_regular_file(tmp_path: Path) -> None:
    cases = {
        "later": [tar_link("copy", "later", tarfile.LNKTYPE), ("later", b"x", 0o644)],
        "link": [tar_link("link", "elsewhere"), tar_link("copy", "link", tarfile.LNKTYPE)],
        "dir": [("dir/file", b"x", 0o644), tar_link("copy", "dir", tarfile.LNKTYPE)],
    }
    for case, entries in cases.items():
        source = write_tar(tmp_path / f"{case}.tar.gz", entries)
        with pytest.raises(ArchiveError, match="hardlink 'copy' names no earlier file"):
            archive.extract(source, fresh(tmp_path / case))
    source = write_tar(tmp_path / "escape.tar.gz", [tar_link("copy", "../outside", tarfile.LNKTYPE)])
    with pytest.raises(ArchiveError, match=r"unsafe archive member path: '\.\./outside'"):
        archive.extract(source, fresh(tmp_path / "escape"))


def test_hardlink_through_an_escaping_directory_link_is_refused(tmp_path: Path) -> None:
    (tmp_path / "secret").write_bytes(b"secret")
    source = write_tar(
        tmp_path / "a.tar.gz", [tar_link("s", "."), tar_link("up", "s/.."), tar_link("copy", "up/secret", tarfile.LNKTYPE)]
    )
    destination = fresh(tmp_path)
    with pytest.raises(ArchiveError):
        archive.extract(source, destination)
    assert not (destination / "copy").exists()


def test_rejects_unreadable_archives(tmp_path: Path) -> None:
    junk = tmp_path / "junk.tar"
    junk.write_bytes(b"not an archive")
    with pytest.raises(ArchiveError, match=r"^junk.tar: not a readable tar archive: "):
        archive.extract(junk, fresh(tmp_path))
    broken = tmp_path / "broken.zip"
    broken.write_bytes(b"PK\x03\x04 truncated")
    with pytest.raises(ArchiveError, match=r"^broken.zip: not a readable zip archive: "):
        archive.extract(broken, fresh(tmp_path / "zip"))


def test_rejects_nul_bytes_that_pax_headers_can_carry(tmp_path: Path) -> None:
    cases = {
        "name": (pax_symlink("a\0b", "c"), "unsafe archive member path: 'a\\x00b'"),
        "link": (pax_symlink("a", "c\0d"), "unsafe archive link target: 'c\\x00d'"),
    }
    for case, (entry, message) in cases.items():
        source = tmp_path / f"{case}.tar"
        with tarfile.open(source, "w", format=tarfile.PAX_FORMAT) as tar:
            tar.addfile(entry)
        with pytest.raises(ArchiveError) as raised:
            archive.extract(source, fresh(tmp_path / case))
        assert str(raised.value) == message


def test_listing_errors_name_the_archive(tmp_path: Path) -> None:
    device = tarfile.TarInfo("null")
    device.type = tarfile.CHRTYPE
    source = write_tar(tmp_path / "dev.tar.gz", [device])
    with pytest.raises(ArchiveError) as raised:
        archive.extract(source, fresh(tmp_path), accept=lambda members: None)
    assert str(raised.value) == "dev.tar.gz: unsupported member type b'3' in 'null'"


def test_a_symlink_replaces_an_earlier_escaping_symlink(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("s", "."), tar_link("a", "s/.."), tar_link("a", "x")])
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert os.readlink(destination / "a") == "x"


def test_no_member_is_written_below_an_earlier_symlink(tmp_path: Path) -> None:
    cases = {
        "traverse": ([directory("real/"), tar_link("link", "real"), ("link/file", b"x", 0o644)], "link/file"),
        "directory": ([directory("real/"), tar_link("link", "real"), directory("link/")], "link"),
        "nested": ([directory("a/real/"), tar_link("a/link", "real"), ("a/link/file", b"x", 0o644)], "a/link/file"),
    }
    for case, (entries, name) in cases.items():
        destination = fresh(tmp_path / case)
        with pytest.raises(ArchiveError) as raised:
            archive.extract(write_tar(tmp_path / f"{case}.tar.gz", entries), destination)
        assert str(raised.value) == f"{case}.tar.gz: member is written through a symlink: {name!r}"
        assert not any(path.is_file() for path in destination.rglob("*"))
    source = write_tar(
        tmp_path / "hard.tar.gz",
        [("real/file", b"x", 0o644), tar_link("link", "real"), tar_link("copy", "link/file", tarfile.LNKTYPE)],
    )
    with pytest.raises(ArchiveError, match="hardlink 'copy' names no earlier file: 'link/file'"):
        archive.extract(source, fresh(tmp_path / "hard"))

def test_descriptor_extraction_refuses_existing_absolute_parent_link(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "input.tar.gz", [("link/file", b"data", 0o644)])
    destination = fresh(tmp_path)
    outside = tmp_path / "outside"
    outside.mkdir()
    (destination / "link").symlink_to(outside, target_is_directory=True)
    fd = os.open(destination, _dirpath.DIRECTORY_FLAGS)
    try:
        with pytest.raises(ArchiveError, match="member path escapes the root"):
            archive.extract(source, _dirpath.DirectoryPath(fd, Path(".")))
    finally:
        os.close(fd)
    assert list(outside.iterdir()) == []

@pytest.mark.parametrize("mode", [0o644, 0o555, 0o000])
def test_directory_modes_in_the_archive_do_not_hide_members(tmp_path: Path, mode: int) -> None:
    outer, inner = directory("d"), directory("d/e")
    outer.mode = inner.mode = mode
    source = write_tar(tmp_path / "a.tar.gz", [outer, inner, ("d/e/f", b"x", 0o644)])
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert (destination / "d/e/f").read_bytes() == b"x"
    assert sorted(path.name for path in tmp_path.iterdir()) == ["a.tar.gz", "out"]


def test_a_later_member_replaces_an_earlier_one(tmp_path: Path) -> None:
    source = write_tar(
        tmp_path / "a.tar.gz",
        [
            ("a", b"first", 0o644),
            ("a", b"second", 0o755),
            tar_link("b", "a", tarfile.LNKTYPE),
            tar_link("c", "a", tarfile.LNKTYPE),
            ("c", b"third", 0o644),
        ],
    )
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert [(destination / name).read_bytes() for name in "abc"] == [b"second", b"second", b"third"]


def test_replacing_a_member_does_not_change_the_mode_of_another(tmp_path: Path) -> None:
    source = write_tar(
        tmp_path / "a.tar.gz", [("a", b"A", 0o755), ("b", b"B", 0o600), tar_link("b", "a", tarfile.LNKTYPE)]
    )
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert [stat.S_IMODE((destination / name).stat().st_mode) for name in "ab"] == [0o755, 0o755]


def test_a_destination_link_through_a_name_that_is_not_utf8_is_refused(tmp_path: Path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    destination = fresh(tmp_path)
    try:
        (destination / "hop\udcff").symlink_to(outside)
    except OSError as error:
        if error.errno != errno.EILSEQ:
            raise
        pytest.skip("the filesystem holds only UTF-8 names")
    (destination / "out").symlink_to("hop\udcff")
    source = write_tar(tmp_path / "a.tar.gz", [("out/file", b"x", 0o644)])
    with pytest.raises(ArchiveError, match="member path escapes the root: 'out/file'"):
        archive.extract(source, destination)
    assert list(outside.iterdir()) == []


def test_a_tar_whose_first_name_looks_like_bzip2_is_a_tar(tmp_path: Path) -> None:
    source = tmp_path / "a.tar"
    with tarfile.open(source, "w") as tar:
        tar.addfile(directory("BZhello"))
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert (destination / "BZhello").is_dir()


CHAIN = {"a": ".", "b": "a/.."}


@pytest.mark.parametrize("order", ["ab", "ba"])
def test_chained_symlinks_cannot_leave_the_destination(tmp_path: Path, order: str) -> None:
    for source in (
        write_tar(tmp_path / "a.tar.gz", [tar_link(name, CHAIN[name]) for name in order]),
        write_zip(tmp_path / "a.zip", [(name, CHAIN[name].encode(), stat.S_IFLNK | 0o777) for name in order]),
    ):
        destination = fresh(tmp_path / source.suffix)
        with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'b'"):
            archive.extract(source, destination)
        assert os.readlink(destination / "a") == "."
        assert not (destination / "b").is_symlink()


def test_a_refused_archive_leaves_no_chained_link_out_of_the_destination(tmp_path: Path) -> None:
    outside = tmp_path / "outside"
    outside.mkdir()
    destination = fresh(tmp_path)
    (destination / "out").symlink_to(outside, target_is_directory=True)
    # Both links are written before the last member is refused.
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("a", "."), tar_link("b", "a/.."), ("out/file", b"x", 0o644)])
    with pytest.raises(ArchiveError, match="member path escapes the root: 'out/file'"):
        archive.extract(source, destination)
    assert not (destination / "b").is_symlink()
    assert list(outside.iterdir()) == []


def test_a_symlink_that_cannot_be_resolved_is_refused(tmp_path: Path) -> None:
    # No file system holds a name this long, so where the link leads cannot be established.
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("x", "n" * 300)])
    destination = fresh(tmp_path)
    with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'x'"):
        archive.extract(source, destination)
    assert not (destination / "x").is_symlink()


def test_a_link_written_under_another_name_is_still_judged(tmp_path: Path) -> None:
    destination = fresh(tmp_path)
    (destination / "p").symlink_to(".")
    (destination / "x").symlink_to("p")
    # The second member redirects `x`, which the first was written through.
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("x/l", ".."), tar_link("p", "q")])
    with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'l'"):
        archive.extract(source, destination)
    assert not (destination / "l").is_symlink()


def test_removing_an_escaping_link_touches_nothing_outside(tmp_path: Path) -> None:
    destination = fresh(tmp_path)
    (destination / "sub").mkdir()
    (destination / "z").symlink_to("sub")
    (destination / "b").symlink_to("z")
    (tmp_path / "l").symlink_to("kept")
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("b/l", "t"), tar_link("a", "."), tar_link("z", "a/..")])
    with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'z'"):
        archive.extract(source, destination)
    assert os.readlink(tmp_path / "l") == "kept"
    assert not (destination / "z").is_symlink()


def test_a_hardlink_cannot_read_from_outside_the_destination(tmp_path: Path) -> None:
    (tmp_path / "secret").write_bytes(b"secret")
    destination = fresh(tmp_path)
    (destination / "x").symlink_to(".")
    entries = [tar_link("a", "."), tar_link("b", "a/.."), tar_link("c", "x/b/secret", tarfile.LNKTYPE)]
    source = write_tar(tmp_path / "a.tar.gz", entries)
    with pytest.raises(ArchiveError, match="names no earlier file"):
        archive.extract(source, destination)
    assert not (destination / "c").exists()
    assert not (destination / "b").is_symlink()


def test_a_path_too_long_to_resolve_cannot_hide_where_a_link_leads(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # A relative destination keeps every path written short enough while its absolute form is not.
    monkeypatch.chdir(tmp_path)
    names = ["d" * 247] * 16
    hop = "/".join(names) + "/" + "s" * 110
    entries: list[tarfile.TarInfo | tuple[str, bytes, int]] = [
        directory("/".join(names[:depth])) for depth in range(1, len(names) + 1)
    ]
    entries += [tar_link(hop, "../" * len(names)), tar_link("escape", f"{hop}/../escaped"), ("escape", b"x", 0o644)]
    source = write_tar(tmp_path / "a.tar.gz", entries)
    fresh(tmp_path)
    with pytest.raises((ArchiveError, OSError), match=r"escapes the root|name too long|Errno 36"):
        archive.extract(source, "out")
    assert not (tmp_path / "escaped").exists()


@pytest.mark.parametrize("spelling", ["relative", "symlinked"])
def test_removes_every_escaping_link_when_one_is_past_the_system_limit(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, spelling: str,
) -> None:
    limit = os.pathconf(tmp_path, "PC_PATH_MAX")
    monkeypatch.chdir(tmp_path)
    if spelling == "relative":
        destination = Path("out")
        real = tmp_path / "out"
        real.mkdir()
    else:
        real = tmp_path / ("p" * 200) / "out"
        real.mkdir(parents=True)
        destination = tmp_path / "out"
        destination.symlink_to(real)
    # The link's directory fits under the limit and the link itself does not.
    depth, spare = divmod(limit - 1 - len(str(real)) - 1, 248)
    names = ["d" * 247] * depth
    long_link = "/".join([*names, "a" * (spare + 1)])
    entries: list[tarfile.TarInfo | tuple[str, bytes, int]] = [
        directory("/".join(names[:count])) for count in range(1, depth + 1)
    ]
    entries += [tar_link(long_link, "t"), tar_link("q", "."), tar_link("w", "q/..")]
    source = write_tar(tmp_path / "a.tar.gz", entries)
    with pytest.raises((ArchiveError, OSError), match=r"escapes the root|name too long|Errno 36"):
        archive.extract(source, destination)
    assert not (real / "w").is_symlink()


def test_removes_an_escaping_link_deeper_than_the_open_file_limit(tmp_path: Path) -> None:
    names = ["a"] * 200
    deep = "/".join(names)
    entries: list[tarfile.TarInfo | tuple[str, bytes, int]] = [
        directory("/".join(names[:count])) for count in range(1, len(names) + 1)
    ]
    entries += [tar_link(f"{deep}/q", "."), tar_link(f"{deep}/w", "q" + "/.." * (len(names) + 1))]
    source = write_tar(tmp_path / "a.tar.gz", entries)
    destination = fresh(tmp_path)
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    resource.setrlimit(resource.RLIMIT_NOFILE, (128, hard))
    try:
        with pytest.raises(ArchiveError, match="escapes the root through another link"):
            archive.extract(source, destination)
    finally:
        resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard))
    assert not (destination / deep / "w").is_symlink()


def test_a_failed_removal_does_not_stop_the_others(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link(name, "q/..") for name in "efw"] + [tar_link("q", ".")])
    destination = fresh(tmp_path)
    unlink = os.unlink

    def refuse(name: str | Path, *, dir_fd: int | None = None) -> None:
        if str(name) in ("e", "f"):
            raise PermissionError(errno.EPERM, "refused", str(name))
        unlink(name, dir_fd=dir_fd)

    monkeypatch.setattr(os, "unlink", refuse)
    with pytest.raises(PermissionError) as caught:
        archive.extract(source, destination)
    assert caught.value.filename == "e"
    assert [(destination / name).is_symlink() for name in "efw"] == [True, True, False]


def test_removes_an_escaping_link_from_a_destination_that_is_a_symlink(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link(name, target) for name, target in CHAIN.items()])
    real = fresh(tmp_path)
    destination = tmp_path / "spelled"
    destination.symlink_to(real)
    with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'b'"):
        archive.extract(source, destination)
    assert not (real / "b").is_symlink()


def test_symlinks_that_only_lead_to_each_other_are_kept(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("x", "y"), tar_link("y", "x")])
    destination = fresh(tmp_path)
    archive.extract(source, destination)
    assert [os.readlink(destination / name) for name in "xy"] == ["y", "x"]


def test_descriptor_extraction_refuses_chained_symlinks(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link(name, target) for name, target in CHAIN.items()])
    destination = fresh(tmp_path)
    fd = os.open(destination, _dirpath.DIRECTORY_FLAGS)
    parent = os.open(tmp_path, _dirpath.DIRECTORY_FLAGS)
    try:
        with pytest.raises(ArchiveError, match="archive link escapes the root through another link: 'b'"):
            archive.extract(_dirpath.DirectoryPath(parent, Path(source.name)),
                            _dirpath.DirectoryPath(fd, Path(".")))
    finally:
        os.close(parent)
        os.close(fd)
    assert not (destination / "b").is_symlink()


def test_descriptor_extraction_keeps_a_link_through_an_absolute_link_it_may_follow(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "a.tar.gz", [tar_link("x", "here/file")])
    destination = fresh(tmp_path)
    (destination / "here").symlink_to(destination / "real")
    fd = os.open(destination, _dirpath.DIRECTORY_FLAGS)
    parent = os.open(tmp_path, _dirpath.DIRECTORY_FLAGS)
    try:
        archive.extract(_dirpath.DirectoryPath(parent, Path(source.name)),
                        _dirpath.DirectoryPath(fd, Path("."), destination))
    finally:
        os.close(parent)
        os.close(fd)
    assert os.readlink(destination / "x") == "here/file"


def test_extract_accepts_string_paths(tmp_path: Path) -> None:
    source = write_tar(tmp_path / "input.tar.gz", [("program", b"data", 0o755)])
    destination = fresh(tmp_path)
    archive.extract(str(source), str(destination))
    assert (destination / "program").read_bytes() == b"data"

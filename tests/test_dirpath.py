import os
import stat
from collections.abc import Iterator
from pathlib import Path

import pytest

from buildlib import _dirpath


@pytest.fixture
def directory(tmp_path: Path) -> Iterator[_dirpath.DirectoryPath]:
    fd = os.open(tmp_path, _dirpath.DIRECTORY_FLAGS)
    try:
        yield _dirpath.DirectoryPath(fd, Path("."))
    finally:
        os.close(fd)


@pytest.mark.parametrize(("uid", "gid", "groups", "mode", "executable"), [
    (0, 9, [], 0o644, False),
    (0, 9, [], 0o010, True),
    (0, 9, [], 0o100, True),
    (0, 9, [], 0o001, True),
    (100, 9, [8], 0o010, False),
    (100, 9, [], 0o100, True),
    (200, 8, [], 0o010, True),
    (200, 9, [8], 0o010, True),
    (200, 9, [8], 0o001, False),
    (200, 9, [], 0o001, True),
    (200, 9, [], 0o640, False),
])
def test_execute_permissions_use_effective_identity(
    monkeypatch: pytest.MonkeyPatch, uid: int, gid: int, groups: list[int], mode: int, executable: bool,
) -> None:
    monkeypatch.setattr(os, "geteuid", lambda: uid)
    monkeypatch.setattr(os, "getegid", lambda: gid)
    monkeypatch.setattr(os, "getgroups", lambda: groups)
    info = os.stat_result((stat.S_IFREG | mode, 0, 0, 1, 100, 8, 0, 0, 0, 0))
    assert _dirpath._can_execute(info) is executable


@pytest.mark.parametrize("name", ["/outside", "../outside"])
def test_paths_must_start_beneath_open_directory(directory: _dirpath.DirectoryPath, name: str) -> None:
    with pytest.raises(ValueError, match=r"^expected a path beneath the opened directory$"):
        _ = directory / name


def test_resolve_preserves_uncreated_descendants(directory: _dirpath.DirectoryPath) -> None:
    assert (directory / "absent" / "future" / "file").resolve() == Path("absent/future/file")


def test_resolve_contained_parent_step(directory: _dirpath.DirectoryPath) -> None:
    (directory / "subdir").mkdir()
    (directory / "shortcut").symlink_to("subdir/../real")
    assert (directory / "shortcut").resolve() == Path("real")
    (directory / "escape").symlink_to("../outside")
    with pytest.raises(ValueError, match=r"^path leaves the opened directory$"):
        (directory / "escape").resolve()


def test_staging_refuses_absolute_links(directory: _dirpath.DirectoryPath) -> None:
    link = directory / "link"
    link.symlink_to("/outside")
    with pytest.raises(ValueError, match=r"^absolute link beneath a private staging directory$"):
        link.resolve()


def test_resolve_link_limit(directory: _dirpath.DirectoryPath) -> None:
    for i in range(41):
        (directory / str(i)).symlink_to(str(i + 1))
    assert (directory / "1").resolve() == Path("41")
    with pytest.raises(ValueError, match=r"^path has cyclic links$"):
        (directory / "0").resolve()


def test_stat_without_links_keeps_final_symlink_and_releases_parent_descriptors(
    directory: _dirpath.DirectoryPath,
) -> None:
    deep = directory / "a/b/c"
    deep.mkdir(parents=True)
    with (deep / "real").open("wb") as output:
        output.write(b"file")
    (deep / "link").symlink_to("real")
    assert stat.S_ISLNK(_dirpath._stat_without_links(directory.fd, Path("a/b/c/link")).st_mode)
    assert os.path.samestat(_dirpath._stat_without_links(directory.fd, Path(".")), os.fstat(directory.fd))


def test_stat_and_kind_checks_follow_a_contained_symlink(directory: _dirpath.DirectoryPath) -> None:
    target = directory / "target"
    target.mkdir()
    link = directory / "link"
    link.symlink_to("target")
    assert os.path.samestat(link.stat(), target.stat())
    assert stat.S_ISLNK(link.stat(follow_symlinks=False).st_mode)
    assert link.is_dir()
    assert link.is_symlink()
    assert not link.is_executable_within(directory)


def test_mkdir_requires_parent_and_refuses_existing_entries(directory: _dirpath.DirectoryPath) -> None:
    with pytest.raises(FileNotFoundError):
        (directory / "missing/child").mkdir()
    child = directory / "parent/child"
    child.mkdir(0o700, parents=True)
    assert stat.S_IMODE(child.stat().st_mode) == 0o700
    with pytest.raises(FileExistsError):
        child.mkdir()
    with (directory / "file").open("wb"):
        pass
    with pytest.raises(FileExistsError):
        (directory / "file").mkdir(exist_ok=True)


def test_mkdir_accepts_a_concurrently_created_parent(
    directory: _dirpath.DirectoryPath, monkeypatch: pytest.MonkeyPatch,
) -> None:
    mkdir = os.mkdir

    def concurrent_mkdir(path: Path, mode: int = 0o777, *, dir_fd: int | None = None) -> None:
        if path == Path("parent"):
            mkdir(path, mode, dir_fd=dir_fd)
        mkdir(path, mode, dir_fd=dir_fd)

    monkeypatch.setattr(os, "mkdir", concurrent_mkdir)
    (directory / "parent/child").mkdir(parents=True)
    assert (directory / "parent/child").is_dir()


def test_open_creates_nonexecutable_file_and_unlink_reports_missing(directory: _dirpath.DirectoryPath) -> None:
    path = directory / "data"
    mask = os.umask(0o022)
    try:
        with path.open("wb") as output:
            output.write(b"content")
    finally:
        os.umask(mask)
    assert stat.S_IMODE(path.stat().st_mode) == 0o644
    path.unlink()
    path.unlink(missing_ok=True)
    with pytest.raises(FileNotFoundError):
        path.unlink()

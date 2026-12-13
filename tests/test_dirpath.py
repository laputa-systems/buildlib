import errno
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
    with (directory / "regular").open("wb"):
        pass
    assert (directory / "regular" / "child").resolve() == Path("regular/child")


def test_resolve_contained_parent_step(directory: _dirpath.DirectoryPath) -> None:
    (directory / "subdir").mkdir()
    (directory / "subdir" / "real").symlink_to("wrong")
    (directory / "real").symlink_to("right")
    (directory / "shortcut").symlink_to("subdir/../real")
    assert (directory / "shortcut").resolve() == Path("right")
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


def test_stat_without_links_keeps_final_symlink_and_open_root(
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


def test_intermediate_symlink_swap_cannot_redirect_operations(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    root = tmp_path / "root"
    outside = tmp_path / "outside"
    (root / "mid" / "sub").mkdir(parents=True)
    (outside / "sub").mkdir(parents=True)
    outside_file = outside / "sub" / "victim"
    outside_file.write_text("keep")
    outside_file.chmod(0o755)
    (outside / "sub" / "link").symlink_to("victim")

    fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    try:
        directory = _dirpath.DirectoryPath(fd, Path("."))

        def reset_mid() -> None:
            mid = root / "mid"
            if mid.is_symlink():
                mid.unlink()
            (mid / "sub").mkdir(parents=True, exist_ok=True)

        def swap_mid() -> None:
            mid = root / "mid"
            if not mid.is_symlink():
                for child in (mid / "sub").iterdir():
                    child.unlink()
                (mid / "sub").rmdir()
                mid.rmdir()
                mid.symlink_to(outside, target_is_directory=True)

        real_resolve = _dirpath.DirectoryPath.resolve
        swap_on_resolve = False

        def resolve_then_swap(self: _dirpath.DirectoryPath) -> Path:
            result = real_resolve(self)
            if swap_on_resolve:
                swap_mid()
            return result

        monkeypatch.setattr(_dirpath.DirectoryPath, "resolve", resolve_then_swap)

        def assert_blocked(action: object) -> None:
            assert callable(action)
            with pytest.raises(OSError, match="mid") as error:
                action()
            assert error.value.errno in {errno.ELOOP, errno.ENOTDIR}

        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/victim").open("wb"))
        assert outside_file.read_text() == "keep"

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/victim").stat())

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: list((directory / "mid/sub").iterdir()))

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/victim").unlink())
        assert outside_file.exists()

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/created").mkdir())
        assert not (outside / "sub" / "created").exists()

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/newlink").symlink_to("target"))
        assert not (outside / "sub" / "newlink").is_symlink()

        swap_on_resolve = False
        reset_mid()
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/link").readlink())

        swap_on_resolve = False
        reset_mid()
        (root / "mid/sub/src").write_text("src")
        swap_on_resolve = True
        assert_blocked(lambda: (directory / "mid/sub/src").rename(directory / "mid/sub/victim"))
        assert outside_file.read_text() == "keep"

        swap_on_resolve = False
        reset_mid()
        prog = root / "mid/sub/victim"
        prog.write_text("prog")
        prog.chmod(0o755)
        real_open = os.open

        def open_swap(file: Path | str, flags: int, mode: int = 0o777, *, dir_fd: int | None = None) -> int:
            if file in (Path("mid/sub"), "mid") and dir_fd == fd:
                swap_mid()
            return real_open(file, flags, mode, dir_fd=dir_fd)

        monkeypatch.setattr(os, "open", open_swap)
        assert not (directory / "mid/sub/victim").is_executable_within(directory / "mid/sub")
    finally:
        os.close(fd)


def test_resolve_holds_intermediate_directory_against_swap(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    root = tmp_path / "root"
    outside = tmp_path / "outside"
    (root / "mid" / "sub").mkdir(parents=True)
    (outside / "sub").mkdir(parents=True)
    (outside / "sub" / "leaf").symlink_to("/outside-target")

    fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    try:
        directory = _dirpath.DirectoryPath(fd, Path("."))
        real_stat = os.stat
        trigger = "mid"
        swapped = False

        def stat_and_swap(
            path: Path | str, *, dir_fd: int | None = None, follow_symlinks: bool = True,
        ) -> os.stat_result:
            nonlocal swapped
            result = real_stat(path, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
            if not swapped and Path(path).name == trigger:
                (root / "mid").rename(tmp_path / f"moved-{trigger}")
                (root / "mid").symlink_to(outside, target_is_directory=True)
                swapped = True
            return result

        monkeypatch.setattr(os, "stat", stat_and_swap)
        with pytest.raises(OSError, match="mid") as error:
            (directory / "mid/sub/leaf").resolve()
        assert error.value.errno in {errno.ELOOP, errno.ENOTDIR}
        assert swapped

        (root / "mid").unlink()
        (root / "mid" / "sub").mkdir(parents=True)
        trigger = "sub"
        swapped = False
        assert (directory / "mid/sub/leaf").resolve() == Path("mid/sub/leaf")
        assert swapped
    finally:
        os.close(fd)


def test_chmod_refuses_swapped_leaf_and_intermediate_symlinks(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    root = tmp_path / "root"
    outside = tmp_path / "outside"
    (root / "mid" / "sub").mkdir(parents=True)
    (outside / "sub").mkdir(parents=True)
    outside_file = outside / "sub" / "victim"
    outside_file.write_text("victim")
    outside_file.chmod(0o644)
    inside_file = root / "mid" / "sub" / "victim"
    inside_file.write_text("inside")
    inside_file.chmod(0o644)

    fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    try:
        directory = _dirpath.DirectoryPath(fd, Path("."))
        (directory / "mid/sub/victim").chmod(0o755)
        assert stat.S_IMODE(inside_file.stat().st_mode) == 0o755

        real_resolve = _dirpath.DirectoryPath.resolve
        mode = "leaf"

        def resolve_then_swap(self: _dirpath.DirectoryPath) -> Path:
            result = real_resolve(self)
            if mode == "leaf":
                inside_file.unlink()
                inside_file.symlink_to(outside_file)
            elif mode == "mid":
                (root / "mid").rename(tmp_path / "moved-mid")
                (root / "mid").symlink_to(outside, target_is_directory=True)
            return result

        monkeypatch.setattr(_dirpath.DirectoryPath, "resolve", resolve_then_swap)

        with pytest.raises(OSError, match="victim") as leaf_error:
            (directory / "mid/sub/victim").chmod(0o755)
        assert leaf_error.value.errno == errno.ELOOP
        assert stat.S_IMODE(outside_file.stat().st_mode) == 0o644

        outside_file.chmod(0o755)
        inside_file.unlink()
        inside_file.write_text("inside")
        inside_file.chmod(0o755)
        mode = "mid"
        with pytest.raises(OSError, match="mid") as mid_error:
            (directory / "mid/sub/victim").chmod(0o644)
        assert mid_error.value.errno in {errno.ELOOP, errno.ENOTDIR}
        assert stat.S_IMODE(outside_file.stat().st_mode) == 0o755
    finally:
        os.close(fd)


def test_resolve_rejects_absolute_link_through_external_symlink(tmp_path: Path) -> None:
    root = tmp_path / "root"
    root.mkdir()
    (root / "real").write_text("inside")
    alias = tmp_path / "alias"
    alias.symlink_to(root, target_is_directory=True)
    (root / "bounce").symlink_to(alias / "real")
    (root / "direct").symlink_to(root.resolve() / "real")

    fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    try:
        directory = _dirpath.DirectoryPath(fd, Path("."), root.resolve())
        assert (directory / "direct").resolve() == Path("real")
        with pytest.raises(ValueError, match="is not in the subpath"):
            (directory / "bounce").resolve()
    finally:
        os.close(fd)


def test_chmod_handles_execute_only_file_and_opath_fallbacks(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    root = tmp_path / "root"
    root.mkdir()
    target = root / "tool"
    target.write_text("binary")
    target.chmod(0o111)

    fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    try:
        directory = _dirpath.DirectoryPath(fd, Path("."))
        (directory / "tool").chmod(0o755)
        assert stat.S_IMODE(target.stat().st_mode) == 0o755

        real_open = os.open
        real_fstat = os.fstat
        real_close = os.close
        opened_fallback: list[int] = []
        closed: list[int] = []

        def open_then_symlink(
            path: Path | str, flags: int, mode: int = 0o777, *, dir_fd: int | None = None,
        ) -> int:
            if flags == _dirpath._CHMOD_FLAGS:
                raise PermissionError("unreadable")
            assert flags == (_dirpath._EXECUTABLE_FLAGS | os.O_NOFOLLOW)
            descriptor = real_open(path, _dirpath._CHMOD_FLAGS, mode, dir_fd=dir_fd)
            opened_fallback.append(descriptor)
            return descriptor

        def fstat_as_symlink(descriptor: int) -> os.stat_result:
            info = real_fstat(descriptor)
            if descriptor in opened_fallback:
                return os.stat_result((stat.S_IFLNK | 0o777, *info[1:]))
            return info

        def track_close(descriptor: int) -> None:
            closed.append(descriptor)
            real_close(descriptor)

        monkeypatch.setattr(os, "open", open_then_symlink)
        monkeypatch.setattr(os, "fstat", fstat_as_symlink)
        monkeypatch.setattr(os, "close", track_close)
        with pytest.raises(OSError, match="tool") as loop_error:
            (directory / "tool").chmod(0o700)
        assert loop_error.value.errno == errno.ELOOP
        assert loop_error.value.strerror == os.strerror(errno.ELOOP)
        assert opened_fallback
        assert opened_fallback[0] in closed

        monkeypatch.undo()
        seen_fd: list[int] = []
        proc_calls: list[tuple[str, int]] = []

        def ebadf_fchmod(descriptor: int, mode: int) -> None:
            seen_fd.append(descriptor)
            raise OSError(errno.EBADF, "bad fd")

        def fake_chmod(path: Path | str, mode: int) -> None:
            proc_calls.append((str(path), mode))

        monkeypatch.setattr(os, "fchmod", ebadf_fchmod)
        monkeypatch.setattr(os, "chmod", fake_chmod)
        (directory / "tool").chmod(0o750)
        assert proc_calls == [(f"/proc/self/fd/{seen_fd[0]}", 0o750)]

        def eperm_fchmod(descriptor: int, mode: int) -> None:
            raise OSError(errno.EPERM, "not permitted")

        monkeypatch.setattr(os, "fchmod", eperm_fchmod)
        with pytest.raises(OSError, match="not permitted") as perm_error:
            (directory / "tool").chmod(0o750)
        assert perm_error.value.errno == errno.EPERM
    finally:
        monkeypatch.undo()
        if target.exists():
            target.chmod(0o644)
        os.close(fd)


def test_close_descriptors_attempts_every_close_and_propagates_first_error(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    root = tmp_path / "root"
    (root / "a" / "b").mkdir(parents=True)
    (root / "real").write_text("ok")
    (root / "a" / "b" / "jump").symlink_to(root.resolve() / "real")

    fd1 = os.open(root / "a", _dirpath.DIRECTORY_FLAGS)
    fd2 = os.open(root / "a" / "b", _dirpath.DIRECTORY_FLAGS)
    fd3 = os.open(root, _dirpath.DIRECTORY_FLAGS)
    real_close = os.close
    attempted: list[int] = []

    def failing_close(descriptor: int) -> None:
        attempted.append(descriptor)
        real_close(descriptor)
        if len(attempted) == 1:
            raise InterruptedError("first close failed")
        if len(attempted) == 2:
            raise OSError("second close failed")

    descriptors: list[int | None] = [fd1, None, fd2, fd3]
    monkeypatch.setattr(os, "close", failing_close)
    try:
        with pytest.raises(InterruptedError, match="first close failed"):
            _dirpath._close_descriptors(descriptors)
        assert set(attempted) == {fd1, fd2, fd3}
        assert len(attempted) == 3
        assert descriptors == []
    finally:
        monkeypatch.undo()
        for remaining in {fd1, fd2, fd3} - set(attempted):
            real_close(remaining)

    root_fd = os.open(root, _dirpath.DIRECTORY_FLAGS)
    resolve_attempts: list[int] = []

    def resolve_failing_close(descriptor: int) -> None:
        resolve_attempts.append(descriptor)
        real_close(descriptor)
        if len(resolve_attempts) == 1:
            raise InterruptedError("interrupted during reset")

    monkeypatch.setattr(os, "close", resolve_failing_close)
    try:
        directory = _dirpath.DirectoryPath(root_fd, Path("."), root.resolve())
        with pytest.raises(InterruptedError, match="interrupted during reset"):
            (directory / "a/b/jump").resolve()
        assert len(resolve_attempts) == 2
        assert len(set(resolve_attempts)) == 2
    finally:
        monkeypatch.undo()
        real_close(root_fd)

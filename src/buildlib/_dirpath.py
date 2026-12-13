"""Paths in a directory held open across cache staging and publication."""

from __future__ import annotations

import errno
import os
import stat
from collections import deque
from collections.abc import Generator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Literal

DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
_CHMOD_FLAGS = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
_EXECUTABLE_FLAGS = getattr(os, "O_PATH", getattr(os, "O_EXEC", os.O_RDONLY | os.O_NONBLOCK))
_SEARCH_FLAGS = getattr(os, "O_PATH", getattr(os, "O_SEARCH", os.O_RDONLY)) | os.O_DIRECTORY | os.O_NOFOLLOW


def _can_execute(info: os.stat_result) -> bool:
    uid = os.geteuid()
    if uid == 0:
        return bool(info.st_mode & (stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH))
    if uid == info.st_uid:
        return bool(info.st_mode & stat.S_IXUSR)
    if info.st_gid == os.getegid() or info.st_gid in os.getgroups():
        return bool(info.st_mode & stat.S_IXGRP)
    return bool(info.st_mode & stat.S_IXOTH)


@contextmanager
def _open_parent(directory: int, path: Path) -> Generator[tuple[int, Path]]:
    parent = directory
    try:
        for component in path.parts[:-1]:
            child = os.open(component, _SEARCH_FLAGS, dir_fd=parent)
            if parent != directory:
                os.close(parent)
            parent = child
        yield parent, Path(path.name or ".")
    finally:
        if parent != directory:
            os.close(parent)


def _stat_without_links(directory: int, path: Path) -> os.stat_result:
    with _open_parent(directory, path) as (parent, name):
        return os.stat(name, dir_fd=parent, follow_symlinks=False)


def _open_for_chmod(parent: int, name: Path) -> int:
    try:
        return os.open(name, _CHMOD_FLAGS, dir_fd=parent)
    except PermissionError:
        descriptor = os.open(name, _EXECUTABLE_FLAGS | os.O_NOFOLLOW, dir_fd=parent)
        try:
            if stat.S_ISLNK(os.fstat(descriptor).st_mode):
                raise OSError(errno.ELOOP, os.strerror(errno.ELOOP), str(name))
        except BaseException:
            os.close(descriptor)
            raise
        return descriptor


def _close_descriptors(descriptors: list[int | None]) -> None:
    first_error: BaseException | None = None
    pending = list(reversed(descriptors))
    descriptors.clear()
    for descriptor in pending:
        if descriptor is None:
            continue
        try:
            os.close(descriptor)
        except BaseException as error:
            if first_error is None:
                first_error = error
    if first_error is not None:
        raise first_error


@dataclass(frozen=True)
class DirectoryPath:
    fd: int
    path: Path
    absolute_root: Path | None = None

    def __post_init__(self) -> None:
        if self.path.is_absolute() or ".." in self.path.parts:
            raise ValueError("expected a path beneath the opened directory")

    def __truediv__(self, name: Path | str) -> DirectoryPath:
        return DirectoryPath(self.fd, self.path / name, self.absolute_root)

    def __str__(self) -> str:
        return str(self.path)

    @property
    def name(self) -> str:
        return self.path.name

    @property
    def parent(self) -> DirectoryPath:
        return DirectoryPath(self.fd, self.path.parent, self.absolute_root)

    def resolve(self) -> Path:
        parts: list[str] = []
        fds: list[int | None] = []
        rest = deque(self.path.parts)
        links = 0
        try:
            while rest:
                name = rest.popleft()
                if name == "..":
                    if not parts:
                        raise ValueError("path leaves the opened directory")
                    parts.pop()
                    closed = fds.pop()
                    if closed is not None:
                        os.close(closed)
                    continue
                parent = self.fd if not fds else fds[-1]
                if parent is None:
                    parts.append(name)
                    fds.append(None)
                    continue
                try:
                    info = os.stat(name, dir_fd=parent, follow_symlinks=False)
                except (FileNotFoundError, NotADirectoryError):
                    parts.append(name)
                    fds.append(None)
                    continue
                if stat.S_ISLNK(info.st_mode):
                    target = Path(os.readlink(name, dir_fd=parent))
                    links += 1
                    if links > 40:
                        raise ValueError("path has cyclic links")
                    if target.is_absolute():
                        if self.absolute_root is None:
                            raise ValueError("absolute link beneath a private staging directory")
                        target = target.relative_to(self.absolute_root)
                        _close_descriptors(fds)
                        parts.clear()
                    rest.extendleft(reversed(target.parts))
                    continue
                opened = os.open(name, _SEARCH_FLAGS, dir_fd=parent) if rest and stat.S_ISDIR(info.st_mode) else None
                parts.append(name)
                fds.append(opened)
            return Path(*parts)
        finally:
            _close_descriptors(fds)

    def is_executable_within(self, entry: DirectoryPath) -> bool:
        """Verify containment and that the kernel opens the same executable."""
        try:
            target = self.resolve().relative_to(entry.resolve())
            program = self.path.relative_to(entry.path)
            with _open_parent(self.fd, entry.path) as (parent, name):
                directory = os.open(name, _SEARCH_FLAGS, dir_fd=parent)
            try:
                expected = _stat_without_links(directory, target)
                if not stat.S_ISREG(expected.st_mode):
                    return False
                descriptor = os.open(program, _EXECUTABLE_FLAGS, dir_fd=directory)
                try:
                    opened = os.fstat(descriptor)
                    return (stat.S_ISREG(opened.st_mode) and os.path.samestat(expected, opened)
                            and _can_execute(opened))
                finally:
                    os.close(descriptor)
            finally:
                os.close(directory)
        except (OSError, ValueError):
            return False

    def stat(self, *, follow_symlinks: bool = True) -> os.stat_result:
        location = self.resolve() if follow_symlinks else self.parent.resolve() / self.name
        return _stat_without_links(self.fd, location)

    def _is(self, kind: int, *, follow_symlinks: bool = True) -> bool:
        try:
            return stat.S_IFMT(self.stat(follow_symlinks=follow_symlinks).st_mode) == kind
        except (FileNotFoundError, NotADirectoryError, ValueError):
            return False

    def is_dir(self) -> bool:
        return self._is(stat.S_IFDIR)

    def is_file(self) -> bool:
        return self._is(stat.S_IFREG)

    def is_symlink(self) -> bool:
        return self._is(stat.S_IFLNK, follow_symlinks=False)

    def exists(self) -> bool:
        try:
            self.stat()
        except (FileNotFoundError, NotADirectoryError, ValueError):
            return False
        return True

    def readlink(self) -> Path:
        with _open_parent(self.fd, self.parent.resolve() / self.name) as (parent, name):
            return Path(os.readlink(name, dir_fd=parent))

    def symlink_to(self, target: Path | str) -> None:
        with _open_parent(self.fd, self.parent.resolve() / self.name) as (parent, name):
            os.symlink(target, name, dir_fd=parent)

    def mkdir(self, mode: int = 0o777, *, parents: bool = False, exist_ok: bool = False) -> None:
        if parents and self.parent.path != self.path and not self.parent.is_dir():
            self.parent.mkdir(parents=True, exist_ok=True)
        try:
            with _open_parent(self.fd, self.parent.resolve() / self.name) as (parent, name):
                os.mkdir(name, mode, dir_fd=parent)
        except FileExistsError:
            if not exist_ok or not self.is_dir():
                raise

    def iterdir(self) -> Iterator[DirectoryPath]:
        with _open_parent(self.fd, self.resolve()) as (parent, name):
            fd = os.open(name, DIRECTORY_FLAGS, dir_fd=parent)
        try:
            for name in os.listdir(fd):
                yield self / name
        finally:
            os.close(fd)

    def chmod(self, mode: int) -> None:
        with _open_parent(self.fd, self.resolve()) as (parent, name):
            descriptor = _open_for_chmod(parent, name)
            try:
                try:
                    os.fchmod(descriptor, mode)
                except OSError as error:
                    if error.errno != errno.EBADF:
                        raise
                    os.chmod(f"/proc/self/fd/{descriptor}", mode)
            finally:
                os.close(descriptor)

    def open(self, mode: Literal["rb", "wb"]) -> BinaryIO:
        flags = os.O_RDONLY if mode == "rb" else os.O_WRONLY | os.O_CREAT | os.O_TRUNC
        with _open_parent(self.fd, self.resolve()) as (parent, name):
            descriptor = os.open(name, flags | os.O_NOFOLLOW, 0o666, dir_fd=parent)
        return os.fdopen(descriptor, mode)

    def unlink(self, *, missing_ok: bool = False) -> None:
        try:
            with _open_parent(self.fd, self.parent.resolve() / self.name) as (parent, name):
                os.unlink(name, dir_fd=parent)
        except FileNotFoundError:
            if not missing_ok:
                raise

    def rename(self, destination: DirectoryPath) -> None:
        with (
            _open_parent(self.fd, self.parent.resolve() / self.name) as (src_parent, src_name),
            _open_parent(destination.fd, destination.parent.resolve() / destination.name) as (dst_parent, dst_name),
        ):
            os.rename(src_name, dst_name, src_dir_fd=src_parent, dst_dir_fd=dst_parent)

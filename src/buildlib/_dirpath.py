"""Paths in a directory held open across cache staging and publication."""

from __future__ import annotations

import os
import stat
from collections import deque
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Literal

DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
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


def _stat_without_links(directory: int, path: Path) -> os.stat_result:
    parent = directory
    try:
        for component in path.parts[:-1]:
            child = os.open(component, _SEARCH_FLAGS, dir_fd=parent)
            if parent != directory:
                os.close(parent)
            parent = child
        return os.stat(path.name or ".", dir_fd=parent, follow_symlinks=False)
    finally:
        if parent != directory:
            os.close(parent)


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
        rest = deque(self.path.parts)
        links = 0
        while rest:
            name = rest.popleft()
            if name == "..":
                if not parts:
                    raise ValueError("path leaves the opened directory")
                parts.pop()
                continue
            candidate = Path(*parts, name)
            try:
                info = os.stat(candidate, dir_fd=self.fd, follow_symlinks=False)
            except (FileNotFoundError, NotADirectoryError):
                parts.append(name)
                continue
            if not stat.S_ISLNK(info.st_mode):
                parts.append(name)
                continue
            target = Path(os.readlink(candidate, dir_fd=self.fd))
            links += 1
            if links > 40:
                raise ValueError("path has cyclic links")
            if target.is_absolute():
                if self.absolute_root is None:
                    raise ValueError("absolute link beneath a private staging directory")
                try:
                    target = target.relative_to(self.absolute_root)
                except ValueError:
                    target = target.resolve().relative_to(self.absolute_root)
                parts.clear()
            rest.extendleft(reversed(target.parts))
        return Path(*parts)

    def is_executable_within(self, entry: DirectoryPath) -> bool:
        """Verify containment and that the kernel opens the same executable."""
        try:
            target = self.resolve().relative_to(entry.resolve())
            program = self.path.relative_to(entry.path)
            directory = os.open(entry.path, _SEARCH_FLAGS, dir_fd=self.fd)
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
        return os.stat(location, dir_fd=self.fd, follow_symlinks=False)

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
        return Path(os.readlink(self.parent.resolve() / self.name, dir_fd=self.fd))

    def symlink_to(self, target: Path | str) -> None:
        os.symlink(target, self.parent.resolve() / self.name, dir_fd=self.fd)

    def mkdir(self, mode: int = 0o777, *, parents: bool = False, exist_ok: bool = False) -> None:
        if parents and self.parent.path != self.path and not self.parent.is_dir():
            self.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.mkdir(self.parent.resolve() / self.name, mode, dir_fd=self.fd)
        except FileExistsError:
            if not exist_ok or not self.is_dir():
                raise

    def iterdir(self) -> Iterator[DirectoryPath]:
        fd = os.open(self.resolve(), DIRECTORY_FLAGS, dir_fd=self.fd)
        try:
            for name in os.listdir(fd):
                yield self / name
        finally:
            os.close(fd)

    def chmod(self, mode: int) -> None:
        os.chmod(self.resolve(), mode, dir_fd=self.fd)

    def open(self, mode: Literal["rb", "wb"]) -> BinaryIO:
        flags = os.O_RDONLY if mode == "rb" else os.O_WRONLY | os.O_CREAT | os.O_TRUNC
        return os.fdopen(os.open(self.resolve(), flags | os.O_NOFOLLOW, 0o666, dir_fd=self.fd), mode)

    def unlink(self, *, missing_ok: bool = False) -> None:
        try:
            os.unlink(self.parent.resolve() / self.name, dir_fd=self.fd)
        except FileNotFoundError:
            if not missing_ok:
                raise

    def rename(self, destination: DirectoryPath) -> None:
        os.rename(self.parent.resolve() / self.name, destination.parent.resolve() / destination.name,
                  src_dir_fd=self.fd, dst_dir_fd=destination.fd)

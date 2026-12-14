"""Extraction of tar and zip archives that cannot write outside the destination.

Members apply in archive order and a later member replaces an earlier one, as
tar does. Paths must be relative without `..`, links must stay inside the
destination, and no member is written below an earlier symlink member. Regular
files, directories, symlinks, and hardlinks to earlier files are supported.

After the last member, or a failure, `extract` removes any symlink from the
archive that leads outside the destination through other links, or that cannot
be resolved, and refuses the archive.
"""

from __future__ import annotations

import errno
import os
import posixpath
import stat
from collections.abc import Callable, Iterator, Sequence
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import IO, TYPE_CHECKING, Literal

from ._dirpath import _SEARCH_FLAGS, DirectoryPath, _open_parent

if TYPE_CHECKING:
    import tarfile
    import zipfile

type MemberKind = Literal["file", "directory", "symlink", "hardlink"]

_ZIP_MAGIC = b"PK\x03\x04"


class ArchiveError(Exception):
    """An archive is unreadable, holds an unsafe member, or would escape the destination."""


@dataclass(frozen=True)
class Member:
    """One archive member as it will be extracted.

    `name` is the normalized relative POSIX path. `size` is the byte count of a
    file and 0 otherwise. `mode` holds the permission bits a file receives,
    and 0 for other kinds.
    `link` is a symlink's target text, or a hardlink's source member name.
    """

    name: str
    kind: MemberKind
    size: int
    mode: int
    link: str = ""


def extract(
    archive: Path | DirectoryPath | str,
    destination: Path | DirectoryPath | str,
    *,
    accept: Callable[[Sequence[Member]], None] | None = None,
) -> None:
    """Extract a tar (any compression tarfile reads) or zip archive into `destination`.

    When `accept` is given, every member is read and validated first and the
    whole list passed to it before anything is written; it raises to refuse
    the archive, and its exception propagates unchanged. Without it the
    archive streams in one pass. Raises ArchiveError for unsafe or unreadable
    archives. A failure can leave a partial tree; extract into a staging
    directory the caller discards on error.
    """
    archive = archive if isinstance(archive, DirectoryPath) else Path(archive)
    destination = destination if isinstance(destination, DirectoryPath) else Path(destination)
    root = destination.resolve()
    created: set[Path] = set()
    try:
        _extract_members(archive, destination, root, set(), accept, created)
    finally:
        escaping = _remove_escaping_links(destination, root, created)
    if escaping:
        raise ArchiveError(f"{archive.name}: archive link escapes the root through another link: {escaping[0]!r}")


def _extract_members(
    archive: Path | DirectoryPath,
    destination: Path | DirectoryPath,
    root: Path,
    links: set[str],
    accept: Callable[[Sequence[Member]], None] | None = None,
    created: set[Path] | None = None,
) -> None:
    """Write every member, checking each link on its own. The caller checks where chains of links lead.

    `created` collects the real location of every symlink written.
    """
    created = set() if created is None else created
    with archive.open("rb") as handle:
        is_zip = handle.read(len(_ZIP_MAGIC)) == _ZIP_MAGIC
    reader = _zip_entries if is_zip else _tar_entries
    for member, read in reader(archive, accept):
        _write(archive, destination, root, links, created, member, read)


type _Reader = Callable[[], IO[bytes]]


def _tar_entries(
    archive: Path | DirectoryPath, accept: Callable[[Sequence[Member]], None] | None
) -> Iterator[tuple[Member, _Reader]]:
    import tarfile

    try:
        with archive.open("rb") as handle, tarfile.open(name=archive.name, fileobj=handle) as tar:
            if accept is not None:
                accept([_tar_member(archive, info) for info in tar.getmembers()])
            for info in tar:
                member = _tar_member(archive, info)

                def read(info: tarfile.TarInfo = info) -> IO[bytes]:
                    source = tar.extractfile(info)
                    assert source is not None
                    return source

                yield member, read
    except tarfile.TarError as error:
        raise ArchiveError(f"{archive.name}: not a readable tar archive: {error}") from error


def _tar_member(archive: Path | DirectoryPath, info: tarfile.TarInfo) -> Member:
    name = _normalize(info.name)
    if info.isreg():
        return Member(name, "file", info.size, info.mode & 0o777 or 0o644)
    if info.isdir():
        return Member(name, "directory", 0, 0)
    if info.issym():
        return Member(name, "symlink", 0, 0, _symlink_target(name, info.linkname))
    if info.islnk():
        return Member(name, "hardlink", 0, 0, _normalize(info.linkname))
    raise ArchiveError(f"{archive.name}: unsupported member type {info.type!r} in {info.name!r}")


def _zip_entries(
    archive: Path | DirectoryPath, accept: Callable[[Sequence[Member]], None] | None
) -> Iterator[tuple[Member, _Reader]]:
    import zipfile

    try:
        with archive.open("rb") as handle, zipfile.ZipFile(handle) as bundle:
            pairs = [(_zip_member(archive, bundle, info), info) for info in bundle.infolist()]
            if accept is not None:
                accept([member for member, _ in pairs])
            for member, info in pairs:
                yield member, lambda info=info: bundle.open(info)
    except (zipfile.BadZipFile, zipfile.LargeZipFile, NotImplementedError, UnicodeError) as error:
        raise ArchiveError(f"{archive.name}: not a readable zip archive: {error}") from error


def _zip_member(archive: Path | DirectoryPath, bundle: zipfile.ZipFile, info: zipfile.ZipInfo) -> Member:
    name = _normalize(info.filename)
    unix = info.external_attr >> 16
    kind = stat.S_IFMT(unix)
    if info.is_dir():
        return Member(name, "directory", 0, 0)
    if kind == stat.S_IFLNK:
        return Member(name, "symlink", 0, 0, _symlink_target(name, bundle.read(info).decode()))
    if kind in (0, stat.S_IFREG):
        return Member(name, "file", info.file_size, unix & 0o777 or 0o644)
    raise ArchiveError(f"{archive.name}: unsupported member type {oct(kind)!r} in {info.filename!r}")


def _normalize(name: str) -> str:
    if PurePosixPath(name).is_absolute() or "\0" in name:
        raise ArchiveError(f"unsafe archive member path: {name!r}")
    parts = [part for part in name.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ArchiveError(f"unsafe archive member path: {name!r}")
    return "/".join(parts)


def _symlink_target(name: str, linkname: str) -> str:
    if not linkname or PurePosixPath(linkname).is_absolute() or "\0" in linkname:
        raise ArchiveError(f"unsafe archive link target: {linkname!r}")
    resolved = posixpath.normpath(posixpath.join(posixpath.dirname(name), linkname))
    if resolved == ".." or resolved.startswith("../"):
        raise ArchiveError(f"archive link escapes the root: {linkname!r}")
    return linkname


def _inside(root: Path, candidate: Path) -> bool:
    try:
        candidate.relative_to(root)
    except ValueError:
        return False
    return True


def _real(path: Path | DirectoryPath) -> Path:
    """Where `path` leads. Raises OSError or ValueError when that cannot be established."""
    if isinstance(path, DirectoryPath):
        return path.resolve()
    try:
        # Non-strict resolution silently stops following links, for one past PATH_MAX.
        return Path(os.path.realpath(path, strict=os.path.ALLOW_MISSING))
    except NotADirectoryError:
        return path.resolve()  # Nothing can be written or followed below a file.


def _resolves_inside(root: Path, link: Path | DirectoryPath) -> bool:
    try:
        resolved = _real(link)
    except OSError as error:
        return error.errno == errno.ELOOP  # Nothing can follow a cycle anywhere.
    except ValueError:
        return False
    return _inside(root, resolved)


def _remove_escaping_links(destination: Path | DirectoryPath, root: Path, created: set[Path]) -> list[str]:
    """Unlink every created symlink that does not resolve beneath `root`, returning their names below it."""
    def held(location: Path) -> Path | DirectoryPath:
        if isinstance(destination, DirectoryPath):
            return DirectoryPath(destination.fd, location, destination.absolute_root)
        return location

    # Judge them all first: removing one changes where another leads.
    escaping = [location for location in sorted(created) if not _resolves_inside(root, held(location))]
    names = [location.relative_to(root) for location in escaping]
    if isinstance(destination, DirectoryPath):
        _unlink_all(destination.fd, escaping)
    elif escaping:
        fd = os.open(destination, _SEARCH_FLAGS & ~os.O_NOFOLLOW)
        try:
            _unlink_all(fd, names)
        finally:
            os.close(fd)
    return [str(name) for name in names]


def _unlink_all(directory: int, locations: list[Path]) -> None:
    """Unlink each location beneath `directory`, trying every one before reporting the first failure.

    A location holds no links. Its path can pass the system limit, and its depth the
    open file limit, so the walk to it holds one directory at a time.
    """
    failure = None
    for location in locations:
        try:
            with _open_parent(directory, location) as (parent, name):
                os.unlink(name, dir_fd=parent)
        except FileNotFoundError:
            pass
        except OSError as error:
            failure = failure or error
    if failure is not None:
        raise failure


def _below_link(name: str, links: set[str]) -> bool:
    parts = name.split("/")
    return any("/".join(parts[:depth]) in links for depth in range(1, len(parts)))


def _write(
    archive: Path | DirectoryPath,
    destination: Path | DirectoryPath,
    root: Path,
    links: set[str],
    created: set[Path],
    member: Member,
    read: _Reader,
) -> None:
    import shutil

    target = destination / member.name
    replaces_link = member.kind != "symlink" and target.is_symlink()
    try:
        contained = _inside(root, _real(target.parent)) and (not replaces_link or _inside(root, _real(target)))
    except (OSError, ValueError):
        contained = False
    if not contained:
        raise ArchiveError(f"{archive.name}: member path escapes the root: {member.name!r}")
    if _below_link(member.name, links) or (member.kind == "directory" and member.name in links):
        raise ArchiveError(f"{archive.name}: member is written through a symlink: {member.name!r}")
    if member.kind == "directory":
        target.mkdir(parents=True, exist_ok=True)
        return
    target.parent.mkdir(parents=True, exist_ok=True)
    if member.kind == "symlink":
        # Resolved before writing: the new link can change where its own parent leads.
        location = _real(target.parent) / target.name
        if target.is_symlink() or target.exists():
            target.unlink()
        target.symlink_to(member.link)
        links.add(member.name)
        created.add(location)
        return
    if member.kind == "hardlink":
        source = destination / member.link
        if (_below_link(member.link, links) or source.is_symlink() or not source.is_file()
                or not _resolves_inside(root, source)):
            raise ArchiveError(f"{archive.name}: hardlink {member.name!r} names no earlier file: {member.link!r}")
        if source.resolve() != target.resolve():
            with source.open("rb") as stream, target.open("wb") as output:
                shutil.copyfileobj(stream, output)
        target.chmod(source.stat().st_mode & 0o777)
        return
    with read() as stream, target.open("wb") as output:
        shutil.copyfileobj(stream, output)
    target.chmod(member.mode)

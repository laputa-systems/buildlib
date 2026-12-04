from __future__ import annotations

import errno
import inspect
import os
import stat
from pathlib import Path

import pytest

from buildlib._atomic import atomic_file


def test_atomic_file_keeps_its_public_name_and_signature() -> None:
    assert inspect.isfunction(atomic_file)
    assert atomic_file.__name__ == atomic_file.__qualname__ == "atomic_file"
    assert tuple(inspect.signature(atomic_file).parameters) == ("destination",)


@pytest.mark.parametrize("existing", [False, True])
def test_atomic_file_publishes_only_after_success(tmp_path: Path, existing: bool) -> None:
    destination = tmp_path / "nested" / "release" / "asset"
    if existing:
        destination.parent.mkdir(parents=True)
        destination.write_bytes(b"old")
    with atomic_file(destination=destination) as handle:
        assert handle.write(b"new") == 3
        assert destination.exists() is existing
        if existing:
            assert destination.read_bytes() == b"old"
        scratch, = (path for path in destination.parent.iterdir() if path != destination)
        assert scratch.name.startswith(".asset.")
        assert scratch.suffix == ".part"
        assert os.fstat(handle.fileno()).st_ino == scratch.stat().st_ino
    assert handle.closed
    assert destination.read_bytes() == b"new"
    assert stat.S_IMODE(destination.stat().st_mode) == 0o644
    assert list(destination.parent.iterdir()) == [destination]


@pytest.mark.parametrize("existing", [False, True])
def test_atomic_file_rolls_back_on_body_error(tmp_path: Path, existing: bool) -> None:
    destination = tmp_path / "asset"
    if existing:
        destination.write_bytes(b"old")
    failure = ValueError("write interrupted")
    def interrupt() -> None:
        with atomic_file(destination) as handle:
            handle.write(b"partial")
            raise failure

    with pytest.raises(ValueError, match=r"^write interrupted$") as raised:
        interrupt()
    assert raised.value is failure
    if existing:
        assert destination.read_bytes() == b"old"
    assert list(tmp_path.iterdir()) == ([destination] if existing else [])


def test_atomic_file_removes_scratch_if_replace_fails(tmp_path: Path) -> None:
    destination = tmp_path / "directory"
    destination.mkdir()
    with pytest.raises(OSError, check=lambda error: error.errno in {errno.EISDIR, errno.ENOTDIR}), atomic_file(
        destination
    ) as handle:
        handle.write(b"new")
    assert destination.is_dir()
    assert list(tmp_path.iterdir()) == [destination]

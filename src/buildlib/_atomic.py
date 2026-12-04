"""Atomic file publication shared by the fetch, manifest, and archive writers."""

from __future__ import annotations

import contextlib
import os
from collections.abc import Generator
from pathlib import Path
from typing import BinaryIO


def _atomic_file(destination: Path) -> Generator[BinaryIO]:
    """Yield a binary handle whose content replaces `destination` only on success."""
    import tempfile

    destination = Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(prefix=f".{destination.name}.", suffix=".part", dir=destination.parent)
    scratch = Path(name)
    try:
        with os.fdopen(descriptor, "wb") as handle:
            yield handle
            handle.flush()
            os.fsync(handle.fileno())
        scratch.chmod(0o644)
        os.replace(scratch, destination)
    finally:
        scratch.unlink(missing_ok=True)


_atomic_file.__name__ = _atomic_file.__qualname__ = "atomic_file"
atomic_file = contextlib.contextmanager(_atomic_file)

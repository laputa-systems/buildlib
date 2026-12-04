"""Shared lock client settings and lazy validation diagnostics."""

from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from pathlib import Path

    from .locks import LockError

USER_AGENT = "laputa-buildlib/0.1"


def lock_error(path: Path | str, reason: str) -> LockError:
    from .locks import LockError

    return LockError(path, reason)

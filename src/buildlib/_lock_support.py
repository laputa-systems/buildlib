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


def request_error_text(error: Exception) -> str:
    """Render HTTP errors using the status code and its standard phrase."""
    from http import HTTPStatus
    from urllib.error import HTTPError

    if not isinstance(error, HTTPError):
        return str(error)
    try:
        phrase = HTTPStatus(error.code).phrase
    except ValueError:
        return f"HTTP Error {error.code}"
    return f"HTTP Error {error.code} {phrase}"

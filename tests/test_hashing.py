from __future__ import annotations

import hashlib
from pathlib import Path

import pytest

from buildlib import hashing


@pytest.mark.parametrize("data", [b"", bytes(range(256)) * 8193])
def test_file_hash_and_size_match_the_entire_binary_payload(tmp_path: Path, data: bytes) -> None:
    path = tmp_path / "asset"
    path.write_bytes(data)
    expected = hashlib.sha256(data).hexdigest()
    assert hashing.digest_file(path) == (expected, len(data))
    assert hashing.sha256_file(path) == expected


def test_digest_streams_a_file_in_bounded_reads(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    path = tmp_path / "asset"
    data = b"x" * ((1 << 20) + 7)
    path.write_bytes(data)
    reads: list[int] = []

    with path.open("rb") as asset:
        class Reader:
            def read(self, size: int) -> bytes:
                reads.append(size)
                return asset.read(size)

            def __enter__(self) -> Reader:
                return self

            def __exit__(self, *args: object) -> None:
                pass

        monkeypatch.setattr(Path, "open", lambda *_: Reader())
        assert hashing.digest_file(path) == (hashlib.sha256(data).hexdigest(), len(data))

    assert reads == [1 << 20] * 3


@pytest.mark.parametrize(
    ("value", "valid"),
    [
        ("0123456789abcdef" * 4, True),
        ("a" * 63, False),
        ("a" * 65, False),
        ("a" * 63 + "A", False),
        ("a" * 63 + "X", False),
        ("a" * 63 + "g", False),
        (b"a" * 64, False),
        (None, False),
    ],
)
def test_sha256_accepts_only_lowercase_hex_digests(value: object, valid: bool) -> None:
    assert hashing.is_sha256(value) is valid

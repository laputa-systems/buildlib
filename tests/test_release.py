from __future__ import annotations

import hashlib
import json
import lzma
import os
import shutil
import subprocess
import sys
import tarfile
from collections import UserDict
from pathlib import Path
from typing import Any

import pytest

from buildlib import release, targets
from permissions import requires_permission_bits

REVISION = "0123456789abcdef0123456789abcdef01234567"
LOCK_SHA = hashlib.sha256(b"lock").hexdigest()
EPOCH = 1_700_000_000


def manifest(**changes: Any) -> dict[str, Any]:
    arguments: dict[str, Any] = {
        "product": "cpython",
        "version": "3.15.1",
        "target": "aarch64-apple-darwin",
        "source_revision": REVISION,
        "sources_lock_sha256": LOCK_SHA,
    }
    arguments.update(changes)
    return release.build_manifest(**arguments)


def test_asset_names_follow_the_contract() -> None:
    assert release.archive_name("node", "26.12.1", "x86_64-unknown-linux-musl") == "node-26.12.1-x86_64-unknown-linux-musl.tar.xz"
    assert (
        release.manifest_name("node", "26.12.1", "x86_64-unknown-linux-musl")
        == "node-26.12.1-x86_64-unknown-linux-musl.manifest.json"
    )


@pytest.mark.parametrize(
    ("product", "version", "target"),
    [
        ("../node", "1", "aarch64-apple-darwin"),
        ("node", "1/2", "aarch64-apple-darwin"),
        ("node", "", "aarch64-apple-darwin"),
        ("node", "1", "x86_64-linux-musl"),
    ],
)
def test_asset_names_reject_unsafe_parts(product: str, version: str, target: str) -> None:
    with pytest.raises((release.ReleaseError, targets.UnsupportedTargetError)):
        release.archive_name(product, version, target)


def test_invalid_asset_version_identifies_the_version_field() -> None:
    with pytest.raises(release.ReleaseError, match=r"^invalid version for an asset name: '1/2'$"):
        release.archive_name("node", "1/2", "aarch64-apple-darwin")


def test_manifest_has_required_fields_first_then_sorted_extras(tmp_path: Path) -> None:
    built = manifest(extra={"toolchain": {"zeta": 1, "alpha": [{"b": 1, "a": 2}]}, "hardening": True, "archive": {"size": 5}})
    assert list(built) == [
        "schema_version",
        "product",
        "version",
        "target",
        "source_revision",
        "sources_lock_sha256",
        "archive",
        "hardening",
        "toolchain",
    ]
    assert list(built["toolchain"]) == ["alpha", "zeta"]
    assert list(built["toolchain"]["alpha"][0]) == ["a", "b"]
    path = release.write_manifest(tmp_path, built)
    assert path.name == "cpython-3.15.1-aarch64-apple-darwin.manifest.json"
    text = path.read_text()
    assert text.endswith("}\n")
    assert json.loads(text) == built
    assert list(json.loads(text)) == list(built)


def test_manifest_bytes_do_not_depend_on_extra_insertion_order(tmp_path: Path) -> None:
    first = release.write_manifest(tmp_path / "a", manifest(extra={"x": {"b": 1, "a": 2}, "y": 3}))
    second = release.write_manifest(tmp_path / "b", manifest(extra={"y": 3, "x": {"a": 2, "b": 1}}))
    assert first.read_bytes() == second.read_bytes()


def test_manifest_name_and_body_use_the_same_product(tmp_path: Path) -> None:
    class ChangingManifest(UserDict[str, release.JSONValue]):
        def __getitem__(self, key: str) -> release.JSONValue:
            value = super().__getitem__(key)
            if key == "product":
                self.data[key] = "other"
            return value

    path = release.write_manifest(tmp_path, ChangingManifest(manifest()))

    assert path.name == "cpython-3.15.1-aarch64-apple-darwin.manifest.json"
    assert json.loads(path.read_bytes())["product"] == "cpython"


@pytest.mark.parametrize(
    ("changes", "message"),
    [
        ({"source_revision": "abc123"}, "source_revision"),
        ({"source_revision": REVISION.upper()}, "source_revision"),
        ({"sources_lock_sha256": "nope"}, "sources_lock_sha256"),
        ({"target": "x86_64-linux-musl"}, "not supported"),
        ({"product": "bad name"}, "invalid product"),
        ({"extra": {"product": "other"}}, "redefine required fields"),
        ({"extra": {"schema_version": 2}}, "redefine required fields"),
        ({"extra": {1: "x"}}, "keys must be strings"),
    ],
)
def test_manifest_validation(changes: dict[str, Any], message: str) -> None:
    with pytest.raises((release.ReleaseError, targets.UnsupportedTargetError), match=message):
        manifest(**changes)


def test_manifest_reports_non_string_keys_exactly() -> None:
    with pytest.raises(release.ReleaseError, match=r"^manifest keys must be strings$"):
        manifest(extra={1: "x"})


def test_write_manifest_rechecks_required_fields(tmp_path: Path) -> None:
    incomplete = manifest()
    del incomplete["source_revision"]
    with pytest.raises(release.ReleaseError, match="lacks required fields"):
        release.write_manifest(tmp_path, incomplete)
    wrong = manifest()
    wrong["schema_version"] = 2
    with pytest.raises(release.ReleaseError, match="schema_version"):
        release.write_manifest(tmp_path, wrong)
    assert list(tmp_path.iterdir()) == []


def make_tree(root: Path, *, reverse: bool = False) -> Path:
    files: list[tuple[str, bytes, int]] = [
        ("bin/tool", b"#!/bin/sh\necho tool\n", 0o700),
        ("lib/libx.so", b"\x7fELF-ish" * 50, 0o600),
        ("lib/a-b", b"dash", 0o664),
        ("lib/a/inner", b"inner", 0o640),
        ("share/doc/LICENSE", "licence é\n".encode(), 0o444),
        ("share/" + "long-name-" * 20 + "/file", b"long", 0o644),
    ]
    for relative, data, mode in reversed(files) if reverse else files:
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        path.chmod(mode)
    (root / "lib" / "libx.so.1").symlink_to("libx.so")
    (root / "empty").mkdir()
    (root / "linked-lib").symlink_to("lib", target_is_directory=True)
    return root


def test_archive_round_trip_normalizes_metadata(tmp_path: Path) -> None:
    tree = make_tree(tmp_path / "tree")
    archive = release.create_archive(tree, tmp_path / "out" / "p.tar.xz", mtime=EPOCH, prefix="python")
    assert archive == tmp_path / "out" / "p.tar.xz"
    assert archive.read_bytes().startswith(b"\xfd7zXZ\x00")
    with lzma.open(archive) as stream:
        assert stream.read(6) == b"python"
    with tarfile.open(archive, "r:xz") as tar:
        members = tar.getmembers()
        names = [member.name for member in members]
        assert names[0] == "python"
        assert names[1:] == sorted(names[1:])
        assert len(set(names)) == len(names)
        for member in members:
            assert (member.uid, member.gid, member.uname, member.gname, member.mtime) == (0, 0, "", "", EPOCH)
        by_name = {member.name: member for member in members}
        assert by_name["python"].isdir()
        assert by_name["python"].mode == 0o755
        assert by_name["python/empty"].isdir()
        assert by_name["python/empty"].mode == 0o755
        assert by_name["python/bin/tool"].mode == 0o755
        assert by_name["python/lib/libx.so"].mode == 0o644
        assert by_name["python/lib/a-b"].mode == 0o644
        assert by_name["python/share/doc/LICENSE"].mode == 0o644
        assert by_name["python/linked-lib"].issym()
        assert "python/linked-lib/libx.so" not in by_name
        link = by_name["python/lib/libx.so.1"]
        assert link.issym()
        assert link.linkname == "libx.so"
        assert link.mode == 0o777
        extracted = tar.extractfile("python/lib/libx.so")
        assert extracted is not None
        assert extracted.read() == (tree / "lib" / "libx.so").read_bytes()
        licence = tar.extractfile("python/share/doc/LICENSE")
        assert licence is not None
        assert licence.read().decode() == "licence é\n"
        assert by_name["python/share/" + "long-name-" * 20 + "/file"].isfile()


def test_archive_without_prefix_has_no_root_entry(tmp_path: Path) -> None:
    tree = make_tree(tmp_path / "tree")
    archive = release.create_archive(tree, tmp_path / "p.tar.xz", mtime=0)
    with tarfile.open(archive) as tar:
        names = tar.getnames()
    assert names[0] == "bin"
    assert "." not in names


def test_archive_uses_pax_even_if_tarfile_default_changes(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    tree = tmp_path / "tree"
    tree.mkdir()
    name = "x" * 110
    (tree / name).write_bytes(b"asset")
    monkeypatch.setattr(tarfile.TarFile, "format", tarfile.USTAR_FORMAT)
    archive = release.create_archive(tree, tmp_path / "pax.tar.xz", mtime=0)
    with tarfile.open(archive) as tar:
        member, = tar.getmembers()
        assert member.name == name
        assert member.pax_headers == {"path": name}


def test_archive_bytes_depend_only_on_content_and_arguments(tmp_path: Path) -> None:
    first = make_tree(tmp_path / "one")
    second = make_tree(tmp_path / "two", reverse=True)
    for path in second.rglob("*"):
        if not path.is_symlink():
            os.utime(path, (1_000, 1_000))
    one = release.create_archive(first, tmp_path / "one.tar.xz", mtime=EPOCH, prefix="p")
    two = release.create_archive(second, tmp_path / "two.tar.xz", mtime=EPOCH, prefix="p")
    assert one.read_bytes() == two.read_bytes()
    again = release.create_archive(first, tmp_path / "again.tar.xz", mtime=EPOCH + 1, prefix="p")
    assert again.read_bytes() != one.read_bytes()


def test_archive_publication_is_atomic(tmp_path: Path) -> None:
    tree = make_tree(tmp_path / "tree")
    destination = tmp_path / "p.tar.xz"
    destination.write_bytes(b"previous release")
    os.mkfifo(tree / "pipe")
    with pytest.raises(release.ReleaseError, match="unsupported file type"):
        release.create_archive(tree, destination, mtime=EPOCH)
    assert destination.read_bytes() == b"previous release"
    assert [path.name for path in tmp_path.iterdir() if path.name != "tree"] == ["p.tar.xz"]


def test_archive_rejects_bad_arguments(tmp_path: Path) -> None:
    tree = make_tree(tmp_path / "tree")
    link = tmp_path / "link"
    link.symlink_to(tree)
    with pytest.raises(release.ReleaseError, match="not a directory"):
        release.create_archive(link, tmp_path / "a.tar.xz", mtime=0)
    with pytest.raises(release.ReleaseError, match="not a directory"):
        release.create_archive(tmp_path / "missing", tmp_path / "a.tar.xz", mtime=0)
    with pytest.raises(release.ReleaseError, match="mtime"):
        release.create_archive(tree, tmp_path / "a.tar.xz", mtime=-1)
    with pytest.raises(release.ReleaseError, match="prefix"):
        release.create_archive(tree, tmp_path / "a.tar.xz", mtime=0, prefix="../x")
    assert not (tmp_path / "a.tar.xz").exists()


def release_directory(tmp_path: Path) -> Path:
    directory = tmp_path / "release"
    directory.mkdir()
    (directory / "b.tar.xz").write_bytes(b"bravo")
    (directory / "a.tar.xz").write_bytes(b"alpha")
    (directory / "B.manifest.json").write_bytes(b"{}")
    return directory


def test_sha256sums_are_sorted_and_cover_every_other_asset(tmp_path: Path) -> None:
    directory = release_directory(tmp_path)
    sums = release.write_sha256sums(directory)
    assert sums == directory / "SHA256SUMS"
    lines = sums.read_text().splitlines()
    assert [line.split("  ")[1] for line in lines] == ["B.manifest.json", "a.tar.xz", "b.tar.xz"]
    assert lines[1] == f"{hashlib.sha256(b'alpha').hexdigest()}  a.tar.xz"
    release.verify_sha256sums(directory)
    release.write_sha256sums(directory)
    release.verify_sha256sums(directory)
    assert sums.read_text().count("\n") == 3


@pytest.mark.skipif(shutil.which("sha256sum") is None and shutil.which("shasum") is None, reason="needs a checksum tool")
def test_sha256sums_satisfy_the_system_checker(tmp_path: Path) -> None:
    directory = release_directory(tmp_path)
    release.write_sha256sums(directory)
    command = ["sha256sum", "-c", "SHA256SUMS"] if shutil.which("sha256sum") else ["shasum", "-a", "256", "-c", "SHA256SUMS"]
    result = subprocess.run(command, cwd=directory, capture_output=True, text=True, check=False)
    assert result.returncode == 0, result.stderr


def test_verify_detects_each_kind_of_drift(tmp_path: Path) -> None:
    directory = release_directory(tmp_path)
    sums = release.write_sha256sums(directory)
    original = sums.read_text()

    (directory / "a.tar.xz").write_bytes(b"tampered")
    with pytest.raises(release.ReleaseError, match=r"digest mismatch for a\.tar\.xz"):
        release.verify_sha256sums(directory)
    (directory / "a.tar.xz").write_bytes(b"alpha")

    (directory / "extra.txt").write_bytes(b"new")
    with pytest.raises(release.ReleaseError, match="does not cover"):
        release.verify_sha256sums(directory)
    (directory / "extra.txt").unlink()

    (directory / "b.tar.xz").unlink()
    with pytest.raises(release.ReleaseError, match=r"missing asset b\.tar\.xz"):
        release.verify_sha256sums(directory)
    (directory / "b.tar.xz").write_bytes(b"bravo")

    lines = original.splitlines(keepends=True)
    cases = {
        "not sorted": "".join(reversed(lines)),
        "listed twice": original + lines[0],
        "malformed": original.replace("  ", " ", 1),
        "trailing newline": original.rstrip("\n"),
        "malformed line": original + "../escape\n",
        r":4: malformed line '0+  sub/c": original + "0" * 64 + "  sub/c.tar.xz\n",
        r":4: malformed line '0+  sub\\\\c": original + "0" * 64 + "  sub\\c.tar.xz\n",
    }
    for message, text in cases.items():
        sums.write_text(text)
        with pytest.raises(release.ReleaseError, match=message):
            release.verify_sha256sums(directory)
    sums.write_text(original)
    release.verify_sha256sums(directory)


def test_sums_reject_nested_or_unlistable_assets(tmp_path: Path) -> None:
    directory = release_directory(tmp_path)
    (directory / "sub").mkdir()
    with pytest.raises(release.ReleaseError, match="not a regular file"):
        release.write_sha256sums(directory)
    (directory / "sub").rmdir()
    (directory / "back\\slash").write_bytes(b"x")
    with pytest.raises(release.ReleaseError, match="cannot be listed"):
        release.write_sha256sums(directory)
    (directory / "back\\slash").unlink()
    empty = tmp_path / "empty"
    empty.mkdir()
    with pytest.raises(release.ReleaseError, match="no assets"):
        release.write_sha256sums(empty)
    with pytest.raises(release.ReleaseError, match="cannot read"):
        release.verify_sha256sums(empty)


@requires_permission_bits
def test_archive_rejects_unreadable_directory_without_replacing_archive(tmp_path: Path) -> None:
    tree = make_tree(tmp_path / "tree")
    destination = tmp_path / "p.tar.xz"
    release.create_archive(tree, destination, mtime=EPOCH)
    original = destination.read_bytes()
    directory = tree / "lib"
    directory.chmod(0)
    try:
        with pytest.raises(PermissionError):
            release.create_archive(tree, destination, mtime=EPOCH)
        assert destination.read_bytes() == original
        assert sorted(path.name for path in tmp_path.iterdir()) == ["p.tar.xz", "tree"]
    finally:
        directory.chmod(0o755)
    release.create_archive(tree, destination, mtime=EPOCH)
    assert destination.read_bytes() == original


def test_manifest_has_canonical_complete_bytes(tmp_path: Path) -> None:
    built = manifest(extra={"z": ("caf\u00e9", {"b": 2, "a": 1}), "a": None})
    path = release.write_manifest(tmp_path, built)
    expected = (
        '{\n  "schema_version": 1,\n  "product": "cpython",\n  "version": "3.15.1",\n'
        '  "target": "aarch64-apple-darwin",\n'
        f'  "source_revision": "{REVISION}",\n  "sources_lock_sha256": "{LOCK_SHA}",\n'
        '  "a": null,\n  "z": [\n    "caf\\u00e9",\n    {\n      "a": 1,\n      "b": 2\n    }\n  ]\n}\n'
    )
    assert path.read_bytes() == expected.encode("ascii")


def test_archive_execute_mode_uses_each_execute_bit_only(tmp_path: Path) -> None:
    tree = tmp_path / "tree"
    tree.mkdir()
    for name, mode in [("other-execute", 0o401), ("group-execute", 0o410), ("group-write", 0o420), ("other-write", 0o402)]:
        path = tree / name
        path.write_bytes(name.encode())
        path.chmod(mode)
    archive = release.create_archive(tree, tmp_path / "modes.tar.xz", mtime=0)
    with tarfile.open(archive) as tar:
        assert {member.name: member.mode for member in tar.getmembers()} == {
            "group-execute": 0o755, "group-write": 0o644,
            "other-execute": 0o755, "other-write": 0o644,
        }


@pytest.mark.parametrize("prefix", ["", "/absolute", "safe/../escape"])
def test_archive_refuses_invalid_prefix_before_replacing_output(tmp_path: Path, prefix: str) -> None:
    tree = tmp_path / "tree"
    tree.mkdir()
    archive = tmp_path / "previous.tar.xz"
    archive.write_bytes(b"previous archive")
    with pytest.raises(release.ReleaseError):
        release.create_archive(tree, archive, mtime=0, prefix=prefix)
    assert archive.read_bytes() == b"previous archive"
    assert sorted(path.name for path in tmp_path.iterdir()) == ["previous.tar.xz", "tree"]


@pytest.mark.parametrize("kind", ["newline", "symlink"])
def test_checksums_refuse_unsafe_assets_without_replacing_output(tmp_path: Path, kind: str) -> None:
    directory = release_directory(tmp_path)
    sums = release.write_sha256sums(directory)
    previous = sums.read_bytes()
    if kind == "newline":
        (directory / "line\nbreak").write_bytes(b"unsafe name")
    else:
        (directory / "alias").symlink_to("a.tar.xz")
    with pytest.raises(release.ReleaseError):
        release.write_sha256sums(directory)
    assert sums.read_bytes() == previous
    with pytest.raises(release.ReleaseError):
        release.verify_sha256sums(directory)


def test_checksum_assets_visit_unsafe_names_in_filesystem_byte_order(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    text_first = tmp_path / "a-first-in-text-order"
    text_first.mkdir()
    byte_first = tmp_path / "z-first-in-byte-order"
    byte_first.mkdir()
    fsencode = os.fsencode
    with monkeypatch.context() as patch:
        patch.setattr(os, "fsencode", lambda path: b"\x80" if path == text_first.name else fsencode(path))
        with pytest.raises(release.ReleaseError) as raised:
            release.write_sha256sums(tmp_path)
    assert str(raised.value) == f"release asset is not a regular file: {byte_first}"


def test_checksum_utf8_reading_is_independent_of_text_locale(tmp_path: Path) -> None:
    directory = release_directory(tmp_path)
    (directory / "caf\u00e9.tar.xz").write_bytes(b"unicode asset")
    release.write_sha256sums(directory)
    release.verify_sha256sums(directory)
    code = '''
import locale
import sys
from pathlib import Path
from buildlib import release
assert Path(release.__file__).resolve() == Path(sys.argv[2]).resolve()
assert sys.flags.utf8_mode == 0
locale.setlocale(locale.LC_CTYPE, "C")
assert "utf" not in locale.getpreferredencoding(False).lower()
release.verify_sha256sums(Path(sys.argv[1]))
print("verified")
'''
    environment = dict(os.environ, PYTHONPATH=str(Path(release.__file__).resolve().parents[1]))
    result = subprocess.run(
        [sys.executable, "-X", "utf8=0", "-c", code, str(directory), release.__file__],
        env=environment, capture_output=True, text=True, timeout=10, check=False,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout == "verified\n"


@pytest.mark.parametrize("source", ["tree", "./tree", "tree/", "."])
def test_archive_sources_may_be_relative(tmp_path: Path, monkeypatch: pytest.MonkeyPatch, source: str) -> None:
    (tmp_path / "tree/d").mkdir(parents=True)
    (tmp_path / "tree/d/f").write_bytes(b"x")
    monkeypatch.chdir(tmp_path / "tree" if source == "." else tmp_path)
    archive = release.create_archive(source, tmp_path / "a.tar.xz", mtime=0)
    with tarfile.open(archive) as bundle:
        assert bundle.getnames() == ["d", "d/f"]


def test_checksums_cover_the_current_directory(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    (tmp_path / "asset").write_bytes(b"x")
    monkeypatch.chdir(tmp_path)
    release.write_sha256sums(Path("."))
    release.verify_sha256sums(Path("."))
    assert (tmp_path / "SHA256SUMS").read_text() == f"{hashlib.sha256(b'x').hexdigest()}  asset\n"


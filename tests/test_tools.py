from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
import stat
import subprocess
import sys
import tarfile
import urllib.parse
import urllib.request
from collections.abc import Generator
from dataclasses import replace
from pathlib import Path
from typing import Any, Literal

import pytest

from buildlib import __main__ as cli
from buildlib import locks, targets, tools

FIXTURES = Path(__file__).parent / "fixtures"
GLUON_TAG = "release-fa8b6aace38683a17ee3f398d8b568341c7192fe"
MOLD_TAG = "mold-musl-3.0.0-cfb4aab"


class Response:
    def __init__(self, body: bytes) -> None:
        self._body = io.BytesIO(body)

    def read(self, size: int = -1) -> bytes:
        return self._body.read(size)

    def __enter__(self) -> Response:
        return self

    def __exit__(self, *args: Any) -> None:
        return None


class FakeGitHub:
    """Serves release downloads, checksum files, and the release API from memory."""

    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.requests: list[str] = []
        self.user_agents: list[str | None] = []
        self.timeouts: list[float | None] = []

    def add_release(
        self,
        repository: str,
        tag: str,
        checksum_name: str,
        assets: dict[str, bytes],
        sums: str | None = None,
    ) -> None:
        base = f"/{repository}/releases/download/{tag}"
        api = f"/repos/{repository}/releases/tags/{tag}"
        for name, data in assets.items():
            self.files[f"{base}/{name}"] = data
        if sums is None:
            sums = "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in sorted(assets.items()))
        self.files[f"{base}/{checksum_name}"] = sums.encode()
        self.files[api] = json.dumps(
            {"assets": [{"name": name, "size": len(data)} for name, data in assets.items()]}
        ).encode()

    def open(self, request: Any, timeout: float | None = None) -> Response:
        url = request.full_url if hasattr(request, "full_url") else str(request)
        path = urllib.parse.urlsplit(url).path
        self.requests.append(path)
        self.user_agents.append(request.get_header("User-agent"))
        self.timeouts.append(timeout)
        if path not in self.files:
            raise OSError(f"no such file: {path}")
        return Response(self.files[path])


@pytest.fixture
def github(monkeypatch: pytest.MonkeyPatch) -> FakeGitHub:
    fake = FakeGitHub()
    monkeypatch.setattr(urllib.request, "urlopen", fake.open)
    return fake


def tar_bytes(
    entries: list[tuple[str, bytes | str | None]], mode: Literal["w:xz", "w:gz"] = "w:xz"
) -> bytes:
    """Build an archive; entries are (name, content) files, (name, None) dirs, (name, "link:...") symlinks,
    and (name, "hardlink:...") hardlinks to an earlier member."""
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode=mode) as tar:
        for name, content in entries:
            if content is None:
                info = tarfile.TarInfo(name)
                info.type = tarfile.DIRTYPE
                info.mode = 0o755
                tar.addfile(info)
            elif isinstance(content, str) and content.startswith("link:"):
                info = tarfile.TarInfo(name)
                info.type = tarfile.SYMTYPE
                info.linkname = content[5:]
                info.mode = 0o777
                tar.addfile(info)
            elif isinstance(content, str) and content.startswith("hardlink:"):
                info = tarfile.TarInfo(name)
                info.type = tarfile.LNKTYPE
                info.linkname = content[9:]
                info.mode = 0o755
                tar.addfile(info)
            else:
                data = content if isinstance(content, bytes) else str(content).encode()
                info = tarfile.TarInfo(name)
                info.size = len(data)
                info.mode = 0o755
                tar.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


def flat_archive(tool: str = "rg", triple: str = "aarch64-apple-darwin") -> bytes:
    name = f"{tool}-{triple}"
    return tar_bytes([(name, b"#!/bin/sh\necho hi\n")])


def top_archive(top: str, triple: str, binary: str = "tool") -> bytes:
    return tar_bytes(
        [
            (f"{top}/", None),
            (f"{top}/bin/", None),
            (f"{top}/bin/{binary}", b"#!/bin/sh\necho hi\n"),
            (f"{top}/README", b"readme\n"),
        ]
    )


def lock_for(tool: str, tag: str, triple: str, archive: bytes, version: str = "1.0") -> tools.ToolEntry:
    spec = tools.spec_for(tool)
    name = spec.asset_name(version, triple)
    return tools.ToolEntry(
        tool=tool,
        repository=spec.repository,
        tag=tag,
        product=spec.product,
        version="" if not spec.versioned else version,
        assets={triple: tools.AssetPin(name=name, size=len(archive), sha256=hashlib.sha256(archive).hexdigest())},
    )


def write_lock(tmp_path: Path, *entries: tools.ToolEntry) -> Path:
    tmp_path.mkdir(parents=True, exist_ok=True)
    path = tmp_path / "tools.lock.json"
    document = {"schema": 1, "tools": {entry.tool: entry.as_dict() for entry in entries}}
    path.write_text(json.dumps(document))
    return path


def gluon_lock(tmp_path: Path) -> Path:
    return FIXTURES / "tools.lock.json"


# --- lock loading and validation -------------------------------------------------


def test_load_lock_reads_fixture() -> None:
    lock = tools.load_lock(FIXTURES / "tools.lock.json")
    entry = lock.entry("gluon")
    assert entry.tool == "gluon"
    assert entry.repository == "laputa-systems/gluon"
    assert entry.version == ""
    assert set(entry.assets) == set(targets.TRIPLES)
    darwin = entry.asset_for("aarch64-apple-darwin")
    assert darwin.name == "gluon-aarch64-apple-darwin.tar.xz"
    assert darwin.size == 860740


@pytest.mark.parametrize(
    "mutate",
    [
        lambda doc: doc.update(schema=2),
        lambda doc: doc.update(schema="1"),
        lambda doc: doc.pop("schema"),
        lambda doc: doc.update(extra=1),
        lambda doc: doc.update(tools=[]),
        lambda doc: doc["tools"].update(bogus={"repository": "x", "tag": "t", "product": "p", "version": "", "assets": {}}),
        lambda doc: doc["tools"]["gluon"].update(repository="evil/repo"),
        lambda doc: doc["tools"]["gluon"].update(product="other"),
        lambda doc: doc["tools"]["gluon"].update(tag=""),
        lambda doc: doc["tools"]["gluon"].update(version="1.0"),
        lambda doc: doc["tools"]["gluon"].update(unexpected=1),
        lambda doc: doc["tools"]["gluon"].pop("assets"),
        lambda doc: doc["tools"]["gluon"].update(assets={}),
        lambda doc: doc["tools"]["gluon"]["assets"].update(
            {"aarch64-apple-darwin": {"name": "wrong.tar.xz", "size": 1, "sha256": "0" * 64}}
        ),
        lambda doc: doc["tools"]["gluon"]["assets"]["aarch64-apple-darwin"].update(size=-1),
        lambda doc: doc["tools"]["gluon"]["assets"]["aarch64-apple-darwin"].update(size="1"),
        lambda doc: doc["tools"]["gluon"]["assets"]["aarch64-apple-darwin"].update(size=True),
        lambda doc: doc["tools"]["gluon"]["assets"]["aarch64-apple-darwin"].update(sha256="XYZ"),
        lambda doc: doc["tools"]["gluon"]["assets"].update(
            {"riscv64-linux": {"name": "x", "size": 1, "sha256": "0" * 64}}
        ),
        lambda doc: doc["tools"]["gluon"]["assets"]["aarch64-apple-darwin"].update(extra=1),
    ],
)
def test_load_lock_rejects_invalid_documents(tmp_path: Path, mutate: Any) -> None:
    document = json.loads((FIXTURES / "tools.lock.json").read_text())
    mutate(document)
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(path) in str(raised.value)


def test_load_lock_versioned_rules(tmp_path: Path) -> None:
    entry = lock_for("cmake", "release-x", "aarch64-apple-darwin", b"x" * 10)
    assert entry.version == "1.0"
    path = write_lock(tmp_path, entry)
    loaded = tools.load_lock(path)
    assert loaded.entry("cmake").asset_for("aarch64-apple-darwin").name == (
        "cmake-1.0-aarch64-apple-darwin.tar.xz"
    )
    document = json.loads(path.read_text())
    document["tools"]["cmake"]["version"] = ""
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError, match="version must be nonempty"):
        tools.load_lock(path)


def test_load_lock_missing_file(tmp_path: Path) -> None:
    with pytest.raises(locks.LockError, match="cannot read"):
        tools.load_lock(tmp_path / "absent.json")


# --- lock entry generation -------------------------------------------------------


def test_lock_entry_from_sha256sums_fixture(github: FakeGitHub) -> None:
    spec = tools.spec_for("gluon")
    github.files[
        f"/{spec.repository}/releases/download/{GLUON_TAG}/SHA256SUMS"
    ] = (FIXTURES / "SHA256SUMS").read_bytes()
    github.files[f"/repos/{spec.repository}/releases/tags/{GLUON_TAG}"] = json.dumps(
        {
            "assets": [
                {"name": "gluon-aarch64-apple-darwin.tar.xz", "size": 111},
                {"name": "gluon-aarch64-unknown-linux-musl.tar.xz", "size": 222},
                {"name": "gluon-x86_64-unknown-linux-musl.tar.xz", "size": 333},
                {"name": "SHA256SUMS", "size": 10},
            ]
        }
    ).encode()
    entry = tools.lock_entry("gluon", GLUON_TAG)
    assert entry.version == ""
    assert entry.tag == GLUON_TAG
    darwin = entry.asset_for("aarch64-apple-darwin")
    assert darwin.size == 111
    assert darwin.sha256 == "4c103442555d8e76a5d57bd4d9b4e90fa86e715ffe1a8e23bcbb3a6247618c6e"
    assert set(entry.assets) == set(targets.TRIPLES)


def test_lock_entry_std_versioned_and_dev_product_isolation(github: FakeGitHub) -> None:
    spec = tools.spec_for("llvm")
    tag = "release-llvm"
    assets = {
        f"llvm-23.1.5-{triple}.tar.xz": b"llvm" for triple in ("aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl")
    }
    assets.update(
        {
            f"llvm-dev-23.1.5-{triple}.tar.xz": b"dev" for triple in ("aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl")
        }
    )
    github.add_release(spec.repository, tag, "SHA256SUMS", assets)
    entry = tools.lock_entry("llvm", tag)
    assert entry.version == "23.1.5"
    assert all(pin.name.startswith("llvm-23.1.5-") for pin in entry.assets.values())
    dev = tools.lock_entry("llvm-dev", tag)
    assert dev.version == "23.1.5"
    assert all(pin.name.startswith("llvm-dev-23.1.5-") for pin in dev.assets.values())


@pytest.mark.parametrize(("tool", "version"), [("gluon", "1.0"), ("kache", "1.0"), ("cmake", "4.4.5")])
def test_lock_entry_refuses_a_release_that_leaves_out_a_target(github: FakeGitHub, tool: str, version: str) -> None:
    """A Linux-first release is not lockable until its macOS archive and refreshed SHA256SUMS land."""
    spec = tools.spec_for(tool)
    linux = [triple for triple in targets.TRIPLES if triple.endswith("-linux-musl")]
    github.add_release(
        spec.repository, "release-abc", "SHA256SUMS", {spec.asset_name(version, triple): b"archive" for triple in linux}
    )
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry(tool, "release-abc")
    assert str(raised.value) == f"{tool} release-abc: SHA256SUMS lacks assets for targets: ['aarch64-apple-darwin']"

    github.add_release(
        spec.repository,
        "release-abc",
        "SHA256SUMS",
        {spec.asset_name(version, triple): b"archive" for triple in targets.TRIPLES},
    )
    entry = tools.lock_entry(tool, "release-abc")
    assert set(entry.assets) == set(targets.TRIPLES)


@pytest.mark.parametrize(("tool", "version"), [("llvm", "23.1.5"), ("llvm-dev", "23.1.5"), ("mold", "3.0.0")])
def test_lock_entry_for_a_linux_only_tool_names_a_missing_linux_target(
    github: FakeGitHub, tool: str, version: str
) -> None:
    spec = tools.spec_for(tool)
    both = ("aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl")
    github.add_release(
        spec.repository, "release-abc", spec.checksum_name, {spec.asset_name(version, both[0]): b"archive"}
    )
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry(tool, "release-abc")
    assert str(raised.value) == f"{tool} release-abc: {spec.checksum_name} lacks assets for targets: ['x86_64-unknown-linux-musl']"

    github.add_release(
        spec.repository, "release-abc", spec.checksum_name, {spec.asset_name(version, triple): b"archive" for triple in both}
    )
    assert set(tools.lock_entry(tool, "release-abc").assets) == set(both)


def test_lock_entry_mold_special_case(github: FakeGitHub) -> None:
    spec = tools.spec_for("mold")
    github.files[f"/{spec.repository}/releases/download/{MOLD_TAG}/checksums"] = (
        FIXTURES / "checksums"
    ).read_bytes()
    github.files[f"/repos/{spec.repository}/releases/tags/{MOLD_TAG}"] = json.dumps(
        {
            "assets": [
                {"name": "mold-3.0.0-aarch64-linux-musl.tar.gz", "size": 10},
                {"name": "mold-3.0.0-x86_64-linux-musl.tar.gz", "size": 20},
            ]
        }
    ).encode()
    entry = tools.lock_entry("mold", MOLD_TAG)
    assert entry.version == "3.0.0"
    assert set(entry.assets) == {"aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"}
    pin = entry.asset_for("aarch64-unknown-linux-musl")
    assert pin.name == "mold-3.0.0-aarch64-linux-musl.tar.gz"
    with pytest.raises(tools.ToolError) as raised:
        entry.asset_for("aarch64-apple-darwin")
    assert str(raised.value) == (
        f"mold {MOLD_TAG}: no asset for target 'aarch64-apple-darwin'"
    )


def test_load_lock_mold_archive_suffixes(tmp_path: Path) -> None:
    triple = "x86_64-unknown-linux-musl"
    entry = lock_for("mold", MOLD_TAG, triple, b"mold", version="3.tar.xz")
    path = write_lock(tmp_path, entry)
    document = json.loads(path.read_text())
    pin = document["tools"]["mold"]["assets"][triple]
    for name in ("mold-3.tar.xz-x86_64-linux-musl.tar.xz", "mold-3.tar.xz-x86_64-linux-musl.tar.gz"):
        pin["name"] = name
        path.write_text(json.dumps(document))
        assert tools.load_lock(path).entry("mold").asset_for(triple).name == name
    for name in ("mold-3.tar.gz-x86_64-linux-musl.tar.gz", "mold-3.tar.xz-x86_64-linux-musl.tar.gz.bak"):
        pin["name"] = name
        path.write_text(json.dumps(document))
        with pytest.raises(locks.LockError, match="name "):
            tools.load_lock(path)


def test_load_lock_gzip_suffix_is_only_for_mold(tmp_path: Path) -> None:
    document = json.loads((FIXTURES / "tools.lock.json").read_text())
    document["tools"]["gluon"]["assets"]["aarch64-apple-darwin"]["name"] = "gluon-aarch64-apple-darwin.tar.gz"
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError, match="name "):
        tools.load_lock(path)


def test_lock_entry_mold_tar_xz_release(github: FakeGitHub) -> None:
    spec = tools.spec_for("mold")
    tag = "mold-musl-3.1.0-abcdef0"
    digests = {
        "aarch64": "2d904b170d804008ada80157f8f18d9920d3ccc1e49e27d80123d01e386668f3",
        "x86_64": "d6e47d61b74961a60868ad308acad4dfdc199e7ec97d61d65728e6ef1d6c2565",
    }
    github.files[f"/{spec.repository}/releases/download/{tag}/checksums"] = "".join(
        f"{digest}  mold-3.1.0-{machine}-linux-musl.tar.xz\n" for machine, digest in digests.items()
    ).encode()
    github.files[f"/repos/{spec.repository}/releases/tags/{tag}"] = json.dumps(
        {"assets": [{"name": f"mold-3.1.0-{machine}-linux-musl.tar.xz", "size": 10} for machine in digests]}
    ).encode()
    entry = tools.lock_entry("mold", tag)
    assert entry.version == "3.1.0"
    assert entry.asset_for("aarch64-unknown-linux-musl").name == "mold-3.1.0-aarch64-linux-musl.tar.xz"
    assert entry.asset_for("x86_64-unknown-linux-musl").name == spec.asset_name("3.1.0", "x86_64-unknown-linux-musl")


def test_lock_entry_rejects_bad_releases(github: FakeGitHub) -> None:
    spec = tools.spec_for("rg")
    github.files[f"/{spec.repository}/releases/download/t1/SHA256SUMS"] = b"not-a-sum\n"
    github.files[f"/repos/{spec.repository}/releases/tags/t1"] = b"{}"
    with pytest.raises(locks.LockError, match="malformed checksum"):
        tools.lock_entry("rg", "t1")
    github.files[f"/{spec.repository}/releases/download/t2/SHA256SUMS"] = b""
    github.files[f"/repos/{spec.repository}/releases/tags/t2"] = b"{}"
    with pytest.raises(locks.LockError, match="lists no assets"):
        tools.lock_entry("rg", "t2")
    github.files[f"/{spec.repository}/releases/download/t3/SHA256SUMS"] = (
        b"0" * 64 + b"  unrelated.bin\n"
    )
    github.files[f"/repos/{spec.repository}/releases/tags/t3"] = b"{}"
    with pytest.raises(tools.ToolError, match="no assets match"):
        tools.lock_entry("rg", "t3")
    with pytest.raises(tools.ToolError, match="unknown tool"):
        tools.lock_entry("nope", "t1")


def test_write_lock_adds_and_replaces(tmp_path: Path) -> None:
    first = lock_for("rg", "t1", "aarch64-apple-darwin", flat_archive())
    path = tmp_path / "tools.lock.json"
    tools.write_lock(path, first)
    loaded = tools.load_lock(path)
    assert loaded.entry("rg").tag == "t1"
    second = lock_for("rg", "t2", "aarch64-apple-darwin", flat_archive())
    tools.write_lock(path, second)
    third = lock_for("fd", "t3", "aarch64-apple-darwin", flat_archive("fd"))
    tools.write_lock(path, third)
    loaded = tools.load_lock(path)
    assert loaded.entry("rg").tag == "t2"
    assert loaded.entry("fd").tag == "t3"


# --- install ----------------------------------------------------------------------


def test_install_downloads_extracts_and_caches(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    spec = tools.spec_for("rg")
    serve(github, "rg", "t1", triple, archive)
    entry = tools.lock_entry("rg", "t1")
    path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    bindir = tools.install(path, "rg", cache, target=triple)
    pin = entry.asset_for(triple)
    assert bindir == cache / "rg" / pin.sha256
    executable = bindir / "rg"
    assert executable.is_file()
    assert executable.stat().st_mode & 0o777 == 0o755
    assert not (bindir / f"rg-{triple}").exists()
    assert github.requests == [
        f"/{spec.repository}/releases/download/t1/SHA256SUMS",
        f"/repos/{spec.repository}/releases/tags/t1",
        f"/{spec.repository}/releases/download/t1/rg-{triple}.tar.xz",
    ]
    assert github.user_agents == [locks.USER_AGENT] * 3
    assert github.timeouts == [120.0] * 3


@pytest.mark.parametrize("tool", ["rg", "fd", "jaq", "ast-grep"])
def test_install_bare_archive_publishes_command_name(
    github: FakeGitHub, tmp_path: Path, tool: str
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive(tool, triple)
    serve(github, tool, "t1", triple, archive)
    entry = lock_for(tool, "t1", triple, archive)
    path = write_lock(tmp_path / tool, entry)
    bindir = tools.install(path, tool, tmp_path / "cache", target=triple)
    executable = bindir / tool
    assert executable.is_file()
    assert executable.stat().st_mode & 0o777 == 0o755
    assert not (bindir / f"{tool}-{triple}").exists()


def test_gh_locks_installs_and_records_the_floor_targets(github: FakeGitHub, tmp_path: Path) -> None:
    # joshuarli/gh also publishes Intel macOS, which is outside the target table.
    published = (*targets.TRIPLES, "x86_64-apple-darwin")
    archives = {f"gh-{triple}.tar.xz": tar_bytes([(f"gh-{triple}", f"#!/bin/sh\necho {triple}\n".encode())]) for triple in published}
    github.add_release("joshuarli/gh", "release-gh", "SHA256SUMS", archives)

    entry = tools.lock_entry("gh", "release-gh")
    assert (entry.repository, entry.product, entry.version) == ("joshuarli/gh", "gh", "")
    assert {triple: pin.name for triple, pin in entry.assets.items()} == {
        triple: f"gh-{triple}.tar.xz" for triple in targets.TRIPLES
    }
    lock = write_lock(tmp_path, entry)
    for triple in targets.TRIPLES:
        cache = tmp_path / triple
        bindir = tools.install(lock, "gh", cache, target=triple)
        assert sorted(item.name for item in bindir.iterdir()) == [tools.MANIFEST_NAME, "gh"]
        assert (bindir / "gh").stat().st_mode & 0o777 == 0o755
        receipt = tools.record_selection(lock, ["gh"], cache, tmp_path / f"{triple}.json", target=triple, search_path=str(bindir))
        assert receipt["gh"] == {"tag": "release-gh", "version": "", "programs": {"gh": str(bindir / "gh")}}


@pytest.mark.parametrize(("triple", "suffix"), [("aarch64-apple-darwin", ""), ("x86_64-unknown-linux-musl", "-static")])
def test_install_kache_pairs_locked_binaries(github: FakeGitHub, tmp_path: Path, triple: str, suffix: str) -> None:
    tag = "release-kache"
    entries = []
    for name in ("kache", "kache-engine"):
        payload = f"{name}-{triple}{suffix}"
        archive = tar_bytes([(payload, f"#!/bin/sh\necho {name}\n".encode())])
        serve(github, name, tag, triple, archive)
        entry = tools.lock_entry(name, tag)
        assert entry.asset_for(triple).name == f"{payload}.tar.xz"
        entries.append(entry)

    lock = write_lock(tmp_path, *entries)
    cache = tmp_path / "cache"
    bindir = tools.install(lock, "kache", cache, target=triple)
    for entry in entries:
        binary = bindir / entry.tool
        assert binary.read_text() == f"#!/bin/sh\necho {entry.tool}\n"
        assert binary.stat().st_mode & 0o777 == 0o755
    assert {item.name for item in bindir.iterdir()} == {"kache", "kache-engine", tools.MANIFEST_NAME}

    requests = list(github.requests)
    assert tools.install(lock, "kache", cache, target=triple) == bindir
    assert github.requests == requests

    mismatched_engine = replace(entries[1], tag="other-release")
    lock = write_lock(tmp_path, entries[0], mismatched_engine)
    with pytest.raises(tools.ToolError) as error:
        tools.install(lock, "kache", cache, target=triple)
    assert str(error.value) == "kache and kache-engine must pin the same release tag"
    assert github.requests == requests

    engine_payload = f"kache-engine-{triple}{suffix}"
    changed_engine = tar_bytes([(engine_payload, b"#!/bin/sh\necho updated engine\n")])
    serve(github, "kache-engine", tag, triple, changed_engine)
    lock = write_lock(tmp_path, entries[0], tools.lock_entry("kache-engine", tag))
    updated = tools.install(lock, "kache", cache, target=triple)
    assert updated != bindir
    assert (updated / "kache-engine").read_text() == "#!/bin/sh\necho updated engine\n"


def test_cached_resolves_the_pair_for_an_explicit_target(tmp_path: Path) -> None:
    triple = next(triple for triple in targets.TARGETS if triple != targets.native_target().triple)
    entries = [lock_for(name, "t1", triple, name.encode()) for name in ("kache", "kache-engine")]
    lock = tools.load_lock(write_lock(tmp_path, *entries))
    cache = tmp_path / "cache"
    bindir = cache / "kache" / tools.cache_key(lock, ["kache"], target=triple)
    bindir.mkdir(parents=True)
    for name in ("kache", "kache-engine"):
        program = bindir / name
        program.write_text("#!/bin/sh\nexit 0\n")
        program.chmod(0o755)
    assert tools.cached(lock, "kache", cache, target=triple) == bindir


@pytest.mark.parametrize("state", ["missing bin", "linked root", "escaped bin", "directory", "not executable"])
def test_cached_rejects_unusable_programs_with_recovery_diagnostics(tmp_path: Path, state: str) -> None:
    name = "oxish"
    triple = targets.native_target().triple
    entry = lock_for(name, "t1", triple, b"locked archive")
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache dir"
    root = cache / name / entry.asset_for(triple).sha256
    bindir = root / "bin"
    program = bindir / name
    outside = tmp_path / "outside"
    if state == "linked root":
        root.parent.mkdir(parents=True)
        (outside / "bin").mkdir(parents=True)
        root.symlink_to(outside, target_is_directory=True)
    elif state == "escaped bin":
        root.mkdir(parents=True)
        outside.mkdir()
        bindir.symlink_to(outside, target_is_directory=True)
    elif state == "missing bin":
        root.mkdir(parents=True)
    else:
        bindir.mkdir(parents=True)
        if state == "directory":
            program.mkdir(mode=0o755)
        else:
            program.write_text("#!/bin/sh\nexit 0\n")
            program.chmod(0o644)

    with pytest.raises(tools.ToolError) as raised:
        tools.cached(lock, name, cache)
    problems = {
        "missing bin": f"locked program directory {bindir} is missing from {root}",
        "linked root": f"locked tool is not installed at {root}",
        "escaped bin": f"locked program directory {bindir} escapes {root}",
    }
    problem = problems.get(state, f"locked executable {program} is missing or not executable in {root}")
    action = f"remove '{root}' and run" if state == "linked root" else "replace this entry with"
    assert str(raised.value) == (
        f"{name}: {problem}; {action} buildlib tools install {name} "
        f"--lock {lock.path} --cache '{cache}' --target {triple}"
    )


def installed(lock: tools.ToolsLock, tool: str, cache: Path, triple: str) -> Path:
    root = cache / tool / lock.entry(tool).asset_for(triple).sha256
    program_dir = tools.spec_for(tool).program_dir(root)
    program_dir.mkdir(parents=True)
    for name in tools.spec_for(tool).programs:
        program = program_dir / name
        program.write_text("#!/bin/sh\nexit 0\n")
        program.chmod(0o755)
    return program_dir


def selection_lock(tmp_path: Path, triple: str) -> tools.ToolsLock:
    entries = [
        lock_for("rg", "release-rg", triple, b"rg archive"),
        lock_for("cpython", "release-cpython", triple, b"cpython archive", version="3.15.1"),
        lock_for("gluon", "release-gluon", triple, b"gluon archive"),
    ]
    return tools.load_lock(write_lock(tmp_path, *entries))


def foreign_triple() -> str:
    return next(triple for triple in targets.TARGETS if triple != targets.native_target().triple)


def test_record_selection_writes_the_receipt_and_keeps_earlier_tools(tmp_path: Path) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    cache = tmp_path / "cache"
    rg, cpython, gluon = (installed(lock, tool, cache, triple) for tool in ("rg", "cpython", "gluon"))
    receipt = tmp_path / "runner temp" / "laputa-tools" / "selected.json"

    first = tools.record_selection(
        lock, ["rg", "cpython"], cache, receipt, target=triple, search_path=os.pathsep.join([str(rg), str(cpython)])
    )

    assert first == {
        "rg": {"tag": "release-rg", "version": "", "programs": {"rg": str(rg / "rg")}},
        "cpython": {"tag": "release-cpython", "version": "3.15.1", "programs": {"python3": str(cpython / "python3")}},
    }
    assert receipt.read_text() == (
        '{\n  "schema": 1,\n  "tools": {\n'
        f'    "cpython": {{\n      "programs": {{\n        "python3": "{cpython / "python3"}"\n      }},\n'
        '      "tag": "release-cpython",\n      "version": "3.15.1"\n    },\n'
        f'    "rg": {{\n      "programs": {{\n        "rg": "{rg / "rg"}"\n      }},\n'
        '      "tag": "release-rg",\n      "version": ""\n    }\n  }\n}\n'
    )

    search_path = os.pathsep.join([str(gluon), str(rg), str(cpython)])
    second = tools.record_selection(str(lock.path), ["gluon"], str(cache), str(receipt), target=triple, search_path=search_path)

    assert list(second) == ["cpython", "rg", "gluon"]
    assert second["gluon"] == {
        "tag": "release-gluon",
        "version": "",
        "programs": {name: str(gluon / name) for name in ("gluon-build", "meson", "ninja")},
    }
    assert json.loads(receipt.read_text())["tools"] == second


def test_record_selection_records_relative_installs_by_absolute_path(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    monkeypatch.chdir(tmp_path)
    rg = installed(lock, "rg", Path("cache"), triple)
    receipt = tmp_path / "selected.json"

    selected = tools.record_selection(lock, ["rg"], "cache", receipt, target=triple, search_path=str(rg))

    assert selected["rg"]["programs"] == {"rg": str(tmp_path / rg / "rg")}


@pytest.mark.parametrize("case", ["shadowed", "missing", "earlier tool shadowed"])
def test_record_selection_refuses_a_program_path_does_not_select(tmp_path: Path, case: str) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    cache = tmp_path / "cache"
    rg, cpython = installed(lock, "rg", cache, triple), installed(lock, "cpython", cache, triple)
    shadow = tmp_path / "runner"
    shadow.mkdir()
    (shadow / "rg").write_text("#!/bin/sh\nexit 0\n")
    (shadow / "rg").chmod(0o755)
    receipt = tmp_path / "selected.json"
    selected = ["rg"]
    search_path = os.pathsep.join([str(shadow), str(rg)])
    if case == "missing":
        search_path = str(cpython)
    elif case == "earlier tool shadowed":
        tools.record_selection(lock, ["rg"], cache, receipt, target=triple, search_path=str(rg))
        selected = ["cpython"]
        search_path = os.pathsep.join([str(shadow), str(rg), str(cpython)])
    before = receipt.read_bytes() if receipt.exists() else None

    with pytest.raises(tools.ToolError) as raised:
        tools.record_selection(lock, selected, cache, receipt, target=triple, search_path=search_path)

    if case == "missing":
        assert str(raised.value) == f"rg: rg is not on PATH; the locked program is {rg / 'rg'}"
    else:
        assert str(raised.value) == f"rg: PATH selects {shadow / 'rg'}, not the locked {rg / 'rg'}"
    assert (receipt.read_bytes() if receipt.exists() else None) == before


def test_record_selection_requires_an_installed_tool(tmp_path: Path) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    receipt = tmp_path / "selected.json"

    with pytest.raises(tools.ToolError) as raised:
        tools.record_selection(lock, ["rg"], tmp_path / "cache", receipt, target=triple, search_path="")

    assert str(raised.value) == (
        f"rg: locked tool is not installed at {tmp_path / 'cache' / 'rg' / lock.entry('rg').asset_for(triple).sha256}; "
        f"replace this entry with buildlib tools install rg --lock {lock.path} --cache {tmp_path / 'cache'} --target {triple}"
    )
    assert not receipt.exists()


def test_record_selection_reports_first_failure_by_tool_and_program_name(tmp_path: Path) -> None:
    lock = selection_lock(tmp_path, foreign_triple())
    receipt = tmp_path / "selected.json"
    document = {"schema": 1, "tools": {
        "rg": {"tag": "t", "version": "", "programs": {"rg": "/locked/rg"}},
        "cpython": {"tag": "t", "version": "3.15", "programs": {
            "python3.15": "/locked/python3.15", "python3": "/locked/python3",
        }},
    }}
    original = json.dumps(document)
    receipt.write_text(original)

    with pytest.raises(tools.ToolError) as raised:
        tools.record_selection(lock, [], tmp_path / "cache", receipt, search_path="")

    assert str(raised.value) == "cpython: python3 is not on PATH; the locked program is /locked/python3"
    assert receipt.read_text() == original


@pytest.mark.parametrize(
    "document",
    [
        {"schema": 1, "tools": {}, "extra": True},
        {"schema": 1},
        {"schema": True, "tools": {}},
        {"schema": 2, "tools": {}},
        {"schema": 1, "tools": []},
        {"schema": 1, "tools": {"rg": []}},
        {"schema": 1, "tools": {"rg": {"tag": "t", "version": ""}}},
        {"schema": 1, "tools": {"rg": {"tag": 1, "version": "", "programs": {}}}},
        {"schema": 1, "tools": {"rg": {"tag": "t", "version": None, "programs": {}}}},
        {"schema": 1, "tools": {"rg": {"tag": "t", "version": "", "programs": []}}},
        {"schema": 1, "tools": {"rg": {"tag": "t", "version": "", "programs": {"rg": 1}}}},
    ],
)
def test_record_selection_rejects_a_malformed_receipt(tmp_path: Path, document: dict[str, Any]) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    rg = installed(lock, "rg", tmp_path / "cache", triple)
    receipt = tmp_path / "selected.json"
    receipt.write_text(json.dumps(document))

    with pytest.raises(locks.LockError) as raised:
        tools.record_selection(lock, ["rg"], tmp_path / "cache", receipt, target=triple, search_path=str(rg))

    assert str(raised.value) == f"{receipt}: not a schema 1 selection receipt"
    assert json.loads(receipt.read_text()) == document


def test_record_selection_merges_into_an_empty_receipt(tmp_path: Path) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    rg = installed(lock, "rg", tmp_path / "cache", triple)
    receipt = tmp_path / "selected.json"
    receipt.write_text('{"schema": 1, "tools": {}}')

    selected = tools.record_selection(lock, ["rg"], tmp_path / "cache", receipt, target=triple, search_path=str(rg))

    assert selected == {"rg": {"tag": "release-rg", "version": "", "programs": {"rg": str(rg / "rg")}}}


def test_install_kache_rejects_an_archive_without_its_binary(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    tag = "release-kache"
    frontend = flat_archive("kache", triple)
    engine = tar_bytes([("unrelated-program", b"not kache-engine")])
    serve(github, "kache", tag, triple, frontend)
    serve(github, "kache-engine", tag, triple, engine)
    entries = [lock_for(name, tag, triple, archive) for name, archive in (("kache", frontend), ("kache-engine", engine))]
    lock = write_lock(tmp_path, *entries)
    cache = tmp_path / "cache"

    with pytest.raises(tools.ToolError) as error:
        tools.install(lock, "kache", cache, target=triple)
    assert str(error.value) == f"kache-engine-{triple}.tar.xz: missing executable kache-engine-{triple}"
    assert list((cache / "kache").iterdir()) == []


def test_install_flat_archive_keeps_payload_names(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes(
        [
            ("gluon-build", b"#!/bin/sh\n"),
            ("meson", b"#!/bin/sh\n"),
            ("ninja", b"#!/bin/sh\n"),
            ("LICENSE-MIT", b"mit\n"),
        ]
    )
    serve(github, "gluon", "t1", triple, archive)
    entry = lock_for("gluon", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "gluon", tmp_path / "cache", target=triple)
    for name in ("gluon-build", "meson", "ninja", "LICENSE-MIT"):
        assert (bindir / name).is_file()
    assert not (bindir / f"gluon-{triple}").exists()
    assert not (bindir / "gluon").exists()


def test_install_cache_hit_makes_no_network_request(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = tools.lock_entry("rg", "t1")
    path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    first = tools.install(path, "rg", cache, target=triple)
    github.requests.clear()
    github.files.clear()
    second = tools.install(path, "rg", cache, target=triple)
    assert second == first
    assert github.requests == []


def application_imports(trace: str) -> set[str]:
    imported: set[str] = set()
    mutmut_depth: int | None = None
    for line in reversed(trace.splitlines()):
        if not line.startswith("import time:") or "|" not in line:
            continue
        timing, _, field = line.split("|", 2)
        module = field.lstrip()
        depth = len(field) - len(module)
        instrumented = module == "mutmut" or module.startswith("mutmut.")
        if timing.removeprefix("import time:").strip() == "cached":
            if mutmut_depth is None and not instrumented:
                imported.add(module)
            continue
        if mutmut_depth is not None and depth <= mutmut_depth:
            mutmut_depth = None
        if instrumented:
            if mutmut_depth is None:
                mutmut_depth = depth
        elif mutmut_depth is None:
            imported.add(module)
    return imported


def test_application_imports_exclude_only_instrumentation_dependencies() -> None:
    trace = (
        "import time:       10 |         10 |       tempfile\n"
        "import time: cached    | cached     | importlib.metadata\n"
        "import time:       20 |         30 |     mutmut.configuration\n"
        "import time:       30 |         60 |   mutmut\n"
        "import time: cached    | cached     |   tempfile\n"
        "import time:       40 |        100 | buildlib.tools\n"
        "import time:       10 |         10 |     hashlib\n"
        "import time:       20 |         30 |   mutmut.state\n"
        "import time:       30 |         60 | buildlib.hashing\n"
    )
    assert application_imports(trace) == {"tempfile", "buildlib.tools", "buildlib.hashing"}


def test_cached_readiness_and_install_defer_http_imports(github: FakeGitHub, tmp_path: Path) -> None:
    triple = targets.native_target().triple
    archive = flat_archive("rg", triple)
    entry = lock_for("rg", "t1", triple, archive)
    pin = entry.asset_for(triple)
    github.add_release(entry.repository, entry.tag, "SHA256SUMS", {pin.name: archive})
    lock = write_lock(tmp_path, entry)
    cache_home = tmp_path / "cache"
    bindir = tools.install(lock, "rg", cache_home / "laputa-tools")
    (tmp_path / "buildlib.toml").write_text(
        '[project]\ntools = ["rg"]\n[profiles.test]\nchecks = ["rg"]\n[checks.rg]\ncommand = ["rg"]\n'
    )
    env = os.environ | {
        "PYTHONPATH": str(Path(__file__).resolve().parents[1] / "src"),
        "XDG_CACHE_HOME": str(cache_home),
        "PATH": "/usr/bin:/bin",
    }
    outputs = []
    for args in (("check", "test", "--json"), ("tools", "install", "rg", "--lock", str(lock))):
        result = subprocess.run(
            [sys.executable, "-X", "importtime=2", "-m", "buildlib", *args],
            cwd=tmp_path, env=env, capture_output=True, text=True, timeout=10,
        )
        assert result.returncode == 0, result.stdout + result.stderr
        imported = application_imports(result.stderr)
        assert not imported.intersection({"urllib.request", "http.client", "ssl"})
        assert not imported.intersection({"tarfile", "tempfile"})
        assert "hashlib" not in imported
        assert "urllib.parse" not in imported
        assert "buildlib.locks" not in imported
        assert not imported.intersection({"buildlib._atomic", "buildlib.release", "shlex"})
        if args[0] == "tools":
            assert not imported.intersection({"datetime", "signal"})
        outputs.append(result.stdout)
    report, install = outputs
    assert json.loads(report)["results"][0]["state"] == "passed"
    assert install.strip() == str(bindir)


def test_install_rejects_digest_and_size_mismatch(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    spec = tools.spec_for("rg")
    name = f"rg-{triple}.tar.xz"
    serve(github, "rg", "t1", triple, archive)
    entry = tools.lock_entry("rg", "t1")
    write_lock(tmp_path, entry)
    cache = tmp_path / "cache"

    bad = tools.ToolEntry(
        tool="rg",
        repository=spec.repository,
        tag="t1",
        product="rg",
        version="",
        assets={
            triple: tools.AssetPin(
                name=name, size=len(archive), sha256="0" * 64
            )
        },
    )
    bad_path = write_lock(tmp_path / "bad", bad)
    with pytest.raises(locks.FetchError, match="sha256"):
        tools.install(bad_path, "rg", cache, target=triple)
    assert list((cache / "rg").iterdir()) == []

    short = tools.ToolEntry(
        tool="rg",
        repository=spec.repository,
        tag="t1",
        product="rg",
        version="",
        assets={triple: tools.AssetPin(name=name, size=len(archive) + 1, sha256=hashlib.sha256(archive).hexdigest())},
    )
    short_path = write_lock(tmp_path / "short", short)
    with pytest.raises(locks.FetchError, match="served"):
        tools.install(short_path, "rg", cache, target=triple)
    assert list((cache / "rg").iterdir()) == []


def test_install_partial_download_leaves_no_staging(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    spec = tools.spec_for("rg")
    name = f"rg-{triple}.tar.xz"
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    # Lock pins a digest that matches nothing served: the download itself fails.
    bad_entry = tools.ToolEntry(
        tool="rg",
        repository=spec.repository,
        tag="t1",
        product="rg",
        version="",
        assets={triple: tools.AssetPin(name=name, size=len(archive), sha256="f" * 64)},
    )
    path = write_lock(tmp_path, bad_entry)
    cache = tmp_path / "cache"
    with pytest.raises(locks.FetchError):
        tools.install(path, "rg", cache, target=triple)
    leftovers = [p for p in cache.rglob("*") if p.name.startswith(".install-") or p.name.startswith(".")]
    assert leftovers == []
    assert not (cache / "rg" / hashlib.sha256(archive).hexdigest()).exists()


def test_install_selects_target_asset(github: FakeGitHub, tmp_path: Path) -> None:
    darwin_archive = flat_archive("rg", "aarch64-apple-darwin")
    musl_archive = flat_archive("rg", "x86_64-unknown-linux-musl")
    spec = tools.spec_for("rg")
    github.add_release(
        spec.repository,
        "t1",
        "SHA256SUMS",
        {
            "rg-aarch64-apple-darwin.tar.xz": darwin_archive,
            "rg-aarch64-unknown-linux-musl.tar.xz": b"other target",
            "rg-x86_64-unknown-linux-musl.tar.xz": musl_archive,
        },
    )
    entry = tools.lock_entry("rg", "t1")
    path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    darwin = tools.install(path, "rg", cache, target="aarch64-apple-darwin")
    assert darwin.name == entry.asset_for("aarch64-apple-darwin").sha256
    musl = tools.install(path, "rg", cache, target="x86_64-unknown-linux-musl")
    assert musl.name == entry.asset_for("x86_64-unknown-linux-musl").sha256
    assert darwin != musl
    # A hand-edited or older lock may omit a target; install still names it.
    partial = replace(entry, assets={t: pin for t, pin in entry.assets.items() if t != "aarch64-unknown-linux-musl"})
    with pytest.raises(tools.ToolError) as raised:
        tools.install(write_lock(tmp_path / "partial", partial), "rg", cache, target="aarch64-unknown-linux-musl")
    assert str(raised.value) == (
        "rg t1: no asset for target 'aarch64-unknown-linux-musl'"
    )
    with pytest.raises(targets.UnsupportedTargetError):
        tools.install(path, "rg", cache, target="riscv64-linux")


@pytest.mark.parametrize("triple", ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"])
def test_install_zig_keeps_its_library_beside_the_executable(
    github: FakeGitHub, tmp_path: Path, triple: str
) -> None:
    spec = tools.spec_for("zig")
    name = spec.asset_name("0.17.1", triple)
    assert name == f"zig-0.17.1-{triple}.tar.xz"
    top = name.removesuffix(".tar.xz")
    archive = tar_bytes(
        [
            (f"{top}/", None),
            (f"{top}/bin/", None),
            (f"{top}/bin/zig", b"#!/bin/sh\necho 0.17.1\n"),
            (f"{top}/lib/", None),
            (f"{top}/lib/std/", None),
            (f"{top}/lib/std/std.zig", b"pub const x = 1;\n"),
            (f"{top}/share/", None),
            (f"{top}/share/zig-build/", None),
            (f"{top}/share/zig-build/identity.json", b"{}\n"),
        ]
    )
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("zig", "t1", triple, archive, version="0.17.1")
    bindir = tools.install(write_lock(tmp_path, entry), "zig", tmp_path / "cache", target=triple)
    assert (bindir / "zig").is_file()
    assert (bindir.parent / "lib" / "std" / "std.zig").read_bytes() == b"pub const x = 1;\n"
    assert (bindir.parent / "share" / "zig-build" / "identity.json").is_file()
    assert spec.match_asset(name, triple) == "0.17.1"


def test_forge_locks_its_archives_and_installs_the_backend_beside_the_executable(
    github: FakeGitHub, tmp_path: Path
) -> None:
    spec = tools.spec_for("forge")
    version = "0.2.0.nightly20261109"
    tag = "release-" + "f" * 40
    archives: dict[str, bytes] = {}
    backends: dict[str, str] = {}
    release: dict[str, bytes] = {}
    for triple in targets.TRIPLES:
        name = spec.asset_name(version, triple)
        assert name == f"forge-{version}-{triple}.tar.xz"
        top = name.removesuffix(".tar.xz")
        backend = "librustc_codegen_forge." + ("dylib" if triple.endswith("-apple-darwin") else "so")
        archive = tar_bytes(
            [
                (f"{top}/", None),
                (f"{top}/bin/", None),
                (f"{top}/bin/forge", b"#!/bin/sh\necho forge\n"),
                (f"{top}/lib/", None),
                (f"{top}/lib/{backend}", f"backend {triple}\n".encode()),
                (f"{top}/LICENSE-APACHE", b"apache\n"),
                (f"{top}/LICENSE-MIT", b"mit\n"),
                (f"{top}/README.md", b"forge\n"),
            ]
        )
        archives[triple] = archive
        backends[triple] = backend
        release[name] = archive
        release[f"{top}.manifest.json"] = b"{}\n"
    github.add_release(spec.repository, tag, "SHA256SUMS", release)

    entry = tools.lock_entry("forge", tag)
    assert entry.version == version
    assert set(entry.assets) == set(targets.TRIPLES)
    path = write_lock(tmp_path, entry)
    for triple in targets.TRIPLES:
        pin = entry.asset_for(triple)
        assert pin.name == spec.asset_name(version, triple)
        assert pin.sha256 == hashlib.sha256(archives[triple]).hexdigest()
        bindir = tools.install(path, "forge", tmp_path / "cache", target=triple)
        assert (bindir / "forge").is_file()
        assert (bindir.parent / "lib" / backends[triple]).read_bytes() == f"backend {triple}\n".encode()
        assert (bindir.parent / "LICENSE-MIT").is_file()
        assert tools.cached(tools.load_lock(path), "forge", tmp_path / "cache", target=triple) == bindir


def test_install_bun_keeps_its_license_beside_the_executable(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    spec = tools.spec_for("bun")
    version = "1.4.6-dev.eb788fcf"
    name = spec.asset_name(version, triple)
    assert name == f"bun-{version}-{triple}.tar.xz"
    archive = tar_bytes(
        [
            ("bun/", None),
            ("bun/bin/", None),
            ("bun/bin/bun", b"#!/bin/sh\necho bun\n"),
            ("bun/LICENSE.md", b"license\n"),
        ]
    )
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("bun", "t1", triple, archive, version=version)
    bindir = tools.install(write_lock(tmp_path, entry), "bun", tmp_path / "cache", target=triple)
    assert (bindir / "bun").is_file()
    assert (bindir.parent / "LICENSE.md").read_bytes() == b"license\n"
    assert spec.match_asset(name, triple) == version


@pytest.mark.parametrize(("triple", "suffix"), [("aarch64-apple-darwin", ""), ("x86_64-unknown-linux-musl", "-static")])
def test_install_shuck_runs_as_shellcheck(github: FakeGitHub, tmp_path: Path, triple: str, suffix: str) -> None:
    payload = f"shuck-{triple}{suffix}"
    archive = tar_bytes([(payload, b'#!/bin/sh\necho "$(basename "$0")"\n')])
    serve(github, "shuck", "t1", triple, archive)
    entry = tools.lock_entry("shuck", "t1")
    assert entry.asset_for(triple).name == f"{payload}.tar.xz"
    cache = tmp_path / "cache"
    lock = write_lock(tmp_path, entry)
    bindir = tools.install(lock, "shuck", cache, target=triple)

    assert {item.name for item in bindir.iterdir()} == {"shuck", "shellcheck", tools.MANIFEST_NAME}
    assert os.readlink(bindir / "shellcheck") == "shuck"
    assert tools.cached(tools.load_lock(lock), "shuck", cache, target=triple) == bindir
    receipt = tools.record_selection(lock, ["shuck"], cache, tmp_path / "selected.json", target=triple, search_path=str(bindir))
    assert receipt["shuck"]["programs"] == {"shuck": str(bindir / "shuck"), "shellcheck": str(bindir / "shellcheck")}
    if triple == targets.native_target().triple:
        ran = subprocess.run([str(bindir / "shellcheck")], capture_output=True, text=True, check=True)
        assert ran.stdout == "shellcheck\n"


def test_install_shuck_refuses_an_archive_that_ships_its_alias(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([(f"shuck-{triple}", b"#!/bin/sh\n"), ("shellcheck", b"#!/bin/sh\n")])
    serve(github, "shuck", "t1", triple, archive)
    lock = write_lock(tmp_path, tools.lock_entry("shuck", "t1"))
    cache = tmp_path / "cache"

    with pytest.raises(tools.ToolError, match=f"shuck-{triple}.tar.xz: archive already has shellcheck"):
        tools.install(lock, "shuck", cache, target=triple)
    assert list((cache / "shuck").iterdir()) == []


def test_install_wrapped_and_mold_layouts(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-unknown-linux-musl"
    cmake_archive = top_archive("cmake-4.4.5-x", triple, "cmake")
    serve(github, "cmake", "t1", triple, cmake_archive, version="4.4.5")
    entry = lock_for("cmake", "t1", triple, cmake_archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "cmake", tmp_path / "cache", target=triple)
    assert (bindir / "cmake").is_file()
    assert bindir.parent.name == entry.asset_for(triple).sha256
    assert not (bindir.parent.parent / "cmake-4.4.5-x").exists()

    mold_archive = tar_bytes(
        [
            ("mold-3.0.0-aarch64-linux-musl/", None),
            ("mold-3.0.0-aarch64-linux-musl/bin/", None),
            ("mold-3.0.0-aarch64-linux-musl/bin/mold", b"#!/bin/sh\n"),
        ],
        mode="w:xz",
    )
    serve(github, "mold", MOLD_TAG, triple, mold_archive, version="3.0.0")
    mentry = tools.lock_entry("mold", MOLD_TAG)
    mpath = write_lock(tmp_path / "mold", mentry)
    mbindir = tools.install(mpath, "mold", tmp_path / "mcache", target=triple)
    assert (mbindir / "mold").is_file()
    assert mbindir.parent.name == mentry.asset_for(triple).sha256


def serve(github: FakeGitHub, tool: str, tag: str, triple: str, archive: bytes, version: str = "") -> None:
    """Publish a complete release: `archive` for `triple`, a placeholder for each other target the tool releases."""
    spec = tools.spec_for(tool)
    assets = {spec.asset_name(version or "1.0", other): b"other target" for other in spec.triples}
    assets[spec.asset_name(version or "1.0", triple)] = archive
    github.add_release(spec.repository, tag, spec.checksum_name, assets)


def test_install_rejects_unsafe_archives(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"

    def install_bad(
        entries: list[tuple[str, bytes | str | None]], mode: Literal["w:xz", "w:gz"] = "w:xz"
    ) -> None:
        archive = tar_bytes(entries, mode)
        serve(github, "rg", "t1", triple, archive)
        entry = lock_for("rg", "t1", triple, archive)
        path = write_lock(tmp_path / hashlib.sha256(archive).hexdigest()[:8], entry)
        with pytest.raises(tools.ToolError):
            tools.install(path, "rg", tmp_path / "cache", target=triple)

    install_bad([("../evil", b"x")])
    install_bad([("/abs/evil", b"x")])
    install_bad([("a/../../evil", b"x")])
    install_bad([("sub/link", "link:../../etc/passwd"), ("sub/", None)])
    install_bad([("sub/link", "link:/etc/passwd"), ("sub/", None)])


def test_install_rejects_archive_member_paths_exact(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"

    def install_bad(entries: list[tuple[str, bytes | str | None]]) -> str:
        archive = tar_bytes(entries)
        serve(github, "rg", "t1", triple, archive)
        entry = lock_for("rg", "t1", triple, archive)
        path = write_lock(tmp_path / hashlib.sha256(archive).hexdigest()[:8], entry)
        with pytest.raises(tools.ToolError) as raised:
            tools.install(path, "rg", tmp_path / "cache", target=triple)
        return str(raised.value)

    for name in ("../evil", "/abs/evil", "a/../../evil", "..", "a/../b", ".", "./"):
        message = install_bad([(name, b"x")])
        assert message == f"unsafe archive member path: {name!r}", name


def test_install_rejects_archive_link_targets_exact(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"

    def install_bad(entries: list[tuple[str, bytes | str | None]]) -> str:
        archive = tar_bytes(entries)
        serve(github, "rg", "t1", triple, archive)
        entry = lock_for("rg", "t1", triple, archive)
        path = write_lock(tmp_path / hashlib.sha256(archive).hexdigest()[:8], entry)
        with pytest.raises(tools.ToolError) as raised:
            tools.install(path, "rg", tmp_path / "cache", target=triple)
        return str(raised.value)

    assert install_bad([("l", "link:")]) == "unsafe archive link target: ''"
    assert install_bad([("l", "link:..")]) == "archive link escapes the root: '..'"
    assert install_bad([("l", "link:../x")]) == "archive link escapes the root: '../x'"
    assert install_bad([("sub/l", "link:../../x"), ("sub/", None)]) == (
        "archive link escapes the root: '../../x'"
    )


def test_install_rejects_members_written_through_escaping_links(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    root = tmp_path / "inner"
    root.mkdir()
    archive = tar_bytes([("s", "link:."), ("a", "link:s/.."), ("a/evil", b"x")])
    serve(github, "rg", "t1", triple, archive)
    path = write_lock(root, lock_for("rg", "t1", triple, archive))
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "rg", root / "cache", target=triple)
    assert str(raised.value).endswith("member path escapes the root: 'a/evil'")
    assert not list(tmp_path.rglob("evil"))


def test_install_rolls_back_when_later_archive_member_is_unsafe(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([(f"rg-{triple}", b"#!/bin/sh\n"), ("../outside", b"wrong")])
    entry = lock_for("rg", "t1", triple, archive)
    serve(github, "rg", "t1", triple, archive)
    lock = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"

    with pytest.raises(tools.ToolError, match="unsafe archive member path"):
        tools.install(lock, "rg", cache, target=triple)

    assert not tuple((cache / "rg").iterdir())
    assert not tuple(tmp_path.rglob("outside"))


def test_install_rejects_file_over_escaping_leaf_link(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("s", "link:."), ("a", "link:s/../outside"), ("a", b"wrong")])
    entry = lock_for("rg", "t1", triple, archive)
    serve(github, "rg", "t1", triple, archive)
    lock = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError, match="member path escapes the root: 'a'"):
        tools.install(lock, "rg", tmp_path / "cache", target=triple)
    assert not tuple(tmp_path.rglob("outside"))


def test_install_accepts_inside_symlinks(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes(
        [
            (f"rg-{triple}", b"#!/bin/sh\n"),
            ("lib/", None),
            ("lib/libfoo.so.1", b"elf\n"),
            ("lib/libfoo.so", "link:libfoo.so.1"),
            ("dup", "link:first"),
            ("dup", "link:second"),
            ("sub/", None),
            ("sub/up", "link:../ok"),
            ("ok", b"target\n"),
            ("alias", "link:ok"),
            ("alias", b"updated\n"),
        ]
    )
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "rg", tmp_path / "cache", target=triple)
    link = bindir / "lib" / "libfoo.so"
    assert link.is_symlink()
    assert os.readlink(link) == "libfoo.so.1"
    assert (bindir / "lib" / "libfoo.so.1").is_file()
    assert os.readlink(bindir / "dup") == "second"
    assert os.readlink(bindir / "sub" / "up") == "../ok"
    assert (bindir / "ok").is_file()
    assert (bindir / "alias").is_symlink()
    assert (bindir / "ok").read_bytes() == b"updated\n"


def test_install_nested_and_out_of_order_members(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes(
        [
            (f"rg-{triple}", b"#!/bin/sh\nexit 0\n"),
            ("deep/nested/dir/tool", b"data\n"),
            ("deep/nested/dir/tool2", b"more\n"),
            ("deep/nested/dir/", None),
            ("deep/nested/", None),
            ("deep/", None),
            ("deep/", None),
            ("lonely/a/b/c/", None),
        ]
    )
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "rg", tmp_path / "cache", target=triple)
    assert (bindir / "deep" / "nested" / "dir" / "tool").is_file()
    assert (bindir / "lonely" / "a" / "b" / "c").is_dir()


def test_install_member_mode_defaults_and_preserves(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:xz") as tar:
        for name, mode in ((f"rg-{triple}", 0o755), ("plain", 0), ("exec", 0o755), ("odd", 0o640)):
            data = b"x\n"
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = mode
            tar.addfile(info, io.BytesIO(data))
    archive = buffer.getvalue()
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "rg", tmp_path / "cache", target=triple)
    assert (bindir / "plain").stat().st_mode & 0o777 == 0o644
    assert (bindir / "exec").stat().st_mode & 0o777 == 0o755
    assert (bindir / "odd").stat().st_mode & 0o777 == 0o640


def test_install_rejects_unreadable_archive(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = b"this is not a tar archive"
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "rg", tmp_path / "cache", target=triple)
    assert str(raised.value).startswith("rg-aarch64-apple-darwin.tar.xz: not a readable tar archive:")


def test_install_rejects_device_members(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:xz") as tar:
        info = tarfile.TarInfo("null")
        info.type = tarfile.CHRTYPE
        tar.addfile(info)
    archive = buffer.getvalue()
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError, match="unsupported member type"):
        tools.install(path, "rg", tmp_path / "cache", target=triple)


def test_install_rejects_missing_bin(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("README", b"x")])
    serve(github, "cmake", "t1", triple, archive, version="4.4.5")
    spec = tools.spec_for("cmake")
    entry = tools.ToolEntry(
        tool="cmake",
        repository=spec.repository,
        tag="t1",
        product="cmake",
        version="4.4.5",
        assets={
            triple: tools.AssetPin(
                name=spec.asset_name("4.4.5", triple),
                size=len(archive),
                sha256=hashlib.sha256(archive).hexdigest(),
            )
        },
    )
    path = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "cmake", tmp_path / "cache", target=triple)
    assert str(raised.value) == "cmake: archive lacks a single top-level directory"


def test_install_rejects_missing_bin_dir(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes(
        [
            ("cmake-4.4.5-x/", None),
            ("cmake-4.4.5-x/README", b"x\n"),
        ]
    )
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "cmake", tmp_path / "cache", target=triple)
    assert str(raised.value) == "cmake: archive has no bin directory"


def test_install_rejects_single_symlink_top(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("only", "link:target")])
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "cmake", tmp_path / "cache", target=triple)
    assert str(raised.value) == "cmake: archive lacks a single top-level directory"


def test_install_rejects_links_that_leave_the_unwrapped_payload(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    cases = (
        ("../..", "cmake: link bin/up leaves the payload"),
        ("../../cmake-4.4.5/bin/cmake", "cmake: link bin/up leaves the payload"),
        ("x/./../../..", "cmake: link bin/up leaves the payload"),
        ("x//../../..", "cmake: link bin/up leaves the payload"),
    )
    for index, (target, message) in enumerate(cases):
        archive = tar_bytes([("cmake-4.4.5/", None), ("cmake-4.4.5/bin/", None),
                             ("cmake-4.4.5/bin/cmake", b"#!/bin/sh\n"), ("cmake-4.4.5/bin/up", f"link:{target}")])
        github.add_release(spec.repository, f"t{index}", "SHA256SUMS", {name: archive})
        path = write_lock(tmp_path / str(index), lock_for("cmake", f"t{index}", triple, archive, version="4.4.5"))
        with pytest.raises(tools.ToolError) as raised:
            tools.install(path, "cmake", tmp_path / "cache", target=triple)
        assert str(raised.value) == message
        assert not (tmp_path / "cache/cmake").exists() or not any((tmp_path / "cache/cmake").iterdir())


def test_install_follows_link_chains_when_checking_containment(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"

    def install(index: int, entries: list[tuple[str, bytes | str | None]]) -> Path:
        archive = tar_bytes([(f"rg-{triple}", b"#!/bin/sh\n"), ("sub/", None), *entries])
        serve(github, "rg", f"t{index}", triple, archive)
        path = write_lock(tmp_path / str(index), lock_for("rg", f"t{index}", triple, archive))
        return tools.install(path, "rg", tmp_path / "cache", target=triple)

    with pytest.raises(tools.ToolError) as raised:
        install(0, [("sub/root", "link:.."), ("sub/out", "link:root/../outside")])
    assert str(raised.value) == "rg: link sub/out leaves the payload"
    installed = install(1, [("lib/", None), ("sub/root", "link:.."), ("sub/lib", "link:root/lib")])
    assert (installed / "sub/lib").resolve() == (installed / "lib").resolve()


def test_walk_link_containment_edge_cases(tmp_path: Path) -> None:
    (tmp_path / "d/x").mkdir(parents=True)
    (tmp_path / "d/x/y").write_bytes(b"y\n")
    (tmp_path / "b").symlink_to("d")
    for target in ("/etc", "./..", "a//../..", "./x/../.."):
        assert tools._walk_link(tmp_path, [], target, 0) is None
    assert tools._walk_link(tmp_path, [], "d//x/./y", 0) == ["d", "x", "y"]
    assert tools._walk_link(tmp_path, [], "b/x/y", 0) == ["d", "x", "y"]

    def chain(length: int) -> Path:
        directory = tmp_path / f"chain{length}"
        directory.mkdir()
        for index in range(length - 1):
            (directory / f"c{index}").symlink_to(f"c{index + 1}")
        (directory / f"c{length - 1}").symlink_to("end")
        return directory

    assert tools._walk_link(chain(41), [], "c1", 0) == ["end"]
    assert tools._walk_link(chain(42), [], "c1", 0) is None


def test_install_follows_at_most_41_links_when_checking_containment(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)

    def install(length: int) -> Path:
        chain = [(f"cmake-4.4.5/bin/l{index}", f"link:l{index + 1}") for index in range(length - 1)]
        archive = tar_bytes([("cmake-4.4.5/", None), ("cmake-4.4.5/bin/", None), ("cmake-4.4.5/bin/cmake", b"#!/bin/sh\n"),
                             ("cmake-4.4.5/lib/", None), ("cmake-4.4.5/lib/real", b"real\n"), *chain,
                             (f"cmake-4.4.5/bin/l{length - 1}", "link:../lib/real")])
        tag = f"chain-{length}"
        github.add_release(spec.repository, tag, "SHA256SUMS", {name: archive})
        path = write_lock(tmp_path / tag, lock_for("cmake", tag, triple, archive, version="4.4.5"))
        return tools.install(path, "cmake", tmp_path / "cache", target=triple)

    bindir = install(41)
    assert os.readlink(bindir / "l0") == "l1"
    assert os.readlink(bindir / "l40") == "../lib/real"
    with pytest.raises(tools.ToolError) as raised:
        install(42)
    assert str(raised.value) == "cmake: link bin/l0 leaves the payload"


def test_contain_links_refuses_an_absolute_target(tmp_path: Path) -> None:
    payload = tmp_path / "payload"
    payload.mkdir()
    (payload / "inside").write_text("inside\n")
    (payload / "absolute").symlink_to(payload / "inside")

    with pytest.raises(tools.ToolError) as raised:
        tools._contain_links(payload, "rg")

    assert str(raised.value) == "rg: link absolute leaves the payload"


def test_install_copies_hardlinked_members_apart(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([(f"rg-{triple}", b"#!/bin/sh\n"), ("alias", f"hardlink:rg-{triple}")])
    serve(github, "rg", "t1", triple, archive)
    installed = tools.install(write_lock(tmp_path, lock_for("rg", "t1", triple, archive)), "rg", tmp_path / "cache",
                              target=triple)
    assert (installed / "alias").read_bytes() == (installed / "rg").read_bytes()
    assert (installed / "alias").stat().st_ino != (installed / "rg").stat().st_ino


def test_cache_key_is_stable_and_target_scoped(tmp_path: Path) -> None:
    darwin = flat_archive("rg", "aarch64-apple-darwin")
    musl = flat_archive("rg", "x86_64-unknown-linux-musl")
    spec = tools.spec_for("rg")
    pins = {
        "aarch64-apple-darwin": tools.AssetPin(
            name="rg-aarch64-apple-darwin.tar.xz", size=len(darwin), sha256=hashlib.sha256(darwin).hexdigest()
        ),
        "x86_64-unknown-linux-musl": tools.AssetPin(
            name="rg-x86_64-unknown-linux-musl.tar.xz", size=len(musl), sha256=hashlib.sha256(musl).hexdigest()
        ),
    }
    e = tools.ToolEntry(tool="rg", repository=spec.repository, tag="t", product="rg", version="", assets=pins)
    path = write_lock(tmp_path, e)
    key1 = tools.cache_key(path, ["rg"], target="aarch64-apple-darwin")
    key2 = tools.cache_key(path, ["rg"], target="aarch64-apple-darwin")
    key3 = tools.cache_key(path, ["rg"], target="x86_64-unknown-linux-musl")
    assert key1 == key2
    assert key1 != key3
    assert len(key1) == 64
    int(key1, 16)


# --- CLI -------------------------------------------------------------------------

TOP_HELP = "usage: buildlib [-h] COMMAND ...\n\nShared helpers for the laputa-systems build repositories. Ctrl-C stops checks\nand exits by signal (130 in a shell); a second signal forces exit.\n\npositional arguments:\n  COMMAND\n    tools     install owned tools from pinned releases\n    check     check project readiness\n    exec      execute after readiness checks\n\noptions:\n  -h, --help  show this help message and exit\n\nCommands:\nusage: buildlib tools [-h] ACTION ...\nusage: buildlib tools lock [-h] --tag TAG [--lock LOCK] tool\n  tool: tool name from the buildlib tool table\n  --tag: release tag to lock, e.g. release-<sha>\n  --lock: lock file path (default: tools.lock.json)\n  Example: buildlib tools lock gluon --tag release-example\nusage: buildlib tools install [-h] --lock LOCK [--cache CACHE]\n                              [--target TARGET]\n                              TOOL [TOOL ...]\n  tools: tool names from the lock\n  --lock: tools.lock.json path\n  --cache: cache directory (default: ~/.cache/laputa-tools)\n  --target: target triple (default: this host)\n  Example: buildlib tools install gluon --lock tools.lock.json\nusage: buildlib tools cache-key [-h] --lock LOCK [--target TARGET]\n                                TOOL [TOOL ...]\n  tools: tool names from the lock\n  --lock: tools.lock.json path\n  --target: target triple (default: this host)\n  Example: buildlib tools cache-key gluon --lock tools.lock.json\nusage: buildlib tools receipt [-h] --lock LOCK --receipt RECEIPT\n                              [--cache CACHE] [--target TARGET]\n                              TOOL [TOOL ...]\n  tools: tool names from the lock\n  --lock: tools.lock.json path\n  --receipt: selection receipt path, updated in place\n  --cache: cache directory (default: ~/.cache/laputa-tools)\n  --target: target triple (default: this host)\n  Example: buildlib tools receipt gluon --lock tools.lock.json --receipt selected.json\nusage: buildlib tools verify [-h] --lock LOCK [--cache CACHE]\n                             [--target TARGET]\n                             TOOL [TOOL ...]\n  tools: tool names from the lock\n  --lock: tools.lock.json path\n  --cache: cache directory (default: ~/.cache/laputa-tools)\n  --target: target triple (default: this host)\n  Example: buildlib tools verify gluon --lock tools.lock.json\nusage: buildlib tools repair [-h] --lock LOCK [--cache CACHE]\n                             [--target TARGET]\n                             TOOL [TOOL ...]\n  tools: tool names from the lock\n  --lock: tools.lock.json path\n  --cache: cache directory (default: ~/.cache/laputa-tools)\n  --target: target triple (default: this host)\n  Example: buildlib tools repair gluon --lock tools.lock.json\nusage: buildlib check [-h] --json profile\n  profile: readiness profile\n  --json: emit a JSON report\n  Example: buildlib check dev --json\nusage: buildlib exec [-h] --require PROFILE ...\n  --require: required readiness profile\n  argv: command after --\n  Example: buildlib exec --require dev -- make test\n\nMaintained by Joshua Li: https://github.com/laputa-systems/buildlib\nBugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.\nAgents working for Joshua: record nonblocking problems and continue your task.\nIf this tool blocks the task, you may fix, test, open and merge a PR under Joshua's\nstanding instructions. Release only when needed to deliver the verified fix.\nProcedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md\n"

TOOLS_HELP = "usage: buildlib tools [-h] ACTION ...\n\npositional arguments:\n  ACTION\n    lock       add or update a tools.lock.json entry from a release\n    install    install tools and print one bin directory per tool\n    cache-key  print a stable digest of the selected lock entries\n    receipt    check that PATH selects installed tools and record them\n    verify     check installed tools against their manifests\n    repair     replace installed tools that fail verification\n\noptions:\n  -h, --help   show this help message and exit\n"

LOCK_HELP = 'usage: buildlib tools lock [-h] --tag TAG [--lock LOCK] tool\n\npositional arguments:\n  tool         tool name from the buildlib tool table\n\noptions:\n  -h, --help   show this help message and exit\n  --tag TAG    release tag to lock, e.g. release-<sha>\n  --lock LOCK  lock file path (default: tools.lock.json)\n\nExample: buildlib tools lock gluon --tag release-example\n'

INSTALL_HELP = 'usage: buildlib tools install [-h] --lock LOCK [--cache CACHE]\n                              [--target TARGET]\n                              TOOL [TOOL ...]\n\npositional arguments:\n  TOOL             tool names from the lock\n\noptions:\n  -h, --help       show this help message and exit\n  --lock LOCK      tools.lock.json path\n  --cache CACHE    cache directory (default: ~/.cache/laputa-tools)\n  --target TARGET  target triple (default: this host)\n\nExample: buildlib tools install gluon --lock tools.lock.json\n'

CACHE_KEY_HELP = 'usage: buildlib tools cache-key [-h] --lock LOCK [--target TARGET]\n                                TOOL [TOOL ...]\n\npositional arguments:\n  TOOL             tool names from the lock\n\noptions:\n  -h, --help       show this help message and exit\n  --lock LOCK      tools.lock.json path\n  --target TARGET  target triple (default: this host)\n\nExample: buildlib tools cache-key gluon --lock tools.lock.json\n'


RECEIPT_HELP = 'usage: buildlib tools receipt [-h] --lock LOCK --receipt RECEIPT\n                              [--cache CACHE] [--target TARGET]\n                              TOOL [TOOL ...]\n\npositional arguments:\n  TOOL               tool names from the lock\n\noptions:\n  -h, --help         show this help message and exit\n  --lock LOCK        tools.lock.json path\n  --receipt RECEIPT  selection receipt path, updated in place\n  --cache CACHE      cache directory (default: ~/.cache/laputa-tools)\n  --target TARGET    target triple (default: this host)\n\nExample: buildlib tools receipt gluon --lock tools.lock.json --receipt\nselected.json\n'

VERIFY_HELP = "usage: buildlib tools verify [-h] --lock LOCK [--cache CACHE]\n                             [--target TARGET]\n                             TOOL [TOOL ...]\n\npositional arguments:\n  TOOL             tool names from the lock\n\noptions:\n  -h, --help       show this help message and exit\n  --lock LOCK      tools.lock.json path\n  --cache CACHE    cache directory (default: ~/.cache/laputa-tools)\n  --target TARGET  target triple (default: this host)\n\nExample: buildlib tools verify gluon --lock tools.lock.json\n"

REPAIR_HELP = "usage: buildlib tools repair [-h] --lock LOCK [--cache CACHE]\n                             [--target TARGET]\n                             TOOL [TOOL ...]\n\npositional arguments:\n  TOOL             tool names from the lock\n\noptions:\n  -h, --help       show this help message and exit\n  --lock LOCK      tools.lock.json path\n  --cache CACHE    cache directory (default: ~/.cache/laputa-tools)\n  --target TARGET  target triple (default: this host)\n\nExample: buildlib tools repair gluon --lock tools.lock.json\n"


def run_cli(argv: list[str]) -> int:
    try:
        return cli.main(argv)
    except SystemExit as error:
        code = error.code
        assert isinstance(code, int)
        return code


def assert_help(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    argv: list[str],
    expected: str,
) -> None:
    monkeypatch.setenv("COLUMNS", "80")
    assert run_cli(argv) == 0
    captured = capsys.readouterr()
    assert captured.out == expected
    assert captured.err == ""


def assert_usage_error(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
    argv: list[str],
    expected_err: str,
) -> None:
    monkeypatch.setenv("COLUMNS", "80")
    assert run_cli(argv) == 2
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == expected_err


def test_cli_help_exact(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    assert_help(monkeypatch, capsys, [], TOP_HELP)
    assert_help(monkeypatch, capsys, ["--help"], TOP_HELP)
    assert_help(monkeypatch, capsys, ["tools"], TOOLS_HELP)
    assert_help(monkeypatch, capsys, ["tools", "--help"], TOOLS_HELP)
    assert_help(monkeypatch, capsys, ["tools", "lock", "--help"], LOCK_HELP)
    assert_help(monkeypatch, capsys, ["tools", "install", "--help"], INSTALL_HELP)
    assert_help(monkeypatch, capsys, ["tools", "cache-key", "--help"], CACHE_KEY_HELP)
    assert_help(monkeypatch, capsys, ["tools", "receipt", "--help"], RECEIPT_HELP)
    assert_help(monkeypatch, capsys, ["tools", "verify", "--help"], VERIFY_HELP)
    assert_help(monkeypatch, capsys, ["tools", "repair", "--help"], REPAIR_HELP)


def test_cli_usage_errors_exact(
    monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    assert_usage_error(
        monkeypatch,
        capsys,
        ["bogus"],
        "usage: buildlib [-h] COMMAND ...\n"
        "buildlib: error: argument COMMAND: invalid choice: 'bogus' (choose from 'tools', 'check', 'exec')\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "bogus"],
        "usage: buildlib tools [-h] ACTION ...\n"
        "buildlib tools: error: argument ACTION: invalid choice: 'bogus' "
        "(choose from 'lock', 'install', 'cache-key', 'receipt', 'verify', 'repair')\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "install"],
        "usage: buildlib tools install [-h] --lock LOCK [--cache CACHE]\n"
        "                              [--target TARGET]\n"
        "                              TOOL [TOOL ...]\n"
        "buildlib tools install: error: the following arguments are required: TOOL, --lock\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "install", "rg"],
        "usage: buildlib tools install [-h] --lock LOCK [--cache CACHE]\n"
        "                              [--target TARGET]\n"
        "                              TOOL [TOOL ...]\n"
        "buildlib tools install: error: the following arguments are required: --lock\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "lock", "rg"],
        "usage: buildlib tools lock [-h] --tag TAG [--lock LOCK] tool\n"
        "buildlib tools lock: error: the following arguments are required: --tag\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "cache-key", "rg"],
        "usage: buildlib tools cache-key [-h] --lock LOCK [--target TARGET]\n"
        "                                TOOL [TOOL ...]\n"
        "buildlib tools cache-key: error: the following arguments are required: --lock\n",
    )
    assert_usage_error(
        monkeypatch,
        capsys,
        ["tools", "receipt", "rg", "--lock", "tools.lock.json"],
        "usage: buildlib tools receipt [-h] --lock LOCK --receipt RECEIPT\n"
        "                              [--cache CACHE] [--target TARGET]\n"
        "                              TOOL [TOOL ...]\n"
        "buildlib tools receipt: error: the following arguments are required: --receipt\n",
    )


def serve_rg(github: FakeGitHub, tag: str = "t9") -> dict[str, bytes]:
    """Publish a complete rg release: an archive for every supported target."""
    archives = {triple: flat_archive("rg", triple) for triple in targets.TRIPLES}
    assets = {f"rg-{triple}.tar.xz": archive for triple, archive in archives.items()}
    github.add_release(tools.spec_for("rg").repository, tag, "SHA256SUMS", assets)
    return archives


def test_cli_lock_install_cache_key(
    github: FakeGitHub,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.setenv("COLUMNS", "80")
    darwin, musl = "aarch64-apple-darwin", "x86_64-unknown-linux-musl"
    serve_rg(github)
    foreign = darwin if targets.native_target().triple == musl else musl
    lock_path = tmp_path / "tools.lock.json"
    assert cli.main(["tools", "lock", "rg", "--tag", "t9", "--lock", str(lock_path)]) == 0
    captured = capsys.readouterr()
    assert captured.out == f"locked rg t9 -> {lock_path}\n"
    assert captured.err == ""

    cache = tmp_path / "cache"
    assert (
        cli.main(
            [
                "tools",
                "install",
                "rg",
                "--lock",
                str(lock_path),
                "--cache",
                str(cache),
                "--target",
                foreign,
            ]
        )
        == 0
    )
    out = capsys.readouterr().out
    bindir = Path(out.strip())
    pin = tools.load_lock(lock_path).entry("rg").asset_for(foreign)
    assert out == f"{cache / 'rg' / pin.sha256}\n"
    assert (bindir / "rg").is_file()
    assert bindir.name == pin.sha256

    assert (
        cli.main(["tools", "cache-key", "rg", "--lock", str(lock_path), "--target", foreign]) == 0
    )
    captured = capsys.readouterr()
    assert captured.err == ""
    assert captured.out == tools.cache_key(lock_path, ["rg"], target=foreign) + "\n"


def test_cli_receipt_prints_and_records_the_selected_programs(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    triple = foreign_triple()
    lock = selection_lock(tmp_path, triple)
    cache = tmp_path / "cache"
    rg, gluon = installed(lock, "rg", cache, triple), installed(lock, "gluon", cache, triple)
    receipt = tmp_path / "selected.json"
    argv = ["tools", "receipt", "rg", "gluon", "--lock", str(lock.path), "--receipt", str(receipt), "--target", triple]
    monkeypatch.setenv("PATH", os.pathsep.join([str(rg), str(gluon)]))

    assert cli.main([*argv, "--cache", str(cache)]) == 0

    captured = capsys.readouterr()
    assert captured.err == ""
    assert captured.out == "".join(
        [f"gluon {name} {gluon / name}\n" for name in ("gluon-build", "meson", "ninja")] + [f"rg rg {rg / 'rg'}\n"]
    )
    assert json.loads(receipt.read_text())["tools"]["rg"]["programs"] == {"rg": str(rg / "rg")}

    shadow = tmp_path / "runner"
    shadow.mkdir()
    (shadow / "ninja").write_text("#!/bin/sh\nexit 0\n")
    (shadow / "ninja").chmod(0o755)
    monkeypatch.setenv("PATH", os.pathsep.join([str(rg), str(shadow), str(gluon)]))
    before = receipt.read_bytes()

    assert cli.main([*argv, "--cache", str(cache)]) == 1

    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == f"buildlib: gluon: PATH selects {shadow / 'ninja'}, not the locked {gluon / 'ninja'}\n"
    assert receipt.read_bytes() == before

    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path))
    monkeypatch.setenv("PATH", os.pathsep.join([str(rg), str(gluon)]))
    assert cli.main(argv) == 1
    default_cache = tmp_path / "laputa-tools"
    assert capsys.readouterr().err == (
        f"buildlib: rg: locked tool is not installed at {default_cache / 'rg' / rg.name}; "
        f"replace this entry with buildlib tools install rg --lock {lock.path} --cache {default_cache} --target {triple}\n"
    )


def test_cli_lock_uses_default_lock_path(
    github: FakeGitHub,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    monkeypatch.chdir(tmp_path)
    serve_rg(github)
    assert cli.main(["tools", "lock", "rg", "--tag", "t9"]) == 0
    captured = capsys.readouterr()
    assert captured.out == "locked rg t9 -> tools.lock.json\n"
    assert captured.err == ""
    assert tools.load_lock(tmp_path / "tools.lock.json").entry("rg").tag == "t9"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["tools.lock.json"]


def test_cli_install_default_cache_xdg(
    github: FakeGitHub,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    native = targets.native_target().triple
    serve_rg(github)
    entry = tools.lock_entry("rg", "t9")
    lock_path = write_lock(tmp_path, entry)
    xdg = tmp_path / "xdg"
    monkeypatch.setenv("XDG_CACHE_HOME", str(xdg))
    assert cli.main(["tools", "install", "rg", "--lock", str(lock_path)]) == 0
    out = capsys.readouterr().out
    pin = entry.asset_for(native)
    assert out == f"{xdg / 'laputa-tools' / 'rg' / pin.sha256}\n"
    assert (xdg / "laputa-tools" / "rg" / pin.sha256 / "rg").is_file()


def test_cli_install_default_cache_home(
    github: FakeGitHub,
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    native = targets.native_target().triple
    serve_rg(github)
    entry = tools.lock_entry("rg", "t9")
    lock_path = write_lock(tmp_path, entry)
    monkeypatch.delenv("XDG_CACHE_HOME", raising=False)
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    assert cli.main(["tools", "install", "rg", "--lock", str(lock_path)]) == 0
    out = capsys.readouterr().out
    pin = entry.asset_for(native)
    expected = tmp_path / "home" / ".cache" / "laputa-tools" / "rg" / pin.sha256
    assert out == f"{expected}\n"
    assert (expected / "rg").is_file()


def test_cli_install_native_target_default(
    github: FakeGitHub,
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    native = targets.native_target().triple
    serve_rg(github)
    entry = tools.lock_entry("rg", "t9")
    lock_path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    assert cli.main(["tools", "install", "rg", "--lock", str(lock_path), "--cache", str(cache)]) == 0
    out = capsys.readouterr().out.strip()
    pin = entry.asset_for(native)
    assert out == str(cache / "rg" / pin.sha256)


def test_cli_reports_errors_on_stderr_exact(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    missing = tmp_path / "absent.json"
    assert cli.main(["tools", "install", "rg", "--lock", str(missing)]) == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == (
        f"buildlib: {missing}: cannot read: [Errno 2] No such file or directory: '{missing}'\n"
    )

    empty = tmp_path / "empty.lock.json"
    empty.write_text('{"schema": 1, "tools": {}}')
    assert cli.main(["tools", "install", "rg", "--lock", str(empty)]) == 1
    captured = capsys.readouterr()
    assert captured.err == f"buildlib: {empty}: no entry for tool 'rg'\n"

    assert cli.main(["tools", "cache-key", "rg", "--lock", str(empty)]) == 1
    captured = capsys.readouterr()
    assert captured.err == f"buildlib: {empty}: no entry for tool 'rg'\n"

    assert cli.main(["tools", "lock", "bogus", "--tag", "t", "--lock", str(tmp_path / "l.json")]) == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == (
        "buildlib: unknown tool 'bogus' (known: "
        "['ast-grep', 'bun', 'cmake', 'cpython', 'fd', 'ffmpeg-fixtures', 'ffmpeg-play-sdk', 'ffmpeg-runtime', "
        "'ffmpeg-tools', 'forge', 'gh', 'git', 'gluon', 'jaq', 'kache', 'kache-engine', 'llvm', 'llvm-dev', 'mold', 'node', "
        "'oxish', 'rg', 'shuck', 'ssh', 'zig'])\n"
    )


def test_cli_lock_failure_on_stderr(
    github: FakeGitHub, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    spec = tools.spec_for("rg")
    assert cli.main(["tools", "lock", "rg", "--tag", "t", "--lock", str(tmp_path / "l.json")]) == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    url = f"https://github.com/{spec.repository}/releases/download/t/SHA256SUMS"
    assert captured.err == f"buildlib: rg: cannot fetch {url}: no such file: /{spec.repository}/releases/download/t/SHA256SUMS\n"


# --- lock document errors ---------------------------------------------------------


def rg_document() -> dict[str, Any]:
    spec = tools.spec_for("rg")
    return {
        "schema": 1,
        "tools": {
            "rg": {
                "repository": spec.repository,
                "tag": "t1",
                "product": "rg",
                "version": "",
                "assets": {
                    "aarch64-apple-darwin": {
                        "name": "rg-aarch64-apple-darwin.tar.xz",
                        "size": 1,
                        "sha256": "0" * 64,
                    }
                },
            }
        },
    }


def asset_pin() -> dict[str, Any]:
    return {"name": "rg-aarch64-apple-darwin.tar.xz", "size": 1, "sha256": "0" * 64}


@pytest.mark.parametrize(
    ("mutate", "expected"),
    [
        (lambda d: d["tools"].update(rg=5), "tools.rg: expected an object"),
        (lambda d: d["tools"]["rg"].pop("tag"), "tools.rg: missing ['tag']"),
        (lambda d: d["tools"]["rg"].pop("tag").pop("version") if False else d["tools"]["rg"].pop("version"), "tools.rg: missing ['version']"),
        (lambda d: d["tools"]["rg"].update(extra=1), "tools.rg: unexpected ['extra']"),
        (
            lambda d: d["tools"]["rg"].update(repository="evil/repo"),
            "tools.rg: repository 'evil/repo' != 'laputa-systems/rg'",
        ),
        (
            lambda d: d["tools"]["rg"].update(product="other"),
            "tools.rg: product 'other' != 'rg'",
        ),
        (
            lambda d: d["tools"]["rg"].update(tag=""),
            "tools.rg: tag must be a nonempty string",
        ),
        (
            lambda d: d["tools"]["rg"].update(tag=5),
            "tools.rg: tag must be a nonempty string",
        ),
        (
            lambda d: d["tools"]["rg"].update(version=5),
            "tools.rg: version must be a string",
        ),
        (
            lambda d: d["tools"]["rg"].update(version="1.0"),
            "tools.rg: rg is unversioned; version must be empty",
        ),
        (
            lambda d: d["tools"]["rg"].update(assets=[]),
            "tools.rg: assets must be a nonempty object",
        ),
        (
            lambda d: d["tools"]["rg"].update(assets={"aarch64-apple-darwin": 5}),
            "tools.rg.assets.aarch64-apple-darwin: expected an object",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"].update(
                {"riscv64-linux": asset_pin()}
            ),
            "tools.rg.assets.riscv64-linux: unsupported target 'riscv64-linux'",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].pop("size"),
            "tools.rg.assets.aarch64-apple-darwin: missing ['size']",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(extra=1),
            "tools.rg.assets.aarch64-apple-darwin: unexpected ['extra']",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(name="x"),
            "tools.rg.assets.aarch64-apple-darwin: name 'x' != 'rg-aarch64-apple-darwin.tar.xz'",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(size=-1),
            "tools.rg.assets.aarch64-apple-darwin: size must be a nonnegative integer",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(sha256="Z" * 64),
            "tools.rg.assets.aarch64-apple-darwin: sha256 must be 64 lowercase hex digits",
        ),
        (
            lambda d: d["tools"]["rg"].update(version=None),
            "tools.rg: version must be a string",
        ),
        (
            lambda d: d["tools"]["rg"].update(repository=5),
            "tools.rg: repository must be a nonempty string",
        ),
        (
            lambda d: d["tools"]["rg"].update(product=5),
            "tools.rg: product must be a nonempty string",
        ),
        (
            lambda d: (
                d["tools"]["rg"].pop("tag"),
                d["tools"]["rg"].update(extra=1),
            ),
            "tools.rg: missing ['tag']; unexpected ['extra']",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(name=5),
            "tools.rg.assets.aarch64-apple-darwin: name must be a nonempty string",
        ),
        (
            lambda d: d["tools"]["rg"]["assets"]["aarch64-apple-darwin"].update(name=""),
            "tools.rg.assets.aarch64-apple-darwin: name must be a nonempty string",
        ),
    ],
)
def test_load_lock_exact_entry_errors(tmp_path: Path, mutate: Any, expected: str) -> None:
    document = rg_document()
    mutate(document)
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(raised.value) == f"{path}: {expected}"


def test_load_lock_exact_top_level_errors(tmp_path: Path) -> None:
    cases = [
        ({"schema": 1, "tools": {}, "extra": 1}, "lock: unexpected ['extra']"),
        ({"schema": 1}, "lock: missing ['tools']"),
        ({"tools": {}}, "lock: missing ['schema']"),
        ({"schema": 2, "tools": {}}, "schema must be 1, found 2"),
        ({"schema": "1", "tools": {}}, "schema must be 1, found '1'"),
        ({"schema": 1, "tools": []}, "tools must be an object"),
    ]
    for document, expected in cases:
        path = tmp_path / "tools.lock.json"
        path.write_text(json.dumps(document))
        with pytest.raises(locks.LockError) as raised:
            tools.load_lock(path)
        assert str(raised.value) == f"{path}: {expected}", document

    path = tmp_path / "list.json"
    path.write_text("[]")
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(raised.value) == f"{path}: expected a JSON object"

    path = tmp_path / "bad.json"
    path.write_text("{")
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(raised.value).startswith(f"{path}: invalid JSON:")

    missing = tmp_path / "absent.json"
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(missing)
    assert str(raised.value).startswith(f"{missing}: cannot read:")


def test_load_lock_reports_first_failure_by_tool_and_target_name(tmp_path: Path) -> None:
    document = rg_document()
    document["tools"]["rg"] = None
    document["tools"]["cpython"] = {
        "repository": tools.spec_for("cpython").repository,
        "tag": "release", "product": "cpython", "version": "3.15",
        "assets": {"x86_64-unknown-linux-musl": None, "aarch64-apple-darwin": None},
    }
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))

    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)

    assert str(raised.value) == f"{path}: tools.cpython.assets.aarch64-apple-darwin: expected an object"


def test_load_lock_keeps_entry_and_asset_order(tmp_path: Path) -> None:
    document = rg_document()
    rg = document["tools"]["rg"]
    linux, macos = "x86_64-unknown-linux-musl", "aarch64-apple-darwin"
    macos_pin = rg["assets"][macos]
    rg["assets"] = {linux: {**macos_pin, "name": f"rg-{linux}.tar.xz"}, macos: macos_pin}
    document["tools"]["cpython"] = {
        "repository": tools.spec_for("cpython").repository,
        "tag": "release", "product": "cpython", "version": "3.15",
        "assets": {macos: {**macos_pin, "name": f"cpython-3.15-{macos}.tar.xz"}},
    }
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))

    loaded = tools.load_lock(path)
    assert list(loaded.entries) == ["rg", "cpython"]
    assert list(loaded.entry("rg").assets) == [linux, macos]


def test_load_lock_unknown_tool_exact(tmp_path: Path) -> None:
    document = rg_document()
    document["tools"]["bogus"] = document["tools"].pop("rg")
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(raised.value) == (
        f"{path}: tools.bogus: unknown tool (known: {sorted(tools.TOOLS)})"
    )


def test_load_lock_versioned_and_zero_size(tmp_path: Path) -> None:
    document = rg_document()
    pin = document["tools"]["rg"]["assets"]["aarch64-apple-darwin"]
    pin["size"] = 0
    path = tmp_path / "tools.lock.json"
    path.write_text(json.dumps(document))
    loaded = tools.load_lock(path)
    assert loaded.entry("rg").asset_for("aarch64-apple-darwin").size == 0

    spec = tools.spec_for("cmake")
    document = {
        "schema": 1,
        "tools": {
            "cmake": {
                "repository": spec.repository,
                "tag": "t",
                "product": "cmake",
                "version": "",
                "assets": {
                    "aarch64-apple-darwin": {
                        "name": "cmake--aarch64-apple-darwin.tar.xz",
                        "size": 0,
                        "sha256": "0" * 64,
                    }
                },
            }
        },
    }
    path.write_text(json.dumps(document))
    with pytest.raises(locks.LockError) as raised:
        tools.load_lock(path)
    assert str(raised.value) == f"{path}: tools.cmake: version must be nonempty for cmake"


# --- lock entry generation ---------------------------------------------------------


def test_lock_entry_exact_sums_errors(github: FakeGitHub) -> None:
    spec = tools.spec_for("rg")
    repo = spec.repository
    base = f"/{repo}/releases/download"
    api = f"/repos/{repo}/releases/tags"

    def serve(tag: str, body: bytes, api_body: bytes = b"{}") -> None:
        github.files[f"{base}/{tag}/SHA256SUMS"] = body
        github.files[f"{api}/{tag}"] = api_body

    serve("t1", b"0" * 64 + b"  ok.tar.xz\nbad\n")
    with pytest.raises(locks.LockError) as raised:
        tools.lock_entry("rg", "t1")
    url = str(Path(f"https://github.com{base}/t1/SHA256SUMS"))
    assert str(raised.value) == f"{url}: line 2: malformed checksum line 'bad'"

    serve("t2", b"0" * 64 + b"  a.tar.xz\n" + b"1" * 64 + b"  a.tar.xz\n")
    with pytest.raises(locks.LockError) as raised:
        tools.lock_entry("rg", "t2")
    assert str(raised.value) == f"{url.replace('t1', 't2')}: line 2: duplicate asset 'a.tar.xz'"

    serve("t3", b"")
    with pytest.raises(locks.LockError) as raised:
        tools.lock_entry("rg", "t3")
    assert str(raised.value) == f"{url.replace('t1', 't3')}: checksum file lists no assets"


def test_lock_entry_exact_api_errors(github: FakeGitHub) -> None:
    spec = tools.spec_for("rg")
    repo = spec.repository
    name = "rg-aarch64-apple-darwin.tar.xz"
    sums = f"{'0' * 64}  {name}\n".encode()
    base = f"/{repo}/releases/download/t1/SHA256SUMS"
    github.files[base] = sums

    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("rg", "t1")
    assert str(raised.value) == (
        f"rg: cannot fetch release API for {repo}@t1: "
        f"no such file: /repos/{repo}/releases/tags/t1"
    )

    github.files[f"/repos/{repo}/releases/tags/t1"] = b"[]"
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("rg", "t1")
    assert str(raised.value) == f"rg: release API has no size for asset {name!r}"

    github.files[f"/repos/{repo}/releases/tags/t1"] = json.dumps(
        {"assets": [{"name": name, "size": "big"}]}
    ).encode()
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("rg", "t1")
    assert str(raised.value) == f"rg: release API has no size for asset {name!r}"

    github.files[f"/repos/{repo}/releases/tags/t1"] = json.dumps(
        {"assets": [{"name": name, "size": True}]}
    ).encode()
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("rg", "t1")
    assert str(raised.value) == f"rg: release API has no size for asset {name!r}"


def test_lock_entry_disagreeing_versions(github: FakeGitHub) -> None:
    spec = tools.spec_for("cmake")
    repo = spec.repository
    darwin = "cmake-1.0-aarch64-apple-darwin.tar.xz"
    musl = "cmake-2.0-x86_64-unknown-linux-musl.tar.xz"
    sums = "".join(f"{'0' * 64}  {n}\n" for n in (darwin, musl)).encode()
    github.files[f"/{repo}/releases/download/t1/SHA256SUMS"] = sums
    github.files[f"/repos/{repo}/releases/tags/t1"] = json.dumps(
        {"assets": [{"name": darwin, "size": 1}, {"name": musl, "size": 2}]}
    ).encode()
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("cmake", "t1")
    assert str(raised.value) == "cmake t1: assets disagree on version: ['1.0', '2.0']"


def test_lock_entry_tag_and_tool_errors() -> None:
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("rg", "")
    assert str(raised.value) == "rg: tag must be nonempty"
    with pytest.raises(tools.ToolError) as raised:
        tools.lock_entry("nope", "t")
    assert str(raised.value) == f"unknown tool 'nope' (known: {sorted(tools.TOOLS)})"


def test_release_and_api_urls() -> None:
    assert tools._release_url("laputa-systems/rg", "release-1", "rg-x.tar.xz") == (
        "https://github.com/laputa-systems/rg/releases/download/release-1/rg-x.tar.xz"
    )
    assert tools._release_url("r", "t", "a b?c#d") == (
        "https://github.com/r/releases/download/t/a%20b%3Fc%23d"
    )
    assert tools._api_url("laputa-systems/rg", "release-1") == (
        "https://api.github.com/repos/laputa-systems/rg/releases/tags/release-1"
    )
    assert tools._api_url("r", "a b") == "https://api.github.com/repos/r/releases/tags/a%20b"
    assert tools._release_url("r", "t", "a/b") == "https://github.com/r/releases/download/t/a/b"
    assert tools._api_url("r", "a/b") == "https://api.github.com/repos/r/releases/tags/a/b"


# --- cache key and lock writing -----------------------------------------------------


def test_cache_key_exact_digest(tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    spec = tools.spec_for("rg")
    pin = tools.AssetPin(
        name=f"rg-{triple}.tar.xz",
        size=len(archive),
        sha256=hashlib.sha256(archive).hexdigest(),
    )
    entry = tools.ToolEntry(
        tool="rg", repository=spec.repository, tag="t", product="rg", version="", assets={triple: pin}
    )
    path = write_lock(tmp_path, entry)
    canonical = json.dumps(
        [{"tool": "rg", "name": pin.name, "size": pin.size, "sha256": pin.sha256}],
        sort_keys=True,
        separators=(",", ":"),
    )
    assert tools.cache_key(path, ["rg"], target=triple) == hashlib.sha256(
        canonical.encode()
    ).hexdigest()


def test_write_lock_exact_format(tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    spec = tools.spec_for("rg")
    entry = tools.ToolEntry(
        tool="rg",
        repository=spec.repository,
        tag="t1",
        product="rg",
        version="",
        assets={
            triple: tools.AssetPin(
                name=f"rg-{triple}.tar.xz",
                size=len(archive),
                sha256=hashlib.sha256(archive).hexdigest(),
            )
        },
    )
    path = tmp_path / "tools.lock.json"
    tools.write_lock(path, entry)
    document = {
        "schema": 1,
        "tools": {
            "rg": {
                "repository": spec.repository,
                "tag": "t1",
                "product": "rg",
                "version": "",
                "assets": {
                    triple: {
                        "name": f"rg-{triple}.tar.xz",
                        "size": len(archive),
                        "sha256": hashlib.sha256(archive).hexdigest(),
                    }
                },
            }
        },
    }
    expected = json.dumps(document, indent=2, sort_keys=True) + "\n"
    assert path.read_text() == expected


# --- install edge cases -------------------------------------------------------------


def test_install_rejects_non_directory_cache_path(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    pin = entry.asset_for(triple)
    cache = tmp_path / "cache"
    final = cache / "rg" / pin.sha256

    final.parent.mkdir(parents=True)
    final.write_text("not a dir")
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "rg", cache, target=triple)
    assert str(raised.value) == f"rg: cache path {final} is not a directory"

    final.unlink()
    final.symlink_to(tmp_path / "elsewhere")
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "rg", cache, target=triple)
    assert str(raised.value) == f"rg: cache path {final} is not a directory"


def test_install_reports_non_directory_created_during_staging(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    final = cache / "rg" / entry.asset_for(triple).sha256
    fetch = locks.fetch_staged_input

    def appear(item: locks.Input, destination: tools.DirectoryPath) -> None:
        fetch(item, destination)
        final.write_text("occupied")

    monkeypatch.setattr(locks, "fetch_staged_input", appear)
    with pytest.raises(tools.ToolError) as raised:
        tools.install(path, "rg", cache, target=triple)
    assert str(raised.value) == f"rg: cache path {final} is not a directory"
    assert final.read_text() == "occupied"
    assert list(final.parent.iterdir()) == [final]


def test_install_repairs_partial_cache_without_program_directory(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = top_archive("cmake-4.4.5-x", triple, "cmake")
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    pin = entry.asset_for(triple)
    cache = tmp_path / "cache"
    stale = cache / "cmake" / pin.sha256
    stale.mkdir(parents=True)
    (stale / "junk").write_text("x")
    with pytest.raises(tools.ToolError, match=r"locked program directory .* is missing from"):
        tools.cached(tools.load_lock(path), "cmake", cache, target=triple)
    assert tools.install(path, "cmake", cache, target=triple) == stale / "bin"
    assert (stale / "bin" / "cmake").is_file()
    assert not (stale / "junk").exists()
    assert github.requests == [f"/{spec.repository}/releases/download/t1/{name}"]


@pytest.mark.parametrize("damage", ["missing", "non-executable", "escaping", "read-only directory"])
def test_install_repairs_invalid_warm_cache(github: FakeGitHub, tmp_path: Path, damage: str) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    program = root / "rg"
    if damage == "non-executable":
        program.write_text("program")
        program.chmod(0o644)
    elif damage == "escaping":
        outside = tmp_path / "outside"
        outside.write_text("program")
        outside.chmod(0o755)
        program.symlink_to(outside)
    elif damage == "read-only directory":
        lib = root / "lib"
        lib.mkdir()
        (lib / "data").write_text("invalid")
        lib.chmod(0o555)
    with pytest.raises(tools.ToolError) as lookup_error:
        tools.cached(lock, "rg", cache, target=triple)
    assert f"locked executable {program} is missing or not executable" in str(lookup_error.value)
    assert f"{root}; replace this entry with buildlib tools install rg" in str(lookup_error.value)
    assert github.requests == []
    assert tools.install(lock, "rg", cache, target=triple) == root
    inode = program.stat().st_ino
    assert not program.is_symlink()
    assert os.access(program, os.X_OK)
    assert tools.cached(lock, "rg", cache, target=triple) == root
    assert tools.install(lock, "rg", cache, target=triple) == root
    assert program.stat().st_ino == inode
    assert list(root.parent.iterdir()) == [root]
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]
    if damage == "escaping":
        assert outside.read_text() == "program"


@pytest.mark.parametrize("mode", [0o755, 0o111])
def test_install_reuses_absolute_program_link_inside_entry(tmp_path: Path, mode: int) -> None:
    triple = "aarch64-apple-darwin"
    entry = lock_for("rg", "t1", triple, flat_archive("rg", triple))
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    executable = root / "real-rg"
    executable.write_text("program")
    executable.chmod(mode)
    target = executable.resolve()
    program = root / "rg"
    program.symlink_to(target)
    inode = program.lstat().st_ino

    assert tools.cached(lock, "rg", cache, target=triple) == root
    assert tools.install(lock, "rg", cache, target=triple) == root
    assert program.readlink() == target
    assert program.lstat().st_ino == inode


def test_install_repairs_absolute_program_link_through_external_alias(
    github: FakeGitHub, tmp_path: Path,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    executable = root / "real-rg"
    executable.write_text("program")
    executable.chmod(0o755)
    named_alias = tmp_path / "alias"
    named_alias.symlink_to(cache, target_is_directory=True)
    program = root / "rg"
    program.symlink_to(named_alias / executable.relative_to(cache))

    assert tools.install(lock, "rg", cache, target=triple) == root
    assert not program.is_symlink()
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]


def test_install_publishes_execute_only_bare_archive(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    buffer = io.BytesIO()
    data = b"#!/bin/sh\necho hi\n"
    with tarfile.open(fileobj=buffer, mode="w:xz") as tar:
        info = tarfile.TarInfo(f"rg-{triple}")
        info.size = len(data)
        info.mode = 0o111
        tar.addfile(info, io.BytesIO(data))
    archive = buffer.getvalue()
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"

    program_dir = tools.install(lock, "rg", cache, target=triple)
    assert stat.S_IMODE((program_dir / "rg").stat().st_mode) == 0o755
    assert tools.cached(lock, "rg", cache, target=triple) == program_dir


@pytest.mark.parametrize("target", ["missing/../real", "real/"])
@pytest.mark.parametrize("absolute", [False, True])
def test_install_repairs_untraversable_cached_links(
    github: FakeGitHub, tmp_path: Path, target: str, absolute: bool,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    real = root / "real"
    real.write_text("program")
    real.chmod(0o755)
    program = root / "rg"
    program.symlink_to(f"{root}/{target}" if absolute else target)

    with pytest.raises(tools.ToolError, match="missing or not executable"):
        tools.cached(lock, "rg", cache, target=triple)
    assert tools.install(lock, "rg", cache, target=triple) == root
    assert not program.is_symlink()
    assert tools.cached(lock, "rg", cache, target=triple) == root
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]


def test_install_rechecks_cached_executable_identity(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    for name in ("first", "second"):
        candidate = root / name
        candidate.write_text("program")
        candidate.chmod(0o755)
    program = root / "rg"
    program.symlink_to("first")
    original = os.open
    switched = False

    def switch(file: Path | str, flags: int, mode: int = 0o777, *, dir_fd: int | None = None) -> int:
        nonlocal switched
        if file == Path("rg") and dir_fd is not None and not switched:
            assert os.path.samestat(os.fstat(dir_fd), root.stat())
            program.unlink()
            program.symlink_to("second")
            switched = True
        return original(file, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(os, "open", switch)
    assert tools.install(lock, "rg", cache, target=triple) == root
    assert switched
    assert program.readlink() == Path("second")
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]


def test_install_checks_execute_permission_on_the_opened_inode(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)
    inside = root / "real"
    outside = tmp_path / "outside"
    for executable in (inside, outside):
        executable.write_text("program")
        executable.chmod(0o755)
    program = root / "rg"
    program.symlink_to("real")
    original_fstat = os.fstat
    original_samestat = os.path.samestat
    identity = inside.stat()
    switched = False

    def revoke_execute(descriptor: int) -> os.stat_result:
        opened = original_fstat(descriptor)
        if original_samestat(identity, opened) and not switched:
            inside.chmod(0o644)
            return original_fstat(descriptor)
        return opened

    def switch_after_identity_check(expected: os.stat_result, opened: os.stat_result) -> bool:
        nonlocal switched
        matched = original_samestat(expected, opened)
        if matched and original_samestat(identity, opened) and not switched:
            program.unlink()
            program.symlink_to(outside)
            switched = True
        return matched

    monkeypatch.setattr(os, "fstat", revoke_execute)
    monkeypatch.setattr(os.path, "samestat", switch_after_identity_check)
    assert tools.install(lock, "rg", cache, target=triple) == root
    assert switched
    assert not program.is_symlink()
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]
    assert outside.read_text() == "program"


def test_failed_stage_cleanup_reports_path_and_preserves_warm_hit(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, lock_for("rg", "t1", triple, archive)))
    cache = tmp_path / "cache"
    selected = tools.install(lock, "rg", cache, target=triple)
    stranded = selected.parent / f".buildlib-stage-{tools._stage_hostname()}-2147483647-{'0' * 32}"
    stranded.mkdir(mode=0o700)
    github.requests.clear()

    def deny(parent: int, name: str) -> None:
        assert name == stranded.name
        raise PermissionError(13, "Permission denied", name)

    monkeypatch.setattr(tools, "_remove_stage_tree", deny)
    assert tools.install(lock, "rg", cache, target=triple) == selected
    assert capsys.readouterr().err == f"buildlib: could not clean cache staging at {stranded}: Permission denied\n"
    assert tools.cached(lock, "rg", cache, target=triple) == selected
    assert stranded.is_dir()
    assert github.requests == []


@pytest.mark.parametrize(("pid", "probed"), [(0, False), (1, True), (2**31 - 1, True), (2**31, False)])
def test_stage_owner_probe_only_checks_valid_pids(
    monkeypatch: pytest.MonkeyPatch, pid: int, probed: bool,
) -> None:
    calls = []

    def live(owner: int, signal: int) -> None:
        calls.append((owner, signal))

    monkeypatch.setattr(os, "kill", live)
    assert tools._stage_owner_gone(pid) is False
    assert calls == ([(pid, 0)] if probed else [])


def test_quarantine_cleanup_only_restores_readonly_subdirectory(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch,
) -> None:
    stage = tmp_path / "stage"
    readonly = stage / "readonly"
    writable = stage / "writable"
    readonly.mkdir(parents=True)
    writable.mkdir()
    for path in (readonly, writable):
        (path / "data").write_text("old")
    readonly.chmod(0o550)
    writable.chmod(0o755)
    stage.chmod(0o700)
    original = tools._restore_directory_permissions
    readonly_inode = readonly.stat().st_ino
    restored = []

    def restore(fd: int, mode: int) -> None:
        restored.append((os.fstat(fd).st_ino, mode))
        original(fd, mode)

    monkeypatch.setattr(tools, "_restore_directory_permissions", restore)
    fd = os.open(tmp_path, tools.DIRECTORY_FLAGS)
    try:
        tools._remove_stage_tree(fd, stage.name)
    finally:
        os.close(fd)
    assert restored == [(readonly_inode, 0o750)]
    assert not stage.exists()


@pytest.mark.parametrize(("dir_fd", "nofollow", "reject"), [
    (False, False, False), (True, False, False), (False, True, False),
    (True, True, False), (True, True, True),
])
def test_restore_directory_permissions_only_uses_supported_calls(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, dir_fd: bool, nofollow: bool, reject: bool,
) -> None:
    path = tmp_path / "quarantine"
    path.mkdir()
    path.chmod(0o555)
    descriptor = os.open(path, tools.DIRECTORY_FLAGS)
    original_fchmod = os.fchmod
    attempted = []
    fallback = []

    def chmod(name: str, mode: int, *, dir_fd: int, follow_symlinks: bool) -> None:
        assert (name, dir_fd, follow_symlinks) == (".", descriptor, False)
        attempted.append(mode)
        if reject:
            raise NotImplementedError
        original_fchmod(dir_fd, mode)

    def fchmod(fd: int, mode: int) -> None:
        fallback.append((fd, mode))
        original_fchmod(fd, mode)

    monkeypatch.setattr(os, "chmod", chmod)
    monkeypatch.setattr(os, "fchmod", fchmod)
    monkeypatch.setattr(os, "supports_dir_fd", {chmod} if dir_fd else set())
    monkeypatch.setattr(os, "supports_follow_symlinks", {chmod} if nofollow else set())
    try:
        tools._restore_directory_permissions(descriptor, 0o755)
    finally:
        os.close(descriptor)
    assert attempted == ([0o755] if dir_fd and nofollow else [])
    assert fallback == ([(descriptor, 0o755)] if reject or not (dir_fd and nofollow) else [])
    assert path.stat().st_mode & 0o777 == 0o755


def test_stage_hostname_replaces_non_utf8_bytes(monkeypatch: pytest.MonkeyPatch) -> None:
    host = os.uname()
    name = os.fsdecode(b"worker-\xff")
    monkeypatch.setattr(os, "uname", lambda: os.uname_result((host.sysname, name, host.release, host.version, host.machine)))
    assert tools._stage_hostname() == hashlib.sha256("worker-�".encode()).hexdigest()


def test_reap_stages_checks_owner_kind_mode_and_liveness(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    host = tools._stage_hostname()
    foreign = hashlib.sha256(b"another host").hexdigest()

    def stage(pid: int, suffix: str, hostname: str = host) -> Path:
        return tmp_path / f".buildlib-stage-{hostname}-{pid}-{suffix * 32}"

    gone = stage(123, "a")
    live = stage(321, "b")
    remote = stage(123, "c", foreign)
    public = stage(123, "d")
    linked = stage(123, "e")
    other_user = stage(123, "f")
    lost = stage(123, "1")
    inaccessible = stage(123, "2")
    unrelated = tmp_path / "preserve"
    file = stage(123, "3")
    for path in (gone, live, remote, public, other_user, lost, inaccessible, unrelated):
        path.mkdir(mode=0o700)
    public.chmod(0o755)
    linked.symlink_to(unrelated, target_is_directory=True)
    file.write_text("file")
    probes = []

    def kill(pid: int, sig: int) -> None:
        probes.append((pid, sig))
        if pid == 123:
            raise ProcessLookupError(3, "No such process")
        assert pid == 321

    original_stat = os.stat
    original_listdir = os.listdir

    def stat_owner(name: str | Path | int, *, dir_fd: int | None = None, follow_symlinks: bool = True) -> os.stat_result:
        if dir_fd == descriptor:
            if name == lost.name:
                lost.rmdir()
                raise FileNotFoundError(2, "No such file or directory")
            if name == inaccessible.name:
                raise PermissionError(13, "Permission denied")
        info = original_stat(name, dir_fd=dir_fd, follow_symlinks=follow_symlinks)
        if dir_fd == descriptor and name == other_user.name:
            return os.stat_result((*info[:4], info.st_uid + 1, *info[5:]))
        return info

    descriptor = os.open(tmp_path, tools.DIRECTORY_FLAGS)
    try:
        with monkeypatch.context() as patch:
            patch.setattr(os, "kill", kill)
            patch.setattr(os, "stat", stat_owner)
            entries = [unrelated, live, remote, lost, inaccessible, file, linked, public, other_user, gone]
            patch.setattr(os, "listdir", lambda fd: [path.name for path in entries] if fd == descriptor else original_listdir(fd))
            tools._reap_stages(tmp_path, descriptor)
        assert set(probes) == {(123, 0), (321, 0)}
    finally:
        os.close(descriptor)
    assert set(tmp_path.iterdir()) == {live, remote, public, linked, other_user, inaccessible, unrelated, file}
    assert capsys.readouterr().err == f"buildlib: could not clean cache staging at {inaccessible}: Permission denied\n"


def test_reap_reports_directory_listing_error(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    def deny(_fd: int) -> list[str]:
        raise OSError("directory listing failed")

    descriptor = os.open(tmp_path, tools.DIRECTORY_FLAGS)
    try:
        with monkeypatch.context() as patch:
            patch.setattr(os, "listdir", deny)
            tools._reap_stages(tmp_path, descriptor)
    finally:
        os.close(descriptor)
    assert capsys.readouterr().err == f"buildlib: could not clean cache staging at {tmp_path}: directory listing failed\n"


def test_stage_owner_probe_keeps_permission_denied_owner(monkeypatch: pytest.MonkeyPatch) -> None:
    def deny(pid: int, signal: int) -> None:
        assert (pid, signal) == (123, 0)
        raise PermissionError(1, "Operation not permitted")

    monkeypatch.setattr(tools.os, "kill", deny)
    assert not tools._stage_owner_gone(123)


def test_cached_recovery_command_repairs_a_foreign_target(github: FakeGitHub, tmp_path: Path) -> None:
    import shlex

    triple = foreign_triple()
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = tools.load_lock(write_lock(tmp_path, entry))
    cache = tmp_path / "cache dir"
    root = cache / "rg" / entry.asset_for(triple).sha256
    root.mkdir(parents=True)

    with pytest.raises(tools.ToolError) as refused:
        tools.cached(lock, "rg", cache, target=triple)
    command = shlex.split(str(refused.value).split("replace this entry with ", 1)[1])
    assert command[-2:] == ["--target", triple]
    assert cli.main(command[1:]) == 0
    assert tools.cached(lock, "rg", cache, target=triple) == root
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]


def test_install_staging_uses_cache_dir(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    parent = cache / "rg"
    fetch = locks.fetch_staged_input

    def observe(item: locks.Input, destination: tools.DirectoryPath) -> None:
        assert os.path.samestat(os.fstat(destination.fd), parent.stat())
        assert destination.parent.name.startswith(".buildlib-stage-")
        assert (parent / destination.parent.name).is_dir()
        fetch(item, destination)

    monkeypatch.setattr(locks, "fetch_staged_input", observe)
    assert tools.install(path, "rg", cache, target=triple).parent == parent


def test_install_reaps_its_private_stage_after_cleanup_failure(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str],
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    final = cache / "rg" / entry.asset_for(triple).sha256
    final.mkdir(parents=True)
    (final / "marker").write_text("old entry")

    def deny_cleanup(_parent: int, _name: str) -> None:
        raise PermissionError(13, "Permission denied")

    with monkeypatch.context() as patch:
        patch.setattr(tools, "_remove_stage_tree", deny_cleanup)
        mask = os.umask(0o022)
        try:
            assert tools.install(lock, "rg", cache, target=triple) == final
        finally:
            os.umask(mask)

    stage, = set(final.parent.iterdir()) - {final}
    assert stat.S_IMODE(stage.stat().st_mode) == 0o700
    assert "invalid" in {child.name for child in stage.iterdir()}
    assert (stage / "invalid" / "marker").read_text() == "old entry"
    assert capsys.readouterr().err == f"buildlib: could not clean cache staging at {stage}: Permission denied\n"

    def owner_gone(pid: int, signal: int) -> None:
        assert (pid, signal) == (os.getpid(), 0)
        raise ProcessLookupError(3, "No such process")

    github.requests.clear()
    with monkeypatch.context() as patch:
        patch.setattr(os, "kill", owner_gone)
        assert tools.install(lock, "rg", cache, target=triple) == final
    assert list(final.parent.iterdir()) == [final]
    assert github.requests == []


@pytest.mark.parametrize("replace_parent", [False, True])
def test_install_cleanup_does_not_follow_a_replaced_cache_parent(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch, replace_parent: bool,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    path = write_lock(tmp_path, lock_for("rg", "t1", triple, archive))
    cache = tmp_path / "cache"
    parent = cache / "rg"
    moved = cache / "moved"
    outside = tmp_path / "outside"
    outside.mkdir()
    created = []
    fetch = locks.fetch_staged_input

    def swap_parent(item: locks.Input, destination: tools.DirectoryPath) -> None:
        parent.rename(moved)
        unrelated = outside / destination.parent.name
        unrelated.mkdir()
        marker = unrelated / "sentinel"
        marker.write_text("outside")
        created.append(marker)
        if replace_parent:
            parent.symlink_to(outside, target_is_directory=True)
        fetch(item, destination)

    monkeypatch.setattr(locks, "fetch_staged_input", swap_parent)
    with pytest.raises(tools.ToolError, match="changed during install"):
        tools.install(path, "rg", cache, target=triple)
    assert created[0].read_text() == "outside"
    assert list(created[0].parent.iterdir()) == created
    assert list(moved.iterdir()) == []


def test_install_fetch_input_fields(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    pin = entry.asset_for(triple)
    seen: list[locks.Input] = []

    def fake_fetch(item: locks.Input, destination: tools.DirectoryPath) -> None:
        seen.append(item)
        with destination.open("wb") as handle:
            handle.write(archive)

    monkeypatch.setattr(locks, "fetch_staged_input", fake_fetch)
    tools.install(path, "rg", tmp_path / "cache", target=triple)
    spec = tools.spec_for("rg")
    assert len(seen) == 1
    item = seen[0]
    assert item.name == pin.name
    assert item.sha256 == pin.sha256
    assert item.size == pin.size
    assert item.version == entry.tag
    assert item.urls == (
        f"https://github.com/{spec.repository}/releases/download/t1/{pin.name}",
    )


def test_install_versioned_entry_uses_version(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = "aarch64-apple-darwin"
    archive = top_archive("cmake-4.4.5-x", triple, "cmake")
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    seen: list[locks.Input] = []

    def fake_fetch(item: locks.Input, destination: tools.DirectoryPath) -> None:
        seen.append(item)
        with destination.open("wb") as handle:
            handle.write(archive)

    monkeypatch.setattr(locks, "fetch_staged_input", fake_fetch)
    tools.install(path, "cmake", tmp_path / "cache", target=triple)
    assert seen[0].version == "4.4.5"


def test_install_cache_appears_during_install(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = "aarch64-apple-darwin"
    archive = top_archive("cmake-4.4.5-x", triple, "cmake")
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    pin = entry.asset_for(triple)
    cache = tmp_path / "cache"
    final = cache / "cmake" / pin.sha256

    def appear(binaries: tools.DirectoryPath, tool_spec: tools.ToolSpec, pin: tools.AssetPin) -> None:
        (final / "bin").mkdir(parents=True)
        (final / "bin" / "cmake").write_text("stale")
        (final / "bin" / "cmake").chmod(0o755)

    monkeypatch.setattr(tools, "_publish_binaries", appear)
    bindir = tools.install(path, "cmake", cache, target=triple)
    assert bindir == final / "bin"
    assert (bindir / "cmake").read_text() == "stale"


def test_install_cache_appears_invalid_during_install(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    triple = "aarch64-apple-darwin"
    archive = top_archive("cmake-4.4.5-x", triple, "cmake")
    spec = tools.spec_for("cmake")
    name = spec.asset_name("4.4.5", triple)
    github.add_release(spec.repository, "t1", "SHA256SUMS", {name: archive})
    entry = lock_for("cmake", "t1", triple, archive, version="4.4.5")
    path = write_lock(tmp_path, entry)
    pin = entry.asset_for(triple)
    cache = tmp_path / "cache"
    final = cache / "cmake" / pin.sha256

    def appear(binaries: tools.DirectoryPath, tool_spec: tools.ToolSpec, pin: tools.AssetPin) -> None:
        (final / "bin").mkdir(parents=True)

    monkeypatch.setattr(tools, "_publish_binaries", appear)
    assert tools.install(path, "cmake", cache, target=triple) == final / "bin"
    assert tools.cached(tools.load_lock(path), "cmake", cache, target=triple) == final / "bin"
    assert list(final.parent.iterdir()) == [final]
    assert github.requests == [f"/{spec.repository}/releases/download/t1/{name}"]


def test_install_rejects_verified_archive_without_declared_program(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("NOTICE", b"license notice")])
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    with pytest.raises(tools.ToolError, match="rg: verified archive lacks a usable declared executable"):
        tools.install(lock, "rg", cache, target=triple)
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]
    assert list((cache / "rg").iterdir()) == []


@pytest.mark.parametrize("target", ["missing/../real", "real/"])
def test_install_rejects_verified_archive_with_untraversable_program_link(
    github: FakeGitHub, tmp_path: Path, target: str,
) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("real", b"#!/bin/sh\nexit 0\n"), ("rg", f"link:{target}")])
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    lock = write_lock(tmp_path, entry)
    cache = tmp_path / "cache"
    with pytest.raises(tools.ToolError, match="rg: verified archive lacks a usable declared executable"):
        tools.install(lock, "rg", cache, target=triple)
    assert github.requests == [f"/{entry.repository}/releases/download/t1/{entry.asset_for(triple).name}"]
    assert list((cache / "rg").iterdir()) == []


def test_install_bare_symlink_payload_not_renamed(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([(f"rg-{triple}", "link:rg"), ("rg", b"#!/bin/sh\nexit 0\n")])
    serve(github, "rg", "t1", triple, archive)
    entry = lock_for("rg", "t1", triple, archive)
    path = write_lock(tmp_path, entry)
    bindir = tools.install(path, "rg", tmp_path / "cache", target=triple)
    assert (bindir / "rg").is_file()
    assert not (bindir / "rg").is_symlink()
    assert (bindir / f"rg-{triple}").is_symlink()


def test_install_git_relocatable_prefix_returns_its_bin(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes(
        [
            ("bin/git", b"#!/bin/sh\n"),
            ("libexec/git-core/git-sh-setup", b"#!/bin/sh\n"),
            ("share/git-core/templates/description", b"t\n"),
        ]
    )
    serve(github, "git", "t2", triple, archive)
    path = write_lock(tmp_path, lock_for("git", "t2", triple, archive))
    bindir = tools.install(path, "git", tmp_path / "cache", target=triple)
    assert bindir.name == "bin"
    assert (bindir / "git").is_file()
    assert (bindir.parent / "libexec/git-core/git-sh-setup").is_file()
    assert tools.install(path, "git", tmp_path / "cache", target=triple) == bindir


def test_install_git_flat_bundle_still_returns_its_root(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = tar_bytes([("git", b"#!/bin/sh\n"), ("git-sh-setup", b"#!/bin/sh\n")])
    serve(github, "git", "t1", triple, archive)
    path = write_lock(tmp_path, lock_for("git", "t1", triple, archive))
    bindir = tools.install(path, "git", tmp_path / "cache", target=triple)
    assert (bindir / "git").is_file()
    assert (bindir / "git-sh-setup").is_file()
    assert tools.install(path, "git", tmp_path / "cache", target=triple) == bindir


def test_flat_fallback_is_limited_to_git() -> None:
    assert [spec.tool for spec in tools.TOOLS.values() if spec.flat_fallback] == ["git"]


KILLED_INSTALL = """
import pathlib
import sys
import time

from buildlib import locks, tools

lock, cache, triple, marker, gate = sys.argv[1:]


def block(item, destination):
    pathlib.Path(marker).write_text(destination.parent.name)
    while not pathlib.Path(gate).exists():
        time.sleep(0.01)
    raise locks.FetchError("released")


locks.fetch_staged_input = block
tools.install(tools.load_lock(lock), "rg", cache, target=triple)
"""


def blocked_install(tmp_path: Path, lock: Path, cache: Path, triple: str) -> tuple[subprocess.Popen[bytes], Path, Path]:
    import time

    script = tmp_path / "blocked_install.py"
    script.write_text(KILLED_INSTALL)
    marker, gate = tmp_path / "marker", tmp_path / "gate"
    env = {**os.environ, "PYTHONPATH": str(Path(tools.__file__).parents[1])}
    child = subprocess.Popen([sys.executable, str(script), str(lock), str(cache), triple, str(marker), str(gate)], env=env)
    deadline = time.monotonic() + 30
    while not marker.exists() or not marker.read_text():
        assert child.poll() is None, "the install exited before its download"
        assert time.monotonic() < deadline, "the install did not reach its download"
        time.sleep(0.01)
    return child, cache / "rg" / marker.read_text(), gate


def test_install_reclaims_staging_left_by_a_killed_install(github: FakeGitHub, tmp_path: Path) -> None:
    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    lock = write_lock(tmp_path, lock_for("rg", "t1", triple, archive))
    cache = tmp_path / "cache"
    child, stranded, _ = blocked_install(tmp_path, lock, cache, triple)
    child.kill()
    child.wait()
    assert stranded.is_dir()
    assert tools._STAGING_NAME.fullmatch(stranded.name)

    selected = tools.install(lock, "rg", cache, target=triple)

    assert not stranded.exists()
    assert sorted(path.name for path in selected.parent.iterdir()) == [selected.name]


def test_install_never_reclaims_the_staging_of_a_live_install(github: FakeGitHub, tmp_path: Path) -> None:
    import threading
    import time

    triple = "aarch64-apple-darwin"
    archive = flat_archive("rg", triple)
    serve(github, "rg", "t1", triple, archive)
    lock = write_lock(tmp_path, lock_for("rg", "t1", triple, archive))
    cache = tmp_path / "cache"
    child, live, gate = blocked_install(tmp_path, lock, cache, triple)
    (live / "partial").write_text("download in progress")
    outcome: list[Path | BaseException] = []

    def concurrent() -> None:
        try:
            outcome.append(tools.install(lock, "rg", cache, target=triple))
        except BaseException as error:
            outcome.append(error)

    waiter = threading.Thread(target=concurrent)
    try:
        waiter.start()
        time.sleep(0.5)
        assert waiter.is_alive()
        assert (live / "partial").read_text() == "download in progress"
        assert not outcome
    finally:
        gate.write_text("")
        child.wait(timeout=30)
        waiter.join(timeout=30)

    assert child.returncode != 0
    resolved = tools.load_lock(lock)
    assert outcome == [tools.cached(resolved, "rg", cache, target=triple)]
    assert not live.exists()
    assert sorted(path.name for path in (cache / "rg").iterdir()) == [resolved.entry("rg").asset_for(triple).sha256]


# --- manifests, verification and repair ------------------------------------------


MANIFEST_TRIPLE = "aarch64-apple-darwin"


def installed_rg(github: FakeGitHub, tmp_path: Path) -> tuple[tools.ToolsLock, Path, Path]:
    archive = flat_archive("rg", MANIFEST_TRIPLE)
    serve(github, "rg", "t1", MANIFEST_TRIPLE, archive)
    lock = tools.load_lock(write_lock(tmp_path, lock_for("rg", "t1", MANIFEST_TRIPLE, archive)))
    cache = tmp_path / "cache"
    return lock, cache, tools.install(lock, "rg", cache, target=MANIFEST_TRIPLE)


def test_install_publishes_a_manifest_of_every_file_and_link(github: FakeGitHub, tmp_path: Path) -> None:
    archive = tar_bytes(
        [
            ("cmake/", None),
            ("cmake/bin/", None),
            ("cmake/bin/cmake", b"#!/bin/sh\n"),
            ("cmake/share/", None),
            ("cmake/share/a b%.txt", b"spaced"),
            ("cmake/share/é", b""),
            ("cmake/share/link", "link:a b%.txt"),
            ("cmake/lib/", None),
            ("cmake/lib/__pycache__/", None),
            ("cmake/lib/__pycache__/x.pyc", b"regenerated"),
            ("cmake/lib/a.b", b"a"),
            ("cmake/lib/a/", None),
            ("cmake/lib/a/z", b"z"),
        ]
    )
    serve(github, "cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0")
    lock = write_lock(tmp_path, lock_for("cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0"))
    bindir = tools.install(lock, "cmake", tmp_path / "cache", target=MANIFEST_TRIPLE)

    def row(path: str, content: bytes) -> str:
        return f"f 0755 {len(content)} {hashlib.sha256(content).hexdigest()} {path}"

    assert (bindir.parent / tools.MANIFEST_NAME).read_text() == "\n".join(
        [
            "buildlib-manifest 1",
            row("bin/cmake", b"#!/bin/sh\n"),
            row("lib/__pycache__/x.pyc", b"regenerated"),
            row("lib/a/z", b"z"),
            row("lib/a.b", b"a"),
            row("share/a%20b%25.txt", b"spaced"),
            "l - - a%20b%25.txt share/link",
            row("share/é", b""),
            "end 7",
            "",
        ]
    )
    assert stat.S_IMODE((bindir.parent / tools.MANIFEST_NAME).stat().st_mode) == 0o644
    assert tools.verify(lock, "cmake", tmp_path / "cache", target=MANIFEST_TRIPLE).status == "verified"


def test_verify_fails_a_corrupted_program_and_repair_restores_it(github: FakeGitHub, tmp_path: Path) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    program = bindir / "rg"
    original = program.read_bytes()
    entry = cache / "rg" / lock.entry("rg").asset_for(MANIFEST_TRIPLE).sha256
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification("rg", "verified", entry)

    flipped = bytes([original[0] ^ 1]) + original[1:]
    program.write_bytes(flipped)
    assert tools.cached(lock, "rg", cache, target=MANIFEST_TRIPLE) == bindir
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification(
        "rg", "failed", entry, "rg: sha256 mismatch"
    )
    assert tools.install(lock, "rg", cache, target=MANIFEST_TRIPLE) == bindir
    assert program.read_bytes() == flipped

    github.requests.clear()
    assert tools.repair(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification("rg", "repaired", entry)
    assert len(github.requests) == 1
    assert program.read_bytes() == original
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "verified"
    assert sorted(path.name for path in entry.parent.iterdir()) == [entry.name]

    github.requests.clear()
    assert tools.repair(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification("rg", "verified", entry)
    assert github.requests == []


@pytest.mark.parametrize(
    ("damage", "problem"),
    [
        ("truncate", "rg: size 0, expected 18"),
        ("chmod", "rg: mode 0700, expected 0755"),
        ("same-size", "rg: sha256 mismatch"),
        ("delete", "rg: locked executable"),
        ("symlink", "rg: locked executable"),
        ("directory", "rg: locked executable"),
    ],
)
def test_verify_reports_each_kind_of_damage_and_repair_fixes_it(
    github: FakeGitHub, tmp_path: Path, damage: str, problem: str
) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    program = bindir / "rg"
    original = program.read_bytes()
    if damage == "truncate":
        program.write_bytes(b"")
    elif damage == "chmod":
        program.chmod(0o700)
    elif damage == "same-size":
        program.write_bytes(original[::-1])
    elif damage == "symlink":
        program.unlink()
        program.symlink_to("elsewhere")
    elif damage == "directory":
        program.unlink()
        program.mkdir()
    else:
        program.unlink()
    result = tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE)
    assert result.status == "failed"
    assert result.detail.startswith(problem)
    assert tools.repair(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "repaired"
    assert program.read_bytes() == original
    assert stat.S_IMODE(program.stat().st_mode) == 0o755
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "verified"


def test_verify_checks_files_the_manifest_records_beyond_the_programs(github: FakeGitHub, tmp_path: Path) -> None:
    archive = tar_bytes(
        [
            ("cmake/", None),
            ("cmake/bin/", None),
            ("cmake/bin/cmake", b"#!/bin/sh\n"),
            ("cmake/share/", None),
            ("cmake/share/data", b"data"),
            ("cmake/share/inner/", None),
            ("cmake/share/inner/leaf", b"leaf"),
            ("cmake/share/link", "link:data"),
        ]
    )
    serve(github, "cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0")
    lock = tools.load_lock(write_lock(tmp_path, lock_for("cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0")))
    cache = tmp_path / "cache"
    root = tools.install(lock, "cmake", cache, target=MANIFEST_TRIPLE).parent

    def status() -> tools.Verification:
        return tools.verify(lock, "cmake", cache, target=MANIFEST_TRIPLE)

    (root / "share/extra").write_text("not recorded")
    (root / "share/__pycache__").mkdir()
    assert status().status == "verified"

    (root / "share/link").unlink()
    (root / "share/link").symlink_to("other")
    assert status().detail == "share/link: link target changed"
    (root / "share/link").unlink()
    (root / "share/link").write_text("data")
    assert status().detail == "share/link: not a symlink"
    (root / "share/link").unlink()
    assert status().detail == "share/link: missing"
    (root / "share/link").symlink_to("data")
    assert status().status == "verified"

    (root / "share/data").write_bytes(b"DATA")
    (root / "share/inner/leaf").unlink()
    assert status().detail == "share/data: sha256 mismatch (and 1 more)"
    (root / "share/data").write_bytes(b"data")
    (root / "share/inner/leaf").write_bytes(b"leaf")

    moved = root / "share/moved"
    (root / "share/inner").rename(moved)
    (root / "share/inner").symlink_to(moved)
    assert status().detail == "share/inner/leaf: missing"


def test_entry_without_a_manifest_is_unverifiable_until_repaired(github: FakeGitHub, tmp_path: Path) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    entry = cache / "rg" / lock.entry("rg").asset_for(MANIFEST_TRIPLE).sha256
    (bindir / tools.MANIFEST_NAME).unlink()
    github.requests.clear()

    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification(
        "rg", "unverifiable", entry, f"no {tools.MANIFEST_NAME}"
    )
    assert tools.cached(lock, "rg", cache, target=MANIFEST_TRIPLE) == bindir
    assert tools.install(lock, "rg", cache, target=MANIFEST_TRIPLE) == bindir
    assert not (bindir / tools.MANIFEST_NAME).exists()
    assert github.requests == []

    assert tools.repair(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "repaired"
    assert len(github.requests) == 1
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "verified"


def test_verify_fails_an_unusable_or_missing_entry_and_a_malformed_manifest(github: FakeGitHub, tmp_path: Path) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    manifest = bindir / tools.MANIFEST_NAME
    good = manifest.read_text()
    row = f"f 0755 1 {'0' * 64}"
    for text in ("", "buildlib-manifest 2\n", good.rstrip("\n"), good + "\n", "buildlib-manifest 1\nend 0\n",
                 f"buildlib-manifest 2\n{row} rg\nend 1\n", f"buildlib-manifest 1\n{row} rg\nend 2\n",
                 f"buildlib-manifest 1\n{row} rg\n{row} rg\nend 2\n",
                 *(f"buildlib-manifest 1\n{item}\nend 1\n" for item in (
                     "f 0755 1 x rg", *(f"{row} {name}" for name in (
                         "../x", "a//b", "a%2Fb", "a\tb", "a%00b", "./rg", "a/./b", tools.MANIFEST_NAME)),
                 ))):
        manifest.write_text(text)
        result = tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE)
        assert (result.status, result.detail) == ("failed", f"{tools.MANIFEST_NAME}: not a buildlib manifest"), text
    manifest.write_bytes(b"\xff")
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "failed"
    manifest.unlink()
    manifest.symlink_to("rg")
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "failed"
    manifest.unlink()
    manifest.symlink_to("nowhere")
    result = tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE)
    assert (result.status, result.detail) == ("failed", f"{tools.MANIFEST_NAME}: not a buildlib manifest")
    manifest.unlink()
    os.mkfifo(manifest)
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "failed"

    missing = tools.verify(lock, "rg", tmp_path / "empty", target=MANIFEST_TRIPLE)
    assert missing == tools.Verification(
        "rg", "failed", missing.entry, f"rg: locked tool is not installed at {missing.entry}"
    )
    assert not (tmp_path / "empty").exists()
    with pytest.raises(tools.ToolError, match="no entry for tool 'gluon'"):
        tools.verify(lock, "gluon", cache, target=MANIFEST_TRIPLE)


def test_install_refuses_an_archive_that_ships_the_manifest_name(github: FakeGitHub, tmp_path: Path) -> None:
    archive = tar_bytes([(f"rg-{MANIFEST_TRIPLE}", b"#!/bin/sh\n"), (tools.MANIFEST_NAME, b"{}")])
    serve(github, "rg", "t1", MANIFEST_TRIPLE, archive)
    lock = write_lock(tmp_path, lock_for("rg", "t1", MANIFEST_TRIPLE, archive))
    with pytest.raises(tools.ToolError, match=f"archive already has {tools.MANIFEST_NAME}"):
        tools.install(lock, "rg", tmp_path / "cache", target=MANIFEST_TRIPLE)
    assert [path.name for path in (tmp_path / "cache" / "rg").iterdir()] == []


def test_repair_refuses_to_replace_a_symlink_at_the_entry(github: FakeGitHub, tmp_path: Path) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    renamed = bindir.with_name("kept")
    bindir.rename(renamed)
    bindir.symlink_to(renamed)
    with pytest.raises(tools.ToolError, match="is not a directory"):
        tools.repair(lock, "rg", cache, target=MANIFEST_TRIPLE)
    assert bindir.is_symlink()
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE).status == "failed"


def test_repair_covers_the_kache_pair(github: FakeGitHub, tmp_path: Path) -> None:
    entries = []
    for name in ("kache", "kache-engine"):
        archive = tar_bytes([(f"{name}-{MANIFEST_TRIPLE}", f"#!/bin/sh\necho {name}\n")])
        serve(github, name, "t1", MANIFEST_TRIPLE, archive)
        entries.append(lock_for(name, "t1", MANIFEST_TRIPLE, archive))
    lock = tools.load_lock(write_lock(tmp_path, *entries))
    cache = tmp_path / "cache"
    bindir = tools.install(lock, "kache", cache, target=MANIFEST_TRIPLE)
    assert tools.verify(lock, "kache", cache, target=MANIFEST_TRIPLE).status == "verified"
    (bindir / "kache-engine").write_text("#!/bin/sh\necho kache-enginX\n")
    assert tools.verify(lock, "kache", cache, target=MANIFEST_TRIPLE).detail == "kache-engine: sha256 mismatch"
    assert tools.repair(lock, "kache", cache, target=MANIFEST_TRIPLE).status == "repaired"
    assert (bindir / "kache-engine").read_text() == "#!/bin/sh\necho kache-engine\n"


def test_cli_verify_and_repair_report_each_tool_and_exit_by_the_worst(
    github: FakeGitHub, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    lock, cache, bindir = installed_rg(github, tmp_path)
    options = ["--lock", str(lock.path), "--cache", str(cache), "--target", MANIFEST_TRIPLE]
    entry = bindir

    assert cli.main(["tools", "verify", "rg", *options]) == 0
    assert capsys.readouterr().out == f"rg verified {entry}\n"

    (bindir / "rg").write_bytes(b"#!/bin/sh\necho ho\n")
    assert cli.main(["tools", "verify", "rg", *options]) == 1
    captured = capsys.readouterr()
    assert captured.out == f"rg failed {entry}: rg: sha256 mismatch\n"
    assert captured.err == ""

    assert cli.main(["tools", "repair", "rg", *options]) == 0
    assert capsys.readouterr().out == f"rg repaired {entry}\n"
    assert cli.main(["tools", "repair", "rg", *options]) == 0
    assert capsys.readouterr().out == f"rg verified {entry}\n"

    (bindir / tools.MANIFEST_NAME).unlink()
    assert cli.main(["tools", "verify", "rg", *options]) == 1
    assert capsys.readouterr().out == f"rg unverifiable {entry}: no {tools.MANIFEST_NAME}\n"

    assert cli.main(["tools", "verify", "gluon", *options]) == 1
    captured = capsys.readouterr()
    assert captured.out == ""
    assert captured.err == f"buildlib: {lock.path}: no entry for tool 'gluon'\n"


def test_cli_verify_and_repair_check_every_tool_for_the_requested_target_and_cache(
    github: FakeGitHub, tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    triple = foreign_triple()
    rg_archive = flat_archive("rg", triple)
    cmake_archive = tar_bytes(
        [("cmake/", None), ("cmake/bin/", None), ("cmake/bin/cmake", b"#!/bin/sh\necho cmake\n")]
    )
    serve(github, "rg", "t1", triple, rg_archive)
    serve(github, "cmake", "t1", triple, cmake_archive, version="3.0")
    lock = tools.load_lock(
        write_lock(
            tmp_path,
            lock_for("rg", "t1", triple, rg_archive),
            lock_for("cmake", "t1", triple, cmake_archive, version="3.0"),
        )
    )
    cache = tmp_path / "cache"
    rg, cmake = (tools.install(lock, tool, cache, target=triple) for tool in ("rg", "cmake"))
    rg_entry, cmake_entry = (cache / tool / lock.entry(tool).asset_for(triple).sha256 for tool in ("rg", "cmake"))
    options = ["--lock", str(lock.path), "--cache", str(cache), "--target", triple]

    assert cli.main(["tools", "verify", "rg", "cmake", *options]) == 0
    assert capsys.readouterr().out == f"rg verified {rg_entry}\ncmake verified {cmake_entry}\n"

    (rg / "rg").write_bytes(b"#!/bin/sh\necho ho\n")
    for order in (["rg", "cmake"], ["cmake", "rg"]):
        assert cli.main(["tools", "verify", *order, *options]) == 1
        lines = {"rg": f"rg failed {rg_entry}: rg: sha256 mismatch\n", "cmake": f"cmake verified {cmake_entry}\n"}
        captured = capsys.readouterr()
        assert captured.out == "".join(lines[tool] for tool in order)
        assert captured.err == ""

    (cmake / "cmake").write_bytes(b"#!/bin/sh\necho ho\n")
    assert cli.main(["tools", "repair", "rg", "cmake", *options]) == 0
    captured = capsys.readouterr()
    assert captured.out == f"rg repaired {rg_entry}\ncmake repaired {cmake_entry}\n"
    assert captured.err == ""
    assert (rg / "rg").read_bytes() == b"#!/bin/sh\necho hi\n"
    assert (cmake / "cmake").read_bytes() == b"#!/bin/sh\necho cmake\n"

    assert cli.main(["tools", "repair", "rg", "cmake", *options]) == 0
    assert capsys.readouterr().out == f"rg verified {rg_entry}\ncmake verified {cmake_entry}\n"


@contextlib.contextmanager
def payload_of(directory: Path) -> Generator[tools.DirectoryPath]:
    parent = os.open(directory.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        yield tools.DirectoryPath(parent, Path(directory.name))
    finally:
        os.close(parent)


def recorded(directory: Path) -> list[tools._Recorded]:
    descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        records = tools._read_manifest(descriptor)
    finally:
        os.close(descriptor)
    assert records is not None
    return records


def test_manifest_escapes_special_names_and_reads_them_back(github: FakeGitHub, tmp_path: Path) -> None:
    names = {"X!": b"1", "a\x7fb": b"22", "c\nd": b"333", "e%f": b"4444", "g h": b"55555"}
    archive = tar_bytes(
        [
            ("cmake/", None),
            ("cmake/bin/", None),
            ("cmake/bin/cmake", b"#!/bin/sh\n"),
            ("cmake/share/", None),
            *((f"cmake/share/{name}", content) for name, content in names.items()),
            ("cmake/share/link", "link:c\nd"),
        ]
    )
    serve(github, "cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0")
    lock = tools.load_lock(write_lock(tmp_path, lock_for("cmake", "t1", MANIFEST_TRIPLE, archive, version="3.0")))
    cache = tmp_path / "cache"
    bindir = tools.install(lock, "cmake", cache, target=MANIFEST_TRIPLE)
    root = bindir.parent

    def row(escaped: str, content: bytes) -> str:
        return f"f 0755 {len(content)} {hashlib.sha256(content).hexdigest()} {escaped}"

    assert (root / tools.MANIFEST_NAME).read_text().splitlines()[1:-1] == [
        row("bin/cmake", b"#!/bin/sh\n"),
        row("share/X!", b"1"),
        row("share/a%7Fb", b"22"),
        row("share/c%0Ad", b"333"),
        row("share/e%25f", b"4444"),
        row("share/g%20h", b"55555"),
        "l - - c%0Ad share/link",
    ]
    expected = [
        tools._Recorded("f", "bin/cmake", "0755", "10", hashlib.sha256(b"#!/bin/sh\n").hexdigest(), ""),
        *(
            tools._Recorded("f", f"share/{name}", "0755", str(len(content)), hashlib.sha256(content).hexdigest(), "")
            for name, content in names.items()
        ),
        tools._Recorded("l", "share/link", "", "", "", "c\nd"),
    ]
    assert recorded(root) == expected
    assert tools.verify(lock, "cmake", cache, target=MANIFEST_TRIPLE).status == "verified"

    (root / "share" / "c\nd").write_bytes(b"334")
    assert tools.verify(lock, "cmake", cache, target=MANIFEST_TRIPLE).detail == "share/c\nd: sha256 mismatch"


def test_manifest_size_limit_is_inclusive(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    payload = tmp_path / "payload"
    payload.mkdir()
    (payload / "f").write_bytes(b"x")
    manifest = payload / tools.MANIFEST_NAME
    with payload_of(payload) as root:
        tools._write_manifest(root)
        size = manifest.stat().st_size
        manifest.unlink()
        monkeypatch.setattr(tools, "_MANIFEST_LIMIT", size - 1)
        with pytest.raises(tools.ToolError) as error:
            tools._write_manifest(root)
        assert str(error.value) == f"{tools.MANIFEST_NAME}: manifest too large"
        assert not manifest.exists()
        monkeypatch.setattr(tools, "_MANIFEST_LIMIT", size)
        tools._write_manifest(root)

    assert stat.S_IMODE(manifest.stat().st_mode) == 0o644
    assert [record.path for record in recorded(payload)] == ["f"]
    monkeypatch.setattr(tools, "_MANIFEST_LIMIT", size - 1)
    with pytest.raises(tools._ManifestError):
        recorded(payload)


def test_digest_descriptor_sums_every_chunk(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setattr(tools, "_READ_CHUNK", 4)
    path = tmp_path / "data"
    path.write_bytes(b"0123456789")
    descriptor = os.open(path, os.O_RDONLY)
    try:
        assert tools._digest_descriptor(descriptor) == (hashlib.sha256(b"0123456789").hexdigest(), 10)
    finally:
        os.close(descriptor)


def test_manifest_refuses_names_it_cannot_encode_and_special_files(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    payload = tmp_path / "payload"
    payload.mkdir()
    descriptor = os.open(payload, os.O_RDONLY | os.O_DIRECTORY)
    try:
        with monkeypatch.context() as patch:
            patch.setattr(os, "listdir", lambda _: ["ok", "\udcff"])
            with pytest.raises(tools.ToolError) as error:
                tools._manifest_lines(descriptor, "", [])
        assert str(error.value) == "cannot record the non-UTF-8 name '\\udcff' in the manifest"
    finally:
        os.close(descriptor)

    os.mkfifo(payload / "pipe")
    with payload_of(payload) as root, pytest.raises(tools.ToolError) as error:
        tools._write_manifest(root)
    assert str(error.value) == "pipe: not a regular file, directory or link"
    assert not (payload / tools.MANIFEST_NAME).exists()


def test_manifest_is_written_into_a_read_only_entry_and_the_mode_restored(tmp_path: Path) -> None:
    payload = tmp_path / "payload"
    payload.mkdir()
    (payload / "f").write_bytes(b"x")
    payload.chmod(0o500)
    try:
        with payload_of(payload) as root:
            tools._write_manifest(root)
        assert stat.S_IMODE(payload.stat().st_mode) == 0o500
        assert stat.S_IMODE((payload / tools.MANIFEST_NAME).stat().st_mode) == 0o644
        assert [record.path for record in recorded(payload)] == ["f"]
    finally:
        payload.chmod(0o700)


def test_manifest_write_never_replaces_a_manifest_that_appears_meanwhile(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    payload = tmp_path / "payload"
    payload.mkdir()

    def appear(directory: int, prefix: str, lines: list[str]) -> None:
        (payload / tools.MANIFEST_NAME).write_text("earlier")
        lines.append("l - - x y")

    monkeypatch.setattr(tools, "_manifest_lines", appear)
    with payload_of(payload) as root, pytest.raises(FileExistsError):
        tools._write_manifest(root)
    assert (payload / tools.MANIFEST_NAME).read_text() == "earlier"


def test_verify_reports_a_manifest_check_that_cannot_open_the_entry(
    github: FakeGitHub, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    lock, cache, _ = installed_rg(github, tmp_path)
    entry = cache / "rg" / lock.entry("rg").asset_for(MANIFEST_TRIPLE).sha256

    def unreadable(root: object) -> list[str]:
        raise OSError("boom")

    monkeypatch.setattr(tools, "_manifest_problems", unreadable)
    assert tools.verify(lock, "rg", cache, target=MANIFEST_TRIPLE) == tools.Verification("rg", "failed", entry, "boom")

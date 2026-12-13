from __future__ import annotations

import hashlib
import json
import os
import subprocess
import sys
import threading
import urllib.request
from collections.abc import Iterator
from dataclasses import FrozenInstanceError
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import pytest

from buildlib import locks

PAYLOAD = b"upstream tarball bytes\n" * 100
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()


def entry(**changes: Any) -> dict[str, Any]:
    base: dict[str, Any] = {
        "name": "cpython",
        "version": "3.15.1",
        "url": "https://example.test/Python-3.15.1.tar.xz",
        "sha256": DIGEST,
    }
    base.update(changes)
    return {key: value for key, value in base.items() if value is not None}


def write(tmp_path: Path, document: Any, name: str = "sources.lock.json") -> Path:
    path = tmp_path / name
    path.write_text(json.dumps(document) if not isinstance(document, str) else document)
    return path


def sources(*entries: Any) -> dict[str, Any]:
    return {"schema_version": 1, "inputs": list(entries)}


def test_load_sources_reads_the_contract_example(tmp_path: Path) -> None:
    path = write(
        tmp_path,
        {
            "schema_version": 1,
            "comment": "kept by the repository",
            "inputs": [
                entry(size=len(PAYLOAD), role="source", license="Python-2.0", purpose="The distributed interpreter"),
                entry(name="mirrored", urls=["https://a.test/x", "https://b.test/x"], url=None, target="all", extra_field=[1]),
            ],
        },
    )
    lock = locks.load_sources(path)
    first, second = lock.inputs
    assert (first.name, first.version, first.sha256, first.size) == ("cpython", "3.15.1", DIGEST, len(PAYLOAD))
    assert first.urls == ("https://example.test/Python-3.15.1.tar.xz",)
    assert first.url == first.urls[0]
    assert (first.role, first.license, first.purpose, first.target) == ("source", "Python-2.0", "The distributed interpreter", None)
    assert second.urls == ("https://a.test/x", "https://b.test/x")
    assert (second.size, second.role, second.target) == (None, None, "all")
    assert dict(second.extra) == {"extra_field": [1]}
    assert lock.get("mirrored") is second
    assert lock.path == path
    field_name = "name"
    with pytest.raises(FrozenInstanceError):
        setattr(first, field_name, "other")
    assert hash(first) == hash(first)


def test_load_sources_reads_utf8_independent_of_locale(tmp_path: Path) -> None:
    path = tmp_path / "sources.lock.json"
    path.write_bytes(json.dumps(sources(entry(name="café")), ensure_ascii=False).encode("utf-8"))
    assert locks.load_sources(path).get("café").name == "café"
    code = """
import locale
import sys
from pathlib import Path
from buildlib import locks
assert Path(locks.__file__).resolve() == Path(sys.argv[2]).resolve()
assert sys.flags.utf8_mode == 0
locale.setlocale(locale.LC_CTYPE, "C")
assert "utf" not in locale.getpreferredencoding(False).lower()
assert locks.load_sources(Path(sys.argv[1])).get("café").name == "café"
print("loaded")
"""
    environment = dict(os.environ, PYTHONPATH=str(Path(locks.__file__).resolve().parents[1]))
    result = subprocess.run(
        [sys.executable, "-X", "utf8=0", "-c", code, str(path), locks.__file__],
        env=environment, capture_output=True, text=True, timeout=10, check=False,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout == "loaded\n"


def test_an_empty_input_is_a_valid_pin(tmp_path: Path) -> None:
    lock = locks.load_sources(write(tmp_path, sources(entry(size=0))))
    assert lock.get("cpython").size == 0


def test_get_reports_unknown_names(tmp_path: Path) -> None:
    lock = locks.load_sources(write(tmp_path, sources(entry())))
    with pytest.raises(locks.LockError, match="no input named 'nope'"):
        lock.get("nope")


@pytest.mark.parametrize(
    ("document", "reason"),
    [
        ("{not json", "invalid JSON"),
        ([], "expected a JSON object"),
        ({"inputs": []}, "schema_version must be 1, found None"),
        ({"schema_version": 2, "inputs": []}, "schema_version must be 1, found 2"),
        ({"schema_version": True, "inputs": []}, "schema_version must be 1, found True"),
        ({"schema_version": "1", "inputs": []}, "schema_version must be 1"),
        ({"schema_version": 1}, "inputs must be a list"),
        ({"schema_version": 1, "inputs": {}}, "inputs must be a list"),
        (sources("cpython"), "inputs[0]: expected an object"),
        (sources(entry(name="")), "inputs[0]: name must be a nonempty string"),
        (sources(entry(version=None)), "input 'cpython': version must be a nonempty string"),
        (sources(entry(sha256="ABC")), "sha256 must be 64 lowercase hex digits"),
        (sources(entry(sha256=DIGEST.upper())), "sha256 must be 64 lowercase hex digits"),
        (sources(entry(url=None)), "exactly one of url and urls is required"),
        (sources(entry(urls=["https://a.test/x"])), "exactly one of url and urls is required"),
        (sources(entry(url=None, urls=[])), "urls must be a nonempty list"),
        (sources(entry(url=None, urls="https://a.test/x")), "urls must be a nonempty list"),
        (sources(entry(url=None, urls=["https://a.test/x", "https://a.test/x"])), "repeat a mirror"),
        (sources(entry(url="http://example.test/x")), "https:// string"),
        (sources(entry(url=7)), "https:// string"),
        (sources(entry(size=-1)), "size must be a nonnegative integer"),
        (sources(entry(size=True)), "size must be a nonnegative integer"),
        (sources(entry(size="12")), "size must be a nonnegative integer"),
        (sources(entry(role="")), "input 'cpython': role must be a nonempty string"),
        (sources(entry(license=3)), "input 'cpython': license must be a nonempty string"),
        (sources(entry(target=5)), "input 'cpython': target must be a nonempty string"),
        (sources(entry(purpose="")), "input 'cpython': purpose must be a nonempty string"),
        (sources(entry(url="https://")), "input 'cpython': invalid URL"),
        (sources(entry(), entry()), "duplicate input 'cpython'"),
    ],
)
def test_load_sources_rejects_invalid_documents(tmp_path: Path, document: Any, reason: str) -> None:
    path = write(tmp_path, document)
    with pytest.raises(locks.LockError, match=r"sources\.lock\.json") as raised:
        locks.load_sources(path)
    assert raised.value.path == path
    assert reason in raised.value.reason
    assert str(raised.value) == f"{path}: {raised.value.reason}"
    if reason in {"expected a JSON object", "inputs must be a list"}:
        assert raised.value.reason == reason


def test_unreadable_file_names_the_path(tmp_path: Path) -> None:
    missing = tmp_path / "missing.json"
    with pytest.raises(locks.LockError, match="cannot read") as raised:
        locks.load_sources(missing)
    assert raised.value.path == missing


def test_load_budgets_keeps_per_target_limits(tmp_path: Path) -> None:
    path = write(
        tmp_path,
        {
            "schema_version": 1,
            "targets": {
                "aarch64-apple-darwin": {"archive_bytes": 100, "nested": {"a": 1}},
                "x86_64-unknown-linux-musl": {},
            },
        },
        "release-budgets.json",
    )
    budgets = locks.load_budgets(path)
    assert budgets.for_target("aarch64-apple-darwin")["archive_bytes"] == 100
    assert dict(budgets.for_target("x86_64-unknown-linux-musl")) == {}
    with pytest.raises(locks.LockError, match="no budget recorded for target 'aarch64-unknown-linux-musl'"):
        budgets.for_target("aarch64-unknown-linux-musl")


@pytest.mark.parametrize(
    ("document", "reason"),
    [
        ({"schema_version": 1}, "targets must be an object"),
        ({"schema_version": 1, "targets": []}, "targets must be an object"),
        ({"schema_version": 1, "targets": {"x86_64-linux-musl": {}}}, "unsupported target"),
        ({"schema_version": 1, "targets": {"aarch64-apple-darwin": 5}}, "targets.aarch64-apple-darwin: expected an object"),
        ({"schema_version": 2, "targets": {}}, "schema_version must be 1"),
    ],
)
def test_load_budgets_rejects_invalid_documents(tmp_path: Path, document: Any, reason: str) -> None:
    path = write(tmp_path, document, "release-budgets.json")
    with pytest.raises(locks.LockError, match=reason) as raised:
        locks.load_budgets(path)
    assert raised.value.path == path
    if reason == "targets must be an object":
        assert raised.value.reason == reason


def test_load_budgets_reports_first_invalid_target_by_name(tmp_path: Path) -> None:
    path = write(tmp_path, {"schema_version": 1, "targets": {"z-invalid": {}, "a-invalid": {}}}, "release-budgets.json")
    with pytest.raises(locks.LockError) as raised:
        locks.load_budgets(path)
    assert str(raised.value) == f"{path}: targets: unsupported target 'a-invalid'"


def test_load_bootstrap_checks_only_the_schema(tmp_path: Path) -> None:
    path = write(tmp_path, {"schema_version": 1, "toolchain": {"llvm": "23"}}, "bootstrap.lock.json")
    document = locks.load_bootstrap(path)
    assert document["toolchain"] == {"llvm": "23"}
    mutable: Any = document
    with pytest.raises(TypeError):
        mutable["other"] = 1
    with pytest.raises(locks.LockError, match="schema_version must be 1"):
        locks.load_bootstrap(write(tmp_path, {"schema_version": 3}, "other.json"))
    with pytest.raises(locks.LockError, match="expected a JSON object"):
        locks.load_bootstrap(write(tmp_path, "[1]", "list.json"))


class Origin:
    def __init__(self) -> None:
        self.files: dict[str, bytes] = {}
        self.requests: list[str] = []
        self.user_agents: list[str | None] = []
        self.redirects: dict[str, str] = {}
        self.errors: dict[str, tuple[int, str]] = {}
        self.base = ""


@pytest.fixture
def origin() -> Iterator[Origin]:
    state = Origin()

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            state.requests.append(self.path)
            state.user_agents.append(self.headers.get("User-Agent"))
            if self.path in state.redirects:
                self.send_response(302)
                self.send_header("Location", state.redirects[self.path])
                self.end_headers()
                return
            body = state.files.get(self.path)
            if body is None:
                code, phrase = state.errors.get(self.path, (404, None))
                self.send_error(code, phrase)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args: Any, **kwargs: Any) -> None:
            return

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    state.base = f"http://127.0.0.1:{server.server_address[1]}"
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield state
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


def item(origin: Origin, *paths: str, size: int | None = len(PAYLOAD), sha256: str = DIGEST) -> locks.Input:
    return locks.Input(
        name="tarball", version="1", sha256=sha256, urls=tuple(origin.base + path for path in paths), size=size
    )


def test_fetch_downloads_verifies_and_publishes(origin: Origin, tmp_path: Path) -> None:
    origin.files["/a"] = PAYLOAD
    destination = tmp_path / "nested" / "inputs" / "tarball.tar.xz"
    assert locks.fetch_input(item(origin, "/a"), destination) == destination
    assert destination.read_bytes() == PAYLOAD
    assert sorted(path.name for path in destination.parent.iterdir()) == ["tarball.tar.xz"]


def test_fetch_streams_large_input_with_request_settings(origin: Origin, tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    payload = b"abcde" * 300_000
    origin.files["/large"] = payload
    pinned = item(origin, "/large", size=len(payload), sha256=hashlib.sha256(payload).hexdigest())
    real_urlopen = urllib.request.urlopen
    timeouts: list[Any] = []
    reads: list[Any] = []

    def open_recording(request: Any, *, timeout: Any = None) -> Any:
        timeouts.append(timeout)
        response = real_urlopen(request, timeout=timeout)
        real_read = response.read

        def read_recording(size: Any = None) -> Any:
            reads.append(size)
            return real_read(size)

        response.read = read_recording
        return response

    monkeypatch.setattr(urllib.request, "urlopen", open_recording)
    destination = tmp_path / "large"
    assert locks.fetch_input(pinned, destination, timeout=7.5) == destination
    assert destination.read_bytes() == payload
    assert locks.fetch_input(pinned, tmp_path / "default") == tmp_path / "default"
    assert (tmp_path / "default").read_bytes() == payload
    assert origin.user_agents == ["laputa-buildlib/0.1", "laputa-buildlib/0.1"]
    assert timeouts == [7.5, 120.0]
    assert reads
    assert all(isinstance(size, int) and 0 < size <= 1_048_576 for size in reads)


def test_fetch_tries_urls_in_order_and_stops_at_the_first_good_one(origin: Origin, tmp_path: Path) -> None:
    origin.files["/bad"] = b"x" * len(PAYLOAD)
    origin.files["/good"] = PAYLOAD
    origin.files["/unused"] = PAYLOAD
    destination = tmp_path / "out"
    locks.fetch_input(item(origin, "/missing", "/bad", "/good", "/unused"), destination)
    assert origin.requests == ["/missing", "/bad", "/good"]
    assert destination.read_bytes() == PAYLOAD


def test_fetch_failure_lists_every_url_and_leaves_nothing_behind(origin: Origin, tmp_path: Path) -> None:
    origin.files["/short"] = PAYLOAD[:-1]
    origin.files["/long"] = PAYLOAD + b"!"
    origin.files["/wrong"] = b"y" * len(PAYLOAD)
    destination = tmp_path / "out" / "tarball"
    with pytest.raises(locks.FetchError) as raised:
        locks.fetch_input(item(origin, "/missing", "/short", "/long", "/wrong"), destination)
    message = str(raised.value)
    assert "/missing" in message
    assert f"served {len(PAYLOAD) - 1} bytes" in message
    assert "more than the pinned" in message
    assert "served sha256" in message
    incidents = message.split(": no URL served the pinned bytes: ", 1)[1].split("; ")
    assert incidents == [
        f"tarball: {origin.base}/missing: HTTP Error 404 Not Found",
        f"tarball: {origin.base}/short served {len(PAYLOAD) - 1} bytes, pinned {len(PAYLOAD)}",
        f"tarball: {origin.base}/long served more than the pinned {len(PAYLOAD)} bytes",
        f"tarball: {origin.base}/wrong served sha256 {hashlib.sha256(origin.files['/wrong']).hexdigest()}, pinned {DIGEST}",
    ]
    assert list(destination.parent.iterdir()) == []


@pytest.mark.parametrize(("code", "status"), [(404, "404 Not Found"), (599, "599")])
def test_fetch_reports_standard_status_for_custom_http_reason(
    origin: Origin, tmp_path: Path, code: int, status: str,
) -> None:
    origin.errors["/missing"] = (code, "Asset never published")
    destination = tmp_path / "tarball"
    with pytest.raises(locks.FetchError) as raised:
        locks.fetch_input(item(origin, "/missing"), destination)
    assert str(raised.value) == (
        f"tarball: no URL served the pinned bytes: tarball: {origin.base}/missing: HTTP Error {status}"
    )
    assert not destination.exists()


def test_fetch_without_a_pinned_size_still_checks_the_digest(origin: Origin, tmp_path: Path) -> None:
    origin.files["/a"] = PAYLOAD
    destination = tmp_path / "out"
    locks.fetch_input(item(origin, "/a", size=None), destination)
    assert destination.read_bytes() == PAYLOAD
    origin.files["/b"] = PAYLOAD + b"tampered"
    with pytest.raises(locks.FetchError, match="served sha256"):
        locks.fetch_input(item(origin, "/b", size=None), tmp_path / "other")


def test_fetch_skips_the_network_when_the_destination_already_verifies(origin: Origin, tmp_path: Path) -> None:
    destination = tmp_path / "out"
    destination.write_bytes(PAYLOAD)
    locks.fetch_input(item(origin, "/a"), destination)
    assert origin.requests == []


def test_fetch_replaces_a_corrupt_destination(origin: Origin, tmp_path: Path) -> None:
    origin.files["/a"] = PAYLOAD
    destination = tmp_path / "out"
    destination.write_bytes(b"corrupt")
    locks.fetch_input(item(origin, "/a"), destination)
    assert destination.read_bytes() == PAYLOAD


def test_failed_fetch_leaves_the_previous_file_and_no_scratch_files(origin: Origin, tmp_path: Path) -> None:
    destination = tmp_path / "out"
    destination.write_bytes(b"old")
    with pytest.raises(locks.FetchError):
        locks.fetch_input(item(origin, "/missing"), destination)
    assert destination.read_bytes() == b"old"
    assert [path.name for path in tmp_path.iterdir()] == ["out"]


def test_fetch_refuses_to_replace_a_symlink(origin: Origin, tmp_path: Path) -> None:
    origin.files["/a"] = PAYLOAD
    target = tmp_path / "target"
    target.write_bytes(b"precious")
    destination = tmp_path / "out"
    destination.symlink_to(target)
    with pytest.raises(locks.FetchError, match="symlink"):
        locks.fetch_input(item(origin, "/a"), destination)
    assert target.read_bytes() == b"precious"
    assert origin.requests == []


def test_unreachable_origin_is_a_fetch_error(tmp_path: Path) -> None:
    unreachable = locks.Input(name="x", version="1", sha256=DIGEST, urls=("http://127.0.0.1:9/x",), size=1)
    with pytest.raises(locks.FetchError, match="no URL served the pinned bytes"):
        locks.fetch_input(unreachable, tmp_path / "out", timeout=2.0)


def test_verify_file_checks_size_and_digest(tmp_path: Path) -> None:
    good = locks.Input(name="x", version="1", sha256=DIGEST, urls=("https://a.test/x",), size=len(PAYLOAD))
    path = tmp_path / "f"
    path.write_bytes(PAYLOAD)
    locks.verify_file(path, good)
    path.write_bytes(PAYLOAD[:-1])
    with pytest.raises(locks.FetchError, match="size"):
        locks.verify_file(path, good)
    path.write_bytes(b"z" * len(PAYLOAD))
    with pytest.raises(locks.FetchError, match="sha256"):
        locks.verify_file(path, good)
    with pytest.raises(locks.FetchError, match="not a regular file"):
        locks.verify_file(tmp_path / "missing", good)


@pytest.mark.parametrize("url", ["https://[broken", "https:///missing-host", "https://host:invalid/x"])
def test_load_sources_rejects_malformed_urls(tmp_path: Path, url: str) -> None:
    with pytest.raises(locks.LockError, match="URL"):
        locks.load_sources(write(tmp_path, sources(entry(url=url))))


def test_load_sources_reports_missing_url_host(tmp_path: Path) -> None:
    path = write(tmp_path, sources(entry(url="https:///archive")))
    with pytest.raises(locks.LockError) as raised:
        locks.load_sources(path)
    assert raised.value.reason == "input 'cpython': invalid URL 'https:///archive': missing host"


def test_bad_redirect_falls_back_to_verified_mirror(origin: Origin, tmp_path: Path) -> None:
    origin.redirects["/bad"] = "https://[broken"
    origin.files["/good"] = PAYLOAD
    destination = tmp_path / "out"
    locks.fetch_input(item(origin, "/bad", "/good"), destination)
    assert origin.requests == ["/bad", "/good"]
    assert destination.read_bytes() == PAYLOAD
    assert list(tmp_path.iterdir()) == [destination]


def test_all_bad_redirects_preserve_destination(origin: Origin, tmp_path: Path) -> None:
    origin.redirects.update({"/bad": "https://[broken", "/also-bad": "https://[broken"})
    destination = tmp_path / "out"
    destination.write_bytes(b"old")
    with pytest.raises(locks.FetchError, match="no URL served") as raised:
        locks.fetch_input(item(origin, "/bad", "/also-bad"), destination)
    assert "/bad" in str(raised.value)
    assert "/also-bad" in str(raised.value)
    assert origin.requests == ["/bad", "/also-bad"]
    assert destination.read_bytes() == b"old"
    assert list(tmp_path.iterdir()) == [destination]


def test_a_retired_alpine_apk_falls_back_to_the_artifact_mirror_by_digest(
    origin: Origin, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(locks, "APK_MIRROR", origin.base + "/mirror/")
    origin.files[f"/mirror/sha256-{DIGEST}.apk"] = PAYLOAD
    retired = locks.Input(
        name="musl",
        version="1.2.6-r0",
        sha256=DIGEST,
        urls=("https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk",),
        size=len(PAYLOAD),
    )
    monkeypatch.setattr(locks, "_download", _only_from(origin.base, locks._download))
    destination = tmp_path / "musl.apk"
    assert locks.fetch_input(retired, destination) == destination
    assert destination.read_bytes() == PAYLOAD
    tarball = item(origin, "/missing")
    with pytest.raises(locks.FetchError) as raised:
        locks.fetch_input(tarball, tmp_path / "tarball")
    assert "mirror" not in str(raised.value)


def _only_from(base: str, download: Any) -> Any:
    def guarded(item: locks.Input, url: str, destination: Path, timeout: float) -> None:
        if not url.startswith(base):
            raise locks.FetchError(f"{item.name}: {url}: offline")
        download(item, url, destination, timeout)

    return guarded


@pytest.mark.parametrize(
    ("urls", "expected_mirror_attempts"),
    [
        (("https://example.test/alpine/musl-1.2.6-r0.apk",), 0),
        (("https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/APKINDEX.tar.gz",), 0),
        (
            (
                "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk",
                f"https://mirror.test/sha256-{DIGEST}.apk",
            ),
            1,
        ),
    ],
)
def test_only_alpine_cdn_apks_fall_back_and_the_mirror_is_tried_once(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, urls: tuple[str, ...], expected_mirror_attempts: int
) -> None:
    monkeypatch.setattr(locks, "APK_MIRROR", "https://mirror.test/")
    attempted: list[str] = []

    def unreachable(item: locks.Input, url: str, destination: Path, timeout: float) -> None:
        attempted.append(url)
        raise locks.FetchError(f"{item.name}: {url}: offline")

    monkeypatch.setattr(locks, "_download", unreachable)
    pinned = locks.Input(name="musl", version="1.2.6-r0", sha256=DIGEST, urls=urls, size=len(PAYLOAD))
    with pytest.raises(locks.FetchError):
        locks.fetch_input(pinned, tmp_path / "musl.apk")
    assert sum(url.startswith("https://mirror.test/") for url in attempted) == expected_mirror_attempts
    assert attempted[: len(urls)] == list(urls)

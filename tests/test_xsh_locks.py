"""The lock behavior tests, run against the XSH ``locks`` module."""

from __future__ import annotations

import dataclasses
import hashlib
import json
from pathlib import Path
from types import MappingProxyType
from typing import Any

import pytest

from buildlib import locks
from test_locks import *  # noqa: F403
from test_locks import DIGEST, PAYLOAD, entry, item, sources
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_locks")]

PYTHON_ONLY = {
    "test_load_sources_reads_utf8_independent_of_locale": "runs a second Python; see the XSH variant below",
    "test_fetch_streams_large_input_with_request_settings": "patches urlopen; see the XSH variant below",
    "test_a_retired_alpine_apk_falls_back_to_the_artifact_mirror_by_digest": "patches _download; see below",
    "test_only_alpine_cdn_apks_fall_back_and_the_mirror_is_tried_once": "patches _download; see below",
}


def reply(operation: str, *arguments: str) -> dict[str, Any]:
    answer = call("locks", operation, *arguments)
    if "lock_error" in answer:
        raise locks.LockError(answer["path"], answer["lock_error"])
    if "fetch_error" in answer:
        raise locks.FetchError(answer["fetch_error"])
    return answer


def built(value: dict[str, Any]) -> locks.Input:
    fields = {name: value[name] for name in ("name", "version", "sha256", "size", "role", "target", "license",
                                             "purpose")}
    return locks.Input(urls=tuple(value["urls"]), extra=MappingProxyType(value["extra"]), **fields)


def encoded(pinned: locks.Input) -> str:
    fields = {field.name: getattr(pinned, field.name) for field in dataclasses.fields(pinned)}
    return json.dumps({**fields, "urls": list(pinned.urls), "extra": dict(pinned.extra)})


def load_sources(path: Path | str) -> locks.SourcesLock:
    return locks.SourcesLock(Path(path), tuple(built(value) for value in reply("load_sources", str(path))["value"]))


def find_input(lock: locks.SourcesLock, name: str) -> locks.Input:
    found = built(reply("find_input", str(lock.path), name)["value"])
    return next(pinned for pinned in lock.inputs if pinned == found)


def load_budgets(path: Path | str) -> locks.ReleaseBudgets:
    limits = reply("load_budgets", str(path))["value"]
    return locks.ReleaseBudgets(Path(path), MappingProxyType(limits))


def fetch_input(pinned: locks.Input, destination: Path | str, *, timeout: float | None = None) -> Path:
    answer = reply("fetch_input", encoded(pinned), str(destination), "" if timeout is None else str(int(timeout * 1000)),
                   locks.APK_MIRROR)
    return Path(answer["value"])


@pytest.fixture
def xsh_locks(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if reason := PYTHON_ONLY.get(request.node.originalname):
        pytest.skip(reason)
    monkeypatch.setattr(locks, "load_sources", load_sources)
    monkeypatch.setattr(locks.SourcesLock, "get", find_input)
    monkeypatch.setattr(locks, "load_budgets", load_budgets)
    monkeypatch.setattr(locks.ReleaseBudgets, "for_target",
                        lambda self, triple: reply("budget_for", str(self.path), triple)["value"])
    monkeypatch.setattr(locks, "load_bootstrap",
                        lambda path: MappingProxyType(reply("load_bootstrap", str(path))["value"]))
    monkeypatch.setattr(locks, "verify_file",
                        lambda path, pinned: reply("verify_file", str(path), encoded(pinned))["value"])
    monkeypatch.setattr(locks, "fetch_input", fetch_input)


def test_xsh_reads_utf8_under_the_c_locale(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LC_ALL", "C")
    path = tmp_path / "sources.lock.json"
    path.write_bytes(json.dumps(sources(entry(name="café")), ensure_ascii=False).encode("utf-8"))
    assert load_sources(path).inputs[0].name == "café"


def test_xsh_fetches_a_large_input_with_the_buildlib_user_agent(origin, tmp_path: Path) -> None:
    payload = b"abcde" * 300_000
    origin.files["/large"] = payload
    pinned = item(origin, "/large", size=len(payload), sha256=hashlib.sha256(payload).hexdigest())
    destination = tmp_path / "large"
    assert fetch_input(pinned, destination, timeout=7.5) == destination
    assert destination.read_bytes() == payload
    assert origin.user_agents == ["laputa-buildlib/0.1"]


def offline(pinned: locks.Input, destination: Path, mirror: str, allowed: str) -> tuple[list[str], str | None]:
    answer = call("locks", "fetch_offline", encoded(pinned), str(destination), mirror, allowed)
    attempted = [line.removeprefix("attempt ") for line in str(answer["stderr"]).splitlines()
                 if line.startswith("attempt ")]
    failure = answer.get("fetch_error")
    return attempted, None if failure is None else str(failure)


def test_xsh_retired_alpine_apk_falls_back_to_the_artifact_mirror_by_digest(origin, tmp_path: Path) -> None:
    mirror = origin.base + "/mirror/"
    origin.files[f"/mirror/sha256-{DIGEST}.apk"] = PAYLOAD
    retired = locks.Input(
        name="musl", version="1.2.6-r0", sha256=DIGEST, size=len(PAYLOAD),
        urls=("https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk",),
    )
    destination = tmp_path / "musl.apk"
    _, failure = offline(retired, destination, mirror, origin.base)
    assert failure is None
    assert destination.read_bytes() == PAYLOAD
    _, failure = offline(item(origin, "/missing"), tmp_path / "tarball", mirror, origin.base)
    assert failure is not None
    assert "mirror" not in failure


@pytest.mark.parametrize(
    ("urls", "expected_mirror_attempts"),
    [
        (("https://example.test/alpine/musl-1.2.6-r0.apk",), 0),
        (("https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/APKINDEX.tar.gz",), 0),
        (("https://dl-cdn.alpinelinux.org/alpine/v3.24/main/x86_64/musl-1.2.6-r0.apk",
          f"https://mirror.test/sha256-{DIGEST}.apk"), 1),
    ],
)
def test_xsh_only_alpine_cdn_apks_fall_back_and_the_mirror_is_tried_once(
    tmp_path: Path, urls: tuple[str, ...], expected_mirror_attempts: int
) -> None:
    pinned = locks.Input(name="musl", version="1.2.6-r0", sha256=DIGEST, urls=urls, size=len(PAYLOAD))
    attempted, failure = offline(pinned, tmp_path / "musl.apk", "https://mirror.test/", "")
    assert failure is not None
    assert sum(url.startswith("https://mirror.test/") for url in attempted) == expected_mirror_attempts
    assert attempted[: len(urls)] == list(urls)


@pytest.mark.parametrize("member", ['"a": 1, "a": 2', '"a": 18446744073709551616'])
def test_xsh_documents_the_decoder_refuses_name_the_file(tmp_path: Path, member: str) -> None:
    path = tmp_path / "sources.lock.json"
    path.write_text("{" + member + "}")
    with pytest.raises(locks.LockError, match=r"sources\.lock\.json: invalid JSON: "):
        load_sources(path)

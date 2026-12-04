"""Source contract fixtures and postconditions for scale and verification rows."""

import hashlib
import json
import os
import shutil
import stat
import sys
from dataclasses import dataclass
from pathlib import Path

from input_driver import ROLE
from prepare_contract import write_json
from prepare_fixtures import TRIPLES, fixture_bytes
from workloads import HERE, sha256

CATALOG_FAILURES = {
    "duplicate": "duplicate input",
    "digest": "sha256 must be 64 lowercase hex digits",
    "size": "size must be a nonnegative integer",
    "missing": "version",
}
FETCH_FAILURES = {
    "wrong-mirrors": ("FetchError", "no URL served the pinned bytes"),
    "oversized": ("FetchError", "more than the pinned"),
    "symlink": ("FetchError", "refusing to replace symlink"),
    "interrupt": ("KeyboardInterrupt", ""),
}
type Record = dict[str, object]
type Identity = tuple[int, int, int]
MISSING = frozenset(range(6))
CORRUPT = frozenset(range(2))
TRUNCATED = frozenset(range(2, 4))
FALLBACK = frozenset(range(4))
TARGET = TRIPLES[0]


def create_catalog(path: Path, count: int, failure: str = "") -> dict[str, object]:
    roles = (ROLE, "build", "headers", "package", "test")
    targets = (None, *TRIPLES)
    records = []
    for index in range(count):
        name = f"input-{index:04}"
        row: Record = {"name": name, "version": f"1.{index % 7}.{index}", "size": index + 1024,
                       "sha256": hashlib.sha256(name.encode()).hexdigest(),
                       "urls": [f"https://{host}.invalid/{name}/source.tar.xz" for host in ("origin", "mirror")],
                       "target": targets[index % len(targets)], "role": roles[index % len(roles)],
                       "license": "CC0-1.0", "purpose": "deterministic catalog fixture"}
        extra = {"catalog": {"position": index, "labels": [f"group-{index % 8}"], "retained": index % 2 == 0}}
        records.append(({**row, **extra}, {**row, "extensions": extra}))
    selected = [row["name"] for _, row in records if row["role"] == ROLE and row["target"] in (None, TARGET)]
    if failure:
        damaged = next(row for row, _ in reversed(records) if row["name"] not in selected)
        if failure == "duplicate":
            damaged["name"] = records[0][0]["name"]
        elif failure == "size":
            damaged["size"] = True
        elif failure == "digest":
            damaged["sha256"] = "malformed"
        elif failure == "missing":
            del damaged["version"]
    inputs = [{key: value for key, value in row.items() if key != "target" or value is not None} for row, _ in records]
    write_json(path, {"schema_version": 1, "inputs": inputs})
    return {"records": [row for _, row in records], "selected": selected,
            "lookups": [records[index * (count - 1) // 63][1] for index in range(64)]}


def validate_catalog(expected: dict[str, object], lock_path: Path, stdout: str, status: int, *, audit: bool = False) -> dict[str, int]:
    actual = json.loads(stdout)
    result = {"lock_bytes": lock_path.stat().st_size}
    if audit:
        duration = actual.pop("load_ns")
        if type(duration) is not int or duration <= 0:
            raise ValueError(f"wrong lock attribution duration: {duration}")
        result["five_loads_ns"] = duration
    if status or actual != expected:
        raise ValueError("wrong lock records, selection, or lookup receipt")
    return {**result, "entries": len(actual["records"]), "selected": len(actual["selected"]), "lookups": len(actual["lookups"])}


def rejection(kind: str, reason: str, stderr: str, status: int) -> str:
    if status != 1 or not stderr.startswith(f"{kind}: ") or reason not in stderr:
        raise ValueError(f"wrong input rejection: {status}, {stderr}")
    return kind


@dataclass(frozen=True)
class Object:
    name: str
    size: int
    digest: str
    urls: tuple[str, str]
    fixture: Path
    version: str

    def record(self) -> Record:
        return {"name": self.name, "version": self.version, "size": self.size, "sha256": self.digest, "urls": self.urls}


def create_objects(root: Path, *, reduced: bool) -> tuple[tuple[Object, ...], Object]:
    root.mkdir()

    def create(index: int, size: int, version: str = "1") -> Object:
        name = f"object-{index:02}"
        if reduced:
            size //= 16
        data = fixture_bytes(f"{name}/{version}", size)
        path = root / f"{name}-{version}.bin"
        path.write_bytes(data)
        origin = f"https://origin.invalid/{name}/{version}/asset.bin"
        mirror = f"https://mirror.invalid/{name}/{version}/asset.bin"
        return Object(name, size, hashlib.sha256(data).hexdigest(), (origin, mirror), path, version)

    sizes = (32 * 1024,) * 16 + (256 * 1024,) * 4 + (1024 * 1024,) * 4
    return tuple(create(index, size) for index, size in enumerate(sizes)), create(0, sizes[0], "2")


def publication(path: Path) -> Identity:
    info = path.lstat()
    return info.st_dev, info.st_ino, info.st_mtime_ns


class FetchState:
    def __init__(self, root: Path, objects: tuple[Object, ...], alternate: Object, state: str):
        self.root = root
        self.destination = root / "destination"
        self.state = state
        self.objects = objects
        self.selected = (alternate, *objects[1:]) if state == "changed" else objects
        write_json(root / "sources.lock.json", {"schema_version": 1, "inputs": [item.record() for item in self.selected]})
        mapping = {url: (None if state == "fallback" and index in FALLBACK and url == item.urls[0] else str(item.fixture))
                   for index, item in enumerate(self.selected) for url in item.urls}
        write_json(root / "transport.json", mapping)
        self.untouched: dict[Path, Identity] = {}

    def reset(self) -> None:
        if self.destination.exists():
            shutil.rmtree(self.destination)
        self.destination.mkdir()
        self.untouched = {}
        for index, item in enumerate(self.objects):
            if self.state in {"cold", "fallback"} or (self.state == "missing" and index in MISSING):
                continue
            output = self.destination / item.name
            shutil.copyfile(item.fixture, output)
            if self.state == "corrupt" and index in CORRUPT:
                before = output.stat()
                with output.open("r+b") as stream:
                    initial = stream.read(1)
                    stream.seek(0)
                    stream.write(bytes([initial[0] ^ 1]))
                os.utime(output, ns=(before.st_atime_ns, before.st_mtime_ns))
            elif self.state == "corrupt" and index in TRUNCATED:
                with output.open("r+b") as stream:
                    stream.truncate(item.size // 2)
            elif not (self.state == "changed" and index == 0):
                self.untouched[output] = publication(output)

    def requests(self) -> list[str]:
        requests = []
        for index, item in enumerate(self.selected):
            if self.state in {"cold", "fallback"} or (self.state == "missing" and index in MISSING) or (
                self.state == "corrupt" and index in CORRUPT | TRUNCATED
            ) or (self.state == "changed" and index == 0):
                requests.extend(item.urls if self.state == "fallback" and index in FALLBACK else item.urls[:1])
        return requests

    def validate(self, stdout: str, status: int, *, audit: bool = False) -> dict[str, object]:
        actual = json.loads(stdout)
        requests = self.requests()
        names = {item.name: item.name for item in self.selected}
        if status or actual["files"] != names or actual["requests"] != requests:
            raise ValueError("wrong fetch identities or request order")
        if {path.name for path in self.destination.iterdir()} != names.keys():
            raise ValueError("unexpected temporary or destination files")
        for item in self.selected:
            path = self.destination / item.name
            meta = path.lstat()
            if not stat.S_ISREG(meta.st_mode) or meta.st_size != item.size or sha256(path) != item.digest:
                raise ValueError(f"wrong fetched or retained file: {path}")
        if any(publication(path) != identity for path, identity in self.untouched.items()):
            raise ValueError("valid destination publication changed")
        evidence = {"files": len(names), "requests": requests, "payload_bytes": sum(item.size for item in self.selected)}
        if audit:
            verification = [
                [item.name, item.size // 2 if self.state == "corrupt" and index in TRUNCATED else item.size]
                for index, item in enumerate(self.objects)
                if self.state not in {"cold", "fallback"} and not (self.state == "missing" and index in MISSING)
            ]
            sizes = {url: item.size for item in self.selected for url in item.urls}
            unavailable = {self.selected[index].urls[0] for index in FALLBACK} if self.state == "fallback" else set()
            transmitted = [[url, sizes[url]] for url in requests if url not in unavailable]
            if actual["verified"] != verification or actual["transported"] != transmitted:
                raise ValueError("wrong verified or transported byte counts")
            evidence.update(verified=verification, transported=transmitted,
                            transported_bytes=sum(sizes[url] for url in requests if url not in unavailable))
        return evidence


def failed_fetch(root: Path, item: Object, variant: str) -> tuple[Path, str, Identity | None]:
    destination = root / "destination"
    destination.mkdir()
    path = destination / item.name
    write_json(root / "sources.lock.json", {"schema_version": 1, "inputs": [item.record()]})
    bad = root / "bad"
    if variant == "oversized":
        bad.write_bytes(item.fixture.read_bytes() + b"x")
    else:
        bad.write_bytes(b"x" * item.size)
    transport = item.fixture if variant in {"interrupt", "symlink"} else bad
    write_json(root / "transport.json", dict.fromkeys(item.urls, str(transport)))
    if variant == "symlink":
        path.symlink_to(bad)
        return path, str(bad), publication(path)
    if variant == "wrong-mirrors":
        path.write_bytes(b"retained invalid input")
        return path, sha256(path), publication(path)
    return path, "", None


def validate_failed_fetch(path: Path, expected: str, before: Identity | None, variant: str, stderr: str, status: int) -> str:
    kind = rejection(*FETCH_FAILURES[variant], stderr, status)
    if set(path.parent.iterdir()) != ({path} if before is not None else set()):
        raise ValueError("failure published an object or left a temporary file")
    if before is not None and (publication(path) != before or (os.readlink(path) if path.is_symlink() else sha256(path)) != expected):
        raise ValueError("failure modified the original destination")
    return kind


def command(operation: str, path: Path, *flags: str) -> tuple[str, ...]:
    return sys.executable, str(HERE / "input_driver.py"), operation, str(path), *flags

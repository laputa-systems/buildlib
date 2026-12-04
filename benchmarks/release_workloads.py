"""Deterministic release fixtures and independent artifact checks."""

import hashlib
import io
import json
import os
import random
import shutil
import stat
import sys
import tarfile
from pathlib import Path

from release_contract import ASSEMBLY_SIZE, EMBEDDED, EPOCH, PAIRS, PREFIX, TREE_MIB, TRIPLES, VERSION, identity
from workloads import HERE, MATRIX_SEED, Project, sha256

type Inventory = dict[str, dict[str, str | int]]
TREE_NAME = f"tree-{VERSION}-{TRIPLES[0]}"
ASSEMBLY_FAILURES = {
    "missing": "wrong asset set",
    "duplicate": "duplicate asset basename",
    "extra-target": "wrong asset set",
    "embedded-revision": "wrong embedded identity",
    "swapped": "wrong external identity or payload digest",
    "corrupt-copy": "copied digest differs",
    "existing-destination": "File exists",
}


def create_tree(root: Path, layout: str, files: int, *, reduced: bool = False) -> Inventory:
    root.mkdir()
    rng = random.Random(MATRIX_SEED)
    if layout == "neutral":
        base = ["bin", "lib", "share"]
    else:
        base = ["Example App.app", "Example App.app/Contents"]
        base += [f"{base[-1]}/{name}" for name in ("MacOS", "Frameworks", "Resources")]
    directories = [*base, *(f"{base[-(index % 3 + 1)]}/resources {index:03}" for index in range(128 - len(base)))]
    expected: Inventory = {}
    for name in directories:
        (root / name).mkdir()
        expected[name] = {"kind": "directory", "mode": 0o755}
    names = []
    size = TREE_MIB * 1024 * 1024 // files if not reduced else 512
    for index in range(files):
        folder = directories[index % len(directories)]
        filename = f"payload {index:04}-e\u0301" + ("-long" * 24 if index < 16 else "")
        name = f"{folder}/{filename}"
        content = rng.randbytes(size // 2) + b"x" * (size - size // 2)
        path = root / name
        mode = 0o755 if index % 4 == 0 else 0o644
        path.write_bytes(content)
        path.chmod(mode)
        expected[name] = {"kind": "file", "mode": mode, "size": size, "sha256": hashlib.sha256(content).hexdigest()}
        names.append(name)
    for index in range(64):
        path = root / directories[-1 - index] / f"link-{index:02}"
        relative = os.path.relpath(root / names[index % len(names)], start=path.parent)
        path.symlink_to(relative)
        expected[path.relative_to(root).as_posix()] = {"kind": "link", "mode": 0o777, "target": relative}
    return expected


def repack_tree(source: Path, target: Path, expected: Inventory, *, changed: bool = False) -> Inventory:
    target.mkdir()
    directories = sorted((name for name, entry in expected.items() if entry["kind"] == "directory"),
                         key=lambda name: (name.count("/"), name), reverse=True)
    for name in directories:
        (target / name).mkdir(parents=True, exist_ok=True)
    result: Inventory = {}
    changed_entries: set[str | int] = set()
    alternative = next(name for name, entry in expected.items() if entry["kind"] == "file")
    for name, entry in reversed(tuple(expected.items())):
        path = target / name
        data = dict(entry)
        kind = data["kind"]
        if kind == "file":
            payload = (source / name).read_bytes()
            mode = int(data["mode"])
            if changed and kind not in changed_entries:
                payload = bytes([payload[0] ^ 1]) + payload[1:]
                mode = 0o644 if mode == 0o755 else 0o755
                data.update(mode=mode, sha256=hashlib.sha256(payload).hexdigest())
                changed_entries.add(kind)
            path.write_bytes(payload)
            path.chmod(mode)
        elif kind == "link":
            link = str(data["target"])
            replacement = os.path.relpath(target / alternative, start=path.parent)
            if changed and kind not in changed_entries and link != replacement:
                link = replacement
                data["target"] = link
                changed_entries.add(kind)
            path.symlink_to(link)
        if kind != "link":
            os.utime(path, (EPOCH + 500, EPOCH + 500))
        result[name] = data
    return result


def checksum_inventory(directory: Path, expected: dict[str, str]) -> None:
    if {path.name for path in directory.iterdir()} != set(expected) | {"SHA256SUMS"}:
        raise ValueError("wrong release output inventory")
    for name, digest in expected.items():
        path = directory / name
        if not stat.S_ISREG(path.lstat().st_mode) or sha256(path) != digest:
            raise ValueError(f"wrong release asset: {path}")
    checksums = directory / "SHA256SUMS"
    want = "".join(f"{expected[name]}  {name}\n" for name in sorted(expected))
    if checksums.read_text() != want:
        raise ValueError("expected sorted, exact SHA256SUMS coverage")


def archive_inventory(path: Path, expected: Inventory, extraction: Path | None) -> None:
    root_entry = {"kind": "directory", "mode": 0o755}
    want = {PREFIX: root_entry, **{f"{PREFIX}/{name}": expected[name] for name in sorted(expected)}}
    with tarfile.open(path, "r:xz") as archive:
        names = []
        for member in archive:
            names.append(member.name)
            entry = want[member.name]
            if (member.uid, member.gid, member.uname, member.gname, member.mtime, member.mode) != (
                0, 0, "", "", EPOCH, entry["mode"],
            ):
                raise ValueError(f"wrong normalized archive metadata: {member.name}")
            if member.isreg() and entry["kind"] == "file":
                stream = archive.extractfile(member)
                assert stream is not None
                with stream:
                    digest = hashlib.sha256(stream.read()).hexdigest()
                if (member.size, digest) != (entry["size"], entry["sha256"]):
                    raise ValueError(f"wrong archive bytes: {member.name}")
            elif member.issym() and entry["kind"] == "link":
                if member.linkname != entry["target"]:
                    raise ValueError(f"wrong archive link: {member.name}")
            elif not member.isdir() or entry["kind"] != "directory":
                raise ValueError(f"wrong archive member type: {member.name}")
        if names != list(want):
            raise ValueError("wrong archive member inventory/order")
        if extraction is not None:
            archive.extractall(extraction, filter="data")
            verify_extraction(extraction, want)


def verify_extraction(root: Path, want: Inventory) -> None:
    paths = {path.relative_to(root).as_posix(): path for path in root.rglob("*")}
    if paths.keys() != want.keys():
        raise ValueError("wrong extracted inventory")
    for name, path in paths.items():
        entry = want[name]
        info = path.lstat()
        if entry["kind"] == "directory" and stat.S_ISDIR(info.st_mode):
            continue
        if (entry["kind"] == "link" and stat.S_ISLNK(info.st_mode) and os.readlink(path) == entry["target"]
                and path.resolve(strict=True).is_relative_to(root / PREFIX)):
            continue
        if entry["kind"] == "file" and stat.S_ISREG(info.st_mode) and (
            info.st_size, stat.S_IMODE(info.st_mode), sha256(path),
        ) == (entry["size"], entry["mode"], entry["sha256"]):
            continue
        raise ValueError(f"wrong extracted member: {path}")


def metrics(stdout: str, status: int, count: int) -> dict[str, object]:
    row = json.loads(stdout)
    if status or row["archive_bytes"] != count or type(row["peak_rss_bytes"]) is not int or row["peak_rss_bytes"] <= 0:
        raise ValueError(f"wrong release metrics: {status}, {row}")
    result: dict[str, object] = dict(row)
    return result


def validate_tree(
    destination: Path, expected: Inventory, stdout: str, status: int, *, extraction: Path | None = None,
    previous: str | None = None, changed: bool = False,
) -> dict[str, object]:
    archive = destination / f"{TREE_NAME}.tar.xz"
    manifest = destination / f"{TREE_NAME}.manifest.json"
    digest = sha256(archive)
    size = archive.stat().st_size
    if previous is not None and (previous != digest) != changed:
        raise ValueError("archive determinism or mutation check failed")
    archive_inventory(archive, expected, extraction)
    if json.loads(manifest.read_bytes()) != {
        **identity("tree", TRIPLES[0]), "files": expected, "archive_sha256": digest, "archive_size": size,
    }:
        raise ValueError("wrong tree manifest")
    checksum_inventory(destination, {archive.name: digest, manifest.name: sha256(manifest)})
    return {**metrics(stdout, status, size), "archive_sha256": digest, "members": len(expected) + 1}


def pair_paths(root: Path, product: str, target: str) -> tuple[Path, Path]:
    stem = f"{product}-{VERSION}-{target}"
    return root / product / f"{stem}.tar.xz", root / product / f"{stem}.manifest.json"


def create_pair(root: Path, product: str, target: str, *, wrong_revision: bool = False) -> None:
    archive, manifest = pair_paths(root, product, target)
    archive.parent.mkdir(parents=True, exist_ok=True)
    want = identity(product, target)
    embedded = {**want, "source_revision": "a" * 40} if wrong_revision else want
    record = json.dumps(embedded, sort_keys=True).encode()
    rng = random.Random(f"{MATRIX_SEED}/{product}/{target}")
    size, remainder = divmod(ASSEMBLY_SIZE - len(record), 31)
    with tarfile.open(archive, "w:xz") as output:
        documents = [(EMBEDDED, record), *((f"file-{index:02}", rng.randbytes(size + (index < remainder))) for index in range(31))]
        for name, data in documents:
            entry = tarfile.TarInfo(name)
            entry.size = len(data)
            entry.mtime = EPOCH
            output.addfile(entry, io.BytesIO(data))
    manifest.write_text(json.dumps({**want, "archive_sha256": sha256(archive), "archive_size": archive.stat().st_size}))


def create_assembly(root: Path) -> tuple[dict[str, str], int]:
    for product, target in PAIRS:
        create_pair(root, product, target)
    paths = [path for product, target in PAIRS for path in pair_paths(root, product, target)]
    return {path.name: sha256(path) for path in paths}, sum(path.stat().st_size for path in paths if path.suffix == ".xz")


def assembly_failure(source: Path, destination: Path, original: Path, variant: str) -> None:
    shutil.copytree(original, source)
    archive, manifest = pair_paths(source, *PAIRS[0])
    if variant == "missing":
        manifest.unlink()
    elif variant == "duplicate":
        other = source / "duplicate"
        other.mkdir()
        shutil.copyfile(archive, other / archive.name)
    elif variant == "extra-target":
        shutil.copyfile(archive, archive.with_name(f"{archive.name.removesuffix('.tar.xz')}-unknown.tar.xz"))
    elif variant == "embedded-revision":
        create_pair(source, *PAIRS[0], wrong_revision=True)
    elif variant == "swapped":
        other, _ = pair_paths(source, *PAIRS[1])
        shutil.copyfile(other, archive)
    elif variant == "existing-destination":
        destination.mkdir()
        (destination / "existing").touch()


def validate_assembly(destination: Path, expected: dict[str, str], total: int, stdout: str, status: int) -> dict[str, object]:
    checksum_inventory(destination, expected)
    return {**metrics(stdout, status, total), "assets": len(expected)}


def validate_rejection(destination: Path, variant: str, stderr: str, status: int) -> str:
    expected = ASSEMBLY_FAILURES[variant]
    if status != 1 or expected not in stderr or (destination / "SHA256SUMS").exists():
        raise ValueError(f"wrong {variant} rejection: {status}, {stderr}")
    if variant == "existing-destination" and {path.name for path in destination.iterdir()} != {"existing"}:
        raise ValueError("existing destination was modified")
    return expected


def command(operation: str, source: Path, destination: Path, *flags: str) -> tuple[str, ...]:
    return sys.executable, str(HERE / "release_driver.py"), operation, str(source), str(destination), *flags


def reset(project: Project, destination: Path) -> None:
    project.check_leftovers()
    if destination.exists():
        shutil.rmtree(destination)

"""Time complete artifact creation or assembly via buildlib's release helpers."""

import argparse
import json
import os
import resource
import shutil
import stat
import sys
import tarfile
import time
from pathlib import Path

from release_contract import EMBEDDED, EPOCH, LOCK_DIGEST, PAIRS, PREFIX, REVISION, TRIPLES, VERSION, identity

from buildlib import hashing, release


def inventory(root: Path) -> dict[str, release.JSONInput]:
    entries: dict[str, release.JSONInput] = {}
    for path in sorted(root.rglob("*")):
        key = path.relative_to(root).as_posix()
        mode = path.lstat().st_mode
        if stat.S_ISREG(mode):
            digest, size = hashing.digest_file(path)
            entries[key] = {"kind": "file", "sha256": digest, "size": size, "mode": 0o755 if mode & 0o111 else 0o644}
        elif stat.S_ISDIR(mode):
            entries[key] = {"kind": "directory", "mode": 0o755}
        elif stat.S_ISLNK(mode):
            entries[key] = {"kind": "link", "target": os.readlink(path), "mode": 0o777}
        else:
            raise release.ReleaseError(f"unsupported source member: {path}")
    return entries


def build_tree(source: Path, destination: Path, phases: dict[str, int] | None) -> int:
    started = time.perf_counter_ns()
    files = inventory(source)
    started = phase(phases, "inventory", started)
    destination.mkdir()
    archive = release.create_archive(source, destination / release.archive_name("tree", VERSION, TRIPLES[0]),
                                     mtime=EPOCH, prefix=PREFIX)
    started = phase(phases, "archive", started)
    digest, size = hashing.digest_file(archive)
    manifest = release.build_manifest(product="tree", version=VERSION, target=TRIPLES[0], source_revision=REVISION,
                                      sources_lock_sha256=LOCK_DIGEST,
                                      extra={"files": files, "archive_sha256": digest, "archive_size": size})
    release.write_manifest(destination, manifest)
    started = phase(phases, "manifest", started)
    release.write_sha256sums(destination)
    release.verify_sha256sums(destination)
    phase(phases, "checksums", started)
    return size


def phase(phases: dict[str, int] | None, label: str, started: int) -> int:
    if phases is None:
        return started
    now = time.perf_counter_ns()
    phases[label] = now - started
    return now


def assets(source: Path) -> dict[str, Path]:
    found: dict[str, Path] = {}
    for directory in sorted(source.iterdir()):
        if directory.is_symlink() or not directory.is_dir():
            raise release.ReleaseError(f"unexpected input directory entry: {directory}")
        for path in sorted(directory.iterdir()):
            if path.name in found:
                raise release.ReleaseError(f"duplicate asset basename: {path.name}")
            if not stat.S_ISREG(path.lstat().st_mode):
                raise release.ReleaseError(f"not a regular asset: {path}")
            found[path.name] = path
    return found


def assemble(source: Path, destination: Path, *, corrupt_copy: bool) -> int:
    expected = {
        release.archive_name(product, VERSION, target): (release.manifest_name(product, VERSION, target), product, target)
        for product, target in PAIRS
    }
    found = assets(source)
    required = set(expected) | {manifest for manifest, _, _ in expected.values()}
    if found.keys() != required:
        raise release.ReleaseError(f"wrong asset set: missing={sorted(required - found.keys())}, extra={sorted(found.keys() - required)}")
    digests = {key: hashing.digest_file(path) for key, path in found.items()}
    for archive, (manifest, product, target) in expected.items():
        want = identity(product, target)
        external = json.loads(found[manifest].read_bytes())
        digest, size = digests[archive]
        if external != {**want, "archive_sha256": digest, "archive_size": size}:
            raise release.ReleaseError(f"wrong external identity or payload digest: {manifest}")
        with tarfile.open(found[archive], "r:xz") as bundle:
            embedded = [entry for entry in bundle if entry.name == EMBEDDED]
            if len(embedded) != 1 or not embedded[0].isreg():
                raise release.ReleaseError(f"expected one embedded provenance record: {archive}")
            payload = bundle.extractfile(embedded[0])
            assert payload is not None
            with payload:
                if json.load(payload) != want:
                    raise release.ReleaseError(f"wrong embedded identity: {archive}")
    destination.mkdir()
    for index, key in enumerate(sorted(found)):
        copied = destination / key
        shutil.copyfile(found[key], copied)
        if corrupt_copy and index == 0:
            with copied.open("ab") as handle:
                handle.write(b"corrupt")
        if hashing.digest_file(copied) != digests[key]:
            raise release.ReleaseError(f"copied digest differs: {key}")
    release.write_sha256sums(destination)
    release.verify_sha256sums(destination)
    return sum(digests[name][1] for name in expected)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("tree", "assembly"))
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--corrupt-copy", action="store_true")
    args = parser.parse_args()
    phases: dict[str, int] | None = {} if args.audit else None
    try:
        if args.operation == "tree":
            total = build_tree(args.source, args.destination, phases)
        else:
            total = assemble(args.source, args.destination, corrupt_copy=args.corrupt_copy)
    except (release.ReleaseError, OSError, tarfile.TarError, ValueError) as error:
        sys.stderr.write(f"release benchmark: {error}\n")
        return 1
    rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    sys.stdout.write(json.dumps({"archive_bytes": total, "peak_rss_bytes": rss if sys.platform == "darwin" else rss * 1024,
                                 **({"phases_ns": phases} if phases is not None else {})}) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Exercise source lock loading, lookup, and verified fetch in fresh processes."""

import argparse
import json
import sys
import time
import urllib.request
from contextlib import ExitStack
from pathlib import Path
from urllib.response import addinfourl

from local_transport import local_transport

from buildlib import hashing, locks

CATALOG_COUNTS = (32, 512, 2048)
LOCK_ROWS = {f"lock-scale-{count}": count for count in CATALOG_COUNTS}
FETCH_STATES = ("cold", "warm", "missing", "corrupt", "changed", "fallback")
FETCH_ROWS = {f"fetch-state-{state}": state for state in FETCH_STATES}
ROLE = "runtime"


def record(item: locks.Input) -> dict[str, object]:
    return {"name": item.name, "version": item.version, "sha256": item.sha256, "urls": item.urls,
            "size": item.size, "role": item.role, "target": item.target, "license": item.license,
            "purpose": item.purpose, "extensions": dict(item.extra)}


def lock_receipt(lock_path: Path, target: str, *, audit: bool) -> dict[str, object]:
    document = locks.load_sources(lock_path)
    count = len(document.inputs)
    selected = [item.name for item in document.inputs if item.role == ROLE and item.target in (None, target)]
    result: dict[str, object] = {
        "selected": selected, "records": [record(item) for item in document.inputs],
        "lookups": [record(document.get(f"input-{index * (count - 1) // 63:04}")) for index in range(64)],
    }
    if audit:
        start = time.perf_counter_ns()
        for _ in range(5):
            locks.load_sources(lock_path)
        result["load_ns"] = time.perf_counter_ns() - start
    return result


def fetch_receipt(root: Path, *, audit: bool, interrupt: bool) -> dict[str, object]:
    pins = locks.load_sources(root / "sources.lock.json")
    mapping = {url: None if name is None else Path(name)
               for url, name in json.loads((root / "transport.json").read_bytes()).items()}
    requests: list[str] = []
    verified: list[tuple[str, int]] = []
    transported: list[tuple[str, int]] = []
    digest_file = hashing.digest_file

    def observe(path: Path) -> tuple[str, int]:
        digest, size = digest_file(path)
        verified.append((path.name, size))
        return digest, size

    def observe_transport(request: urllib.request.Request, *, timeout: float) -> addinfourl:
        response = original(request, timeout=timeout)
        if not isinstance(response, addinfourl):
            raise ValueError("expected a local fixture response")
        read = response.read
        index = len(transported)
        transported.append((request.full_url, 0))

        def read_chunk(size: int) -> bytes:
            _, received = transported[index]
            if interrupt and received:
                raise KeyboardInterrupt
            chunk = read(min(size, 8192) if interrupt else size)
            if not isinstance(chunk, bytes):
                raise ValueError("expected bytes from the local fixture")
            transported[index] = (request.full_url, received + len(chunk))
            return chunk

        vars(response)["read"] = read_chunk
        return response

    with ExitStack() as stack:
        stack.enter_context(local_transport(mapping, requests))
        if audit or interrupt:
            from unittest.mock import patch

            if audit:
                stack.enter_context(patch.object(hashing, "digest_file", observe))
            original = vars(urllib.request)["urlopen"]
            stack.enter_context(patch.object(urllib.request, "urlopen", observe_transport))
        files = {item.name: locks.fetch_input(item, root / "destination" / item.name).name for item in pins.inputs}
    result: dict[str, object] = {"files": files, "requests": requests}
    if audit:
        result.update(verified=verified, transported=transported)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("lock", "fetch"), help="source workload to execute")
    parser.add_argument("path", type=Path, help="source lock or fetch-state root")
    parser.add_argument("--target", help="target for lock selection")
    parser.add_argument("--audit", action="store_true", help="report separate attribution")
    parser.add_argument("--interrupt", action="store_true", help="inject interruption on the second transport read")
    args = parser.parse_args()
    try:
        if args.operation == "lock":
            if args.target is None:
                parser.error("lock requires --target")
            result = lock_receipt(args.path, args.target, audit=args.audit)
        else:
            result = fetch_receipt(args.path, audit=args.audit, interrupt=args.interrupt)
    except (locks.LockError, locks.FetchError, OSError, ValueError, KeyboardInterrupt) as error:
        sys.stderr.write(f"{type(error).__name__}: {error}\n")
        return 1
    sys.stdout.write(json.dumps(result, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

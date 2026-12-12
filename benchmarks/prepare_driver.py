"""Run the real buildlib preparation workflow in a fresh process."""

import argparse
import json
import sys
import time
from collections.abc import Callable, Generator
from contextlib import ExitStack, contextmanager
from pathlib import Path
from urllib.parse import urlsplit

from local_transport import local_transport
from prepare_contract import INPUT_COUNT, PASS_COUNT, ROLE, TOOL_NAMES, write_json

from buildlib import locks, tools


def source_path(cache: Path, digest: str, url: str) -> Path:
    return cache / digest / Path(urlsplit(url).path).name


def source_receipt(name: str, path: Path, digest: str) -> dict[str, str]:
    return {"name": name, "path": path.as_posix(), "sha256": digest}


def prepare(
    root: Path, target: str, number: int, source_limit: int, tool_limit: int, audit: dict[str, list[int]] | None,
) -> None:
    source_lock = locks.load_sources(root / "sources.lock.json")
    selected = [source for source in source_lock.inputs if source.role == ROLE and source.target in (None, target)]
    inputs = []
    for item in selected[:source_limit]:
        destination = source_path(root / "sources", item.sha256, item.url)
        result = locks.fetch_input(item, destination)
        inputs.append(source_receipt(item.name, result.relative_to(root), item.sha256))
    tool_lock = tools.load_lock(root / "tools.lock.json")
    installed = []
    for name in TOOL_NAMES[:tool_limit]:
        result = tools.install(tool_lock, name, root / "tools", target)
        cached = tools.cached(tool_lock, name, root / "tools", target)
        if result != cached:
            raise ValueError(f"{name}: install and cached disagree")
        installed.append(source_receipt(name, cached.relative_to(root), tool_lock.entry(name).asset_for(target).sha256))
    start = time.perf_counter_ns() if audit is not None else 0
    write_json(root / "receipts" / f"{number}.json", {"target": target, "inputs": inputs, "tools": installed})
    if audit is not None:
        audit["receipt"] = [time.perf_counter_ns() - start]


@contextmanager
def audit_operations(record: dict[str, list[int]]) -> Generator[None]:
    def observer[**P, T](call: Callable[P, T], key: str) -> Callable[P, T]:
        def observed(*args: P.args, **kwargs: P.kwargs) -> T:
            start = time.perf_counter_ns()
            try:
                return call(*args, **kwargs)
            finally:
                record[key].append(time.perf_counter_ns() - start)
        return observed

    with ExitStack() as stack:
        for module, name in ((locks, "load_sources"), (locks, "verify_file"), (locks, "fetch_staged_input"),
                             (tools, "load_lock"), (tools, "_extract"), (tools, "cached")):
            original = getattr(module, name)
            record[name] = []
            stack.callback(setattr, module, name, original)
            setattr(module, name, observer(original, name))
        yield


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, help="prepared state directory")
    parser.add_argument("target", help="lock target triple")
    parser.add_argument("transport", type=Path, help="exact local fixture URL mapping")
    parser.add_argument("--pass-number", type=int, choices=range(1, PASS_COUNT + 1), help="run just this pass")
    parser.add_argument("--source-limit", type=int, default=INPUT_COUNT, help="limit selected inputs for untimed fixture setup")
    parser.add_argument("--tool-limit", type=int, default=len(TOOL_NAMES), help="limit tools for untimed fixture setup")
    parser.add_argument("--audit", action="store_true", help="record transport and attribute operation costs in controls")
    args = parser.parse_args()
    mapping = {url: Path(path) for url, path in json.loads(args.transport.read_bytes()).items()}
    numbers = (args.pass_number,) if args.pass_number is not None else range(1, PASS_COUNT + 1)
    for number in numbers:
        requests: list[str] = []
        operations: dict[str, list[int]] = {}
        with ExitStack() as stack:
            stack.enter_context(local_transport(mapping, requests if args.audit else None))
            if args.audit:
                stack.enter_context(audit_operations(operations))
            start = time.perf_counter_ns() if args.audit else 0
            prepare(args.root, args.target, number, args.source_limit, args.tool_limit, operations if args.audit else None)
            if args.audit:
                write_json(args.root / "receipts" / f"audit-{number}.json", {
                    "requests": requests, "operations_ns": operations, "prepare_ns": time.perf_counter_ns() - start,
                })
    return 0


if __name__ == "__main__":
    sys.exit(main())

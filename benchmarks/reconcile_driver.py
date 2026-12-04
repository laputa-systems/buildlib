"""Drive the frozen Python Graph API with filesystem callbacks."""

import json
import sys
import time
from dataclasses import asdict
from functools import partial
from pathlib import Path

from buildlib.dag import Graph, Probe, Task


def observe(root: Path, phase: str, name: str) -> Probe:
    record(root, phase, name)
    value = root / "tree" / name / "value"
    if not value.exists():
        return Probe(False, "missing")
    if value.read_text() != name:
        return Probe(False, "conflicting contents", conflict=True)
    return Probe(True, "matches")


def record(root: Path, phase: str, name: str) -> None:
    marker = root / "counts" / phase / name
    count = int(marker.read_text()) if marker.exists() else 0
    marker.write_text(str(count + 1))


def await_marker(marker: Path) -> None:
    deadline = time.monotonic() + 2
    while not marker.exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("independent apply did not overlap")
        time.sleep(0.002)


def apply(root: Path, name: str, action: str) -> None:
    record(root, "apply", name)
    if action == "skip":
        return
    ready, peer, released = (root / name for name in ("a-ready", "b-ready", "a-released"))
    if action == "hold":
        ready.touch()
        await_marker(peer)
        released.touch()
    elif action == "peer":
        await_marker(ready)
        peer.touch()
    elif action == "await-release":
        await_marker(root / "released")
    elif action == "release":
        (root / "released").touch()
    elif action == "same-resource" and not (released.exists() and (root / "counts/verify/a").exists()):
        raise ValueError("shared resource overlapped")
    destination = root / "tree" / name / "value"
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_text(name)


if __name__ == "__main__":
    spec, state, jobs = sys.argv[1:]
    root = Path(state)
    journey = json.loads(Path(spec).read_bytes())
    graph = Graph([
        Task(row["name"], tuple(row["needs"]), partial(observe, root, "probe", row["name"]),
             partial(apply, root, row["name"], row["action"]), partial(observe, root, "verify", row["name"]),
             frozenset(row["resources"]), row["reconcile"])
        for row in journey["tasks"]
    ]).select(journey["targets"])
    inspection = graph.inspect()
    sys.stdout.write(json.dumps({"order": [task.name for task, _ in inspection],
                                 "inspected": [asdict(probe) for _, probe in inspection],
                                 "outcomes": [asdict(result) for result in graph.run(int(jobs))]}) + "\n")

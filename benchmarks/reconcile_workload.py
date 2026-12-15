"""Generated reconciliation journeys and a receipt/filesystem oracle."""

import json
import shutil
import sys
from graphlib import TopologicalSorter
from pathlib import Path

from readiness_matrix import LEAVES, NODES
from workloads import HERE, Project
from xsh_product import XSH

ENTRY = XSH / "examples/reconcile.xsh"
CLOSURE = (ENTRY, XSH / "check_graph.xsh")
ROWS = {f"reconcile-library-j{jobs}": jobs for jobs in (1, 4)}
NOOP_ROWS = {f"reconcile-noop-j{jobs}": jobs for jobs in (1, 4)}
PHASES = ("probe", "apply", "verify")
SESSION_PREFIX = ("/bin/sh", "-c", '"$@" && exec "$@"', "reconcile-session")


def spec(
    name: str, needs: tuple[str, ...] = (), *, resources: tuple[str, ...] = (), reconcile: bool = False,
    action: str = "write",
) -> dict[str, object]:
    return {"name": name, "needs": list(needs), "resources": list(resources), "reconcile": reconcile, "action": action}


class Journey:
    def __init__(self, project: Project, variant: str):
        self.root = project.root / "state"
        self.config = project.config
        self.variant = variant
        self.initial: dict[str, str] = {}
        if variant == "noop":
            tasks = [spec(name, needs, resources=("shared",) if name.startswith("join-") else ())
                     for name, needs in NODES.items()]
            targets = list(LEAVES)
            self.order = list(TopologicalSorter(NODES).static_order())
            self.initial = {name: name for name in NODES}
            self.outcomes = [("current", "matches")] * len(NODES)
        elif variant == "failure":
            tasks = [spec("bad"), spec("blocked", ("bad",)), spec("skip", action="skip"),
                     spec("independent"), spec("leaf", ("skip", "blocked")), spec("unselected")]
            targets = ["leaf", "independent"]
            self.order = ["bad", "skip", "independent", "blocked", "leaf"]
            self.initial["bad"] = "wrong"
            self.outcomes = [("failed", "conflicting contents"), ("failed", "missing"), ("applied", "matches"),
                             ("blocked", "failed prerequisites: bad"), ("blocked", "failed prerequisites: skip, blocked")]
        elif variant == "rolling":
            tasks = [spec("first"), spec("a-waiting", action="await-release"), spec("z-release", action="release"),
                     spec("middle", ("first",)), spec("last", ("middle",))]
            targets = [task["name"] for task in tasks]
            self.order = targets
            self.initial["first"] = "wrong"
            self.outcomes = [("failed", "conflicting contents"), ("applied", "matches"), ("applied", "matches"),
                             ("blocked", "failed prerequisites: first"), ("blocked", "failed prerequisites: middle")]
        elif variant == "coordination":
            tasks = [spec("a", resources=("exclusive",), action="hold"), spec("b", action="peer"),
                     spec("c", resources=("exclusive",), action="same-resource")]
            targets = ["a", "b", "c"]
            self.order = targets
            self.outcomes = [("applied", "matches")] * 3
        else:
            tasks = [spec("join", ("derivation", "mirror")), spec("source"),
                     spec("derivation", ("source",), resources=("shared",)),
                     spec("mirror", ("source",), resources=("shared",)), spec("other", reconcile=True),
                     spec("unselected")]
            targets = ["join", "other"]
            self.order = ["source", "other", "derivation", "mirror", "join"]
            self.initial["other"] = "other"
            self.outcomes = [("applied", "matches")] * len(self.order)
        self.config.write_text(json.dumps({"tasks": tasks, "targets": targets}))

    def reset(self) -> None:
        if self.root.exists():
            shutil.rmtree(self.root)
        for phase in PHASES:
            (self.root / "counts" / phase).mkdir(parents=True)
        (self.root / "tree").mkdir()
        for name, value in self.initial.items():
            destination = self.root / "tree" / name / "value"
            destination.parent.mkdir()
            destination.write_text(value)

    def command(self, binary: Path | None, checkout: Path, jobs: int, *, repeat: bool) -> tuple[str, ...]:
        args = (str(self.config), str(self.root), str(jobs))
        if binary is None:
            consumer = (sys.executable, str(HERE / "reconcile_driver.py"), *args)
        else:
            consumer = (str(binary), str(checkout / ENTRY), "--", *args)
        return (*SESSION_PREFIX, *consumer) if repeat else consumer

    def expected(self, *, repeat: bool) -> tuple[list[dict[str, object]], dict[str, str]]:
        value = dict(self.initial)
        counts: dict[str, int] = {}
        receipts: list[dict[str, object]] = []
        for invocation in range(2 if repeat else 1):
            inspected = []
            results = []
            for name, (state, detail) in zip(self.order, self.outcomes, strict=True):
                present = name in value
                current = value.get(name) == name
                inspected.append({"current": current, "conflict": present and not current,
                                  "detail": "matches" if current else "conflicting contents" if present else "missing"})
                if invocation and name != "other":
                    state = "current"
                results.append({"name": name, "state": state, "detail": detail})
                actions = ["probe"] if state == "blocked" else ["probe", "probe"]
                if state == "applied" or name == "skip":
                    actions += ["apply", "verify"]
                for phase in actions:
                    key = f"counts/{phase}/{name}"
                    counts[key] = counts.get(key, 0) + 1
                if state == "applied":
                    value[name] = name
            receipts.append({"order": self.order, "inspected": inspected, "outcomes": results})
        files = {name: str(count) for name, count in counts.items()}
        files.update({f"tree/{name}/value": content for name, content in value.items()})
        if self.variant == "coordination":
            files.update(dict.fromkeys(("a-ready", "b-ready", "a-released"), ""))
        if self.variant == "rolling":
            files["released"] = ""
        return receipts, files

    def validate(self, stdout: str, status: int, *, repeat: bool) -> list[dict[str, object]]:
        receipts, files = self.expected(repeat=repeat)
        if status or [json.loads(row) for row in stdout.splitlines()] != receipts:
            raise ValueError("unexpected reconciliation status or receipt")
        expected_dirs = {"tree", "counts", *(f"counts/{phase}" for phase in PHASES),
                         *(str(Path(name).parent) for name in files if name.startswith("tree/"))}
        actual: dict[str, str] = {}
        directories = set()
        for path in self.root.rglob("*"):
            name = str(path.relative_to(self.root))
            if path.is_symlink():
                raise ValueError(f"unexpected symlink in reconciliation state: {name}")
            if path.is_dir():
                directories.add(name)
            elif path.is_file():
                actual[name] = path.read_text()
            else:
                raise ValueError(f"unexpected special member in reconciliation state: {name}")
        if actual != files or directories != expected_dirs:
            raise ValueError("unexpected completed tree, callback counts, or cleanup")
        return receipts

"""Native evidence fixtures and admission independent of buildlib's parser."""

import json

from workloads import PYTHON, Graph, Project, readiness_report

from buildlib import targets

SIZES = {"1k": 1024, "48k": 48 * 1024}
ROWS = {f"native-evidence-{size}-j{jobs}": (size, jobs) for size in SIZES for jobs in (1, 4)}
NATIVES = tuple(f"native-{index}" for index in range(8))
QUIET = tuple(f"quiet-{index}" for index in range(8))
NODES: dict[str, tuple[str, ...]] = dict.fromkeys((*NATIVES, *QUIET), ()) | {"final": (*NATIVES, *QUIET)}
OPERATION = "benchmark-probe"
LEVEL = "local"
NEGATIVES = {
    "empty": "native evidence not ready",
    "malformed": "native evidence not ready",
    "wrong-operation": "native evidence not ready",
    "failed": "native evidence not ready",
    "skipped-only": "native evidence not ready",
    "over-limit": "output exceeded limit",
    "held-open": "output remained open",
}


def fixture(name: str, size: str, status: str = "pass") -> dict[str, object]:
    return {
        "operation": OPERATION,
        "target": {"triple": targets.native_target().triple, "check": name},
        "checks": [{"name": f"{name}-{i}", "status": status, "target": name,
                    "hint": "evidence payload " * (36 if size == "48k" else 2)}
                   for i in range(64 if size == "48k" else 8)],
        "evidence": {LEVEL: "pass"}, "ready": True, "observed_at": 0,
    }


def configure(project: Project, size: str, jobs: int, bad: str = "") -> tuple[tuple[str, ...], dict[str, object]]:
    config = (f'[project]\njobs = {jobs}\n[profiles.dev]\nchecks = ["final"]\n')
    projected = {}
    for name, dependencies in NODES.items():
        if name in NATIVES:
            variant = bad if name == NATIVES[0] else ""
            record = fixture(name, size, {"failed": "fail", "skipped-only": "skipped"}.get(variant, "pass"))
            if variant == "wrong-operation":
                record["operation"] = "not-the-requested-operation"
            path = project.root / f"{name}.json"
            payload = json.dumps(record, separators=(",", ":"))
            payload = payload.ljust(SIZES[size], " ")
            if len(payload) > 65536:
                raise ValueError(f"normal native evidence fixture exceeds limit: {path}")
            script = ["/bin/cat", str(path)]
            if variant in {"empty", "malformed"}:
                payload = "" if variant == "empty" else "not JSON"
            elif variant == "over-limit":
                payload = payload.ljust(65537, " ")
            elif variant == "held-open":
                script = [str(project.probe), "--hold-stdout"]
            path.write_text(payload)
            if name == NATIVES[0] and bad not in {"", "failed", "skipped-only"}:
                projected[name] = None if bad in {"held-open", "over-limit"} else {}
            else:
                projected[name] = {key: record[key] for key in ("target", "checks")}
            kind = f'kind = "native"\nlevel = "{LEVEL}"\nnative_operation = "{OPERATION}"\n'
        else:
            script = [str(project.probe)]
            kind = ""
        config += (f'[checks.{name}]\ncommand = {json.dumps(script)}\nneeds = {json.dumps(dependencies)}\n'
                   f'timeout = 10\n{kind}')
    project.config.write_text(config)
    return (*PYTHON, "check", "dev", "--json"), projected


def validate(
    project: Project, expected: dict[str, object], jobs: int, stdout: str, status: int, *, bad: str = "",
) -> dict[str, object]:
    project.check_leftovers()
    graph = Graph(NODES, jobs=jobs, failed=NATIVES[0] if bad else "")
    states = readiness_report(project, graph, stdout, status)
    rows = json.loads(stdout)["results"]
    actual = {row["name"]: row["native"] for row in rows if row["name"] in NATIVES}
    if actual != expected or any(row["native"] is not None for row in rows if row["name"] not in NATIVES):
        raise ValueError("missing, changed, or unexpected native evidence")
    wanted = dict.fromkeys(NATIVES, f"{LEVEL} passed")
    if bad:
        wanted[NATIVES[0]] = NEGATIVES[bad]
    if {row["name"]: row["evidence"] for row in rows if row["name"] in NATIVES} != wanted:
        raise ValueError("wrong native evidence outcome")
    return {"states": states, "native_records": len(actual)}

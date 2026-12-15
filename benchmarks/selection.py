"""Selection and preflight metadata for the original matched workloads."""

from dataclasses import asdict, dataclass

import native_evidence
import readiness_matrix
from binary_fixtures import ROW as BINARY_ROW
from input_driver import FETCH_ROWS, LOCK_ROWS
from install_layouts import INSTALL_ROWS
from prepare_contract import INPUT_COUNT, PASS_COUNT, TOOL_NAMES
from prepare_repeat import ROWS
from reconcile_workload import NOOP_ROWS
from reconcile_workload import ROWS as RECONCILE_ROWS
from release_contract import ASSEMBLY_ROW, ASSEMBLY_SIZE, PAIRS, TREE_MIB, TREE_ROWS
from toolset_workloads import KEY_ROW, LARGE_ROW, MATCHED_ROWS, RESOLVE_ROW, SETUP_ROW
from workloads import READINESS


@dataclass(frozen=True)
class Workload:
    area: str
    lanes: str
    scale: str
    state: str
    requirements: tuple[str, ...]
    work: dict[str, int]
    estimated_block_ms: int
    command: str
    output: str = "samples.jsonl"
    required: bool = True
    mise_exclusion: str | None = None


INSTALLS = {
    "installed-cache-hit": ("tiny", "warm prepared", 1),
    "local-fixture-install-tiny": ("tiny", "empty application install", 1),
    "local-fixture-install-1mib": ("1 MiB", "empty application install", 5),
}
REQUIREMENTS = ("Python 3.15+", "pinned mise", "native C compiler", "OS network guard")
REGISTRY = {
    name: Workload(
        "readiness", "matched + direct argv", f"{len(graph.nodes)} checks, jobs={graph.jobs}", "warm prepared",
        REQUIREMENTS, {"checks": len(graph.nodes), "installed_tools": int(name == "ready-installed")}, 500,
        f"make shootout SHOOTOUT_ARGS='--workloads {name} …'",
    )
    for name, graph in READINESS.items()
} | {
    name: Workload("install", "matched", scale, state, REQUIREMENTS, {"tools": 1, "payload_files": files}, 500,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, (scale, state, files) in INSTALLS.items()
}
DEFAULT_WORKLOADS = tuple(REGISTRY)
MATCHED = frozenset(DEFAULT_WORKLOADS) | readiness_matrix.LAYERED.keys() | set(MATCHED_ROWS)
XSH_SUPPORTED = READINESS.keys() | INSTALLS.keys() | readiness_matrix.LAYERED.keys() | readiness_matrix.CLOSURE.keys()
XSH_SCOPED = MATCHED | readiness_matrix.CLOSURE.keys()
BUILD_LIB_ONLY = ROWS.keys() | readiness_matrix.CLOSURE.keys() | native_evidence.ROWS.keys() | TREE_ROWS.keys() | {
    ASSEMBLY_ROW, BINARY_ROW,
} | LOCK_ROWS.keys() | FETCH_ROWS.keys() | INSTALL_ROWS.keys()
REGISTRY.update({
    name: Workload("lock-scale", "baseline/candidate", f"{count} entries", "read-only",
                   ("Python 3.15+", "OS network guard"), {"entries": count, "lookups": 64}, 1000,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, count in LOCK_ROWS.items()
})
REGISTRY.update({
    name: Workload("fetch-state", "baseline/candidate", "24 objects, 5.5 MiB", state,
                   ("Python 3.15+", "OS network guard"), {"objects": 24, "payload_bytes": 5767168}, 1000,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, state in FETCH_ROWS.items()
})
REGISTRY.update({
    name: Workload("install-layouts", "baseline/candidate", "two assets" if state == "kache" else "five tools", state,
                   ("Python 3.15+", "native C compiler", "OS network guard"),
                   {"assets": 2 if state == "kache" else len(TOOL_NAMES), "files_per_asset": 128,
                    "bytes_per_asset": 512 * 1024}, 1500, f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, state in INSTALL_ROWS.items()
})
REGISTRY[BINARY_ROW] = Workload(
    BINARY_ROW, "baseline/candidate", "15 MiB binary distribution tree", "read-only",
    ("Python 3.15+", "OS network guard"),
    {"elf": 128, "macho": 128, "nonbinary_files": 768, "links": 32, "payload_mib": 15}, 2000,
    f"make shootout SHOOTOUT_ARGS='--workloads {BINARY_ROW} …'",
)
REGISTRY.update({
    name: Workload("release-tree", "baseline/candidate", f"{files} files, {layout}, {TREE_MIB} MiB", "fresh output",
                   ("Python 3.15+", "OS network guard"),
                   {"files": files, "directories": 128, "links": 64, "payload_mib": TREE_MIB}, 8000,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, (layout, files) in TREE_ROWS.items()
})
REGISTRY[ASSEMBLY_ROW] = Workload(
    ASSEMBLY_ROW, "baseline/candidate", "ten archive/manifest pairs", "fresh staging",
    ("Python 3.15+", "OS network guard"),
    {"assets": len(PAIRS) * 2, "payload_bytes_per_archive": ASSEMBLY_SIZE}, 2000,
    f"make shootout SHOOTOUT_ARGS='--workloads {ASSEMBLY_ROW} …'",
)
REGISTRY.update({
    name: Workload(
        "ready-closure" if closure else "ready-layered", "baseline/candidate" if closure else "matched",
        f"{256 if closure else 48} configured checks, jobs={graph.jobs}", "warm prepared",
        tuple(item for item in REQUIREMENTS if not closure or item != "pinned mise"),
        {"configured_checks": 256 if closure else 48, "selected_checks": 48}, 1500,
        f"make shootout SHOOTOUT_ARGS='--workloads {name} …'",
    )
    for closure, rows in ((False, readiness_matrix.LAYERED), (True, readiness_matrix.CLOSURE))
    for name, graph in rows.items()
})
REGISTRY.update({
    name: Workload("native-evidence", "baseline/candidate", f"{size} per native check, jobs={jobs}", "warm prepared",
                   tuple(item for item in REQUIREMENTS if item != "pinned mise"),
                   {"checks": 17, "native_checks": 8, "bytes_per_native_check": native_evidence.SIZES[size]}, 1000,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, (size, jobs) in native_evidence.ROWS.items()
})
REGISTRY.update({
    name: Workload("prepare-repeat", "baseline/candidate", f"standard, four passes ({shape})", state,
                   tuple(item for item in REQUIREMENTS if item != "pinned mise"),
                   {"passes": PASS_COUNT, "inputs_per_pass": INPUT_COUNT, "tools_per_pass": len(TOOL_NAMES)}, 1000,
                   f"make shootout SHOOTOUT_ARGS='--workloads {name} …'")
    for name, (shape, state) in ROWS.items()
})


XSH_REGISTRY = REGISTRY | {
    f"reconcile-library-j{jobs}": Workload(
        "reconcile-library", "buildlib/xsh", f"two consumer invocations, jobs={jobs}", "reset then repeat",
        ("Python 3.15+", "pinned XSH", "OS network guard"), {"invocations": 2, "jobs": jobs}, 1500,
        f"make shootout SHOOTOUT_ARGS='--workloads reconcile-library-j{jobs} …'",
    )
    for jobs in RECONCILE_ROWS.values()
}
XSH_SUPPORTED |= RECONCILE_ROWS.keys()
XSH_REGISTRY.update({
    name: Workload(
        area, "matched" if name in MATCHED_ROWS else "buildlib/xsh", scale, state,
        ("Python 3.15+", "pinned XSH", *(("pinned mise",) if name in MATCHED_ROWS else ()), "native C compiler",
         "OS network guard"), work, 1000, f"make shootout SHOOTOUT_ARGS='--workloads {name} …'",
    )
    for name, area, scale, state, work in (
        (RESOLVE_ROW, "warm-tools", "one tool from a 13-tool lock", "warm prepared", {"tools": 1}),
        (SETUP_ROW, "warm-tools", "13-tool image selection", "warm prepared", {"tools": 13}),
        (KEY_ROW, "cache-key", "cpython git kache", "read-only", {"tools": 3}),
        (LARGE_ROW, "large-install", "96 MiB, 1500 files", "empty application install", {"tools": 1}),
    )
} | {
    name: Workload(
        "reconcile-noop", "buildlib/xsh", f"48 current tasks, jobs={jobs}", "converged",
        ("Python 3.15+", "pinned XSH", "OS network guard"), {"tasks": 48, "jobs": jobs}, 1000,
        f"make shootout SHOOTOUT_ARGS='--workloads {name} …'",
    )
    for name, jobs in NOOP_ROWS.items()
})
XSH_SUPPORTED |= {RESOLVE_ROW, SETUP_ROW, KEY_ROW, LARGE_ROW} | NOOP_ROWS.keys()


def xsh_lanes(name: str) -> tuple[str, ...]:
    return ("buildlib", "xsh", "mise") if name in MATCHED else ("buildlib", "xsh")


def selection(
    names: str | None, exclusions: list[str], *, listing: bool = False, xsh: bool = False,
) -> tuple[tuple[str, ...], dict[str, str]]:
    registry = XSH_REGISTRY if xsh else REGISTRY
    selected = set(registry if listing else DEFAULT_WORKLOADS) if names is None else set()
    areas = {row.area for row in registry.values()}
    if names is not None:
        for name in names.split(","):
            if name in registry:
                selected.add(name)
            elif name in areas:
                selected.update(key for key, row in registry.items() if row.area == name)
            else:
                raise ValueError(f"unknown workload or area: {name!r}")
    skipped = {}
    for item in exclusions:
        name, _, reason = item.partition("=")
        if name not in selected or name in skipped or not reason.strip():
            raise ValueError(f"expected a selected workload and a reason, got {item!r} (use --skip NAME=REASON)")
        skipped[name] = reason.strip()
    result = tuple(name for name in registry if name in selected and name not in skipped)
    if not result:
        raise ValueError("workload selection is empty")
    return result, skipped


def describe(selected: tuple[str, ...], *, xsh: bool = False) -> dict[str, object]:
    registry = XSH_REGISTRY if xsh else REGISTRY
    return {name: {
        **asdict(registry[name]),
        "mise_exclusion": (
            "mise native backend does not provide the same tool cache validation and kache merge contract"
            if name in INSTALL_ROWS else "no equivalent matched workload in the campaign" if name not in MATCHED else None
        ),
        **({"contenders": {
            "buildlib": "supported" if name in XSH_SUPPORTED or name in REGISTRY else "reference driver not implemented",
            "mise": "supported" if name in MATCHED else "no equivalent matched workload",
            "xsh": ("supported" if name in XSH_SUPPORTED else "not yet ported"
                    if name in XSH_SCOPED or name not in REGISTRY else "outside the scoped port"),
        }, "required_lanes": xsh_lanes(name)} if xsh else {}),
    } for name in selected}

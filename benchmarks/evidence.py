"""Retain compact shootout evidence and replay the ordered observations offline."""

import argparse
import gzip
import hashlib
import json
import shutil
import sys
import tempfile
from collections.abc import Callable, Iterator, Mapping
from pathlib import Path, PurePosixPath

import reconcile_workload
import resources
import toolset_workloads
from lane_process import Usage
from selection import INSTALLS, XSH_SUPPORTED, xsh_lanes
from xsh_product import DARWIN_UNOBSERVED, ENTRY, INSTALL_ADAPTER, INSTALL_CLOSURE, XSH

REQUIRED = ("provenance.json", "controls.jsonl.gz", "samples.jsonl.gz", "summary.json")
MANIFEST = "SHA256SUMS"
EXTRAS = (
    "discarded-summary.json",
    "prepare-fixtures/manifest.json",
)
ATTRIBUTION_SUFFIXES = {".json", ".jsonl", ".stderr", ".stdout", ".strace", ".trace", ".txt"}
STATE_FILES = {"buildlib.toml", "mise.toml", "mise.lock", "tools.lock.json", "sources.lock.json", "transport.json"}


LEGACY_XSH = Path("xsh")
# Version 4 bundles predate the lock reader and target table becoming separate modules.
V4_INSTALL_CLOSURE = (INSTALL_ADAPTER, XSH / "tool_install.xsh", XSH / "tool_cache.xsh")


def module_layout(closure: Mapping[str, object]) -> Callable[[Path], Path]:
    """Map the XSH module paths onto the module directory a bundle's recorded closure used."""
    directories = {Path(PurePosixPath(key).parent) for key in closure}
    if len(directories) != 1 or not directories <= {XSH, LEGACY_XSH}:
        raise ValueError("raw XSH bundle closure spans an unknown module directory")
    (directory,) = directories
    return lambda path: directory / path.relative_to(XSH) if path.is_relative_to(XSH) else path


def digest(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def packed(source: Path, destination: Path) -> None:
    with destination.open("wb") as output, gzip.GzipFile(filename="", fileobj=output, mode="wb", mtime=0) as compressed:
        if source.is_file():
            with source.open("rb") as data:
                shutil.copyfileobj(data, compressed)


def retain(source: Path, destination: Path) -> None:
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    with tempfile.TemporaryDirectory(prefix=".retain-", dir=destination.parent) as pending:
        bundle = Path(pending) / "bundle"
        pack(source.resolve(strict=True), bundle)
        bundle.rename(destination)


def pack(source: Path, destination: Path) -> None:
    for name in ("provenance.json", "controls.jsonl", "summary.json"):
        if not (source / name).is_file():
            raise ValueError(f"missing run file: {source / name}")
    destination.mkdir()
    for name in ("controls.jsonl", "samples.jsonl"):
        packed(source / name, destination / f"{name}.gz")
    extras = [source / name for name in EXTRAS if (source / name).is_file()]
    attribution = source / "attribution"
    if attribution.is_dir():
        extras.extend(p for p in attribution.iterdir() if p.suffix in ATTRIBUTION_SUFFIXES)
    provenance = json.loads((source / "provenance.json").read_bytes())
    workdirs = {Path(spec["cwd"]) for lanes in provenance["commands"].values() for spec in lanes.values()}
    controls = source / "controls.jsonl"
    with controls.open(encoding="utf-8") as report:
        for line in report:
            if cwd := json.loads(line).get("cwd"):
                workdirs.add(Path(cwd))
    root = source.resolve()
    states = [workdir / name for workdir in sorted(workdirs) if workdir.is_relative_to(root)
              for name in sorted(STATE_FILES) if (workdir / name).is_file()]
    catalogs = source / "catalogs"
    if catalogs.is_dir():
        states.extend(sorted(catalogs.glob("*.json")))
    if states:
        paths = {}
        contents = {}
        for path in states:
            data = path.read_bytes()
            key = hashlib.sha256(data).hexdigest()
            paths[path.relative_to(root).as_posix()] = key
            contents.setdefault(key, data.decode("utf-8"))
        (destination / "state.json.gz").write_bytes(gzip.compress(
            (json.dumps({"paths": paths, "contents": contents}, sort_keys=True) + "\n").encode(), mtime=0
        ))
    for path in (source / "provenance.json", source / "summary.json", *extras):
        target = destination / path.resolve().relative_to(root)
        target.parent.mkdir(parents=True, exist_ok=True)
        if path.suffix == ".txt":
            packed(path, target.with_suffix(".txt.gz"))
        else:
            shutil.copyfile(path, target)
    files = sorted(p for p in destination.rglob("*") if p.is_file())
    (destination / MANIFEST).write_text(
        "".join(f"{digest(path)}  {path.relative_to(destination).as_posix()}\n" for path in files), encoding="utf-8"
    )


def verify(root: Path) -> None:
    entries = set()
    for line in (root / MANIFEST).read_text(encoding="utf-8").splitlines():
        expected, sep, relative = line.partition("  ")
        path = PurePosixPath(relative)
        if not sep or not path.parts or path.is_absolute() or ".." in path.parts or path.as_posix() != relative or relative in entries:
            raise ValueError(f"invalid bundle checksum entry: {line!r}")
        actual = root / relative
        if not actual.resolve().is_relative_to(root.resolve()) or digest(actual) != expected:
            raise ValueError(f"bundle checksum mismatch: {relative}")
        entries.add(relative)
    if not set(REQUIRED) <= entries or entries != {
        path.relative_to(root).as_posix() for path in root.rglob("*") if path.is_file() and path != root / MANIFEST
    }:
        raise ValueError("bundle file inventory does not match checksums")


def records(path: Path) -> Iterator[dict[str, object]]:
    with gzip.open(path, "rt", encoding="utf-8") as report:
        for line in report:
            yield json.loads(line)


type Score = Callable[..., Mapping[str, object]]


def replay(root: Path, score: Score) -> dict[str, object]:
    verify(root)
    provenance = json.loads((root / "provenance.json").read_bytes())
    historical = "comparison_kind" not in provenance
    version = provenance.get("summary_version", 1)
    if version not in (1, 2, 3, 4, 5):
        raise ValueError("unsupported summary format")
    xsh = version >= 3
    commands: dict[str, dict[str, object]] = provenance["commands"]
    selection = provenance.get("selection", commands)
    if commands.keys() != selection.keys():
        raise ValueError("bundle commands differ from its workload selection")
    reconcile_rows = commands.keys() & reconcile_workload.ROWS.keys()
    if xsh:
        identity = provenance["xsh"]
        application = identity["application"]
        checkout = Path(application["checkout"])
        place = module_layout(application["closure"])
        install_rows = commands.keys() & INSTALLS.keys()
        if install_rows and (
            version < 4 or application.get("install_closure", {}).keys()
            != {place(path).as_posix() for path in (V4_INSTALL_CLOSURE if version == 4 else INSTALL_CLOSURE)}
        ):
            raise ValueError("missing raw XSH installation source closure")
        if reconcile_rows and (
            version < 4 or application.get("reconcile_closure", {}).keys() != {place(path).as_posix() for path in reconcile_workload.CLOSURE}
        ):
            raise ValueError("missing raw XSH reconciliation source closure")
        if provenance.get("comparison_kind") != "xsh-raw" or not commands:
            raise ValueError("raw XSH bundle has the wrong comparison kind or empty selection")
        for name, lanes in commands.items():
            if name not in XSH_SUPPORTED or lanes.keys() != set(xsh_lanes(name)):
                raise ValueError(f"unsupported raw XSH selection or wrong lane set: {name}")
            recorded = lanes["xsh"]["argv"]
            if name in reconcile_rows:
                prefix = [*reconcile_workload.SESSION_PREFIX, identity["executable"], str(checkout / place(reconcile_workload.ENTRY)), "--"]
            elif name in toolset_workloads.ROWS and name != toolset_workloads.LARGE_ROW and "tools" in recorded:
                # Bundles recorded before the launcher had narrow entries ran everything through install.xsh.
                narrow = toolset_workloads.xsh_argv(identity["executable"], checkout / place(XSH), tuple(recorded[recorded.index("tools"):]))
                legacy = [identity["executable"], str(checkout / place(XSH / "install.xsh")), "--"]
                prefix = legacy if recorded[:3] == legacy else list(narrow)
            else:
                if name in reconcile_workload.NOOP_ROWS:
                    entry = checkout / place(reconcile_workload.ENTRY)
                elif name in install_rows or name == toolset_workloads.LARGE_ROW:
                    entry = checkout / INSTALL_ADAPTER
                else:
                    entry = checkout / place(ENTRY)
                prefix = [identity["executable"], str(entry), "--"]
            if recorded[:len(prefix)] != prefix:
                raise ValueError(f"wrong XSH source or executable: {name}")
    failed: set[str] = set()
    admitted = set()
    for row in records(root / "controls.jsonl.gz"):
        if "failure" in row:
            control = row["control"]
            if not isinstance(control, str):
                raise ValueError("expected a named control in the bundle")
            failed.add(control)
        elif xsh and row.get("lane") == "xsh":
            control = row["control"]
            outcome = row["outcome"]
            if version >= 4 and not (isinstance(outcome, dict) and "launch" in outcome):
                continue
            allowed = commands.keys() if version == 3 else {"ready-one", "xsh-source-admission"}
            if install_rows:
                allowed |= {"xsh-install-admission"}
            if reconcile_rows:
                allowed |= {"xsh-reconcile-admission"}
            if (not isinstance(control, str) or control not in allowed or control in admitted
                    or row.get("status") != 0 or "process_failure" in row or "cleanup_failure" in row):
                raise ValueError("invalid raw XSH admission control")
            expected_exec = [identity["executable"], "/bin/sh", provenance["probe"]["argv"][-2]]
            expected_sources = application["closure"]
            if control == "xsh-install-admission":
                expected_exec = [identity["executable"]]
                expected_sources = application["install_closure"]
            if control == "xsh-reconcile-admission":
                expected_exec = [identity["executable"]]
                expected_sources = application["reconcile_closure"]
            expected_launch: dict[str, object] = {"sources": expected_sources, "exec": expected_exec}
            if str(identity["runtime"].get("target", "")).endswith("-apple-darwin"):
                expected_launch.update(exec=expected_exec[:2], observer="dyld-interpose", unobserved=DARWIN_UNOBSERVED)
            if (not isinstance(outcome, dict) or (control != "xsh-install-admission" and outcome.get("forged_success") != "rejected")
                    or outcome.get("launch") != expected_launch):
                raise ValueError("raw XSH admission disagrees with the recorded source or executable")
            admitted.add(control)
    required_admission = {"ready-one" if "ready-one" in commands else "xsh-source-admission"} if version >= 4 else commands.keys()
    if xsh and install_rows:
        required_admission |= {"xsh-install-admission"}
    if xsh and reconcile_rows:
        required_admission |= {"xsh-reconcile-admission"}
    if xsh and admitted != required_admission - failed:
        raise ValueError("missing raw XSH admission control")
    groups: dict[str, dict[int, dict[str, int]]] = {name: {} for name in commands}
    usages: dict[str, dict[int, dict[str, Usage]]] = {name: {} for name in commands}
    measured_usage = "resource_usage" in provenance
    broken = set()
    unsafe_after = set()
    for row in records(root / "samples.jsonl.gz"):
        name, block, lane, elapsed = row["workload"], row["block"], row["lane"], row["elapsed_ns"]
        if (not isinstance(name, str) or not isinstance(lane, str) or type(block) is not int
                or type(elapsed) is not int or name not in groups or lane not in commands.get(name, {})
                or block not in range(-provenance["warmups"], provenance["samples"]) or row["warmup"] is not (block < 0)):
            raise ValueError(f"unexpected observation identity: {name}, {block}, {lane}")
        seen = groups[name].setdefault(block, {})
        if lane in seen or row["position"] != len(seen):
            raise ValueError(f"duplicate or out-of-order lane: {name}, {block}, {lane}")
        seen[lane] = elapsed
        if measured_usage and "usage" in row:
            usages[name].setdefault(block, {})[lane] = resources.decode(row["usage"])
        validation = row.get("validation")
        if (row["status"] != 0 or elapsed <= 0 or "process_failure" in row or "cleanup_failure" in row
                or (not historical and (not isinstance(validation, dict) or "outcome" not in validation
                                        or "failure" in validation))):
            broken.add(name)
        if "cleanup_failure" in row:
            unsafe_after.add(name)

    workloads: dict[str, Mapping[str, object]] = {}
    shared_failure = bool(failed - selection.keys())
    gate = provenance.get("perf_gate")
    host_status = gate.get("status") if gate else None
    unsafe = False
    for name, blocks in groups.items():
        if shared_failure or name in failed or unsafe:
            workloads[name] = {"target": "incomplete"}
            continue
        if provenance["controls_only"]:
            if blocks:
                raise ValueError(f"controls-only bundle includes timed observations: {name}")
            workloads[name] = {"target": "not measured"}
            continue
        expected = commands.get(name, {})
        all_blocks = range(-provenance["warmups"], provenance["samples"])
        if name in broken or blocks.keys() != set(all_blocks) or any(blocks[b].keys() != expected.keys() for b in all_blocks):
            failed.add(name)
            workloads[name] = {"target": "incomplete"}
            unsafe |= name in unsafe_after
            continue
        samples = [blocks[index] for index in range(provenance["samples"])]
        exploratory = provenance["samples"] < 30 or provenance["warmups"] < 3
        stats = dict(score(name, samples, exploratory=exploratory, legacy=version == 1, **({"xsh": True} if xsh else {})))
        if measured_usage:
            consumed = [usages[name].get(index, {}) for index in range(provenance["samples"])]
            if any(lanes.keys() != expected.keys() for lanes in consumed):
                raise ValueError(f"missing lane resource usage: {name}")
            stats["resources"] = resources.summarize(consumed, decided=not exploratory)
        override = ("inconclusive" if host_status == "busy" else "exploratory"
                    if host_status == "unavailable" or provenance.get("comparison_kind") == "A/A"
                    or provenance.get("tier") == "change" else None)
        if override is not None:
            stats["target"] = override
            if isinstance(candidate := stats.get("candidate_vs_mise"), dict):
                candidate["target"] = override
            if "candidate_vs_baseline_outcome" in stats:
                stats["candidate_vs_baseline_outcome"] = "inconclusive"
            for comparison in ("xsh_over_buildlib", "xsh_over_mise"):
                if isinstance(raw := stats.get(comparison), dict):
                    raw["outcome"] = "inconclusive"
            if isinstance(consumed := stats.get("resources"), dict) and "cpu_candidate_over_baseline" in consumed:
                consumed["cpu_candidate_over_baseline"]["outcome"] = "inconclusive"
        workloads[name] = stats
    result: dict[str, object] = {"workloads": workloads, "failed_controls": sorted(failed)}
    if not historical:
        result.update(comparison_kind=provenance["comparison_kind"], perf_gate=gate, skipped=provenance["skipped"])
    saved = json.loads((root / "summary.json").read_bytes())
    canonical = json.loads(json.dumps(result))
    if canonical != saved:
        changed = [name for name, row in workloads.items()
                   if json.loads(json.dumps(row)) != saved.get("workloads", {}).get(name)]
        raise ValueError(f"replayed summary differs from saved summary: {', '.join(changed) or 'run metadata'}")
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", type=Path, help="completed shootout result directory")
    parser.add_argument("bundle", type=Path, help="new directory for retained evidence")
    args = parser.parse_args()
    try:
        retain(args.run, args.bundle)
    except (OSError, ValueError) as error:
        sys.stderr.write(f"shootout retention: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

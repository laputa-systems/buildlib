"""Reproduce the beat-mise campaign on this host: acquire the pinned contenders, measure, and judge each gate.

Acquisition happens before any measurement and is the only step that uses the network. The shootout
then runs inside its offline guard. Re-running reuses verified downloads under .work/campaign.
"""

import argparse
import hashlib
import json
import os
import platform
import statistics
import subprocess
import sys
import tempfile
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from resources import ci95
from shootout import MISE_DIGESTS, MISE_TAG
from workloads import sha256
from xsh_product import PYTHON_REFERENCE, ROOT

STATE = ROOT / ".work" / "campaign"


@dataclass(frozen=True)
class Gate:
    target: str
    rows: tuple[str, ...]
    reference: str | None
    limit: float
    requirement: str


GATES = (
    Gate("1 warm resolution and cache hits", ("toolset-resolve", "toolset-install-warm", "installed-cache-hit"),
         "mise", 0.5, "XSH/mise <= 0.5"),
    Gate("2 fresh single check", ("ready-one",), "mise", 0.5, "XSH/mise <= 0.5"),
    Gate("3 CI cache key", ("cache-key",), None, 5.0, "XSH median < 5 ms"),
    Gate("4 no-op reconciliation", ("reconcile-noop-j1", "reconcile-noop-j4"), "buildlib", 0.5, "XSH/Python <= 0.5"),
    Gate("5 serial graphs", ("ready-chain-16", "ready-independent-16-j1", "ready-layered-j1"), "mise", 1.0,
         "XSH/mise <= 1.0"),
    Gate("5 parallel graphs", ("ready-independent-16-j4", "ready-diamond", "ready-layered-j4"), "mise", 0.8,
         "XSH/mise <= 0.8"),
    Gate("6 large install", ("large-install", "local-fixture-install-1mib"), "buildlib", 1.0, "XSH/Python <= 1.0"),
)
WORKLOADS = tuple(row for gate in GATES for row in gate.rows)


def emit(text: str) -> None:
    sys.stdout.write(f"{text}\n")


def target() -> tuple[str, str]:
    machine = {"aarch64": "arm64", "arm64": "arm64", "x86_64": "x64"}[platform.machine()]
    if platform.system() == "Darwin":
        return "aarch64-apple-darwin", f"macos-{machine}"
    triple = {"arm64": "aarch64", "x64": "x86_64"}[machine]
    musl = Path(f"/lib/ld-musl-{triple}.so.1").exists()
    return f"{triple}-unknown-linux-musl", f"linux-{machine}{'-musl' if musl else ''}"


def download(url: str, destination: Path, digest: str) -> Path:
    if destination.is_file() and sha256(destination) == digest:
        return destination
    destination.parent.mkdir(parents=True, exist_ok=True)
    request = urllib.request.Request(url, headers={"User-Agent": "laputa-buildlib-benchmark"})
    with urllib.request.urlopen(request, timeout=300) as response:
        data = response.read()
    actual = hashlib.sha256(data).hexdigest()
    if actual != digest:
        raise ValueError(f"{url}: sha256 {actual}, expected {digest}")
    with tempfile.NamedTemporaryFile(dir=destination.parent, delete=False) as stream:
        pending = Path(stream.name)
        stream.write(data)
    pending.chmod(0o755)
    pending.replace(destination)
    return destination


def runtime() -> tuple[Path, Path]:
    """Acquire the xsh the setup action ships, plus its xsht, and record their provenance."""
    triple, _ = target()
    rows = [line.split() for line in (ROOT / "bootstrap/xsh-runtime.lock").read_text().splitlines() if line]
    (_, url, _, digest, source), = (row for row in rows if row[0] == triple)
    xsh = download(url, STATE / "xsh", digest)
    xsht_url = url.replace("/xsh-release-", "/xsht-release-")
    request = urllib.request.Request(f"{xsht_url}.sha256", headers={"User-Agent": "laputa-buildlib-benchmark"})
    with urllib.request.urlopen(request, timeout=60) as response:
        xsht_digest = response.read().decode().split()[0]
    xsht = download(xsht_url, STATE / "xsht", xsht_digest)
    provenance = STATE / "runtime.json"
    provenance.write_text(json.dumps({
        "source": source, "build": f"release asset {url.rsplit('/', 1)[1]}", "target": triple,
        "linkage": "dynamic libSystem" if triple.endswith("darwin") else "static-pie", "patch": None,
        "sha256": {"xsh": digest, "xsht": sha256(xsht)},
    }, indent=2) + "\n")
    return xsh, provenance


def mise() -> Path:
    _, asset = target()
    name = f"mise-{MISE_TAG}-{asset}"
    url = f"https://github.com/jdx/mise/releases/download/{MISE_TAG}/{name}"
    return download(url, STATE / name, MISE_DIGESTS[asset])


def python_reference() -> Path:
    checkout = STATE / "python-reference"
    if not checkout.is_dir():
        subprocess.run(["git", "worktree", "add", "--detach", str(checkout), PYTHON_REFERENCE], cwd=ROOT, check=True)
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=checkout, text=True).strip()
    if head != PYTHON_REFERENCE:
        raise ValueError(f"{checkout} is at {head}, expected {PYTHON_REFERENCE}; remove it and rerun")
    return checkout


def measure(tier: str, workloads: str) -> int:
    xsh, provenance = runtime()
    reference = python_reference()
    triple, _ = target()
    arguments = [
        sys.executable, str(ROOT / "benchmarks/shootout.py"), "--source", str(reference), "--xsh", str(xsh),
        "--xsh-source", str(ROOT), "--xsh-provenance", str(provenance), "--mise", str(mise()),
        "--python-provenance", f"{platform.python_implementation()} {platform.python_version()} {sys.executable}",
        "--host-details", f"{platform.platform()} {triple} {os.cpu_count()} logical CPUs",
        "--tier", tier, "--workloads", workloads,
    ]
    before = set((ROOT / ".work").glob("shootout-*"))
    status = subprocess.run(arguments, env={**os.environ, "PYTHONPATH": str(ROOT / "src")}, check=False).returncode
    runs = [path for path in set((ROOT / ".work").glob("shootout-*")) - before if (path / "summary.json").is_file()]
    if status or len(runs) != 1:
        emit(f"shootout failed with exit {status}")
        return status or 1
    report(runs[0])
    if platform.system() != "Linux":
        emit("7 warm offline setup: not run (the trace needs Linux strace and unshare)")
        return 0
    emit("7 warm offline setup trace:")
    sys.stdout.flush()
    return subprocess.run([sys.executable, str(ROOT / "benchmarks/offline_setup.py"), "--xsh", str(xsh)],
                          env={**os.environ, "PYTHONPATH": str(ROOT / "src")}, check=False).returncode


def paired_cpu(samples: list[dict], workload: str, reference: str) -> float | None:
    blocks: dict[int, dict[str, int]] = {}
    for row in samples:
        if row["workload"] == workload and not row["warmup"] and "usage" in row:
            blocks.setdefault(row["block"], {})[row["lane"]] = row["usage"]["user_ns"] + row["usage"]["system_ns"]
    ratios = [block["xsh"] / block[reference] for block in blocks.values() if block.get(reference) and "xsh" in block]
    return statistics.median(ratios) if ratios else None


def verdict(low: float, high: float, limit: float) -> str:
    return "met" if high <= limit else "unmet" if low > limit else "inconclusive"


def report(run: Path) -> None:
    summary = json.loads((run / "summary.json").read_text())
    samples = [json.loads(line) for line in (run / "samples.jsonl").read_text().splitlines()]
    rows = summary["workloads"]
    host = summary["perf_gate"] or {}
    emit(f"Run {run.name}; host check: {host.get('status', 'unknown')}. Ratios are paired medians [95% CI].")
    emit("| Gate | Workload | XSH ms | Python ms | mise ms | Requirement | Wall ratio [95% CI] | CPU ratio | Verdict |")
    emit("| --- | --- | ---: | ---: | ---: | --- | --- | ---: | --- |")
    for gate in GATES:
        for name in gate.rows:
            row = rows.get(name)
            if row is None or "lanes" not in row:
                emit(f"| {gate.target} | `{name}` | | | | {gate.requirement} | | | not measured |")
                continue
            lanes = row["lanes"]
            times = [f"{lanes[lane]['median_ms']:.1f}" if lane in lanes else "—" for lane in ("xsh", "buildlib", "mise")]
            if gate.reference is None:
                durations = [sample["elapsed_ns"] / 1e6 for sample in samples
                             if sample["workload"] == name and sample["lane"] == "xsh" and not sample["warmup"]]
                low, high = ci95(durations)
                ratio = f"{statistics.median(durations):.2f} ms [{low:.2f}, {high:.2f}]"
                cpu = None
            else:
                stats = row[f"xsh_over_{gate.reference}"]
                low, high = stats["ci95"]
                ratio = f"{stats['median']:.3f} [{low:.3f}, {high:.3f}]"
                cpu = paired_cpu(samples, name, gate.reference)
            emit(f"| {gate.target} | `{name}` | {times[0]} | {times[1]} | {times[2]} | {gate.requirement} | {ratio} | "
                 f"{'—' if cpu is None else f'{cpu:.3f}'} | {verdict(low, high, gate.limit)} |")
    for line in (run / "controls.jsonl").read_text().splitlines():
        control = json.loads(line)
        outcome = control.get("outcome")
        if isinstance(outcome, dict) and "peak_rss_bytes" in outcome:
            emit(f"{control['control']} {control['lane']}: {outcome['peak_rss_bytes'] / 2**20:.1f} MiB")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tier", choices=("edit", "change", "scenario"), default="scenario")
    parser.add_argument("--workloads", default=",".join(WORKLOADS), help="subset of the campaign rows")
    parser.add_argument("--report", type=Path, metavar="RUN", help="print the gate table of a finished run")
    args = parser.parse_args()
    if args.report is not None:
        report(args.report)
        return 0
    return measure(args.tier, args.workloads)


if __name__ == "__main__":
    sys.exit(main())

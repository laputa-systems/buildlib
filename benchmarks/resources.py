"""Summarize per-sample lane resource usage and gate paired candidate regressions."""

import math
import random
import statistics
from collections.abc import Mapping, Sequence
from typing import NotRequired, TypedDict

from lane_process import Usage
from workloads import MATRIX_SEED

REGRESSION_MARGIN = 1.10


class LaneResources(TypedDict):
    cpu_median_ms: float
    cpu_p95_ms: float
    maxrss_median_bytes: int
    maxrss_max_bytes: int
    inblock_median: float
    oublock_median: float


class PairedCpu(TypedDict):
    median: float
    ci95: tuple[float, float]
    outcome: str


class Resources(TypedDict):
    lanes: dict[str, LaneResources]
    cpu_candidate_over_baseline: NotRequired[PairedCpu]


def decode(value: object) -> Usage:
    """Validate one retained sample's usage record."""
    if not isinstance(value, dict) or value.keys() != Usage.__required_keys__ or any(
        type(field) is not int or field < 0 for field in value.values()
    ):
        raise ValueError(f"invalid lane resource usage: {value!r}")
    return {"user_ns": value["user_ns"], "system_ns": value["system_ns"], "maxrss_bytes": value["maxrss_bytes"],
            "inblock": value["inblock"], "oublock": value["oublock"]}


def cpu_ns(sample: Usage) -> int:
    return sample["user_ns"] + sample["system_ns"]


def ci95(ratios: list[float]) -> tuple[float, float]:
    rng = random.Random(MATRIX_SEED)
    boot = sorted(statistics.median(rng.choices(ratios, k=len(ratios))) for _ in range(10_000))
    return boot[249], boot[9749]


def lane(samples: Sequence[Usage]) -> LaneResources:
    cpu = sorted(cpu_ns(sample) for sample in samples)
    rss = [sample["maxrss_bytes"] for sample in samples]
    return {
        "cpu_median_ms": statistics.median(cpu) / 1e6,
        "cpu_p95_ms": cpu[math.ceil(0.95 * len(cpu)) - 1] / 1e6,
        "maxrss_median_bytes": round(statistics.median(rss)),
        "maxrss_max_bytes": max(rss),
        "inblock_median": statistics.median(sample["inblock"] for sample in samples),
        "oublock_median": statistics.median(sample["oublock"] for sample in samples),
    }


def summarize(pairs: Sequence[Mapping[str, Usage]], *, decided: bool) -> Resources:
    """Per-lane CPU, peak RSS and block I/O; paired candidate/buildlib CPU when both lanes ran.

    An undecided run (exploratory tier, busy or unavailable host, A/A) keeps the ratio but reports
    its outcome as inconclusive, matching the elapsed-time comparison.
    """
    result: Resources = {"lanes": {name: lane([pair[name] for pair in pairs]) for name in sorted(pairs[0])}}
    if {"buildlib", "candidate"} <= pairs[0].keys():
        ratios = [cpu_ns(pair["candidate"]) / max(cpu_ns(pair["buildlib"]), 1) for pair in pairs]
        lo, hi = ci95(ratios)
        outcome = ("improvement" if hi < 1 else "regression" if lo > 1 else "inconclusive") if decided else "inconclusive"
        result["cpu_candidate_over_baseline"] = {"median": statistics.median(ratios), "ci95": (lo, hi), "outcome": outcome}
    return result


def regressions(workloads: Mapping[str, Mapping[str, object]], margin: float = REGRESSION_MARGIN) -> list[str]:
    """Rows whose candidate is slower than baseline beyond the paired spread and the margin."""
    found = []
    for name, row in workloads.items():
        elapsed = row.get("median_paired_candidate_over_baseline")
        if row.get("candidate_vs_baseline_outcome") == "regression" and isinstance(elapsed, float) and elapsed > margin:
            found.append(f"{name}: elapsed")
        resources = row.get("resources")
        cpu = resources.get("cpu_candidate_over_baseline") if isinstance(resources, Mapping) else None
        if isinstance(cpu, Mapping) and cpu["outcome"] == "regression" and cpu["median"] > margin:
            found.append(f"{name}: cpu")
    return found

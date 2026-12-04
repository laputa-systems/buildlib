"""Small pre/post host contention check; missing telemetry cannot qualify a run."""

import math
import os
import subprocess
from pathlib import Path

MAX_LOAD_PER_CPU = 0.7


def linux_quota() -> float | None:
    root = Path("/sys/fs/cgroup")
    relative = next(line.split(":", 2)[2] for line in Path("/proc/self/cgroup").read_text().splitlines()
                    if line.startswith("0::"))
    group = root / relative.lstrip("/")
    quotas = []
    for directory in (group, *group.parents):
        if not directory.is_relative_to(root):
            break
        path = directory / "cpu.max"
        if path.is_file():
            amount, period = path.read_text().split()
            if amount != "max":
                quotas.append(int(amount) / int(period))
    return min(quotas, default=None)


def observe(platform: str, adapter: str | None, *, after: bool = False) -> dict[str, object]:
    if adapter is not None:
        try:
            result = subprocess.run([adapter, *(("-1",) if after else ())], timeout=15, check=False)
            status = {0: "valid", 75: "busy"}.get(result.returncode, "unavailable")
            return {"method": "optional adapter", "path": adapter, "status": status, "exit": result.returncode}
        except (OSError, subprocess.SubprocessError) as error:
            return {"method": "optional adapter", "path": adapter, "status": "unavailable", "reason": str(error)}
    reading: dict[str, object] = {"method": "one-minute load / allocated CPUs", "max_load_per_cpu": MAX_LOAD_PER_CPU}
    try:
        available = os.process_cpu_count()
        load, _, _ = os.getloadavg()
        if available is None or available < 1 or not math.isfinite(load) or load < 0:
            raise ValueError("invalid CPU allocation or load")
        quota = linux_quota() if platform == "linux" else None
        allocation = min(available, quota) if quota is not None else available
        if allocation <= 0:
            raise ValueError("invalid CPU quota")
        reading.update(load_1m=load, visible_cpus=available, quota_cpus=quota, allocated_cpus=allocation,
                       status="busy" if load / allocation > MAX_LOAD_PER_CPU else "valid")
    except (OSError, ValueError, StopIteration, ZeroDivisionError) as error:
        reading.update(status="unavailable", reason=str(error) or "missing cgroup v2 CPU allocation")
    return reading

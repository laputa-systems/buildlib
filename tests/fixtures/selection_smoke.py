from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STALE = "stale-cache-entry"


def _paths() -> tuple[Path, Path]:
    cache = Path(os.environ["RUNNER_TEMP"]) / "laputa-tools"
    return cache, cache / "selected.json"


def _runner_copy(names: list[str], cache: Path) -> Path | None:
    for name in names:
        for directory in os.environ["PATH"].split(os.pathsep):
            candidate = Path(directory, name)
            if directory and not Path(directory).is_relative_to(cache) and candidate.is_file() and os.access(candidate, os.X_OK):
                return candidate
    return None


def check(lock: Path, selected: list[str]) -> None:
    cache, receipt = _paths()
    recorded = json.loads(receipt.read_text(encoding="utf-8"))["tools"]
    if sorted(recorded) != sorted(selected):
        raise SystemExit(f"the receipt records {sorted(recorded)}, but setup selected {sorted(selected)}")
    locked = json.loads(lock.read_text(encoding="utf-8"))["tools"]
    names: list[str] = []
    for tool in selected:
        record = recorded[tool]
        if (record["tag"], record["version"]) != (locked[tool]["tag"], locked[tool]["version"]):
            raise SystemExit(f"{tool}: the receipt records {record['tag']} {record['version']!r}, not the lock's release")
        for name, location in record["programs"].items():
            found = shutil.which(name)
            if found != location or not Path(location).is_relative_to(cache):
                raise SystemExit(f"{tool}: PATH selects {found}, the receipt records {location}")
            names.append(name)
    shadow = _runner_copy(names, cache)
    origin = "runner-installed"
    if shadow is None:
        shadow = Path(tempfile.mkdtemp(dir=os.environ["RUNNER_TEMP"])) / names[0]
        shadow.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        shadow.chmod(0o755)
        origin = "planted"
    before = receipt.read_bytes()
    environment = dict(os.environ, PATH=f"{shadow.parent}{os.pathsep}{os.environ['PATH']}")
    command = [str(ROOT / "setup" / "buildlib"), "tools", "receipt", *selected, "--lock", str(lock),
               "--cache", str(cache), "--receipt", str(receipt)]
    result = subprocess.run(command, env=environment, capture_output=True, text=True, check=False)
    if result.returncode != 1 or f"PATH selects {shadow.parent}{os.sep}" not in result.stderr:
        raise SystemExit(f"setup accepted the {origin} {shadow} ahead of the locked tools: {result}")
    if receipt.read_bytes() != before:
        raise SystemExit("a refused selection changed the receipt")
    sys.stdout.write(f"refused the {origin} {shadow}: {result.stderr}")


def plant_stale() -> None:
    _, receipt = _paths()
    document = json.loads(receipt.read_text(encoding="utf-8"))
    document["tools"][STALE] = {"tag": STALE, "version": "", "programs": {STALE: f"/{STALE}/{STALE}"}}
    receipt.write_text(json.dumps(document), encoding="utf-8")


def main() -> None:
    parser = argparse.ArgumentParser(description="Check the setup action's selection receipt on a GitHub runner.")
    parser.add_argument("phase", choices=("check", "plant-stale"))
    phase = parser.parse_args().phase
    if phase == "check":
        check(Path(os.environ["SMOKE_LOCK"]), os.environ["SMOKE_TOOLS"].split())
    else:
        plant_stale()


if __name__ == "__main__":
    main()

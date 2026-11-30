from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
from pathlib import Path


def _local_hits() -> int:
    result = subprocess.check_output(["kache", "stats", "--json"])
    hits = json.loads(result)["local_hits"]
    if type(hits) is not int:
        raise ValueError(f"expected the Kache hit counter to be an integer, found {hits!r}")
    return hits


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("phase", choices=("compile", "clean", "verify"))
    phase = parser.parse_args().phase
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    fixture = runner_temp / "kache-fixture"
    target = os.environ["KACHE_TEST_TARGET"]
    command = ["cargo", "test", "--offline", "--target", target]
    if phase == "compile":
        (fixture / "src").mkdir(parents=True)
        (fixture / "Cargo.toml").write_text(
            '[package]\nname = "kache_probe"\nversion = "0.1.0"\nedition = "2021"\n',
            encoding="utf-8",
        )
        (fixture / "src" / "lib.rs").write_text(
            "pub fn answer() -> u32 { 42 }\n"
            "#[test]\n"
            "fn computes_answer() { assert_eq!(answer(), 42); }\n",
            encoding="utf-8",
        )
        subprocess.run(command, cwd=fixture, check=True)
    elif phase == "clean":
        Path(os.environ["KACHE_CACHE_DIR"]).rename(runner_temp / "kache-store-first")
        subprocess.run(["cargo", "clean"], cwd=fixture, check=True)
    else:
        if os.environ["CACHE_HIT"] != "true":
            raise SystemExit("GitHub Actions did not restore the exact Kache cache key")
        before = _local_hits()
        subprocess.run(command, cwd=fixture, check=True)
        after = _local_hits()
        if after <= before:
            raise SystemExit(f"no compiler hit after cache restore ({before} → {after})")
        sys.stdout.write(f"Kache local hits increased from {before} to {after}\n")


if __name__ == "__main__":
    main()

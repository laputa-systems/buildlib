"""Run pinned native and differential tests for the implemented spike areas."""

import argparse
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

import xsh_product
from workloads import Project


def compare_pilot(xsh: Path, directory: Path, env: dict[str, str]) -> None:
    root = xsh_product.ROOT
    project = Project(directory / "project", "xsh", None, root, Path("/bin/true"))
    for program in (
        'test "$PILOT_SELECTED" = "exact bytes" && test "$PWD" = "$1" && ! read line',
        "printf hidden; printf hidden >&2; exit 7",
    ):
        argv = ["/bin/sh", "-c", program, "check", str(project.root)]
        project.config.write_text(
            '[project]\njobs = 1\n[project.env]\nPILOT_SELECTED = "exact bytes"\n'
            '[profiles.alternate]\nchecks = ["different"]\n[checks.different]\n'
            f"command = {json.dumps(argv)}\nneeds = []\ntimeout = 3\n"
        )
        args = ["check", "alternate", "--json"]
        commands = ([sys.executable, "-m", "buildlib", *args],
                    [str(xsh), str(root / xsh_product.ENTRY), "--", *args])
        results = []
        for command in commands:
            result = subprocess.run(command, cwd=project.root, env=env | project.env,
                                    capture_output=True, timeout=15, check=False)
            if result.stderr:
                raise ValueError(f"{command[0]}: {result.stderr.decode(errors='replace')}")
            report = json.loads(result.stdout)
            del report["observed_at"]
            for row in report["results"]:
                del row["duration_seconds"]
            results.append((result.returncode, report))
        if results[0] != results[1]:
            raise ValueError(f"pilot differential mismatch: {results!r}")
        project.check_leftovers()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xsh", required=True, type=Path)
    parser.add_argument("--xsht", required=True, type=Path)
    parser.add_argument("--provenance", required=True, type=Path)
    parser.add_argument("--area", choices=("pilot", "readiness", "install", "reconcile", "all"), required=True)
    args = parser.parse_args()
    try:
        if args.area != "pilot":
            raise ValueError(f"XSH area {args.area!r} includes required cases not implemented by X0")
        xsh = args.xsh.resolve(strict=True)
        xsht = args.xsht.resolve(strict=True)
        xsh_product.runtime_identity(xsh, args.provenance)
        xsh_product.runtime_identity(xsht, args.provenance, tool="xsht")
        root = xsh_product.ROOT
        env = {**os.environ, "PYTHONPATH": str(root / "src"), "XSH_BIN": str(xsh)}
        env.pop("XSH_MODULE_PATH", None)
        commands = ([xsht, "check", "buildlib.xsh", "readiness_test.xsh"],
                    [xsht, "test", "--exact-id", "./readiness_test.xsh::test_buildlib_pilot_reads_and_executes_configuration"])
        for command in commands:
            subprocess.run(command, cwd=root / "xsh", env=env, timeout=60, check=True)
        temporary = root / ".work/tmp"
        temporary.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="xsh-check-", dir=temporary) as directory:
            compare_pilot(xsh, Path(directory), env)
        sys.stdout.write("XSH pilot differential checks passed (2 cases)\n")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.stderr.write(f"test-xsh: {error}\n")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

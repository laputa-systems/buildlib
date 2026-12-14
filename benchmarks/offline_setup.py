"""Trace a warm, offline run of the setup action's XSH steps and reject Python, uv or network use.

Linux only: needs `unshare` with user and network namespaces, and `strace`.
"""

import argparse
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from toolset_workloads import TOOL_SET, lock_document, tool_archives
from workloads import sha256
from xsh_product import INSTALL_ADAPTER, ROOT, XSH

FORBIDDEN_PROGRAM = re.compile(r"^(python[0-9.]*|uvx?|curl|wget)$")
EXEC = re.compile(r'\bexecve(?:at)?\((?:[^,"]*, )?"([^"]+)".*\) = 0$')
INTERNET = re.compile(r"\bconnect\(.*sa_family=AF_INET6?\b")
# The setup action's steps after the runner inputs are resolved (setup/action.yml).
STEPS = """
set -eu
run=$1 lock=$2 cache=$3 receipt=$4
shift 4
"$run" tools cache-key --lock "$lock" "$@" >/dev/null
directories=$("$run" tools install "$@" --lock "$lock" --cache "$cache")
for directory in $directories; do PATH=$directory:$PATH; done
export PATH
"$run" tools receipt "$@" --lock "$lock" --cache "$cache" --receipt "$receipt"
"""


def run(runtime: Path, workspace: Path) -> tuple[list[str], list[str]]:
    probe = workspace / "program"
    probe.write_text("#!/bin/sh\nexit 0\n")
    probe.chmod(0o755)
    archives = tool_archives(workspace / "fixtures", probe)
    lock = workspace / "tools.lock.json"
    lock.write_text(lock_document(archives))
    cache = workspace / "tools"
    home = workspace / "home"
    runner = workspace / "runner"
    seeded = runner / "buildlib-xsh"
    for directory in (home, runner, seeded):
        directory.mkdir(mode=0o700)
    shutil.copyfile(runtime, seeded / sha256(runtime))
    (seeded / sha256(runtime)).chmod(0o700)
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "HOME": str(home), "RUNNER_TEMP": str(runner),
           "XSH_MODULE_PATH": str(ROOT / XSH),
           "TMPDIR": str(runner), "BUILDLIB_EXECUTOR": "xsh"}
    pairs = [value for item in archives for value in (item.url, str(item.path))]
    subprocess.run([str(runtime), str(ROOT / INSTALL_ADAPTER), "--", *pairs, "tools", "install", *TOOL_SET,
                    "--lock", str(lock), "--cache", str(cache)], env=env, check=True, stdout=subprocess.DEVNULL)
    trace = workspace / "trace.txt"
    subprocess.run(
        ["unshare", "--user", "--map-root-user", "--net", "--", "strace", "-f", "-qq", "-s", "512",
         "-e", "trace=execve,execveat,connect", "-o", str(trace), "/bin/sh", "-c", STEPS, "setup",
         str(ROOT / "setup/run"), str(lock), str(cache), str(runner / "selected.json"), *TOOL_SET],
        env=env, check=True, stdout=subprocess.DEVNULL,
    )
    programs, connections = [], []
    for line in trace.read_text().splitlines():
        if match := EXEC.search(line):
            programs.append(match[1])
        if INTERNET.search(line):
            connections.append(line)
    return programs, connections


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xsh", type=Path, required=True, help="the runtime pinned in bootstrap/xsh-runtime.lock")
    args = parser.parse_args()
    work = ROOT / ".work"
    work.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="offline-setup-", dir=work) as scratch:
        programs, connections = run(args.xsh.resolve(strict=True), Path(scratch))
    forbidden = [program for program in programs if FORBIDDEN_PROGRAM.match(Path(program).name)]
    for program in sorted({Path(program).name for program in programs}):
        sys.stdout.write(f"exec {program}\n")
    sys.stdout.write(f"execve calls: {len(programs)}; forbidden programs: {len(forbidden)}; "
                     f"internet connections: {len(connections)}\n")
    for line in (*forbidden, *connections):
        sys.stdout.write(f"violation: {line}\n")
    if not programs:
        sys.stderr.write("offline setup trace observed no program\n")
        return 1
    return 1 if forbidden or connections else 0


if __name__ == "__main__":
    sys.exit(main())

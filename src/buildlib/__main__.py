"""Command line interface: `python -m buildlib <command>`.

Commands print results on stdout and errors on stderr. Bare invocation prints
help; usage errors exit 2 and runtime failures exit 1.
"""

from __future__ import annotations

import argparse
import json
import os
import signal
import sys
from pathlib import Path

from . import dag, locks, project, targets, tools


def _default_cache() -> Path:
    base = os.environ.get("XDG_CACHE_HOME")
    return Path(base) / "laputa-tools" if base else Path.home() / ".cache" / "laputa-tools"


def _parser() -> tuple[argparse.ArgumentParser, argparse.ArgumentParser]:
    parser = argparse.ArgumentParser(
        prog="buildlib",
        description="Shared helpers for the laputa-systems build repositories.",
    )
    subcommands = parser.add_subparsers(dest="command", metavar="COMMAND")
    tool_parser = subcommands.add_parser("tools", help="install owned tools from pinned releases")
    actions = tool_parser.add_subparsers(dest="action", metavar="ACTION")

    lock = actions.add_parser("lock", help="add or update a tools.lock.json entry from a release")
    lock.add_argument("tool", help="tool name from the buildlib tool table")
    lock.add_argument("--tag", required=True, help="release tag to lock, e.g. release-<sha>")
    lock.add_argument("--lock", default="tools.lock.json", help="lock file path (default: tools.lock.json)")

    install = actions.add_parser("install", help="install tools and print one bin directory per tool")
    install.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
    install.add_argument("--lock", required=True, help="tools.lock.json path")
    install.add_argument("--cache", help="cache directory (default: ~/.cache/laputa-tools)")
    install.add_argument("--target", help="target triple (default: this host)")

    key = actions.add_parser("cache-key", help="print a stable digest of the selected lock entries")
    key.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
    key.add_argument("--lock", required=True, help="tools.lock.json path")
    key.add_argument("--target", help="target triple (default: this host)")
    check = subcommands.add_parser("check", help="check project readiness")
    check.add_argument("profile", help="readiness profile")
    check.add_argument("--json", action="store_true", required=True, help="emit a JSON report")
    execute = subcommands.add_parser("exec", help="execute after readiness checks")
    execute.add_argument("--require", required=True, dest="profile", help="required readiness profile")
    execute.add_argument("argv", nargs=argparse.REMAINDER, help="command after --")
    return parser, tool_parser


def _target_arg(value: str | None) -> str | targets.Target | None:
    return None if value is None else targets.target_for_triple(value)


def main(argv: list[str] | None = None) -> int:
    """Run the CLI; return the process exit code."""
    parser, tool_parser = _parser()
    args = parser.parse_args(argv)
    if args.command is None:
        parser.print_help()
        return 0
    if args.command == "tools" and args.action is None:
        tool_parser.print_help()
        return 0
    try:
        if args.command in ("check", "exec"):
            root = Path.cwd().resolve()
            if args.command == "exec" and (not args.argv or args.argv[0] != "--" or len(args.argv) < 2):
                raise project.ProjectError("exec requires -- followed by a command")
            project.cancelled.clear()
            received: list[int] = []
            def interrupt(signum: int, frame: object) -> None:
                received.append(signum)
                project.cancelled.set()
            previous = {sig: signal.signal(sig, interrupt) for sig in (signal.SIGINT, signal.SIGTERM)}
            try:
                report, env = project.check(root, args.profile, args.command)
            finally:
                for sig, handler in previous.items():
                    signal.signal(sig, handler)
                if received:
                    signal.signal(received[0], signal.SIG_DFL)
                    os.kill(os.getpid(), received[0])
            if args.command == "check" or not report["ready"]:
                print(json.dumps(report))
            if not report["ready"]:
                return 1
            if args.command == "exec":
                os.execvpe(args.argv[1], args.argv[1:], env)
        elif args.action == "lock":
            entry = tools.lock_entry(args.tool, args.tag)
            tools.write_lock(args.lock, entry)
            print(f"locked {entry.tool} {entry.tag} -> {args.lock}")
        elif args.action == "install":
            lock = tools.load_lock(args.lock)
            cache = Path(args.cache) if args.cache else _default_cache()
            target = _target_arg(args.target)
            for tool in args.tools:
                print(tools.install(lock, tool, cache, target=target))
        elif args.action == "cache-key":
            target = _target_arg(args.target)
            print(tools.cache_key(args.lock, args.tools, target=target))
    except (locks.LockError, locks.FetchError, tools.ToolError, targets.UnsupportedTargetError, project.ProjectError, dag.GraphError, OSError) as error:
        print(f"buildlib: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

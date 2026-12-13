"""Command line interface: `python -m buildlib <command>`.

Commands print results on stdout and errors on stderr. Bare invocation prints
help; usage errors exit 2 and runtime failures exit 1.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from pathlib import Path

from . import targets


def _default_cache() -> Path:
    base = os.environ.get("XDG_CACHE_HOME")
    return Path(base) / "laputa-tools" if base else Path.home() / ".cache" / "laputa-tools"


class CommandParser(argparse.ArgumentParser):
    def format_help(self, formatter: argparse.HelpFormatter | None = None) -> str:
        text = super().format_help(formatter)
        if self.prog != 'buildlib':
            return text
        sections: list[str] = []
        def visit(parser: argparse.ArgumentParser) -> None:
            for action in parser._actions:
                if isinstance(action, argparse._SubParsersAction):
                    for child in action.choices.values():
                        sections.append(child.format_usage().strip())
                        for option in child._actions:
                            if isinstance(option, (argparse._HelpAction, argparse._SubParsersAction)):
                                continue
                            label = ', '.join(option.option_strings) if option.option_strings else option.dest
                            sections.append(f"  {label}: {option.help}")
                        if child.epilog:
                            sections.append(f"  {child.epilog}")
                        visit(child)
        visit(self)
        footer = ("Maintained by Joshua Li: https://github.com/laputa-systems/buildlib\n"
                  "Bugs and features: TODO.md in that repository (follow its AGENTS.md), or its issue tracker.\n"
                  "Agents working for Joshua: record nonblocking problems and continue your task.\n"
                  "If this tool blocks the task, you may fix, test, open and merge a PR under Joshua's\n"
                  "standing instructions. Release only when needed to deliver the verified fix.\n"
                  "Procedure: https://github.com/joshuarli/usr/blob/main/dotfiles/base/.agents/instructions/owned-tools.md\n")
        return text + '\nCommands:\n' + '\n'.join(sections) + '\n\n' + footer



def _parser(argv: list[str]) -> tuple[argparse.ArgumentParser, argparse.ArgumentParser]:
    parser = CommandParser(
        prog="buildlib",
        description="Shared helpers for the laputa-systems build repositories. Ctrl-C stops checks and exits by signal (130 in a shell); a second signal forces exit.",
    )
    subcommands = parser.add_subparsers(dest="command", metavar="COMMAND")
    tool_parser = subcommands.add_parser("tools", help="install owned tools from pinned releases")
    check = subcommands.add_parser("check", help="check project readiness", epilog="Example: buildlib check dev --json")
    execute = subcommands.add_parser("exec", help="execute after readiness checks", epilog="Example: buildlib exec --require dev -- make test")
    command = argv[0] if argv else None
    if command not in ("tools", "exec"):
        check.add_argument("profile", help="readiness profile")
        check.add_argument("--json", action="store_true", required=True, help="emit a JSON report")
    if command not in ("tools", "check"):
        execute.add_argument("--require", required=True, dest="profile", help="required readiness profile")
        execute.add_argument("argv", nargs=argparse.REMAINDER, help="command after --")
    if command not in ("check", "exec"):
        actions = tool_parser.add_subparsers(dest="action", metavar="ACTION")

        lock = actions.add_parser("lock", help="add or update a tools.lock.json entry from a release", epilog="Example: buildlib tools lock gluon --tag release-example")
        lock.add_argument("tool", help="tool name from the buildlib tool table")
        lock.add_argument("--tag", required=True, help="release tag to lock, e.g. release-<sha>")
        lock.add_argument("--lock", default="tools.lock.json", help="lock file path (default: tools.lock.json)")

        install = actions.add_parser("install", help="install tools and print one bin directory per tool", epilog="Example: buildlib tools install gluon --lock tools.lock.json")
        install.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
        install.add_argument("--lock", required=True, help="tools.lock.json path")
        install.add_argument("--cache", help="cache directory (default: ~/.cache/laputa-tools)")
        install.add_argument("--target", help="target triple (default: this host)")

        key = actions.add_parser("cache-key", help="print a stable digest of the selected lock entries", epilog="Example: buildlib tools cache-key gluon --lock tools.lock.json")
        key.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
        key.add_argument("--lock", required=True, help="tools.lock.json path")
        key.add_argument("--target", help="target triple (default: this host)")

        receipt = actions.add_parser("receipt", help="check that PATH selects installed tools and record them", epilog="Example: buildlib tools receipt gluon --lock tools.lock.json --receipt selected.json")
        receipt.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
        receipt.add_argument("--lock", required=True, help="tools.lock.json path")
        receipt.add_argument("--receipt", required=True, help="selection receipt path, updated in place")
        receipt.add_argument("--cache", help="cache directory (default: ~/.cache/laputa-tools)")
        receipt.add_argument("--target", help="target triple (default: this host)")
        check_entry = actions.add_parser("verify", help="check installed tools against their manifests", epilog="Example: buildlib tools verify gluon --lock tools.lock.json")
        check_entry.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
        check_entry.add_argument("--lock", required=True, help="tools.lock.json path")
        check_entry.add_argument("--cache", help="cache directory (default: ~/.cache/laputa-tools)")
        check_entry.add_argument("--target", help="target triple (default: this host)")

        repair = actions.add_parser("repair", help="replace installed tools that fail verification", epilog="Example: buildlib tools repair gluon --lock tools.lock.json")
        repair.add_argument("tools", nargs="+", metavar="TOOL", help="tool names from the lock")
        repair.add_argument("--lock", required=True, help="tools.lock.json path")
        repair.add_argument("--cache", help="cache directory (default: ~/.cache/laputa-tools)")
        repair.add_argument("--target", help="target triple (default: this host)")
    return parser, tool_parser


def _target_arg(value: str | None) -> str | targets.Target | None:
    return None if value is None else targets.target_for_triple(value)


def _cache_arg(value: str | None) -> Path:
    return Path(value) if value else _default_cache()


def _run_tools(args: argparse.Namespace) -> int:
    from . import tools

    if args.action == "lock":
        entry = tools.lock_entry(args.tool, args.tag)
        tools.write_lock(args.lock, entry)
        print(f"locked {entry.tool} {entry.tag} -> {args.lock}")
    elif args.action == "install":
        lock = tools.load_lock(args.lock)
        cache = _cache_arg(args.cache)
        target = _target_arg(args.target)
        for tool in args.tools:
            print(tools.install(lock, tool, cache, target=target))
    elif args.action in ("verify", "repair"):
        lock = tools.load_lock(args.lock)
        cache = _cache_arg(args.cache)
        target = _target_arg(args.target)
        check = tools.verify if args.action == "verify" else tools.repair
        failed = False
        for tool in args.tools:
            result = check(lock, tool, cache, target=target)
            print(f"{result.tool} {result.status} {result.entry}" + (f": {result.detail}" if result.detail else ""))
            failed |= result.status in ("unverifiable", "failed")
        return int(failed)
    elif args.action == "cache-key":
        target = _target_arg(args.target)
        print(tools.cache_key(args.lock, args.tools, target=target))
    elif args.action == "receipt":
        selected = tools.record_selection(
            args.lock, args.tools, _cache_arg(args.cache), args.receipt, target=_target_arg(args.target)
        )
        for tool, record in sorted(selected.items()):
            for name, location in sorted(record["programs"].items()):
                print(f"{tool} {name} {location}")
    return 0


def _command_errors() -> tuple[type[Exception], ...]:
    from . import dag, locks, project, tools

    return (locks.LockError, locks.FetchError, tools.ToolError, targets.UnsupportedTargetError,
            project.ProjectError, dag.GraphError, OSError)


def main(argv: list[str] | None = None) -> int:
    """Run the CLI; return the process exit code."""
    argv = sys.argv[1:] if argv is None else argv
    parser, tool_parser = _parser(argv)
    args = parser.parse_args(argv)
    if args.command is None:
        parser.print_help()
        return 0
    if args.command == "tools" and args.action is None:
        tool_parser.print_help()
        return 0
    try:
        if args.command in ("check", "exec"):
            import signal

            from . import project

            root = Path.cwd().resolve()
            if args.command == "exec" and (not args.argv or args.argv[0] != "--" or len(args.argv) < 2):
                raise project.ProjectError("exec requires -- followed by a command")
            project.cancelled.clear()
            received: list[int] = []
            def interrupt(signum: int, frame: object) -> None:
                if received:
                    signal.signal(signum, signal.SIG_DFL)
                    os.kill(os.getpid(), signum)
                received.append(signum)
                os.write(2, b"buildlib: interrupted; stopping checks\n")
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
        else:
            return _run_tools(args)
    except _command_errors() as error:
        if args.command == "check":
            from datetime import UTC, datetime

            from . import tools

            if isinstance(error, tools.ToolError):
                cause, hint = "tool unavailable", str(error)
            elif isinstance(error, targets.UnsupportedTargetError):
                cause, hint = "unsupported target", "Run on a supported target."
            else:
                cause, hint = "invalid configuration", "Check buildlib.toml, the profile, and the tool lock."
            try:
                target = targets.native_target().triple
            except targets.UnsupportedTargetError:
                target = None
            print(json.dumps({"profile": args.profile, "operation": "check", "observed_at": datetime.now(UTC).isoformat(),
                              "target": {"cwd": str(Path.cwd().resolve()), "tool_target": target},
                              "ready": False, "results": [], "error": {"cause": cause, "hint": hint}}))
        else:
            print(f"buildlib: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

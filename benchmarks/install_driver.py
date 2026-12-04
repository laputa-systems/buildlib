"""Exercise locked tool installation and cache validation in a fresh process."""

import argparse
import json
import sys
from pathlib import Path

from local_transport import local_transport
from prepare_contract import TOOL_NAMES

from buildlib import locks, tools


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cache", type=Path)
    parser.add_argument("target")
    parser.add_argument("names", nargs="*", default=TOOL_NAMES)
    parser.add_argument("--cached", action="store_true")
    args = parser.parse_args()
    try:
        lock = tools.load_lock(Path("tools.lock.json"))
        mapping = {url: None if name is None else Path(name)
                   for url, name in json.loads(Path("transport.json").read_bytes()).items()}
        requests: list[str] = []
        operation = tools.cached if args.cached else tools.install
        with local_transport(mapping, requests):
            results = {name: operation(lock, name, args.cache, args.target).relative_to(args.cache).as_posix()
                       for name in args.names}
    except (tools.ToolError, locks.FetchError, OSError, ValueError) as error:
        sys.stderr.write(f"{type(error).__name__}: {error}\n")
        return 1
    sys.stdout.write(json.dumps({"tools": results, "requests": requests}) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

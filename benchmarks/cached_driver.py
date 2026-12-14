"""Locate one installed tool through the Python API, which has no `tools cached` command."""

import os
import sys
from pathlib import Path

from buildlib import tools


def main() -> int:
    lock, tool = sys.argv[1:]
    cache = Path(os.environ["XDG_CACHE_HOME"]) / "laputa-tools"
    sys.stdout.write(f"{tools.cached(tools.load_lock(Path(lock)), tool, cache)}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

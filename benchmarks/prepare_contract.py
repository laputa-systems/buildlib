"""Shared names and serialization for preparation fixtures and drivers."""

import json
from pathlib import Path

TOOL_NAMES = ("rg", "fd", "cmake", "node", "llvm")
ROLE = "prepare"
PASS_COUNT = 4
INPUT_COUNT = 20


def write_json(path: Path, value: object) -> None:
    path.write_text(json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")) + "\n",
                    encoding="utf-8")

"""Run an XSH library module through a driver script, for the shared behavior tests."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parents[1]
XSH = os.environ.get("XSH_LIBRARY")
needs_xsh = pytest.mark.skipif(not XSH, reason="set XSH_LIBRARY to a prepared XSH runtime")


def call(driver: str, *args: str) -> dict[str, Any]:
    assert XSH is not None
    script = ROOT / "tests/xsh_drivers" / f"{driver}_driver.xsh"
    result = subprocess.run(
        [XSH, str(script), "--", *args],
        env={**os.environ, "XSH_MODULE_PATH": str(ROOT / "src/buildlib/xsh")},
        capture_output=True, text=True, check=False, timeout=60,
    )
    assert result.returncode == 0, result.stderr
    reply = json.loads(result.stdout)
    reply["stderr"] = result.stderr
    if "errno" in reply:
        if reply["errno"] is not None:
            raise OSError(reply["errno"], reply["message"])
        raise RuntimeError(reply["message"])
    return reply

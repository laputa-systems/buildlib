"""The campaign driver's own effects: it must not cut short the shootout's cleanup or leave partial downloads."""

import hashlib
import os
import runpy
import signal
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
BENCHMARKS = ROOT / "benchmarks"

# The delay is longer than the 0.25 s `subprocess.run` gives an interrupted child before killing it.
SLOW_CLEANUP = """\
import signal, sys, time
from pathlib import Path

def stop(*_):
    time.sleep(1)
    Path(sys.argv[1]).write_text("cleaned")
    sys.exit(0)

signal.signal(signal.SIGINT, stop)
signal.signal(signal.SIGTERM, stop)
print("ready", flush=True)
signal.pause()
"""
DRIVER = """\
import os, sys
sys.path.insert(0, sys.argv[1])
import campaign
sys.exit(campaign.supervise([sys.executable, sys.argv[2], sys.argv[3]], dict(os.environ)))
"""


@pytest.mark.parametrize(("signum", "whole_group"), [(signal.SIGINT, True), (signal.SIGTERM, False)])
def test_interrupt_waits_for_the_child_cleanup(tmp_path: Path, signum: signal.Signals, whole_group: bool) -> None:
    (tmp_path / "child.py").write_text(SLOW_CLEANUP)
    (tmp_path / "driver.py").write_text(DRIVER)
    marker = tmp_path / "marker"
    argv = [sys.executable, str(tmp_path / "driver.py"), str(BENCHMARKS), str(tmp_path / "child.py"), str(marker)]
    env = {**os.environ, "PYTHONPATH": str(ROOT / "src")}

    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, text=True, start_new_session=True) as driver:
        assert driver.stdout is not None
        assert driver.stdout.readline() == "ready\n"
        if whole_group:
            os.killpg(driver.pid, signum)
        else:
            os.kill(driver.pid, signum)
        status = driver.wait(timeout=30)

    assert marker.read_text() == "cleaned"
    assert status == -signum


def test_a_download_that_cannot_be_published_leaves_nothing(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.syspath_prepend(str(BENCHMARKS))
    download = runpy.run_path(str(BENCHMARKS / "campaign.py"))["download"]
    source = tmp_path / "asset"
    source.write_bytes(b"payload")
    state = tmp_path / "state"
    (state / "tool").mkdir(parents=True)

    with pytest.raises(IsADirectoryError):
        download(source.as_uri(), state / "tool", hashlib.sha256(b"payload").hexdigest())

    assert [path.name for path in state.iterdir()] == ["tool"]

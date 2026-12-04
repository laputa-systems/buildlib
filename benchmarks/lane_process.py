"""Bound a lane's output and clean up its session and registered fixture children."""

import ctypes
import os
import resource
import select
import selectors
import signal
import subprocess
import sys
import time
from pathlib import Path
from typing import NotRequired, TypedDict

OUTPUT_LIMIT = 8 * 1024 * 1024
LANE_TIMEOUT = 60.0
TEARDOWN_TIMEOUT = 5.0
PR_SET_CHILD_SUBREAPER = 36


class Usage(TypedDict):
    user_ns: int
    system_ns: int
    maxrss_bytes: int
    inblock: int
    oublock: int


class Observation(TypedDict):
    elapsed_ns: int
    status: int
    stdout: str
    stderr: str
    usage: NotRequired[Usage]
    process_failure: NotRequired[str]
    cleanup_failure: NotRequired[str]


def adopt_orphans() -> None:
    if sys.platform == "linux":
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))


def registered_sessions(registry: Path) -> set[int]:
    try:
        entries = registry.read_text().splitlines()
    except FileNotFoundError:
        return set()
    sessions = set()
    for entry in entries:
        pid, session = map(int, entry.split())
        if pid <= 1 or pid != session or session == os.getsid(0):
            raise ValueError(f"invalid fixture session registration: {entry!r}")
        try:
            if os.getsid(pid) == session:
                sessions.add(session)
        except ProcessLookupError:
            continue
    return sessions


def signal_group(group: int, signum: signal.Signals = signal.SIGKILL) -> bool:
    try:
        os.killpg(group, signum)
    except ProcessLookupError:
        return False
    return True


def group_has_live_member(group: int) -> bool:
    # sandbox-exec, the macOS network guard, refuses to run the setuid /bin/ps. Darwin's
    # killpg reports EPERM for a group whose remaining members are all zombies.
    try:
        os.killpg(group, 0)
    except ProcessLookupError, PermissionError:
        return False
    return True


def live_owned_groups(groups: set[int], timeout: float) -> bool:
    if not groups:
        return False
    if sys.platform == "darwin":
        reap_groups(groups)
        return any(group_has_live_member(group) for group in groups)
    rows = subprocess.check_output(["/bin/ps", "-axo", "pgid=,stat="], timeout=timeout, text=True)
    return any(int(group) in groups and not state.startswith("Z") for group, state in map(str.split, rows.splitlines()))


def reap_groups(groups: set[int]) -> None:
    for group in groups:
        try:
            while os.waitpid(-group, os.WNOHANG)[0]:
                pass
        except ChildProcessError:
            pass


def teardown(process: subprocess.Popen[bytes], registry: Path) -> bool:
    deadline = time.monotonic() + TEARDOWN_TIMEOUT
    affected = set()
    if process.poll() is None:
        signal_group(process.pid, signal.SIGTERM)
        try:
            process.wait(timeout=TEARDOWN_TIMEOUT / 2)
        except subprocess.TimeoutExpired:
            affected.add(process.pid)
    if signal_group(process.pid):
        affected.add(process.pid)
    process.wait(timeout=max(0, deadline - time.monotonic()))
    for group in registered_sessions(registry):
        if signal_group(group):
            affected.add(group)
    while (remaining := deadline - time.monotonic()) > 0:
        if not live_owned_groups(affected, remaining):
            reap_groups(affected)
            return bool(affected)
        time.sleep(min(0.01, remaining))
    raise ValueError("owned fixture processes remained alive after teardown")


def usage(rusage: resource.struct_rusage) -> Usage:
    return {"user_ns": round(rusage.ru_utime * 1e9), "system_ns": round(rusage.ru_stime * 1e9),
            "maxrss_bytes": rusage.ru_maxrss if sys.platform == "darwin" else rusage.ru_maxrss * 1024,
            "inblock": rusage.ru_inblock, "oublock": rusage.ru_oublock}


def exit_event(pid: int, timeout: float) -> bool:
    if sys.platform == "darwin":
        queue = select.kqueue()
        try:
            event = select.kevent(pid, select.KQ_FILTER_PROC, select.KQ_EV_ADD | select.KQ_EV_ONESHOT, select.KQ_NOTE_EXIT)
            try:
                return bool(queue.control([event], 1, timeout))
            except ProcessLookupError:
                return True
        finally:
            queue.close()
    descriptor = os.pidfd_open(pid)
    try:
        return bool(select.select([descriptor], [], [], timeout)[0])
    finally:
        os.close(descriptor)


def reap(process: subprocess.Popen[bytes], deadline: float) -> tuple[int, Usage]:
    """Reap the lane with wait4: its rusage includes every descendant it reaped, unlike Popen.wait."""
    while True:
        pid, status, rusage = os.wait4(process.pid, os.WNOHANG)
        if pid:
            process.returncode = os.waitstatus_to_exitcode(status)
            return process.returncode, usage(rusage)
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not exit_event(process.pid, remaining):
            raise TimeoutError("sample deadline expired")


def capture(
    process: subprocess.Popen[bytes], deadline: float, output: tuple[bytearray, bytearray], limit: int,
) -> tuple[int, Usage]:
    with selectors.DefaultSelector() as selector:
        assert process.stdout is not None
        assert process.stderr is not None
        selector.register(process.stdout, selectors.EVENT_READ, output[0])
        selector.register(process.stderr, selectors.EVENT_READ, output[1])
        while selector.get_map():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("sample deadline expired")
            for key, _ in selector.select(remaining):
                chunk = os.read(key.fd, min(65536, limit + 1))
                if not chunk:
                    selector.unregister(key.fileobj)
                    continue
                if len(chunk) > limit:
                    raise ValueError("lane exceeded captured output limit")
                key.data.extend(chunk)
                limit -= len(chunk)
    return reap(process, deadline)


def execute(
    command: tuple[str, ...], cwd: Path, env: dict[str, str], registry: Path, *,
    timeout: float = LANE_TIMEOUT, limit: int = OUTPUT_LIMIT,
) -> Observation:
    try:
        registry.unlink(missing_ok=True)
    except OSError as error:
        return {"elapsed_ns": 0, "status": -1, "stdout": "", "stderr": "", "cleanup_failure": str(error)}
    output = (bytearray(), bytearray())
    status = -1
    consumed: Usage | None = None
    process_failure = None
    cleanup_failure = None
    start = time.perf_counter_ns()
    deadline = time.monotonic() + timeout
    try:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    except OSError as error:
        elapsed = time.perf_counter_ns() - start
        process_failure = str(error)
    else:
        try:
            status, consumed = capture(process, deadline, output, limit)
        except (TimeoutError, subprocess.TimeoutExpired):
            process_failure = f"timeout ({timeout:g} s)"
        except (OSError, ValueError) as error:
            process_failure = str(error)
        finally:
            elapsed = time.perf_counter_ns() - start
            try:
                if teardown(process, registry):
                    process_failure = process_failure or "lane left fixture descendants after exit"
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                cleanup_failure = str(error)
            for stream in (process.stdout, process.stderr):
                if stream is not None:
                    stream.close()
    result: Observation = {"elapsed_ns": elapsed, "status": status, "stdout": output[0].decode(errors="replace"),
                           "stderr": output[1].decode(errors="replace")}
    if consumed is not None:
        result["usage"] = consumed
    if process_failure is not None:
        result["process_failure"] = process_failure
    if cleanup_failure is not None:
        result["cleanup_failure"] = cleanup_failure
    return result

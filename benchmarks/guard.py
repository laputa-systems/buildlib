"""Enter network isolation once and independently check it from a child."""

import errno
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
from pathlib import Path


def namespace() -> str:
    return os.readlink("/proc/self/ns/net") if sys.platform == "linux" else ""


def probe(host_namespace: str, port: int) -> dict[str, object]:
    child_namespace = namespace()
    interfaces = [name for _, name in socket.if_nameindex()]
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=3):
            raise ValueError("network guard allowed connection to the host canary")
    except OSError as error:
        if sys.platform == "linux":
            isolated = host_namespace and child_namespace != host_namespace and interfaces == ["lo"]
            denied = isolated and error.errno in {errno.ENETUNREACH, errno.ECONNREFUSED}
        else:
            denied = error.errno in {errno.EACCES, errno.EPERM}
        if not denied:
            raise ValueError(f"network isolation not established: {error}") from error
        return {
            "host_canary": f"127.0.0.1:{port}", "host_namespace": host_namespace,
            "child_namespace": child_namespace, "interfaces": interfaces,
            "connect_errno": error.errno, "connect_error": str(error),
        }


def enter(argv: list[str]) -> int:
    if sys.platform == "linux" and (unshare := shutil.which("unshare")):
        guard = [unshare, "--user", "--map-root-user", "--net", "--"]
    elif sys.platform == "darwin" and (sandbox := shutil.which("sandbox-exec")):
        guard = [sandbox, "-p", "(version 1) (allow default) (deny network*)"]
    else:
        raise ValueError("need Linux unshare with user/network namespaces or macOS sandbox-exec")
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        address, port = listener.getsockname()
        with socket.create_connection((address, port), timeout=3), listener.accept()[0]:
            pass
        env = dict(os.environ, SHOOTOUT_GUARD=json.dumps({
            "command": guard, "host_namespace": namespace(), "port": port, "host_canary_connected": True,
        }))
        with subprocess.Popen([*guard, sys.executable, *argv], env=env) as child:
            def forward_termination(_signum: int, _frame: object) -> None:
                child.terminate()

            previous = signal.signal(signal.SIGTERM, forward_termination)
            try:
                return child.wait()
            finally:
                signal.signal(signal.SIGTERM, previous)


def verify(encoded: str) -> dict[str, object]:
    guard: dict[str, object] = json.loads(encoded)
    result = subprocess.check_output([
        sys.executable, "-I", str(Path(__file__).resolve()), str(guard["host_namespace"]), str(guard["port"]),
    ], text=True)
    observed: dict[str, object] = json.loads(result)
    return {**guard, **observed}


if __name__ == "__main__":
    sys.stdout.write(json.dumps(probe(sys.argv[1], int(sys.argv[2]))))

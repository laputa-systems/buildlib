"""The release gate's requests: they go through `gh` to `GH_HOST` with that host's own credential.

A private forge that serves the GitHub REST API is selected with `GH_HOST` and `GH_ENTERPRISE_TOKEN`;
`GH_TOKEN` belongs to github.com. These tests run the real entry and a real `gh`, whose
`http_unix_socket` setting sends every request to one local server that records the host and the
credential of each request, so a redirect to a second host is visible.
"""

from __future__ import annotations

import json
import shutil
import socketserver
import subprocess
import tempfile
import threading
from collections.abc import Generator
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler
from pathlib import Path
from typing import Any

import pytest

from xsh_library import ROOT, XSH, needs_xsh

pytestmark = [needs_xsh, pytest.mark.skipif(shutil.which("gh") is None, reason="needs gh")]

SHA = "0123456789abcdef0123456789abcdef01234567"
REPOSITORY = "owner/repo"
GITHUB_TOKEN = "github-token-must-stay-home"
FORGE_TOKEN = "forge-token-for-the-forge-only"
FORGE = "forge.example"
ELSEWHERE = "elsewhere.example"
NATIVE = ".niceforge/workflows/test.yml"
GITHUB = ".github/workflows/test.yml"


class Requests:
    def __init__(self, runs: list[dict[str, Any]], redirect: bool = False) -> None:
        self.runs = runs
        self.redirect = redirect
        self.seen: list[tuple[str, str, str]] = []

    def credentials(self, host: str) -> list[str]:
        return [credential for seen_host, _, credential in self.seen if seen_host == host]


def run_record(path: str, *, conclusion: str | None = "success") -> dict[str, Any]:
    return {
        "path": path, "head_sha": SHA, "head_branch": "main", "event": "push", "run_number": 1, "run_attempt": 1,
        "status": "completed", "conclusion": conclusion, "repository": {"full_name": REPOSITORY},
        "head_repository": {"full_name": REPOSITORY},
    }


@contextmanager
def serve(requests: Requests) -> Generator[Path]:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            host = self.headers.get("Host", "")
            requests.seen.append((host, self.path, self.headers.get("Authorization", "")))
            if requests.redirect and host == FORGE and "matching-refs" in self.path:
                self.send_response(302)
                self.send_header("Location", f"https://{ELSEWHERE}{self.path}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            body = [] if "matching-refs" in self.path else {"total_count": len(requests.runs), "workflow_runs": requests.runs}
            data = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args: Any, **kwargs: Any) -> None:
            return

    # A Unix socket path is limited to about 100 bytes, which the pytest directories exceed.
    with tempfile.TemporaryDirectory(dir="/tmp") as directory:
        path = Path(directory) / "s"
        server = socketserver.ThreadingUnixStreamServer(str(path), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield path
        finally:
            server.shutdown()
            server.server_close()
            thread.join()


def gate(tmp_path: Path, required: str, runs: list[dict[str, Any]], *, redirect: bool = False, **credentials: str) -> tuple[subprocess.CompletedProcess[str], Requests]:
    assert XSH is not None
    requests = Requests(runs, redirect)
    config = tmp_path / "gh"
    config.mkdir()
    with serve(requests) as path:
        (config / "config.yml").write_text(f"http_unix_socket: {path}\n")
        environment = {
            "PATH": f"{Path(shutil.which('gh') or '').parent}:/usr/bin:/bin",
            "HOME": str(tmp_path),
            "GH_CONFIG_DIR": str(config),
            "GH_PROMPT_DISABLED": "1",
            "GH_NO_UPDATE_NOTIFIER": "1",
            "GH_HOST": FORGE,
            "XSH_MODULE_PATH": str(ROOT / "src/buildlib/xsh"),
            **credentials,
        }
        done = subprocess.run(
            [XSH, str(ROOT / "src/buildlib/xsh/release_gate_run.xsh"), "--", REPOSITORY, SHA, "main", "workflow_run", "release", required],
            env=environment, capture_output=True, text=True, check=False, timeout=120,
        )
    return done, requests


def test_a_native_workflow_run_releases_with_the_forge_credential_only(tmp_path: Path) -> None:
    done, requests = gate(tmp_path, NATIVE, [run_record(NATIVE)], GH_TOKEN=GITHUB_TOKEN, GH_ENTERPRISE_TOKEN=FORGE_TOKEN)
    assert done.returncode == 0, done.stderr
    assert done.stdout.strip() == "publish=true"
    assert [host for host, _, _ in requests.seen] == [FORGE, FORGE]
    assert all(path.startswith(f"/api/v3/repos/{REPOSITORY}/") for _, path, _ in requests.seen)
    assert all(FORGE_TOKEN in credential for credential in requests.credentials(FORGE))
    assert not any(GITHUB_TOKEN in credential for _, _, credential in requests.seen)


def test_the_github_token_alone_is_not_sent_to_a_forge_host(tmp_path: Path) -> None:
    _, requests = gate(tmp_path, NATIVE, [run_record(NATIVE)], GH_TOKEN=GITHUB_TOKEN)
    assert requests.seen
    assert not any(GITHUB_TOKEN in credential for _, _, credential in requests.seen)


def test_no_token_follows_a_redirect_to_another_host(tmp_path: Path) -> None:
    done, requests = gate(
        tmp_path, NATIVE, [run_record(NATIVE)], redirect=True, GH_TOKEN=GITHUB_TOKEN, GH_ENTERPRISE_TOKEN=FORGE_TOKEN
    )
    assert requests.credentials(ELSEWHERE), done.stderr
    assert any(FORGE_TOKEN in credential for credential in requests.credentials(FORGE))
    assert all(credential == "" for credential in requests.credentials(ELSEWHERE))


@pytest.mark.parametrize(("reported", "required"), [(GITHUB, NATIVE), (NATIVE, GITHUB)])
def test_a_run_of_one_path_family_never_satisfies_the_other(tmp_path: Path, reported: str, required: str) -> None:
    done, _ = gate(tmp_path, required, [run_record(reported)], GH_ENTERPRISE_TOKEN=FORGE_TOKEN)
    assert done.returncode == 0, done.stderr
    assert done.stdout.strip() == "publish=false"
    assert f"waiting for required CI at {SHA}: {required}" in done.stderr

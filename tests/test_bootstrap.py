import hashlib
import os
import shutil
import subprocess
import tarfile
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "bootstrap" / "buildlib-run"


def set_macos(bindir, version):
    """Stub sw_vers; each call appends to sw_vers.calls beside the stub."""
    stub = bindir / "sw_vers"
    stub.write_text(
        f'#!/bin/sh\necho called >> "{bindir}/sw_vers.calls"\n'
        f'[ "$1" = -productVersion ] || exit 2\n{version}\n'
    )
    stub.chmod(0o755)


@pytest.fixture
def fixture(tmp_path):
    scripts = tmp_path / "scripts"
    scripts.mkdir()
    shutil.copy(SCRIPT, scripts / "buildlib-run")
    data = tmp_path / "data"
    data.mkdir()
    payload = tmp_path / "payload" / "python" / "bin"
    payload.mkdir(parents=True)
    python = payload / "python3.15"
    python.write_text('#!/bin/sh\nif [ "$2" != "import sys" ]; then echo executed; fi\n')
    python.chmod(0o755)
    archive = data / "python.tar.xz"
    with tarfile.open(archive, "w:xz") as tar:
        tar.add(payload.parent, arcname="python")
    wheel = data / "wheel.whl"
    wheel.write_bytes(b"wheel fixture")
    def digest(path):
        return hashlib.sha256(path.read_bytes()).hexdigest()
    handler = partial(SimpleHTTPRequestHandler, directory=str(data))
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    bindir = tmp_path / "bin"
    bindir.mkdir()
    (bindir / "uname").write_text('#!/bin/sh\ncase "$1" in -s) echo Darwin;; -m) echo arm64;; esac\n')
    (bindir / "uname").chmod(0o755)
    set_macos(bindir, "echo 27.0")
    real_curl = shutil.which("curl")
    wrapper = bindir / "curl"
    wrapper.write_text(
        '#!/bin/sh\nout=\nwhile [ "$#" -gt 0 ]; do\n'
        'case "$1" in -o) out=$2; shift 2;; https://fixture/*) name=${1#https://fixture/}; shift;; '
        '--proto|--proto-redir|--retry) shift 2;; *) shift;; esac\ndone\n'
        f'exec "{real_curl}" -fsS -o "$out" "http://127.0.0.1:{server.server_port}/$name"\n'
    )
    wrapper.chmod(0o755)
    lock = scripts / "python.lock"
    lock.write_text(
        f"release fixture\nwheel https://fixture/wheel.whl {digest(wheel)}\n"
        f"python aarch64-apple-darwin https://fixture/python.tar.xz {archive.stat().st_size} {digest(archive)}\n"
    )
    env = dict(os.environ, PATH=f"{bindir}:{os.environ['PATH']}", BUILDLIB_CACHE=str(tmp_path / "cache"))
    try:
        yield scripts, lock, env, server
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


def run(fixture):
    scripts, _, env, _ = fixture
    return subprocess.run(["sh", str(scripts / "buildlib-run"), "--", "-c", "pass"], env=env, capture_output=True, text=True)


def test_rejects_archive_digest_and_size(fixture):
    _, lock, _, _ = fixture
    original = lock.read_text()
    fields = original.splitlines()[-1].split()
    fields[-1] = "0" * 64
    lock.write_text("\n".join([*original.splitlines()[:-1], " ".join(fields)]) + "\n")
    result = run(fixture)
    assert result.returncode != 0
    assert "sha256 mismatch" in result.stderr
    assert "executed" not in result.stdout
    fields[-1] = original.splitlines()[-1].split()[-1]
    fields[-2] = "1"
    lock.write_text("\n".join([*original.splitlines()[:-1], " ".join(fields)]) + "\n")
    result = run(fixture)
    assert result.returncode != 0
    assert "size mismatch" in result.stderr
    assert "executed" not in result.stdout


def without_sha256sum(env, shasum):
    bindir = Path(env["PATH"].split(":")[0])
    isolated = bindir.parent / "isolated-bin"
    isolated.mkdir()
    for directory in (bindir, Path("/usr/bin"), Path("/bin")):
        if not directory.is_dir():
            continue
        for tool in directory.iterdir():
            target = isolated / tool.name
            if tool.name != "sha256sum" and not target.exists() and os.access(tool, os.X_OK):
                target.symlink_to(tool)
    (isolated / "shasum").unlink(missing_ok=True)
    if shasum and (native := shutil.which("shasum")):
        (isolated / "shasum").symlink_to(native)
    elif shasum:
        real = shutil.which("sha256sum")
        (isolated / "shasum").write_text(
            f'#!/bin/sh\n[ "$1" = -a ] && [ "$2" = 256 ] || exit 2\nshift 2\nexec "{real}" "$@"\n'
        )
        (isolated / "shasum").chmod(0o755)
    return dict(env, PATH=str(isolated))


def test_uses_shasum_without_sha256sum(fixture):
    scripts, _, env, _ = fixture
    result = subprocess.run(
        ["/bin/sh", str(scripts / "buildlib-run"), "--", "-c", "pass"],
        env=without_sha256sum(env, shasum=True), capture_output=True, text=True,
    )
    assert result.returncode == 0, result.stderr
    assert "executed" in result.stdout


def test_requires_a_sha256_tool(fixture):
    scripts, _, env, _ = fixture
    result = subprocess.run(
        ["/bin/sh", str(scripts / "buildlib-run"), "--", "-c", "pass"],
        env=without_sha256sum(env, shasum=False), capture_output=True, text=True,
    )
    assert result.returncode != 0
    assert "install sha256sum or shasum" in result.stderr


@pytest.mark.parametrize("version", ["26.4", "26.99.9", "15.6.1", "10.16", "9"])
def test_refuses_macos_older_than_27(fixture, version):
    _, _, env, _ = fixture
    set_macos(Path(env["PATH"].split(":")[0]), f"echo {version}")
    result = run(fixture)
    assert result.returncode == 1
    assert result.stderr.startswith("buildlib-run: ")
    assert f"macOS {version}" in result.stderr
    assert "requires macOS 27" in result.stderr
    assert result.stdout == ""
    assert not Path(env["BUILDLIB_CACHE"]).exists()


@pytest.mark.parametrize("version", ["27", "27.0", "27.2.1", "28.0", "100.1"])
def test_runs_on_macos_27_or_newer(fixture, version):
    _, _, env, _ = fixture
    set_macos(Path(env["PATH"].split(":")[0]), f"echo {version}")
    result = run(fixture)
    assert result.returncode == 0, result.stderr
    assert "executed" in result.stdout


@pytest.mark.parametrize("stub", ["exit 1", "echo", "echo beta", "echo .5"])
def test_refuses_an_unreadable_macos_version(fixture, stub):
    _, _, env, _ = fixture
    set_macos(Path(env["PATH"].split(":")[0]), stub)
    result = run(fixture)
    assert result.returncode == 1
    assert "macOS version" in result.stderr
    assert "executed" not in result.stdout
    assert not Path(env["BUILDLIB_CACHE"]).exists()


def test_linux_ignores_the_macos_floor(fixture):
    _, _, env, _ = fixture
    bindir = Path(env["PATH"].split(":")[0])
    (bindir / "uname").write_text('#!/bin/sh\ncase "$1" in -s) echo Linux;; -m) echo x86_64;; esac\n')
    set_macos(bindir, "echo 1")
    result = run(fixture)
    assert "macOS" not in result.stderr
    assert not (bindir / "sw_vers.calls").exists()


def test_unsupported_host(fixture):
    _, _, env, _ = fixture
    uname = Path(env["PATH"].split(":")[0]) / "uname"
    uname.write_text('#!/bin/sh\necho unsupported\n')
    result = run(fixture)
    assert result.returncode != 0
    assert "unsupported host" in result.stderr


def test_concurrent_publish_and_offline_cache(fixture):
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda _: run(fixture), range(4)))
    for result in results:
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert "executed" in result.stdout, (result.stdout, result.stderr)
    _, _, env, _ = fixture
    curl = Path(env["PATH"].split(":")[0]) / "curl"
    curl.write_text("#!/bin/sh\nexit 1\n")
    result = run(fixture)
    assert result.returncode == 0
    assert "executed" in result.stdout
    cache = Path(env["BUILDLIB_CACHE"])
    assert not list(cache.glob(".buildlib-run.*"))
    assert not list(cache.glob("*.lock"))


def test_rejects_uv_fallback_records(fixture):
    _, lock, _, _ = fixture
    lock.write_text(lock.read_text() + "uv aarch64-apple-darwin https://fixture/uv.tar.gz 1 " + "0" * 64 + "\n")
    result = run(fixture)
    assert result.returncode != 0
    assert "invalid lock record: uv" in result.stderr
    assert "executed" not in result.stdout


def test_relocation_failure_names_the_musl_floor(fixture):
    scripts, lock, env, _ = fixture
    failed_python = scripts.parent / "failed" / "python" / "bin"
    failed_python.mkdir(parents=True)
    executable = failed_python / "python3.15"
    executable.write_text('#!/bin/sh\necho "Error relocating: symbol not found" >&2\nexit 1\n')
    executable.chmod(0o755)
    archive = scripts.parent / "data" / "python.tar.xz"
    with tarfile.open(archive, "w:xz") as tar:
        tar.add(failed_python.parent, arcname="python")
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    records = lock.read_text().splitlines()
    fields = records[-1].split()
    fields[-2:] = [str(archive.stat().st_size), digest]
    records[-1] = " ".join(fields)
    lock.write_text("\n".join(records) + "\n")
    result = run(fixture)
    assert result.returncode != 0
    assert "system musl too old: need >= 1.2.5" in result.stderr
    assert "executed" not in result.stdout
    assert not (Path(env["BUILDLIB_CACHE"]) / digest / ".smoke-ok").exists()

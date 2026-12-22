"""Compare the consumer tool CLI against Python using pinned loopback assets."""

import contextlib
import hashlib
import io
import json
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import threading
import urllib.request
from collections.abc import Callable, Iterator
from concurrent.futures import ThreadPoolExecutor
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from buildlib import locks, targets, tools
from buildlib.__main__ import main

ROOT = Path(__file__).resolve().parents[1]
MODULES = ROOT / "src/buildlib/xsh"
GITHUB = "https://github.com"
RELEASE = "fixture/sub +#é"
UNTRAVERSABLE_TARGETS = ("missing/../real", "real/")


@contextlib.contextmanager
def release_server(
    responses: dict[str, bytes], *, missing_status: int = 404, missing_reason: str | None = None,
    before_send: Callable[[], None] | None = None,
) -> Iterator[tuple[str, list[str]]]:
    requests: list[str] = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            requests.append(self.path)
            if before_send is not None:
                before_send()
            body = responses.get(self.path, b"missing asset")
            if self.path in responses:
                self.send_response(200)
            else:
                self.send_response(missing_status, missing_reason)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, _format: str, *args: object) -> None:
            pass

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
        thread.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}", requests
        finally:
            server.shutdown()
            thread.join()


def archive(
    program: str, *, packaged: bool, aliases: bool = False, gzip: bool = False, rg_link: str | None = None,
) -> bytes:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz" if gzip else "w:xz") as tar:
        if packaged:
            directory = tarfile.TarInfo(str(Path(program).parent))
            directory.type, directory.mode = tarfile.DIRTYPE, 0o700
            tar.addfile(directory)
        entry = tarfile.TarInfo(program)
        data = b"#!/bin/sh\nexit 0\n"
        entry.size, entry.mode = len(data), 0o755 if packaged or rg_link is not None else 0o644
        tar.addfile(entry, io.BytesIO(data))
        if rg_link is not None:
            link = tarfile.TarInfo("rg")
            link.type, link.linkname = tarfile.SYMTYPE, rg_link
            tar.addfile(link)
        if aliases:
            data = tarfile.TarInfo(f"{program} data%é")
            data.size = 4
            tar.addfile(data, io.BytesIO(b"data"))
            data_link = tarfile.TarInfo(f"{program}-data-link")
            data_link.type, data_link.linkname = tarfile.SYMTYPE, Path(data.name).name
            tar.addfile(data_link)
            link = tarfile.TarInfo(f"{program}-link")
            link.type, link.linkname = tarfile.SYMTYPE, Path(program).name
            tar.addfile(link)
            copy = tarfile.TarInfo(f"{program}-copy")
            copy.type, copy.linkname = tarfile.LNKTYPE, program
            tar.addfile(copy)
            data = tarfile.TarInfo(f"{program}-data")
            data.mode = 0
            tar.addfile(data)
    return buffer.getvalue()


def published_tree(root: Path) -> dict[str, tuple[str, int, bytes | str, int]]:
    tree = {}
    for path in root.rglob("*"):
        metadata = path.lstat()
        mode = stat.S_IMODE(metadata.st_mode)
        if path.is_symlink():
            item = ("link", mode, os.readlink(path), 0)
        elif path.is_file():
            item = ("file", mode, path.read_bytes(), metadata.st_nlink)
        else:
            item = ("directory", mode, "", 0)
        tree[str(path.relative_to(root))] = item
    return tree


def python_cli(argv: list[str], origin: str, search: str) -> tuple[int, bytes, bytes]:
    open_url = urllib.request.urlopen

    def fixture_open(request: urllib.request.Request, *, timeout: float) -> object:
        if not request.full_url.startswith(GITHUB + "/"):
            raise ValueError(f"unexpected asset URL {request.full_url}")
        wire = urllib.request.Request(origin + request.full_url[len(GITHUB):], headers=dict(request.header_items()))
        return open_url(wire, timeout=timeout)

    output, errors = io.StringIO(), io.StringIO()
    with (patch("urllib.request.urlopen", fixture_open), patch.dict(os.environ, {"PATH": search}),
          contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors)):
        if argv[1] == "cached":
            try:
                lock, cache = argv[argv.index("--lock") + 1], argv[argv.index("--cache") + 1]
                target = argv[argv.index("--target") + 1] if "--target" in argv else None
                output.write(f"{tools.cached(tools.load_lock(lock), argv[2], cache, target=target)}\n")
                status = 0
            except (locks.LockError, tools.ToolError, targets.UnsupportedTargetError) as error:
                errors.write(f"buildlib: {error}\n")
                status = 1
        else:
            status = main(argv)
    return status, output.getvalue().encode(), errors.getvalue().encode()


def xsh_cli(
    xsh: Path, argv: list[str], origin: str | None, search: str, *, modules: Path = MODULES,
) -> tuple[int, bytes, bytes]:
    if argv[1] in {"install", "repair"} and origin is not None:
        script = ROOT / "benchmarks/xsh/http_install.xsh"
        command = [xsh, script, "--", origin, *argv]
    else:
        command = [xsh, modules / "install.xsh", "--", *argv]
    env = {**os.environ, "PATH": search, "XSH_MODULE_PATH": str(modules)}
    result = subprocess.run(command, env=env, capture_output=True, timeout=20, check=False)
    return result.returncode, result.stdout, result.stderr


def readonly_cache_data(entry: Path) -> None:
    lib = entry / "lib"
    lib.mkdir()
    (lib / "data").write_text("invalid cache data")
    lib.chmod(0o555)


def run_interrupted_python(boundary: str, key: str, origin: str, argv: list[str]) -> None:
    original = os.rename
    when, step = boundary.split("-")
    expected_destination = "invalid" if step == "quarantine" else key

    def interrupted(source: Path, destination: Path, *, src_dir_fd: int, dst_dir_fd: int) -> None:
        stop = destination.name == expected_destination
        if stop and when == "before":
            os.kill(os.getpid(), signal.SIGKILL)
        original(source, destination, src_dir_fd=src_dir_fd, dst_dir_fd=dst_dir_fd)
        if stop and when == "after":
            os.kill(os.getpid(), signal.SIGKILL)

    with patch("os.rename", interrupted):
        status, output, errors = python_cli(argv, origin, "")
    sys.stdout.buffer.write(output)
    sys.stderr.buffer.write(errors)
    raise SystemExit(status)


def check_interrupted_repairs(
    xsh: Path, root: Path, lock: Path, key: str, route: str, data: bytes, tree: dict[str, tuple[str, int, bytes | str, int]],
) -> None:
    work = root / "interrupted"
    modules = work / "modules"
    shutil.copytree(MODULES, modules)
    module = modules / "tool_install.xsh"
    source = module.read_text()
    rename = {
        "quarantine": '      owned.rename(from: key, to: fp"{name}/invalid".require(RelPath)?)?',
        "publish": '  owned.rename(from: fp"{name}/payload".require(RelPath)?, to: key)?',
    }
    outside = work / "outside"
    outside.mkdir()
    marker = outside / "sentinel"
    marker.write_text("retain")
    local_host = hashlib.sha256(os.uname().nodename.encode()).hexdigest()
    foreign_host = hashlib.sha256(b"an unrelated cache host").hexdigest()
    dead_pid = 2**31 - 1
    for boundary in ("before-quarantine", "after-quarantine", "before-publish", "after-publish"):
        when, step = boundary.split("-")
        selected = rename[step]
        if source.count(selected) != 1:
            raise ValueError(f"cannot inject an interruption at {boundary}")
        kill = f'{selected[:len(selected) - len(selected.lstrip())]}process.kill(process.current_pid()?, signal: "KILL")?'
        module.write_text(source.replace(selected, f"{kill}\n{selected}" if when == "before" else f"{selected}\n{kill}"))
        for lane in ("python", "xsh"):
            cache = work / boundary / lane
            parent = cache / "rg"
            entry = parent / key
            entry.mkdir(parents=True)
            readonly_cache_data(entry)
            (entry / "old-link").symlink_to(outside, target_is_directory=True)
            original = published_tree(entry)
            def stage_name(host: str, pid: str | int, digit: str, parent: Path = parent) -> Path:
                return parent / f".buildlib-stage-{host}-{pid}-{digit * 32}"

            unowned = parent / ".buildlib-stage-unrelated"
            legacy = parent / (".buildlib-stage-" + "2" * 32)
            live = stage_name(local_host, os.getpid(), "3")
            remote = stage_name(foreign_host, dead_pid, "4")
            malformed = stage_name(local_host, "9999999999", "5")
            for kept in (unowned, legacy, live, remote, malformed):
                kept.mkdir(mode=0o700)
                (kept / "keep").write_text("untouched")
            matching_link = stage_name(local_host, dead_pid, "0")
            matching_link.symlink_to(outside, target_is_directory=True)
            public = stage_name(local_host, dead_pid, "1")
            public.mkdir(mode=0o755)
            public.chmod(0o755)
            retained = {entry, unowned, legacy, live, remote, malformed, matching_link, public}
            untouched = {kept: published_tree(kept) for kept in (unowned, legacy, live, remote, malformed)}
            options = ["--lock", str(lock), "--cache", str(cache)]
            args = ["tools", "install", "rg", *options]
            with release_server({route: data}) as (origin, seen):
                if lane == "python":
                    result = subprocess.run(
                        [sys.executable, __file__, boundary, key, origin, *args],
                        capture_output=True, timeout=20, check=False,
                    )
                    status, errors = result.returncode, result.stderr
                else:
                    status, _, errors = xsh_cli(xsh, args, origin, "", modules=modules)
                if status != -signal.SIGKILL or seen != [route]:
                    raise ValueError(f"{lane} {boundary} did not reach its interruption: {status}, {errors!r}, {seen!r}")
                stale = set(parent.iterdir()) - retained
                if len(stale) != 1 or not next(iter(stale)).name.startswith(".buildlib-stage-"):
                    raise ValueError(f"{lane} {boundary} left an unexpected staging set: {stale!r}")
                if boundary == "before-quarantine":
                    if published_tree(entry) != original:
                        raise ValueError(f"{lane} {boundary} changed the old entry")
                elif boundary == "after-publish":
                    if published_tree(entry) != tree:
                        raise ValueError(f"{lane} {boundary} left a partial publication")
                elif entry.exists():
                    raise ValueError(f"{lane} {boundary} left an unexpected canonical entry")
                lookup = ["tools", "cached", "rg", *options]
                python = python_cli(lookup, origin, "")
                native = xsh_cli(xsh, lookup, origin, "")
                if native != python or python[0] != (0 if boundary == "after-publish" else 1):
                    raise ValueError(f"{lane} {boundary} lookup differs: {python!r}, {native!r}")
                if boundary == "after-publish" and lane == "python":
                    blocked = next(iter(stale))
                    signature = "proc remove_tree(root: FsRoot, directory: RelPath) -> Result[Unit, Error] {"
                    forced = f'  return Err(tool_cache.CacheError.Invalid("Permission denied")) when directory.name() == "{blocked.name}"'
                    if source.count(signature) != 1:
                        raise ValueError("cannot inject a cache cleanup failure")
                    module.write_text(source.replace(signature, f"{signature}\n{forced}"))
                    expected = (0, f"{entry}\n".encode(),
                                f"buildlib: could not clean cache staging at {blocked}: Permission denied\n".encode())
                    with patch.object(tools, "_remove_stage_tree", side_effect=PermissionError(13, "Permission denied")):
                        if python_cli(args, origin, "") != expected:
                            raise ValueError("Python failed to preserve a warm hit after a cleanup failure")
                    if xsh_cli(xsh, args, origin, "", modules=modules) != expected or seen != [route] or not blocked.is_dir():
                        raise ValueError("XSH failed to preserve a warm hit after a cleanup failure")
                    module.write_text(source.replace(selected, f"{selected}\n{kill}"))
                if lane == "python":
                    repaired = xsh_cli(xsh, args, origin, "")
                else:
                    repaired = python_cli(args, origin, "")
                expected_requests = [route] if boundary == "after-publish" else [route, route]
                if repaired != (0, f"{entry}\n".encode(), b"") or seen != expected_requests or published_tree(entry) != tree:
                    raise ValueError(f"{lane} {boundary} was not recovered: {repaired!r}, {seen!r}")
                if (set(parent.iterdir()) != retained or marker.read_text() != "retain" or
                        any(published_tree(kept) != before for kept, before in untouched.items())):
                    raise ValueError(f"{lane} {boundary} cleanup changed protected stages or left abandoned stages")


def check_live_stage(xsh: Path, cache: Path, lock: Path, route: str, data: bytes, key: str) -> None:
    fetching = threading.Event()
    release = threading.Event()

    def hold_download() -> None:
        fetching.set()
        if not release.wait(10):
            raise TimeoutError("live installer was not released")

    parent = cache / "rg"
    argv = ["tools", "install", "rg", "--lock", str(lock), "--cache", str(cache)]
    with release_server({route: data}, before_send=hold_download) as (origin, seen), ThreadPoolExecutor(2) as pool:
        owner = pool.submit(xsh_cli, xsh, argv, origin, "")
        try:
            if not fetching.wait(5):
                raise ValueError("XSH installer did not reach its download")
            stages = set(parent.glob(".buildlib-stage-*"))
            if len(stages) != 1:
                raise ValueError(f"XSH did not create one live stage: {stages!r}")
            contender = pool.submit(xsh_cli, xsh, argv, origin, "")
            try:
                early = contender.result(timeout=0.25)
            except TimeoutError:
                pass
            else:
                raise ValueError(f"concurrent XSH installer finished before publication: {early!r}")
            if set(parent.glob(".buildlib-stage-*")) != stages or seen != [route]:
                raise ValueError("concurrent XSH installer did not preserve the live stage")
        finally:
            release.set()
        expected = (0, f"{parent / key}\n".encode(), b"")
        if owner.result() != expected or contender.result() != expected or seen != [route] or set(parent.iterdir()) != {parent / key}:
            raise ValueError("concurrent XSH installers failed to share the published entry")


def compare(xsh: Path, root: Path) -> str:
    triple = targets.native_target().triple
    lock = root / "tools.lock.json"
    cache = root / "tools"
    receipt = root / "selected.json"
    entries: dict[str, dict[str, object]] = {}
    responses = {}
    for tool, version, packaged, program in (
        ("rg", "", False, ""), ("cpython", "preview", True, "payload/bin/python3"),
        ("shuck", "", False, ""), ("gh", "", False, ""),
        ("kache", "", False, ""), ("kache-engine", "", False, ""),
    ):
        spec = tools.spec_for(tool)
        name = spec.asset_name(version, triple)
        body = archive(program or name.removesuffix(".tar.xz"), packaged=packaged, aliases=packaged)
        key = tools._release_url(spec.repository, RELEASE, name).removeprefix(GITHUB)
        responses[key] = body
        entries[tool] = {"repository": spec.repository, "tag": RELEASE, "product": tool, "version": version,
                         "assets": {triple: {"name": name, "sha256": hashlib.sha256(body).hexdigest(), "size": len(body)}}}
    lock.write_text(json.dumps({"schema": 1, "tools": entries}))
    options = ["--lock", str(lock), "--cache", str(cache)]
    selection = ["rg", "cpython", "shuck", "gh", "kache"]
    install = ["tools", "install", *selection, *options]
    record = ["tools", "receipt", *selection, "--receipt", str(receipt), *options]

    with release_server(responses) as (origin, requests):
        python = python_cli(install, origin, "")
        if python[0] != 0 or len(requests) != 6:
            raise ValueError(f"Python cold install failed: {python!r}, requests {requests!r}")
        expected_requests = requests[:]
        expected_tree = published_tree(cache)
        shutil.rmtree(cache)
        native = xsh_cli(xsh, install, origin, "")
        if native != python or requests[6:] != expected_requests:
            raise ValueError(f"cold install differs: Python {python!r}, XSH {native!r}; requests {requests[6:]!r}")
        if published_tree(cache) != expected_tree:
            raise ValueError("cold install published a different tree")

    refusals = 0

    def check(argv: list[str], status: int, *, origin: str = origin, search: str = "") -> tuple[int, bytes, bytes]:
        nonlocal refusals
        expected = python_cli(argv, origin, search)
        observed = xsh_cli(xsh, argv, origin, search)
        if expected[0] != status or observed != expected:
            raise ValueError(f"{argv[:3]} differs: Python {expected!r}, XSH {observed!r}")
        refusals += status == 1
        return observed

    search = os.pathsep.join(line.decode() for line in python[1].splitlines())
    check(install, 0)
    if xsh_cli(xsh, install, None, "") != python:
        raise ValueError("standalone XSH install did not reuse the warm cache")
    for tool in selection:
        check(["tools", "cached", tool, *options], 0)
    expected = python_cli(record, origin, search)
    expected_receipt = receipt.read_bytes()
    receipt.unlink()
    observed = xsh_cli(xsh, record, origin, search)
    if expected[0] != 0 or observed != expected or receipt.read_bytes() != expected_receipt:
        raise ValueError(f"selection differs: Python {expected!r}, XSH {observed!r}")
    receipt.chmod(0o600)
    check(record, 0, search=search)
    if stat.S_IMODE(receipt.stat().st_mode) != 0o644:
        raise ValueError("receipt publication did not restore mode 0644")

    decoy = root / "rg"
    decoy.write_text("#!/bin/sh\nexit 0\n")
    decoy.chmod(0o755)
    check(record, 1, search=f"{root}{os.pathsep}{search}")
    if receipt.read_bytes() != expected_receipt:
        raise ValueError("PATH shadowing rewrote the receipt")
    check(record, 1)
    if receipt.read_bytes() != expected_receipt:
        raise ValueError("missing programs rewrote the receipt")
    check(["tools", "install", "rg", *options, "--target", "riscv64-linux"], 1)
    other = next(item for item in targets.TRIPLES if item != triple)
    check(["tools", "install", "rg", *options, "--target", other], 1)
    check(["tools", "cached", "rg", *options, "--target", other], 1)
    if published_tree(cache) != expected_tree or requests != expected_requests * 2:
        raise ValueError("offline operations changed the tool cache or fetched an asset")

    rg_cache = Path(python[1].splitlines()[0].decode())
    rg_route = expected_requests[0]
    check_live_stage(xsh, root / "live-stage", lock, rg_route, responses[rg_route], rg_cache.name)
    verify = ["tools", "verify", "rg", *options]
    repair = ["tools", "repair", "rg", *options]
    program = rg_cache / "rg"
    manifest = rg_cache / tools.MANIFEST_NAME
    original = program.read_bytes()
    saved_manifest = manifest.read_bytes()
    verified = (0, f"rg verified {rg_cache}\n".encode(), b"")
    repaired = (0, f"rg repaired {rg_cache}\n".encode(), b"")
    if check(["tools", "verify", *selection, *options], 0)[1].count(b" verified ") != len(selection):
        raise ValueError("verification omitted an installed tool")
    for lane in (python_cli, lambda argv, origin, search: xsh_cli(xsh, argv, origin, search)):
        for damage in ("corrupt", "legacy"):
            if damage == "corrupt":
                program.write_bytes(bytes([original[0] ^ 1]) + original[1:])
                rejected = f"rg failed {rg_cache}: rg: sha256 mismatch\n"
            else:
                manifest.unlink()
                rejected = f"rg unverifiable {rg_cache}: no {tools.MANIFEST_NAME}\n"
            if check(verify, 1) != (1, rejected.encode(), b""):
                raise ValueError(f"verification did not report a {damage} entry")
            before_repair = published_tree(rg_cache)
            with release_server({}) as (missing_origin, seen):
                status, output, error = lane(repair, missing_origin, "")
                if status != 1 or output or b"no URL served the pinned bytes" not in error or seen != [rg_route]:
                    raise ValueError(f"repair did not report the unavailable release for a {damage} entry: {error!r}")
            if published_tree(rg_cache) != before_repair or set(rg_cache.parent.iterdir()) != {rg_cache}:
                raise ValueError(f"failed repair changed a {damage} cache entry")
            with release_server({rg_route: responses[rg_route]}) as (repair_origin, seen):
                if lane(repair, repair_origin, "") != repaired or seen != [rg_route]:
                    raise ValueError(f"repair did not replace a {damage} entry")
            if program.read_bytes() != original or manifest.read_bytes() != saved_manifest or check(verify, 0) != verified:
                raise ValueError(f"repair left a {damage} entry")
    if check(repair, 0) != verified or xsh_cli(xsh, repair, None, "") != verified:
        raise ValueError("a verified entry did not get an offline repair hit")
    bare_program = rg_cache / "rg"
    real_program = rg_cache / "rg-real"
    bare_program.rename(real_program)
    bare_program.symlink_to(real_program)
    linked_tree = published_tree(cache)
    linked_inode = bare_program.lstat().st_ino
    check(["tools", "cached", "rg", *options], 0)
    check(["tools", "install", "rg", *options], 0)
    if published_tree(cache) != linked_tree or bare_program.lstat().st_ino != linked_inode:
        raise ValueError("offline install replaced a contained absolute executable link")
    bare_program.unlink()
    real_program.rename(bare_program)

    check_interrupted_repairs(
        xsh, root, lock, rg_cache.name, expected_requests[0], responses[expected_requests[0]], published_tree(rg_cache),
    )
    renamed = rg_cache.with_name("retained")
    rg_cache.rename(renamed)
    rg_cache.symlink_to(renamed)
    check(["tools", "install", "rg", *options], 1)
    check(["tools", "cached", "rg", *options], 1)
    if not rg_cache.is_symlink():
        raise ValueError("install or lookup replaced a cache symlink")
    rg_cache.unlink()
    renamed.rename(rg_cache)

    outside = root / "outside-rg"
    outside.write_bytes(b"outside fixture")
    outside.chmod(0o755)
    rg_path = expected_requests[0]
    cpython_bin = Path(python[1].splitlines()[1].decode())
    broken_links = {target: target for target in UNTRAVERSABLE_TARGETS}
    broken_links.update({f"absolute {target}": f"{rg_cache}/{target}" for target in UNTRAVERSABLE_TARGETS})
    with release_server(responses) as (repair_origin, seen):
        for damage in ("missing directory", "missing", "non-executable", "escaping", "read-only directory", *broken_links):
            tool, directory = ("cpython", cpython_bin) if damage == "missing directory" else ("rg", rg_cache)
            args = ["tools", "install", tool, *options]
            program = directory / "rg"
            target_path = expected_requests[1] if tool == "cpython" else rg_path
            repaired = []
            for cli in (python_cli, lambda argv, origin, search: xsh_cli(xsh, argv, origin, search)):
                if damage == "missing directory":
                    shutil.rmtree(directory)
                elif damage in ("missing", "read-only directory"):
                    program.unlink()
                    if damage == "read-only directory":
                        readonly_cache_data(directory)
                elif damage == "non-executable":
                    program.chmod(0o644)
                elif damage in broken_links:
                    program.rename(directory / "real")
                    program.symlink_to(broken_links[damage])
                else:
                    program.unlink()
                    program.symlink_to(outside)
                before = published_tree(cache)
                seen.clear()
                lookup = cli(["tools", "cached", tool, *options], repair_origin, "")
                if (lookup[0] != 1 or b"replace this entry with buildlib tools install" not in lookup[2] or
                        seen or published_tree(cache) != before):
                    raise ValueError(f"cached lookup changed or fetched the damaged entry: {damage}")
                result = cli(args, repair_origin, "")
                if (result[0] or seen != [target_path] or published_tree(cache) != expected_tree or
                        outside.read_bytes() != b"outside fixture"):
                    raise ValueError(f"install did not repair {damage}: {result!r}, {seen!r}")
                inode = directory.stat().st_ino
                if cli(args, repair_origin, "") != result or seen != [target_path] or directory.stat().st_ino != inode:
                    raise ValueError(f"warm install modified a repaired entry: {damage}")
                repaired.append((lookup, result))
            if repaired[0] != repaired[1]:
                raise ValueError(f"lookup or repair output differs for {damage}: {repaired!r}")
            refusals += 1

    for winner in ("invalid", "valid"):
        results = []
        for cli in (python_cli, lambda argv, origin, search: xsh_cli(xsh, argv, origin, search)):
            shutil.rmtree(rg_cache)

            def publish_winner(winner: str = winner) -> None:
                rg_cache.mkdir()
                if winner == "valid":
                    program = rg_cache / "rg"
                    program.write_bytes(b"winner")
                    program.chmod(0o755)

            with release_server(responses, before_send=publish_winner) as (race_origin, seen):
                result = cli(["tools", "install", "rg", *options], race_origin, "")
            expected_program = b"winner" if winner == "valid" else expected_tree[str((rg_cache / "rg").relative_to(cache))][2]
            if result[0] or seen != [rg_path] or (rg_cache / "rg").read_bytes() != expected_program:
                raise ValueError(f"install did not handle a {winner} concurrent winner: {result!r}, {seen!r}")
            results.append(result)
        if results[0] != results[1]:
            raise ValueError(f"install output differs for a {winner} concurrent winner: {results!r}")

    foreign = next(item for item in targets.TARGETS if item != triple)
    foreign_name = tools.spec_for("rg").asset_name("", foreign)
    foreign_body = archive(foreign_name.removesuffix(".tar.xz"), packaged=False)
    foreign_pin = {"name": foreign_name, "size": len(foreign_body), "sha256": hashlib.sha256(foreign_body).hexdigest()}
    foreign_path = tools._release_url(tools.spec_for("rg").repository, RELEASE, foreign_name).removeprefix(GITHUB)
    foreign_lock = root / "foreign.lock.json"
    foreign_lock.write_text(json.dumps({"schema": 1, "tools": {"rg": dict(entries["rg"], assets={foreign: foreign_pin})}}))
    foreign_root = cache / "rg" / str(foreign_pin["sha256"])
    recovered = []
    for cli in (python_cli, lambda argv, origin, search: xsh_cli(xsh, argv, origin, search)):
        foreign_root.mkdir()
        with release_server({foreign_path: foreign_body}) as (foreign_origin, seen):
            refusal = cli(["tools", "cached", "rg", "--lock", str(foreign_lock), "--cache", str(cache),
                           "--target", foreign], foreign_origin, "")
            if refusal[0] != 1 or seen:
                raise ValueError(f"cached lookup accepted an incomplete foreign entry: {refusal!r}")
            recovered_command = shlex.split(refusal[2].decode().split("replace this entry with ", 1)[1])
            if recovered_command[-2:] != ["--target", foreign]:
                raise ValueError(f"recovery command omitted the target: {refusal!r}")
            repair = cli(recovered_command[1:], foreign_origin, "")
            if repair[0] or not (foreign_root / "rg").is_file() or seen != [foreign_path]:
                raise ValueError(f"foreign-target repair failed: {repair!r}, {seen!r}")
            recovered.append((refusal, repair, published_tree(foreign_root)))
        shutil.rmtree(foreign_root)
    if recovered[0] != recovered[1]:
        raise ValueError(f"foreign-target recovery differs: {recovered!r}")
    refusals += 1

    for lane, cli in (("python", python_cli), ("xsh", lambda argv, origin, search: xsh_cli(xsh, argv, origin, search))):
        swap_cache = root / f"swap-{lane}"
        parent = swap_cache / "rg"
        moved = swap_cache / "moved"
        outside_cache = root / f"outside-{lane}"
        outside_cache.mkdir()

        def swap_parent(parent: Path = parent, moved: Path = moved, outside_cache: Path = outside_cache) -> None:
            parent.rename(moved)
            for entry in moved.iterdir():
                (outside_cache / entry.name).mkdir()
                (outside_cache / entry.name / "sentinel").write_text("untouched")
            (outside_cache / "sentinel").write_text("outside")
            parent.symlink_to(outside_cache, target_is_directory=True)

        with release_server(responses, before_send=swap_parent) as (swap_origin, seen):
            result = cli(["tools", "install", "rg", "--lock", str(lock), "--cache", str(swap_cache)], swap_origin, "")
        expected = f"buildlib: cache directory {parent} changed during install\n".encode()
        if result != (1, b"", expected) or seen != [rg_path] or list(moved.iterdir()):
            raise ValueError(f"parent swap did not safely abort {lane}: {result!r}, {seen!r}")
        if any(path.read_text() != ("outside" if path.parent == outside_cache else "untouched")
               for path in outside_cache.rglob("sentinel")) or not (outside_cache / "sentinel").is_file():
            raise ValueError(f"parent swap changed outside files in {lane}")
        if len(tuple(outside_cache.rglob("sentinel"))) != 2:
            raise ValueError(f"parent swap removed the same-name outside directory in {lane}")
    refusals += 1

    good = responses[rg_path]
    for label, body, code, reason in (
        ("hash", bytes([good[0] ^ 1]) + good[1:], 404, None),
        ("short", good[:-1], 404, None),
        ("long", good + b"x", 404, None),
        ("missing", None, 404, None),
        ("custom-reason", None, 404, "Asset never published"),
        ("standard-status", None, 413, "Asset too large"),
        ("unassigned-status", None, 599, "Unassigned status"),
    ):
        failure_cache = root / label
        argv = ["tools", "install", "rg", "--lock", str(lock), "--cache", str(failure_cache)]
        with release_server({rg_path: body} if body is not None else {}, missing_status=code, missing_reason=reason) as (failure_origin, seen):
            check(argv, 1, origin=failure_origin)
            if list(failure_cache.glob("rg/*")) or seen != [rg_path, rg_path]:
                raise ValueError(f"failed {label} install published files or made unexpected requests")

    mold = tools.spec_for("mold")
    mold_version = "2.40.1"
    mold_name = mold.asset_name(mold_version, triple).removesuffix(".xz") + ".gz"
    mold_body = archive("payload/bin/mold", packaged=True, gzip=True)
    mold_path = tools._release_url(mold.repository, RELEASE, mold_name).removeprefix(GITHUB)

    def lock_mold(name: str) -> None:
        pin = {"name": name, "size": len(mold_body), "sha256": hashlib.sha256(mold_body).hexdigest()}
        lock.write_text(json.dumps({"schema": 1, "tools": {"mold": {
            "repository": mold.repository, "tag": RELEASE, "product": "mold", "version": mold_version,
            "assets": {triple: pin},
        }}}))

    lock_mold(mold_name)
    installed = []
    for cli in (python_cli, lambda argv, origin, search: xsh_cli(xsh, argv, origin, search)):
        with release_server({mold_path: mold_body}) as (mold_origin, seen):
            result = cli(["tools", "install", "mold", *options], mold_origin, "")
        if result[0] or seen != [mold_path]:
            raise ValueError(f"legacy gzip mold install failed: {result!r}, {seen!r}")
        installed.append((result, published_tree(cache / "mold")))
        shutil.rmtree(cache / "mold")
    if installed[0] != installed[1]:
        raise ValueError(f"legacy gzip mold install differs: {installed!r}")

    lock_mold(f"{mold_name}.bak")
    with release_server({mold_path: mold_body}) as (mold_origin, seen):
        check(["tools", "install", "mold", *options], 1, origin=mold_origin)
        if seen or (cache / "mold").exists():
            raise ValueError("invalid mold asset pin reached the installer")

    notice = archive("NOTICE", packaged=False)
    no_program = dict(entries["rg"], assets={
        triple: {"name": tools.spec_for("rg").asset_name("", triple),
                 "size": len(notice), "sha256": hashlib.sha256(notice).hexdigest()},
    })
    lock.write_text(json.dumps({"schema": 1, "tools": {"rg": no_program}}))
    before = published_tree(cache)
    with release_server({rg_path: notice}) as (notice_origin, seen):
        rejected = check(["tools", "install", "rg", *options], 1, origin=notice_origin)
        if (b"verified archive lacks a usable declared executable" not in rejected[2] or
                seen != [rg_path, rg_path] or published_tree(cache) != before):
            raise ValueError(f"an archive without its declared program was published: {rejected!r}")

    for target in broken_links.values():
        data = archive("real", packaged=False, rg_link=target)
        entry = dict(entries["rg"], assets={
            triple: {"name": tools.spec_for("rg").asset_name("", triple),
                     "size": len(data), "sha256": hashlib.sha256(data).hexdigest()},
        })
        lock.write_text(json.dumps({"schema": 1, "tools": {"rg": entry}}))
        command = ["tools", "install", "rg", *options]
        with release_server({rg_path: data}) as (archive_origin, seen):
            if target.startswith("/"):
                python = python_cli(command, archive_origin, "")
                native = xsh_cli(xsh, command, archive_origin, "")
                if python[:2] != (1, b"") or native[:2] != python[:2] or not (python[2] and native[2]):
                    raise ValueError(f"archive with absolute link was not refused: {python!r}, {native!r}")
                refusals += 1
            else:
                rejected = check(command, 1, origin=archive_origin)
                if b"verified archive lacks a usable declared executable" not in rejected[2]:
                    raise ValueError(f"archive with untraversable link was not refused by executable validation: {rejected!r}")
            if seen != [rg_path, rg_path] or published_tree(cache) != before:
                raise ValueError(f"refusing archive link {target!r} changed the cache or unexpected requests: {seen!r}")

    malformed_documents = (
        b"{", b'{\n  "schema":', '{\n  "é": 1 x}'.encode(), b'{"schema": 1,\n}', '{"bad": "\\é"}'.encode(),
        rb'{"k":"\u12\u01"}', b'{"k":1e-.}', rb'{"a":"abc\q',
        rb'["\u123', b'[1.e]', b'[1e-]', b'[true false]', b'["abc' + b"\\",
    )
    lock.write_text(json.dumps({"schema": 1, "tools": entries}))
    for malformed in malformed_documents:
        receipt.write_bytes(malformed)
        check(record, 1, search=search)
        if receipt.read_bytes() != malformed:
            raise ValueError("receipt syntax failure changed the receipt")
    for malformed in malformed_documents:
        lock.write_bytes(malformed)
        check(["tools", "install", "rg", *options], 1)

    broken = {"schema": 1, "tools": {"rg": None, "cpython": None}}
    lock.write_text(json.dumps(broken))
    check(["tools", "install", "rg", *options], 1)
    lock.unlink()
    check(["tools", "install", "rg", *options], 1)
    return ("XSH consumer CLI matched Python (1 cold install, 11 offline successes, 11 repairs, "
            f"1 valid concurrent winner, 1 live-stage check, 8 interruption recoveries, 4 manifest repairs, {refusals} refusals)")


if __name__ == "__main__":
    run_interrupted_python(sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:])

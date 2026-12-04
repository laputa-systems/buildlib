"""Install laputa-owned released tools from a pinned `tools.lock.json`.

A lock entry names the producer repository, release tag, product, version, and one
asset per target triple with its size and SHA-256. `install` downloads only on a
cache miss into `<cache>/<tool>/<sha256>/`, verifies size and digest before
extraction, extracts defensively, and publishes the directory atomically.
"""

from __future__ import annotations

import json
import os
import posixpath
import re
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from types import MappingProxyType
from typing import Any

from . import hashing, locks, targets

LOCK_SCHEMA = 1
USER_AGENT = locks.USER_AGENT
_USER_AGENT_HEADERS = {"User-Agent": USER_AGENT}
_DOWNLOAD_TIMEOUT = 120.0
_SUMS_LINE = re.compile(r"([0-9a-f]{64})  (.+)\Z")
_VERSION = r"[0-9][A-Za-z0-9._+-]*"
_LOCK_KEYS = frozenset({"repository", "tag", "product", "version", "assets"})
_ASSET_KEYS = frozenset({"name", "size", "sha256"})


class ToolError(Exception):
    """A tool is unknown, a release does not match the contract, or an archive is unsafe."""


@dataclass(frozen=True)
class ToolSpec:
    """How one owned tool's release assets are named and laid out.

    `layout` is "std" (`<product>-<version>-<triple>.tar.xz`), "bare"
    (`<product>-<triple>.tar.xz`, unversioned), "bare-static" (bare with a
    `-static` suffix on Linux), or "mold"
    (`<product>-<version>-<arch>-linux-musl.tar.gz`). `prefix` is "flat" when the
    archive root is the payload or "top" when a single top-level directory wraps
    it. `bin_dir` is the payload-relative directory holding the programs; empty
    means the payload root itself. `flat_fallback` accepts a payload without
    `bin_dir` and uses its root instead: git-build releases before the
    relocatable bin/libexec/share layout shipped a flat bundle, and consumer
    locks still pin them; drop it once no approved lock pins a flat release.
    `programs` lists the required executable names in the installed directory.
    """

    tool: str
    repository: str
    product: str
    layout: str
    versioned: bool
    checksum_name: str = "SHA256SUMS"
    prefix: str = "flat"
    bin_dir: str = ""
    flat_fallback: bool = False
    programs: tuple[str, ...] = ()

    def program_dir(self, payload: Path) -> Path:
        """The directory under `payload` that holds the programs."""
        candidate = payload / self.bin_dir
        if self.flat_fallback and not candidate.is_dir():
            return payload
        return candidate

    def _bare_asset_name(self, target: targets.Target) -> str:
        suffix = "-static" if self.layout == "bare-static" and target.is_linux else ""
        return f"{self.product}-{target.triple}{suffix}.tar.xz"

    def asset_name(self, version: str, triple: str) -> str:
        """The release asset name for `version` on `triple`."""
        target = targets.target_for_triple(triple)
        if self.layout in {"bare", "bare-static"}:
            return self._bare_asset_name(target)
        if self.layout == "mold":
            return f"{self.product}-{version}-{target.machine}-linux-musl.tar.gz"
        from . import release

        return release.archive_name(self.product, version, target.triple)

    def match_asset(self, name: str, triple: str) -> str | None:
        """The version `name` carries for `triple`, or None when it is not this tool's asset."""
        target = targets.target_for_triple(triple)
        if self.layout in {"bare", "bare-static"}:
            return "" if name == self._bare_asset_name(target) else None
        product = re.escape(self.product)
        if self.layout == "mold":
            pattern = (
                rf"^{product}-(?P<version>{_VERSION})-{re.escape(target.machine)}-linux-musl\.tar\.gz$"
            )
        else:
            pattern = rf"^{product}-(?P<version>{_VERSION})-{re.escape(target.triple)}\.tar\.xz$"
        match = re.fullmatch(pattern, name)
        if match is None:
            return None
        version = match.group("version")
        assert isinstance(version, str)
        return version


TOOLS: Mapping[str, ToolSpec] = MappingProxyType(
    {
        spec.tool: spec
        for spec in (
            ToolSpec("gluon", "laputa-systems/gluon", "gluon", "bare", versioned=False, programs=('gluon-build', 'meson', 'ninja')),
            ToolSpec("rg", "laputa-systems/rg", "rg", "bare", versioned=False, programs=('rg',)),
            ToolSpec("fd", "laputa-systems/fd", "fd", "bare", versioned=False, programs=('fd',)),
            ToolSpec("jaq", "laputa-systems/jaq", "jaq", "bare", versioned=False, programs=('jaq',)),
            ToolSpec("ast-grep", "laputa-systems/ast-grep", "ast-grep", "bare", versioned=False, programs=('ast-grep',)),
            ToolSpec("bun", "laputa-systems/bun-build", "bun", "std", versioned=True, prefix="top", bin_dir="bin", programs=("bun",)),
            ToolSpec("kache", "joshuarli/kache", "kache", "bare-static", versioned=False, programs=('kache', 'kache-engine')),
            ToolSpec("kache-engine", "joshuarli/kache", "kache-engine", "bare-static", versioned=False, programs=('kache-engine',)),
            ToolSpec("git", "laputa-systems/git-build", "git", "std", versioned=True, bin_dir="bin", flat_fallback=True, programs=('git',)),
            ToolSpec("ssh", "laputa-systems/ssh-build", "ssh", "std", versioned=True, programs=('ssh',)),
            ToolSpec("oxish", "laputa-systems/ssh-build", "oxish", "std", versioned=True, bin_dir="bin", programs=('oxish',)),
            ToolSpec("cmake", "laputa-systems/cmake-build", "cmake", "std", versioned=True, prefix="top", bin_dir="bin", programs=('cmake',)),
            ToolSpec("node", "laputa-systems/node-build", "node", "std", versioned=True, prefix="top", bin_dir="bin", programs=('node',)),
            ToolSpec("cpython", "laputa-systems/python-build", "cpython", "std", versioned=True, prefix="top", bin_dir="bin", programs=('python3',)),
            ToolSpec("llvm", "laputa-systems/llvm-prebuilt-musl", "llvm", "std", versioned=True, prefix="top", bin_dir="bin", programs=('clang',)),
            ToolSpec("llvm-dev", "laputa-systems/llvm-prebuilt-musl", "llvm-dev", "std", versioned=True, prefix="top", bin_dir="bin", programs=('llvm-config',)),
            ToolSpec("zig", "laputa-systems/zig-build", "zig", "std", versioned=True, prefix="top", bin_dir="bin", programs=('zig',)),
            ToolSpec("ffmpeg-runtime", "laputa-systems/ffmpeg-build", "ffmpeg-runtime", "std", versioned=True, prefix="top", bin_dir="bin", programs=('ffmpeg', 'ffprobe')),
            ToolSpec("ffmpeg-tools", "laputa-systems/ffmpeg-build", "ffmpeg-tools", "std", versioned=True, prefix="top", bin_dir="bin", programs=('ffmpeg', 'ffprobe')),
            ToolSpec("ffmpeg-play-sdk", "laputa-systems/ffmpeg-build", "ffmpeg-play-sdk", "std", versioned=True, prefix="top"),
            ToolSpec("ffmpeg-fixtures", "laputa-systems/ffmpeg-build", "ffmpeg-fixtures", "std", versioned=True, prefix="top", bin_dir="bin", programs=('ffmpeg', 'ffprobe')),
            ToolSpec(
                "mold",
                "joshuarli/mold",
                "mold",
                "mold",
                versioned=True,
                checksum_name="checksums",
                prefix="top",
                bin_dir="bin",
                programs=("mold",),
            ),
        )
    }
)


@dataclass(frozen=True)
class AssetPin:
    """One locked release asset: its name, byte size, and SHA-256."""

    name: str
    size: int
    sha256: str


@dataclass(frozen=True)
class ToolEntry:
    """The locked release of one tool, with an asset pin per target triple."""

    tool: str
    repository: str
    tag: str
    product: str
    version: str
    assets: Mapping[str, AssetPin]

    def asset_for(self, triple: str) -> AssetPin:
        """The pin for `triple`, or raise ToolError."""
        try:
            return self.assets[triple]
        except KeyError:
            raise ToolError(f"{self.tool} {self.tag}: no asset for target {triple!r}") from None

    def as_dict(self) -> dict[str, Any]:
        return {
            "repository": self.repository,
            "tag": self.tag,
            "product": self.product,
            "version": self.version,
            "assets": {
                triple: {"name": pin.name, "size": pin.size, "sha256": pin.sha256}
                for triple, pin in self.assets.items()
            },
        }


@dataclass(frozen=True)
class ToolsLock:
    """A validated `tools.lock.json`."""

    path: Path
    entries: Mapping[str, ToolEntry]

    def entry(self, tool: str) -> ToolEntry:
        """The entry for `tool`, or raise ToolError."""
        try:
            return self.entries[tool]
        except KeyError:
            raise ToolError(f"{self.path}: no entry for tool {tool!r}") from None


def spec_for(tool: str) -> ToolSpec:
    """The tool-table spec for `tool`, or raise ToolError."""
    try:
        return TOOLS[tool]
    except KeyError:
        raise ToolError(f"unknown tool {tool!r} (known: {sorted(TOOLS)})") from None


def _read_json(path: Path | str) -> tuple[Path, dict[str, Any]]:
    path = Path(path)
    try:
        document = json.loads(path.read_bytes())
    except (OSError, UnicodeDecodeError) as error:
        raise locks.LockError(path, f"cannot read: {error}") from error
    except json.JSONDecodeError as error:
        raise locks.LockError(path, f"invalid JSON: {error}") from error
    if not isinstance(document, dict):
        raise locks.LockError(path, "expected a JSON object")
    return path, document


def _require_keys(path: Path, where: str, entry: Mapping[str, Any], allowed: frozenset[str]) -> None:
    extra = sorted(set(entry) - allowed)
    missing = sorted(allowed - set(entry))
    if extra or missing:
        parts = []
        if missing:
            parts.append(f"missing {missing}")
        if extra:
            parts.append(f"unexpected {extra}")
        raise locks.LockError(path, f"{where}: {'; '.join(parts)}")


def _text(path: Path, where: str, entry: Mapping[str, Any], key: str) -> str:
    value = entry.get(key)
    if not isinstance(value, str) or not value:
        raise locks.LockError(path, f"{where}: {key} must be a nonempty string")
    return value


def _entry(path: Path, tool: str, raw: object) -> ToolEntry:
    spec = TOOLS.get(tool)
    if spec is None:
        raise locks.LockError(path, f"tools.{tool}: unknown tool (known: {sorted(TOOLS)})")
    where = f"tools.{tool}"
    if not isinstance(raw, dict):
        raise locks.LockError(path, f"{where}: expected an object")
    _require_keys(path, where, raw, _LOCK_KEYS)
    repository = _text(path, where, raw, "repository")
    if repository != spec.repository:
        raise locks.LockError(path, f"{where}: repository {repository!r} != {spec.repository!r}")
    tag = _text(path, where, raw, "tag")
    product = _text(path, where, raw, "product")
    if product != spec.product:
        raise locks.LockError(path, f"{where}: product {product!r} != {spec.product!r}")
    version = raw.get("version")
    if not isinstance(version, str):
        raise locks.LockError(path, f"{where}: version must be a string")
    if spec.versioned and not version:
        raise locks.LockError(path, f"{where}: version must be nonempty for {tool}")
    if not spec.versioned and version:
        raise locks.LockError(path, f"{where}: {tool} is unversioned; version must be empty")
    raw_assets = raw.get("assets")
    if not isinstance(raw_assets, dict) or not raw_assets:
        raise locks.LockError(path, f"{where}: assets must be a nonempty object")
    assets: dict[str, AssetPin] = {}
    for triple, pin_raw in raw_assets.items():
        asset_where = f"{where}.assets.{triple}"
        if triple not in targets.TARGETS:
            raise locks.LockError(path, f"{asset_where}: unsupported target {triple!r}")
        if not isinstance(pin_raw, dict):
            raise locks.LockError(path, f"{asset_where}: expected an object")
        _require_keys(path, asset_where, pin_raw, _ASSET_KEYS)
        name = _text(path, asset_where, pin_raw, "name")
        expected = spec.asset_name(version, triple)
        if name != expected:
            raise locks.LockError(path, f"{asset_where}: name {name!r} != {expected!r}")
        size = pin_raw.get("size")
        if type(size) is not int or size < 0:
            raise locks.LockError(path, f"{asset_where}: size must be a nonnegative integer")
        sha256 = pin_raw.get("sha256")
        if not hashing.is_sha256(sha256):
            raise locks.LockError(path, f"{asset_where}: sha256 must be 64 lowercase hex digits")
        assets[triple] = AssetPin(name=name, size=size, sha256=sha256)
    return ToolEntry(
        tool=tool,
        repository=repository,
        tag=tag,
        product=product,
        version=version,
        assets=MappingProxyType(assets),
    )


def load_lock(path: Path | str) -> ToolsLock:
    """Load and validate `tools.lock.json` (schema 1)."""
    path, document = _read_json(path)
    _require_keys(path, "lock", document, frozenset({"schema", "tools"}))
    schema = document.get("schema")
    if type(schema) is not int or schema != LOCK_SCHEMA:
        raise locks.LockError(path, f"schema must be {LOCK_SCHEMA}, found {schema!r}")
    raw_tools = document.get("tools")
    if not isinstance(raw_tools, dict):
        raise locks.LockError(path, "tools must be an object")
    entries = {tool: _entry(path, tool, raw) for tool, raw in raw_tools.items()}
    return ToolsLock(path, MappingProxyType(entries))


def _fetch(url: str) -> bytes:
    import urllib.request

    request = urllib.request.Request(url, headers=_USER_AGENT_HEADERS)
    with urllib.request.urlopen(request, timeout=_DOWNLOAD_TIMEOUT) as response:
        return bytes(response.read())


def _release_url(repository: str, tag: str, name: str) -> str:
    from urllib.parse import quote

    base = quote(f"{repository}/releases/download/{tag}")
    return f"https://github.com/{base}/{quote(name)}"


def _api_url(repository: str, tag: str) -> str:
    from urllib.parse import quote

    return f"https://api.github.com/repos/{repository}/releases/tags/{quote(tag)}"


def _parse_sums(text: str, path: Path) -> dict[str, str]:
    sums: dict[str, str] = {}
    for number, line in enumerate(text.splitlines(), 1):
        match = _SUMS_LINE.fullmatch(line)
        if match is None:
            raise locks.LockError(path, f"line {number}: malformed checksum line {line!r}")
        digest, name = match.groups()
        if name in sums:
            raise locks.LockError(path, f"line {number}: duplicate asset {name!r}")
        sums[name] = digest
    if not sums:
        raise locks.LockError(path, "checksum file lists no assets")
    return sums


def lock_entry(tool: str, tag: str) -> ToolEntry:
    """Build a lock entry for `tool` at release `tag` from the release's checksum file.

    Fetches the checksum file and the GitHub release API over HTTPS; every asset
    the tool table matches for a supported triple is pinned with its size and
    digest. Raises LockError or ToolError when the release does not fit.
    """
    spec = spec_for(tool)
    if not tag:
        raise ToolError(f"{tool}: tag must be nonempty")
    sums_url = _release_url(spec.repository, tag, spec.checksum_name)
    try:
        sums_text = _fetch(sums_url).decode()
    except (OSError, UnicodeDecodeError) as error:
        raise ToolError(f"{tool}: cannot fetch {sums_url}: {error}") from error
    sums = _parse_sums(sums_text, Path(sums_url))
    try:
        api = json.loads(_fetch(_api_url(spec.repository, tag)))
    except (OSError, json.JSONDecodeError) as error:
        raise ToolError(f"{tool}: cannot fetch release API for {spec.repository}@{tag}: {error}") from error
    sizes: dict[str, int] = {}
    assets = api.get("assets", []) if isinstance(api, dict) else []
    for asset in assets:
        name, size = asset.get("name"), asset.get("size")
        if isinstance(name, str) and type(size) is int:
            sizes[name] = size
    pins: dict[str, AssetPin] = {}
    versions: set[str] = set()
    for triple in targets.TRIPLES:
        for name, digest in sums.items():
            found = spec.match_asset(name, triple)
            if found is None:
                continue
            if name not in sizes:
                raise ToolError(f"{tool}: release API has no size for asset {name!r}")
            pins[triple] = AssetPin(name=name, size=sizes[name], sha256=digest)
            versions.add(found)
            break
    if not pins:
        raise ToolError(f"{tool} {tag}: no assets match the tool table in {spec.checksum_name}")
    if len(versions) > 1:
        raise ToolError(f"{tool} {tag}: assets disagree on version: {sorted(versions)}")
    version = versions.pop()
    return ToolEntry(
        tool=tool,
        repository=spec.repository,
        tag=tag,
        product=spec.product,
        version=version,
        assets=MappingProxyType(pins),
    )


def write_lock(path: Path | str, entry: ToolEntry) -> ToolsLock:
    """Add or replace `entry` in the lock file at `path` and return the reloaded lock."""
    from . import _atomic

    path = Path(path)
    tools_map: dict[str, Any] = {}
    if path.exists():
        existing = load_lock(path)
        tools_map = {name: item.as_dict() for name, item in existing.entries.items()}
    tools_map[entry.tool] = entry.as_dict()
    document = {"schema": LOCK_SCHEMA, "tools": tools_map}
    text = json.dumps(document, indent=2, sort_keys=True) + "\n"
    with _atomic.atomic_file(path) as handle:
        handle.write(text.encode())
    return load_lock(path)


def _resolve_lock(lock: ToolsLock | Path | str) -> ToolsLock:
    if isinstance(lock, ToolsLock):
        return lock
    return load_lock(lock)


def _resolve_target(target: str | targets.Target | None) -> str:
    if target is None:
        return targets.native_target().triple
    if isinstance(target, targets.Target):
        return target.triple
    return targets.target_for_triple(target).triple


def _install_entries(lock: ToolsLock, tool: str) -> tuple[ToolEntry, ...]:
    entry = lock.entry(tool)
    if tool != "kache":
        return (entry,)
    engine = lock.entry("kache-engine")
    if entry.tag != engine.tag:
        raise ToolError("kache and kache-engine must pin the same release tag")
    return entry, engine


def cache_key(lock: ToolsLock | Path | str, tools: list[str], target: str | targets.Target | None = None) -> str:
    """A stable digest of the selected entries' pins for one target, for CI caching."""
    import hashlib

    resolved = _resolve_lock(lock)
    triple = _resolve_target(target)
    selected = []
    for tool in sorted(tools):
        for entry in _install_entries(resolved, tool):
            pin = entry.asset_for(triple)
            selected.append({"tool": entry.tool, "name": pin.name, "size": pin.size, "sha256": pin.sha256})
    canonical = json.dumps(selected, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()


def _member_parts(name: str) -> list[str]:
    if PurePosixPath(name).is_absolute():
        raise ToolError(f"unsafe archive member path: {name!r}")
    parts = [part for part in name.split("/") if part not in ("", ".")]
    if not parts or any(part == ".." for part in parts):
        raise ToolError(f"unsafe archive member path: {name!r}")
    return parts


def _inside(root: Path, candidate: Path) -> bool:
    try:
        candidate.relative_to(root)
    except ValueError:
        return False
    return True


def _check_link(member_dir: str, linkname: str) -> None:
    if not linkname or PurePosixPath(linkname).is_absolute():
        raise ToolError(f"unsafe archive link target: {linkname!r}")
    resolved = posixpath.normpath(posixpath.join(member_dir, linkname))
    if resolved == ".." or resolved.startswith("../"):
        raise ToolError(f"archive link escapes the root: {linkname!r}")


def _extract(archive: Path, destination: Path) -> None:
    """Extract `archive` into `destination`, rejecting escapes and non-file members."""
    import shutil
    import tarfile

    try:
        with tarfile.open(archive) as tar:
            members = tar.getmembers()
            checked: list[tuple[tarfile.TarInfo, list[str]]] = []
            for member in members:
                parts = _member_parts(member.name)
                member_dir = posixpath.dirname(posixpath.join(*parts))
                if member.issym():
                    _check_link(member_dir, member.linkname)
                elif not (member.isreg() or member.isdir()):
                    raise ToolError(
                        f"{archive.name}: unsupported member type {member.type!r} in {member.name!r}"
                    )
                checked.append((member, parts))
            root_real = destination.resolve()
            for member, parts in checked:
                target = destination.joinpath(*parts)
                if not _inside(root_real, target.parent.resolve()):
                    raise ToolError(f"{archive.name}: member path escapes the root: {member.name!r}")
                if member.isdir():
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                if member.issym():
                    if target.is_symlink() or target.exists():
                        target.unlink()
                    os.symlink(member.linkname, target)
                    continue
                source = tar.extractfile(member)
                assert source is not None
                with source, target.open("wb") as output:
                    shutil.copyfileobj(source, output)
                target.chmod(member.mode & 0o777 or 0o644)
    except tarfile.TarError as error:
        raise ToolError(f"{archive.name}: not a readable tar archive: {error}") from error


def _payload(root: Path, spec: ToolSpec) -> Path:
    """The directory `bin_dir` is relative to: the single top-level directory for "top" archives."""
    if spec.prefix == "flat":
        return root
    entries = list(root.iterdir())
    if len(entries) != 1 or not entries[0].is_dir() or entries[0].is_symlink():
        raise ToolError(f"{spec.tool}: archive lacks a single top-level directory")
    return entries[0]


def _bin_dir(payload: Path, spec: ToolSpec) -> Path:
    """The payload-relative directory holding the programs."""
    candidate = spec.program_dir(payload)
    if not candidate.is_dir():
        raise ToolError(f"{spec.tool}: archive has no {spec.bin_dir} directory")
    return candidate


def _publish_binaries(directory: Path, spec: ToolSpec, pin: AssetPin) -> None:
    """Rename bare-archive payloads to their command names.

    A bare release ships the program as `<product>-<triple>`; consumers put the
    bin directory on PATH, so it must appear as `<product>` and stay executable.
    """
    if spec.layout not in {"bare", "bare-static"}:
        return
    source = directory / pin.name.removesuffix(".tar.xz")
    if not source.is_file() or source.is_symlink():
        if spec.layout == "bare-static":
            raise ToolError(f"{pin.name}: missing executable {source.name}")
        return
    target = directory / spec.product
    source.replace(target)
    target.chmod(0o755)


def cached(lock: ToolsLock, tool: str, cache_dir: Path | str, target: str | targets.Target | None = None) -> Path:
    """Return a previously installed locked tool without modifying the cache."""
    selected = _install_entries(lock, tool)
    triple = _resolve_target(target)
    pins = [entry.asset_for(triple) for entry in selected]
    digest = pins[0].sha256 if len(pins) == 1 else cache_key(lock, [tool], target=triple)
    root = Path(cache_dir) / tool / digest
    program_dir = spec_for(tool).program_dir(root)
    if root.is_symlink() or not root.is_dir() or not program_dir.is_dir():
        raise ToolError(f"{tool}: locked tool is not installed; run buildlib tools install")
    if not _inside(root.resolve(), program_dir.resolve()):
        import shlex

        raise ToolError(
            f"{tool}: locked program directory {program_dir} escapes {root}; "
            f"remove {shlex.quote(str(root))} and run buildlib tools install {shlex.quote(tool)} "
            f"--lock {shlex.quote(str(lock.path))} --cache {shlex.quote(str(cache_dir))}"
        )
    for name in spec_for(tool).programs:
        program = program_dir / name
        if not program.is_file() or not os.access(program, os.X_OK) or not _inside(root.resolve(), program.resolve()):
            import shlex

            raise ToolError(
                f"{tool}: locked executable {program} is missing or not executable; "
                f"remove {shlex.quote(str(root))} and run buildlib tools install {shlex.quote(tool)} "
                f"--lock {shlex.quote(str(lock.path))} --cache {shlex.quote(str(cache_dir))}"
            )
    return program_dir


def install(
    lock: ToolsLock | Path | str,
    tool: str,
    cache_dir: Path | str,
    target: str | targets.Target | None = None,
) -> Path:
    """Install `tool` from the lock into `cache_dir`; return its bin directory.

    The cache lives at `<cache_dir>/<tool>/<digest>/`. A hit returns without network
    access. A miss verifies each pinned asset before extraction and publishes the
    installation with one rename. Kache installs both binaries from the same release.
    """
    resolved = _resolve_lock(lock)
    selected = _install_entries(resolved, tool)
    spec = spec_for(tool)
    triple = _resolve_target(target)
    entries = [(entry, entry.asset_for(triple)) for entry in selected]
    digest = entries[0][1].sha256
    if len(entries) > 1:
        digest = cache_key(resolved, [tool], target=triple)
    cache = Path(cache_dir) / tool
    final = cache / digest
    cached = spec.program_dir(final)
    if final.is_symlink() or (final.exists() and not final.is_dir()):
        raise ToolError(f"{tool}: cache path {final} is not a directory")
    final_is_dir = final.is_dir()
    if final_is_dir and cached.is_dir():
        return cached

    import shutil
    import tempfile

    if final_is_dir:
        shutil.rmtree(final)
    cache.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(dir=cache))
    try:
        tree = staging / digest
        tree.mkdir()
        payload = tree
        for entry, pin in entries:
            archive = staging / pin.name
            item = locks.Input(
                name=pin.name,
                version=entry.version or entry.tag,
                sha256=pin.sha256,
                urls=(_release_url(entry.repository, entry.tag, pin.name),),
                size=pin.size,
            )
            locks.fetch_input(item, archive)
            asset_spec = spec_for(entry.tool)
            if len(entries) == 1:
                _extract(archive, tree)
                payload = _payload(tree, asset_spec)
                _publish_binaries(_bin_dir(payload, asset_spec), asset_spec, pin)
            else:
                asset_tree = staging / entry.tool
                asset_tree.mkdir()
                _extract(archive, asset_tree)
                _publish_binaries(asset_tree, asset_spec, pin)
                (asset_tree / entry.tool).rename(tree / entry.tool)
        if final.exists() or final.is_symlink():
            if final.is_dir() and spec.program_dir(final).is_dir():
                shutil.rmtree(staging)
                return spec.program_dir(final)
            raise ToolError(f"{tool}: cache path {final} appeared during install")
        os.rename(payload, final)
    except BaseException:
        shutil.rmtree(staging)
        raise
    shutil.rmtree(staging)
    return spec.program_dir(final)


__all__ = [
    "LOCK_SCHEMA",
    "TOOLS",
    "AssetPin",
    "ToolEntry",
    "ToolError",
    "ToolSpec",
    "ToolsLock",
    "cache_key",
    "cached",
    "install",
    "load_lock",
    "lock_entry",
    "spec_for",
    "write_lock",
]

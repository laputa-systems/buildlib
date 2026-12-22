"""Install laputa-owned released tools from a pinned `tools.lock.json`.

A lock entry names the producer repository, release tag, product, version, and one
asset per target triple with its size and SHA-256. `install` downloads only on a
cache miss into `<cache>/<tool>/<sha256>/`, verifies size and digest before
extraction, extracts defensively, and publishes the directory atomically.
`record_selection` checks that PATH selects the installed programs and records
them in a JSON receipt.
"""

from __future__ import annotations

import json
import os
import re
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from types import MappingProxyType
from typing import Any, Literal

from . import hashing, targets
from ._dirpath import DIRECTORY_FLAGS, DirectoryPath, _open_parent
from ._lock_support import USER_AGENT as USER_AGENT
from ._lock_support import lock_error, request_error_text

LOCK_SCHEMA = 1
_USER_AGENT_HEADERS = {"User-Agent": USER_AGENT}
_DOWNLOAD_TIMEOUT = 120.0
_SUMS_LINE = re.compile(r"([0-9a-f]{64})  (.+)\Z")
_READ_CHUNK = 1 << 20
MANIFEST_NAME = ".buildlib-manifest"
_MANIFEST_HEADER = "buildlib-manifest 1"
_MANIFEST_LIMIT = 16 << 20
_REGULAR_READ_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
_MANIFEST_FILE = re.compile(r"f ([0-7]{4}) (0|[1-9][0-9]*) ([0-9a-f]{64}) ([^ \n]+)")
_MANIFEST_LINK = re.compile(r"l - - ([^ \n]+) ([^ \n]+)")
_MANIFEST_ESCAPED = re.compile(r"(?:[^%\x00-\x20\x7f]|%(?:[01][0-9A-F]|20|25|7F))+")
_STAGING_NAME = re.compile(r"\.buildlib-stage-([0-9a-f]{64})-([1-9][0-9]{0,9})-[0-9a-f]{32}")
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
    (`<product>-<version>-<arch>-linux-musl.tar.xz`; releases made before mold
    switched to tar.xz carry `.tar.gz` and still match). `prefix` is "flat" when the
    archive root is the payload or "top" when a single top-level directory wraps
    it. `bin_dir` is the payload-relative directory holding the programs; empty
    means the payload root itself. `flat_fallback` accepts a payload without
    `bin_dir` and uses its root instead: git-build releases before the
    relocatable bin/libexec/share layout shipped a flat bundle, and consumer
    locks still pin them; drop it once no approved lock pins a flat release.
    `aliases` names links to a bare product that make it run under another name;
    shuck runs its ShellCheck compatibility mode when invoked as `shellcheck`.
    `programs` lists the required executable names in the installed directory.
    `triples` lists the targets the tool releases; a lock must pin every one of them.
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
    aliases: tuple[str, ...] = ()
    programs: tuple[str, ...] = ()
    triples: tuple[str, ...] = targets.TRIPLES

    def program_dir(self, payload: Path) -> Path:
        """The directory under `payload` that holds the programs."""
        return _program_path(payload, self)

    def _bare_asset_name(self, target: targets.Target) -> str:
        suffix = "-static" if self.layout == "bare-static" and target.is_linux else ""
        return f"{self.product}-{target.triple}{suffix}.tar.xz"

    def asset_name(self, version: str, triple: str) -> str:
        """The release asset name for `version` on `triple`."""
        target = targets.target_for_triple(triple)
        if self.layout in {"bare", "bare-static"}:
            return self._bare_asset_name(target)
        if self.layout == "mold":
            return f"{self.product}-{version}-{target.machine}-linux-musl.tar.xz"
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
                rf"^{product}-(?P<version>{_VERSION})-{re.escape(target.machine)}-linux-musl\.tar\.(?:xz|gz)$"
            )
        else:
            pattern = rf"^{product}-(?P<version>{_VERSION})-{re.escape(target.triple)}\.tar\.xz$"
        match = re.fullmatch(pattern, name)
        if match is None:
            return None
        version = match.group("version")
        assert isinstance(version, str)
        return version


_LINUX_TRIPLES = tuple(triple for triple in targets.TRIPLES if targets.target_for_triple(triple).is_linux)

TOOLS: Mapping[str, ToolSpec] = MappingProxyType(
    {
        spec.tool: spec
        for spec in (
            ToolSpec("gluon", "laputa-systems/gluon", "gluon", "bare", versioned=False, programs=('gluon-build', 'meson', 'ninja')),
            ToolSpec("rg", "laputa-systems/rg", "rg", "bare", versioned=False, programs=('rg',)),
            ToolSpec("fd", "laputa-systems/fd", "fd", "bare", versioned=False, programs=('fd',)),
            ToolSpec("jaq", "laputa-systems/jaq", "jaq", "bare", versioned=False, programs=('jaq',)),
            ToolSpec("ast-grep", "laputa-systems/ast-grep", "ast-grep", "bare", versioned=False, programs=('ast-grep',)),
            ToolSpec("gh", "joshuarli/gh", "gh", "bare", versioned=False, programs=("gh",)),
            ToolSpec(
                "shuck",
                "joshuarli/shck",
                "shuck",
                "bare-static",
                versioned=False,
                aliases=("shellcheck",),
                programs=("shuck", "shellcheck"),
            ),
            ToolSpec("bun", "laputa-systems/bun-build", "bun", "std", versioned=True, prefix="top", bin_dir="bin", programs=("bun",)),
            ToolSpec("kache", "joshuarli/kache", "kache", "bare-static", versioned=False, programs=('kache', 'kache-engine')),
            ToolSpec("kache-engine", "joshuarli/kache", "kache-engine", "bare-static", versioned=False, programs=('kache-engine',)),
            ToolSpec("git", "laputa-systems/git-build", "git", "std", versioned=True, bin_dir="bin", flat_fallback=True, programs=('git',)),
            ToolSpec("ssh", "laputa-systems/ssh-build", "ssh", "std", versioned=True, programs=('ssh',)),
            ToolSpec("oxish", "laputa-systems/ssh-build", "oxish", "std", versioned=True, bin_dir="bin", programs=('oxish',)),
            ToolSpec("cmake", "laputa-systems/cmake-build", "cmake", "std", versioned=True, prefix="top", bin_dir="bin", programs=('cmake',)),
            ToolSpec("node", "laputa-systems/node-build", "node", "std", versioned=True, prefix="top", bin_dir="bin", programs=('node',)),
            ToolSpec("cpython", "laputa-systems/python-build", "cpython", "std", versioned=True, prefix="top", bin_dir="bin", programs=('python3',)),
            ToolSpec("llvm", "laputa-systems/llvm-prebuilt-musl", "llvm", "std", versioned=True, prefix="top", bin_dir="bin", programs=('clang',), triples=_LINUX_TRIPLES),
            ToolSpec("llvm-dev", "laputa-systems/llvm-prebuilt-musl", "llvm-dev", "std", versioned=True, prefix="top", bin_dir="bin", programs=('llvm-config',), triples=_LINUX_TRIPLES),
            ToolSpec("zig", "laputa-systems/zig-build", "zig", "std", versioned=True, prefix="top", bin_dir="bin", programs=('zig',)),
            ToolSpec("forge", "laputa-systems/forge", "forge", "std", versioned=True, prefix="top", bin_dir="bin", programs=("forge",)),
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
                triples=_LINUX_TRIPLES,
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
        raise lock_error(path, f"cannot read: {error}") from error
    except json.JSONDecodeError as error:
        raise lock_error(path, f"invalid JSON: {error}") from error
    if not isinstance(document, dict):
        raise lock_error(path, "expected a JSON object")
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
        raise lock_error(path, f"{where}: {'; '.join(parts)}")


def _text(path: Path, where: str, entry: Mapping[str, Any], key: str) -> str:
    value = entry.get(key)
    if not isinstance(value, str) or not value:
        raise lock_error(path, f"{where}: {key} must be a nonempty string")
    return value


def _entry(path: Path, tool: str, raw: object) -> ToolEntry:
    spec = TOOLS.get(tool)
    if spec is None:
        raise lock_error(path, f"tools.{tool}: unknown tool (known: {sorted(TOOLS)})")
    where = f"tools.{tool}"
    if not isinstance(raw, dict):
        raise lock_error(path, f"{where}: expected an object")
    _require_keys(path, where, raw, _LOCK_KEYS)
    repository = _text(path, where, raw, "repository")
    if repository != spec.repository:
        raise lock_error(path, f"{where}: repository {repository!r} != {spec.repository!r}")
    tag = _text(path, where, raw, "tag")
    product = _text(path, where, raw, "product")
    if product != spec.product:
        raise lock_error(path, f"{where}: product {product!r} != {spec.product!r}")
    version = raw.get("version")
    if not isinstance(version, str):
        raise lock_error(path, f"{where}: version must be a string")
    if spec.versioned and not version:
        raise lock_error(path, f"{where}: version must be nonempty for {tool}")
    if not spec.versioned and version:
        raise lock_error(path, f"{where}: {tool} is unversioned; version must be empty")
    raw_assets = raw.get("assets")
    if not isinstance(raw_assets, dict) or not raw_assets:
        raise lock_error(path, f"{where}: assets must be a nonempty object")
    assets: dict[str, AssetPin] = {}
    for triple, pin_raw in sorted(raw_assets.items()):
        asset_where = f"{where}.assets.{triple}"
        if triple not in targets.TARGETS:
            raise lock_error(path, f"{asset_where}: unsupported target {triple!r}")
        if not isinstance(pin_raw, dict):
            raise lock_error(path, f"{asset_where}: expected an object")
        _require_keys(path, asset_where, pin_raw, _ASSET_KEYS)
        name = _text(path, asset_where, pin_raw, "name")
        expected = spec.asset_name(version, triple)
        legacy = expected.removesuffix(".xz") + ".gz" if spec.layout == "mold" else expected
        if name not in {expected, legacy}:
            raise lock_error(path, f"{asset_where}: name {name!r} != {expected!r}")
        size = pin_raw.get("size")
        if type(size) is not int or size < 0:
            raise lock_error(path, f"{asset_where}: size must be a nonnegative integer")
        sha256 = pin_raw.get("sha256")
        if not hashing.is_sha256(sha256):
            raise lock_error(path, f"{asset_where}: sha256 must be 64 lowercase hex digits")
        assets[triple] = AssetPin(name=name, size=size, sha256=sha256)
    return ToolEntry(
        tool=tool,
        repository=repository,
        tag=tag,
        product=product,
        version=version,
        assets=MappingProxyType({triple: assets[triple] for triple in raw_assets}),
    )


def load_lock(path: Path | str) -> ToolsLock:
    """Load and validate `tools.lock.json` (schema 1)."""
    path, document = _read_json(path)
    _require_keys(path, "lock", document, frozenset({"schema", "tools"}))
    schema = document.get("schema")
    if type(schema) is not int or schema != LOCK_SCHEMA:
        raise lock_error(path, f"schema must be {LOCK_SCHEMA}, found {schema!r}")
    raw_tools = document.get("tools")
    if not isinstance(raw_tools, dict):
        raise lock_error(path, "tools must be an object")
    entries = {tool: _entry(path, tool, raw) for tool, raw in sorted(raw_tools.items())}
    return ToolsLock(path, MappingProxyType({tool: entries[tool] for tool in raw_tools}))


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
            raise lock_error(path, f"line {number}: malformed checksum line {line!r}")
        digest, name = match.groups()
        if name in sums:
            raise lock_error(path, f"line {number}: duplicate asset {name!r}")
        sums[name] = digest
    if not sums:
        raise lock_error(path, "checksum file lists no assets")
    return sums


def lock_entry(tool: str, tag: str) -> ToolEntry:
    """Build a lock entry for `tool` at release `tag` from the release's checksum file.

    Fetches the checksum file and the GitHub release API over HTTPS; every asset
    the tool table matches for a supported triple is pinned with its size and
    digest. Raises LockError or ToolError when the release does not fit, including when it
    lacks an asset for a target the tool releases (a Linux-first release whose macOS
    assets are not uploaded yet).
    """
    spec = spec_for(tool)
    if not tag:
        raise ToolError(f"{tool}: tag must be nonempty")
    sums_url = _release_url(spec.repository, tag, spec.checksum_name)
    try:
        sums_text = _fetch(sums_url).decode()
    except (OSError, UnicodeDecodeError) as error:
        raise ToolError(f"{tool}: cannot fetch {sums_url}: {request_error_text(error)}") from error
    sums = _parse_sums(sums_text, Path(sums_url))
    try:
        api = json.loads(_fetch(_api_url(spec.repository, tag)))
    except (OSError, json.JSONDecodeError) as error:
        raise ToolError(f"{tool}: cannot fetch release API for {spec.repository}@{tag}: {request_error_text(error)}") from error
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
    missing = [triple for triple in spec.triples if triple not in pins]
    if missing:
        raise ToolError(f"{tool} {tag}: {spec.checksum_name} lacks assets for targets: {missing}")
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


def _inside(root: Path, candidate: Path) -> bool:
    try:
        candidate.relative_to(root)
    except ValueError:
        return False
    return True


def _extract(archive: DirectoryPath, destination: DirectoryPath) -> None:
    from . import archive as archives

    try:
        # `_contain_links` judges chains of links against the payload, which is stricter.
        archives._extract_members(archive, destination, destination.resolve(), set())
    except archives.ArchiveError as error:
        raise ToolError(str(error)) from error


def _payload(root: DirectoryPath, spec: ToolSpec) -> DirectoryPath:
    """The directory `bin_dir` is relative to: the single top-level directory for "top" archives."""
    if spec.prefix == "flat":
        return root
    entries = list(root.iterdir())
    if len(entries) != 1 or not entries[0].is_dir() or entries[0].is_symlink():
        raise ToolError(f"{spec.tool}: archive lacks a single top-level directory")
    return entries[0]


def _walk_link(payload: Path | DirectoryPath, parts: list[str], target: str, depth: int) -> list[str] | None:
    """The payload-relative components `target` reaches from `parts`, or None when it leaves the payload."""
    if depth > 40 or target.startswith("/"):
        return None
    current = list(parts)
    for component in target.split("/"):
        if component in ("", "."):
            continue
        if component == "..":
            if not current:
                return None
            current.pop()
            continue
        candidate = payload / Path(*current, component)
        if candidate.is_symlink():
            reached = _walk_link(payload, current, str(candidate.readlink()), depth + 1)
            if reached is None:
                return None
            current = reached
        else:
            current.append(component)
    return current


def _contain_links(payload: Path | DirectoryPath, tool: str) -> None:
    """Refuse symlinks that will leave the payload once it is published."""
    pending = [payload]
    while pending:
        for path in pending.pop().iterdir():
            if path.is_symlink():
                relative = Path(str(path)).relative_to(str(payload))
                if _walk_link(payload, list(relative.parent.parts), str(path.readlink()), 0) is None:
                    raise ToolError(f"{tool}: link {relative} leaves the payload")
            elif path.is_dir():
                pending.append(path)


def _bin_dir(payload: DirectoryPath, spec: ToolSpec) -> DirectoryPath:
    """The payload-relative directory holding the programs."""
    candidate = _program_path(payload, spec)
    if not candidate.is_dir():
        raise ToolError(f"{spec.tool}: archive has no {spec.bin_dir} directory")
    return candidate


def _program_path[Entry: (Path, DirectoryPath)](root: Entry, spec: ToolSpec) -> Entry:
    candidate = root / spec.bin_dir
    return root if spec.flat_fallback and not candidate.is_dir() else candidate


def _publish_binaries(directory: DirectoryPath, spec: ToolSpec, pin: AssetPin) -> None:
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
    source.rename(target)
    target.chmod(0o755)
    for alias in spec.aliases:
        try:
            (directory / alias).symlink_to(spec.product)
        except FileExistsError:
            raise ToolError(f"{pin.name}: archive already has {alias}") from None


def _entry_root(
    lock: ToolsLock, tool: str, cache_dir: Path | str, target: str | targets.Target | None,
) -> tuple[Path, str]:
    selected = _install_entries(lock, tool)
    triple = _resolve_target(target)
    pins = [entry.asset_for(triple) for entry in selected]
    digest = pins[0].sha256 if len(pins) == 1 else cache_key(lock, [tool], target=triple)
    return Path(cache_dir) / tool / digest, triple


def cached(lock: ToolsLock, tool: str, cache_dir: Path | str, target: str | targets.Target | None = None) -> Path:
    """Return a previously installed locked tool without modifying the cache."""
    root, triple = _entry_root(lock, tool, cache_dir, target)
    try:
        return _program_directory(tool, root)
    except ToolError as error:
        import shlex

        if root.is_symlink() or (root.exists() and not root.is_dir()):
            action = f"remove {shlex.quote(str(root))} and run"
        else:
            action = "replace this entry with"
        raise ToolError(
            f"{error}; {action} buildlib tools install {shlex.quote(tool)} "
            f"--lock {shlex.quote(str(lock.path))} --cache {shlex.quote(str(cache_dir))} --target {triple}"
        ) from None


def _resolved(path: Path | DirectoryPath) -> Path:
    return path.resolve()


def _program_directory[Entry: (Path, DirectoryPath)](tool: str, root: Entry) -> Entry:
    spec = spec_for(tool)
    program_dir = _program_path(root, spec)
    if root.is_symlink() or not root.is_dir():
        raise ToolError(f"{tool}: locked tool is not installed at {root}")
    if not program_dir.is_dir():
        raise ToolError(f"{tool}: locked program directory {program_dir} is missing from {root}")
    resolved = _resolved(root)
    if not _inside(resolved, _resolved(program_dir)):
        raise ToolError(f"{tool}: locked program directory {program_dir} escapes {root}")
    for name in spec.programs:
        program = program_dir / name
        if isinstance(program, Path):
            executable = (program.is_file() and os.access(program, os.X_OK)
                          and _inside(resolved, _resolved(program)))
        else:
            assert isinstance(root, DirectoryPath)
            executable = program.is_executable_within(root)
        if not executable:
            raise ToolError(f"{tool}: locked executable {program} is missing or not executable in {root}")
    return program_dir


def _installed_directory(tool: str, root: DirectoryPath, cache: Path) -> DirectoryPath | None:
    if root.is_symlink() or (root.exists() and not root.is_dir()):
        raise ToolError(f"{tool}: cache path {cache / root.path} is not a directory")
    try:
        return _program_directory(tool, root)
    except ToolError:
        return None


@dataclass(frozen=True)
class Verification:
    """The outcome of checking or repairing one installed cache entry.

    `status` is "verified" when every recorded file matches its manifest,
    "unverifiable" when the entry has no manifest (it was published before
    manifests existed, or by an interrupted publication), "failed" when the entry
    is unusable or differs from its manifest, and "repaired" after `repair`
    replaced the entry. `detail` names the first problem when there is one.
    """

    tool: str
    status: Literal["verified", "unverifiable", "failed", "repaired"]
    entry: Path
    detail: str = ""


class _ManifestError(Exception):
    pass


@dataclass(frozen=True)
class _Recorded:
    kind: Literal["f", "l"]
    path: str
    mode: str
    size: str
    digest: str
    target: str


def _escape_path(text: str) -> str:
    return "".join(f"%{ord(char):02X}" if ord(char) <= 0x20 or char in "\x7f%" else char for char in text)


def _unescape_path(text: str) -> str:
    if _MANIFEST_ESCAPED.fullmatch(text) is None:
        raise _ManifestError
    return re.sub(r"%([0-9A-F]{2})", lambda found: chr(int(found[1], 16)), text)


def _sort_key(name: str) -> bytes:
    try:
        return name.encode()
    except UnicodeEncodeError:
        raise ToolError(f"cannot record the non-UTF-8 name {name!r} in the manifest") from None


def _digest_descriptor(descriptor: int) -> tuple[str, int]:
    import hashlib

    digest = hashlib.sha256()
    size = 0
    while chunk := os.read(descriptor, _READ_CHUNK):
        digest.update(chunk)
        size += len(chunk)
    return digest.hexdigest(), size


def _manifest_lines(directory: int, prefix: str, lines: list[str]) -> None:
    import stat

    for name in sorted(os.listdir(directory), key=_sort_key):
        path = prefix + name
        if not prefix and name == MANIFEST_NAME:
            raise ToolError(f"archive already has {MANIFEST_NAME}")
        info = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if stat.S_ISDIR(info.st_mode):
            child = os.open(name, DIRECTORY_FLAGS, dir_fd=directory)
            try:
                _manifest_lines(child, path + "/", lines)
            finally:
                os.close(child)
        elif stat.S_ISLNK(info.st_mode):
            target = os.readlink(name, dir_fd=directory)
            _sort_key(target)
            lines.append(f"l - - {_escape_path(target)} {_escape_path(path)}")
        elif stat.S_ISREG(info.st_mode):
            descriptor = os.open(name, _REGULAR_READ_FLAGS, dir_fd=directory)
            try:
                digest, size = _digest_descriptor(descriptor)
                mode = stat.S_IMODE(os.fstat(descriptor).st_mode)
            finally:
                os.close(descriptor)
            lines.append(f"f {mode:04o} {size} {digest} {_escape_path(path)}")
        else:
            raise ToolError(f"{path}: not a regular file, directory or link")


def _open_entry(root: Path | DirectoryPath) -> int:
    if isinstance(root, DirectoryPath):
        with _open_parent(root.fd, root.path) as (parent, name):
            return os.open(name, DIRECTORY_FLAGS, dir_fd=parent)
    return os.open(root, DIRECTORY_FLAGS)


def _write_manifest(payload: DirectoryPath) -> None:
    import stat

    entry = _open_entry(payload)
    try:
        lines: list[str] = []
        _manifest_lines(entry, "", lines)
        data = "".join(f"{line}\n" for line in [_MANIFEST_HEADER, *lines, f"end {len(lines)}"]).encode()
        if len(data) > _MANIFEST_LIMIT:
            raise ToolError(f"{MANIFEST_NAME}: manifest too large")
        mode = stat.S_IMODE(os.fstat(entry).st_mode)
        if mode & 0o300 != 0o300:
            os.fchmod(entry, mode | 0o300)
        try:
            descriptor = os.open(MANIFEST_NAME, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=entry)
            with os.fdopen(descriptor, "wb") as handle:
                handle.write(data)
                os.fchmod(handle.fileno(), 0o644)
        finally:
            if mode & 0o300 != 0o300:
                os.fchmod(entry, mode)
    finally:
        os.close(entry)


def _read_manifest(entry: int) -> list[_Recorded] | None:
    import stat

    try:
        if not stat.S_ISREG(os.stat(MANIFEST_NAME, dir_fd=entry, follow_symlinks=False).st_mode):
            raise _ManifestError
        descriptor = os.open(MANIFEST_NAME, _REGULAR_READ_FLAGS, dir_fd=entry)
    except FileNotFoundError:
        return None
    except OSError:
        raise _ManifestError from None
    try:
        with os.fdopen(descriptor, "rb") as handle:
            if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                raise _ManifestError
            data = handle.read(_MANIFEST_LIMIT + 1)
        if len(data) > _MANIFEST_LIMIT:
            raise _ManifestError
        lines = data.decode().split("\n")
    except (OSError, UnicodeDecodeError):
        raise _ManifestError from None
    count = len(lines) - 3
    if count < 1 or lines[0] != _MANIFEST_HEADER or lines[-2:] != [f"end {count}", ""]:
        raise _ManifestError
    records = []
    paths: set[str] = set()
    for line in lines[1:-2]:
        if file := _MANIFEST_FILE.fullmatch(line):
            mode, size, digest, path = file.groups()
            record = _Recorded("f", _unescape_path(path), mode, size, digest, "")
        elif link := _MANIFEST_LINK.fullmatch(line):
            target, path = link.groups()
            record = _Recorded("l", _unescape_path(path), "", "", "", _unescape_path(target))
        else:
            raise _ManifestError
        if (record.path == MANIFEST_NAME or record.path in paths or "\0" in record.path
                or any(part in ("", ".", "..") for part in record.path.split("/"))):
            raise _ManifestError
        paths.add(record.path)
        records.append(record)
    return records


def _record_problem(directory: int, name: Path, record: _Recorded) -> str | None:
    import stat

    try:
        info = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        return f"{record.path}: missing"
    if record.kind == "l":
        if not stat.S_ISLNK(info.st_mode):
            return f"{record.path}: not a symlink"
        try:
            target = os.readlink(name, dir_fd=directory)
        except OSError:
            return f"{record.path}: unreadable"
        return None if target == record.target else f"{record.path}: link target changed"
    if not stat.S_ISREG(info.st_mode):
        return f"{record.path}: not a regular file"
    mode = f"{stat.S_IMODE(info.st_mode):04o}"
    if mode != record.mode:
        return f"{record.path}: mode {mode}, expected {record.mode}"
    if str(info.st_size) != record.size:
        return f"{record.path}: size {info.st_size}, expected {record.size}"
    try:
        descriptor = os.open(name, _REGULAR_READ_FLAGS, dir_fd=directory)
        try:
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                return f"{record.path}: not a regular file"
            digest, _ = _digest_descriptor(descriptor)
        finally:
            os.close(descriptor)
    except OSError:
        return f"{record.path}: unreadable"
    return None if digest == record.digest else f"{record.path}: sha256 mismatch"


def _manifest_problems(root: Path | DirectoryPath) -> list[str] | None:
    """The entry's differences from its manifest, or None when it has no manifest."""
    entry = _open_entry(root)
    try:
        try:
            records = _read_manifest(entry)
        except _ManifestError:
            return [f"{MANIFEST_NAME}: not a buildlib manifest"]
        if records is None:
            return None
        problems = []
        for record in records:
            try:
                with _open_parent(entry, Path(record.path)) as (parent, name):
                    problem = _record_problem(parent, name, record)
            except OSError:
                problem = f"{record.path}: missing"
            if problem is not None:
                problems.append(problem)
        return problems
    finally:
        os.close(entry)


def _verification[Entry: (Path, DirectoryPath)](tool: str, root: Entry, location: Path) -> Verification:
    try:
        _program_directory(tool, root)
    except ToolError as error:
        return Verification(tool, "failed", location, str(error))
    try:
        problems = _manifest_problems(root)
    except OSError as error:
        return Verification(tool, "failed", location, str(error))
    if problems is None:
        return Verification(tool, "unverifiable", location, f"no {MANIFEST_NAME}")
    if not problems:
        return Verification(tool, "verified", location)
    more = f" (and {len(problems) - 1} more)" if len(problems) > 1 else ""
    return Verification(tool, "failed", location, problems[0] + more)


def verify(
    lock: ToolsLock | Path | str,
    tool: str,
    cache_dir: Path | str,
    target: str | targets.Target | None = None,
) -> Verification:
    """Check an installed entry against the manifest written when it was published.

    The check validates the declared executables as `cached` does, then compares
    the mode, size and SHA-256 of every file the manifest records and the target of
    every recorded link. Files the manifest does not record are ignored. An entry
    published before manifests existed is "unverifiable", never "verified". The
    cache is not modified and no lock is taken, so a concurrent install can make
    the result transient.
    """
    root, _ = _entry_root(_resolve_lock(lock), tool, cache_dir, target)
    return _verification(tool, root, root)


def repair(
    lock: ToolsLock | Path | str,
    tool: str,
    cache_dir: Path | str,
    target: str | targets.Target | None = None,
) -> Verification:
    """Replace an entry that does not verify through the staged install.

    An entry that verifies is left untouched and makes no network request. A
    failed or unverifiable entry is replaced from the locked release under the
    cache lock, which also publishes its manifest. The result is "verified" or
    "repaired".
    """
    resolved = _resolve_lock(lock)
    root, _ = _entry_root(resolved, tool, cache_dir, target)
    _, replaced = _install(resolved, tool, cache_dir, target, repair=True)
    return Verification(tool, "repaired" if replaced else "verified", root)


RECEIPT_SCHEMA = 1


def _receipt_record(record: object) -> bool:
    if not isinstance(record, dict) or set(record) != {"tag", "version", "programs"}:
        return False
    programs = record["programs"]
    return (
        isinstance(record["tag"], str)
        and isinstance(record["version"], str)
        and isinstance(programs, dict)
        and all(isinstance(location, str) for location in programs.values())
    )


def _read_receipt(path: Path) -> dict[str, Any]:
    """The tools an earlier selection recorded in `path`, or none when it does not exist."""
    if not path.exists():
        return {}
    path, document = _read_json(path)
    records = document.get("tools")
    if (
        set(document) != {"schema", "tools"}
        or type(document["schema"]) is not int
        or document["schema"] != RECEIPT_SCHEMA
        or not isinstance(records, dict)
        or not all(_receipt_record(record) for record in records.values())
    ):
        raise lock_error(path, f"not a schema {RECEIPT_SCHEMA} selection receipt")
    return records


def record_selection(
    lock: ToolsLock | Path | str,
    tools: list[str],
    cache_dir: Path | str,
    receipt: Path | str,
    target: str | targets.Target | None = None,
    search_path: str | None = None,
) -> dict[str, Any]:
    """Check that `search_path` selects each installed tool's programs and record them in `receipt`.

    The receipt maps each tool to its locked tag and version and to the absolute
    path of every program. Tools that an existing receipt records stay in it and
    are checked again, so a later installation that shadows them fails.
    `search_path` defaults to the PATH environment variable. Raises ToolError,
    leaving the receipt unchanged, when a program is missing from `search_path`
    or another copy comes first.
    """
    import shutil

    resolved = _resolve_lock(lock)
    receipt = Path(receipt)
    selected = _read_receipt(receipt)
    for tool in tools:
        entry = resolved.entry(tool)
        program_dir = cached(resolved, tool, cache_dir, target=target)
        selected[tool] = {
            "tag": entry.tag,
            "version": entry.version,
            "programs": {name: os.path.abspath(program_dir / name) for name in spec_for(tool).programs},
        }
    for tool, record in sorted(selected.items()):
        for name, expected in sorted(record["programs"].items()):
            found = shutil.which(name, path=search_path)
            if found is None:
                raise ToolError(f"{tool}: {name} is not on PATH; the locked program is {expected}")
            if os.path.abspath(found) != expected:
                raise ToolError(f"{tool}: PATH selects {found}, not the locked {expected}")
    from . import _atomic

    text = json.dumps({"schema": RECEIPT_SCHEMA, "tools": selected}, indent=2, sort_keys=True) + "\n"
    with _atomic.atomic_file(receipt) as handle:
        handle.write(text.encode())
    return selected


def install(
    lock: ToolsLock | Path | str,
    tool: str,
    cache_dir: Path | str,
    target: str | targets.Target | None = None,
) -> Path:
    """Install `tool` from the lock into `cache_dir`; return its bin directory.

    The cache lives at `<cache_dir>/<tool>/<digest>/`. A hit validates the declared
    executables without network access. A miss or invalid entry stages a verified
    replacement, then publishes it, with its `.buildlib-manifest`, under the cache
    directory lock. Kache installs both binaries from the same release.
    """
    return _install(_resolve_lock(lock), tool, cache_dir, target, repair=False)[0]


def _install(
    resolved: ToolsLock,
    tool: str,
    cache_dir: Path | str,
    target: str | targets.Target | None,
    *,
    repair: bool,
) -> tuple[Path, bool]:
    """Install under the cache lock; return the bin directory and whether an entry was published.

    `repair` first verifies a valid entry against its manifest and publishes a
    replacement unless it verifies, without rechecking for a concurrent winner.
    """
    selected = _install_entries(resolved, tool)
    spec = spec_for(tool)
    triple = _resolve_target(target)
    entries = [(entry, entry.asset_for(triple)) for entry in selected]
    digest = entries[0][1].sha256
    if len(entries) > 1:
        digest = cache_key(resolved, [tool], target=triple)
    cache = Path(cache_dir) / tool
    import fcntl

    cache.mkdir(parents=True, exist_ok=True)
    directory = os.open(cache, DIRECTORY_FLAGS)
    root = DirectoryPath(directory, Path("."))
    try:
        fcntl.flock(directory, fcntl.LOCK_EX)
        _check_cache_directory(cache, directory)
        destination = DirectoryPath(directory, Path(digest), cache.resolve())
        _reap_stages(cache, directory)
        installed = _installed_directory(tool, destination, cache)
        if installed is not None and (not repair or _verification(tool, destination, cache / digest).status == "verified"):
            _check_cache_directory(cache, directory)
            return cache / installed.path, False

        import secrets

        staging = root / f".buildlib-stage-{_stage_hostname()}-{os.getpid()}-{secrets.token_hex(16)}"
        staging.mkdir(0o700)
        try:
            payload = _stage_install(staging, tool, digest, entries)
            _check_cache_directory(cache, directory)
            installed = _installed_directory(tool, destination, cache)
            replaced = repair or installed is None
            if replaced:
                if destination.is_dir():
                    destination.rename(staging / "invalid")
                payload.rename(destination)
                installed = _program_path(destination, spec)
            assert installed is not None
            _check_cache_directory(cache, directory)
            return cache / installed.path, replaced
        finally:
            _discard_stage(cache, directory, staging.name)
    finally:
        os.close(directory)


def _remove_stage_tree(parent: int, name: str) -> None:
    import stat

    directory = os.open(name, DIRECTORY_FLAGS, dir_fd=parent)
    try:
        mode = stat.S_IMODE(os.fstat(directory).st_mode)
        if mode & 0o300 != 0o300:
            _restore_directory_permissions(directory, mode | 0o300)
        for child in os.listdir(directory):
            if stat.S_ISDIR(os.stat(child, dir_fd=directory, follow_symlinks=False).st_mode):
                _remove_stage_tree(directory, child)
            else:
                os.unlink(child, dir_fd=directory)
    finally:
        os.close(directory)
    os.rmdir(name, dir_fd=parent)


def _restore_directory_permissions(directory: int, mode: int) -> None:
    if os.chmod in os.supports_dir_fd and os.chmod in os.supports_follow_symlinks:
        try:
            os.chmod(".", mode, dir_fd=directory, follow_symlinks=False)
        except (NotImplementedError, ValueError):
            pass
        else:
            return
    os.fchmod(directory, mode)


def _warn_stage_cleanup(path: Path, error: OSError) -> None:
    import sys

    sys.stderr.write(f"buildlib: could not clean cache staging at {path}: {error.strerror or error}\n")


def _discard_stage(cache: Path, directory: int, name: str) -> None:
    try:
        _remove_stage_tree(directory, name)
    except OSError as error:
        _warn_stage_cleanup(cache / name, error)


def _stage_hostname() -> str:
    import hashlib

    hostname = os.fsencode(os.uname().nodename).decode("utf-8", "replace")
    return hashlib.sha256(hostname.encode()).hexdigest()


def _stage_owner_gone(pid: int) -> bool:
    if not 0 < pid <= 2**31 - 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


def _reap_stages(cache: Path, directory: int) -> None:
    import stat

    try:
        names = os.listdir(directory)
    except OSError as error:
        _warn_stage_cleanup(cache, error)
        return

    owner = os.geteuid()
    host = None
    for name in names:
        match = _STAGING_NAME.fullmatch(name)
        if match is None:
            continue
        if host is None:
            host = _stage_hostname()
        if match[1] != host or not _stage_owner_gone(int(match[2])):
            continue
        try:
            info = os.stat(name, dir_fd=directory, follow_symlinks=False)
        except FileNotFoundError:
            continue
        except OSError as error:
            _warn_stage_cleanup(cache / name, error)
            continue
        if stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) & 0o777 == 0o700 and info.st_uid == owner:
            _discard_stage(cache, directory, name)


def _check_cache_directory(cache: Path, directory: int) -> None:
    try:
        same = os.path.samestat(cache.lstat(), os.fstat(directory))
    except FileNotFoundError:
        same = False
    if not same:
        raise ToolError(f"cache directory {cache} changed during install")


def _stage_install(
    staging: DirectoryPath, tool: str, digest: str, entries: list[tuple[ToolEntry, AssetPin]],
) -> DirectoryPath:
    from . import locks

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
        locks.fetch_staged_input(item, archive)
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
    _contain_links(payload, tool)
    try:
        _program_directory(tool, payload)
    except ToolError as error:
        raise ToolError(f"{tool}: verified archive lacks a usable declared executable") from error
    _write_manifest(payload)
    return payload


__all__ = [
    "LOCK_SCHEMA",
    "MANIFEST_NAME",
    "RECEIPT_SCHEMA",
    "TOOLS",
    "AssetPin",
    "ToolEntry",
    "ToolError",
    "ToolSpec",
    "ToolsLock",
    "Verification",
    "cache_key",
    "cached",
    "install",
    "load_lock",
    "lock_entry",
    "record_selection",
    "repair",
    "spec_for",
    "verify",
    "write_lock",
]

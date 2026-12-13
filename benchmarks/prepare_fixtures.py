"""Deterministic source and reusable tool fixtures for offline workloads."""

import hashlib
import io
import random
import tarfile
from dataclasses import asdict, dataclass
from pathlib import Path

from prepare_contract import ROLE, TOOL_NAMES, write_json
from workloads import MATRIX_SEED, sha256

from buildlib import targets, tools

TRIPLES = tuple(sorted(targets.TARGETS))
STATES = ("cold", "warm", "sources-only", "partial", "changed-source", "changed-tool")


def fixture_bytes(label: str, size: int) -> bytes:
    prefix = (f"{label}\n".encode() * 64)[:size // 4]
    return prefix + random.Random(f"{MATRIX_SEED}:{label}").randbytes(size - len(prefix))


@dataclass(frozen=True)
class Source:
    name: str
    target: str | None
    role: str
    version: str
    url: str
    path: Path
    digest: str
    size: int

    def record(self) -> dict[str, object]:
        row = {"name": self.name, "version": self.version, "url": self.url, "role": self.role,
               "size": self.size, "sha256": self.digest, "license": "CC0-1.0", "purpose": "offline benchmark fixture"}
        return row if self.target is None else {**row, "target": self.target}


@dataclass(frozen=True)
class File:
    digest: str
    size: int
    mode: int


def expected_manifest(files: dict[str, File], links: dict[str, str]) -> File:
    escapes = str.maketrans({code: f"%{code:02X}" for code in (*range(33), 37, 127)})
    rows = ["buildlib-manifest 1"]
    for name in sorted(files.keys() | links.keys(), key=lambda name: name.encode().split(b"/")):
        encoded = name.translate(escapes)
        if name in files:
            file = files[name]
            rows.append(f"f {file.mode:04o} {file.size} {file.digest} {encoded}")
        else:
            rows.append(f"l - - {links[name].translate(escapes)} {encoded}")
    rows.extend((f"end {len(rows) - 1}", ""))
    data = "\n".join(rows).encode()
    return File(hashlib.sha256(data).hexdigest(), len(data), 0o644)


@dataclass(frozen=True)
class Asset:
    name: str
    archive: Path
    url: str
    pin: tools.AssetPin
    bin_dir: str
    files: dict[str, File]
    links: dict[str, str]


def create_tool_asset(root: Path, probe: bytes, name: str, target: str, generation: int = 1, *,
                      count: int = 128, size: int = 512 * 1024, link_count: int = 8) -> Asset:
    spec = tools.spec_for(name)
    version = "1.2.3" if spec.versioned else ""
    archive_name = spec.asset_name(version, target)
    directory = root / f"{name}-{target}-{generation}"
    directory.mkdir()
    archive = directory / archive_name
    label = f"{name}/{target}/{generation}"
    programs = (spec.product,) if spec.layout == "bare-static" else spec.programs
    paths = [f"{group}/part {index % 8}/piñata-{index:03d}.txt"
             for index in range(count - len(programs))
             for group in ("share" if index % 2 else "libexec",)]
    available = size - len(probe) * len(programs)
    per_file, remainder = divmod(available, len(paths))
    if per_file < 1:
        raise ValueError("probe is too large for the selected fixture payload")
    payload = {path: (fixture_bytes(f"{label}/{path}", per_file + int(index == 0) * remainder), 0o644)
               for index, path in enumerate(paths)}
    payload.update({(Path(spec.bin_dir) / program).as_posix(): (probe, 0o755) for program in programs})
    links = {f"{Path(path).parent}/alias-{index}": Path(path).name for index, path in enumerate(paths[:link_count])}
    prefix = "fixture root/" if spec.prefix == "top" else ""
    with tarfile.open(archive, "w:xz", format=tarfile.PAX_FORMAT, preset=0) as stream:
        for path, (data, mode) in sorted(payload.items()):
            member_name = archive_name.removesuffix(".tar.xz") if spec.layout in {"bare", "bare-static"} and path == name else path
            entry = tarfile.TarInfo(prefix + member_name)
            entry.size, entry.mode = len(data), mode
            stream.addfile(entry, io.BytesIO(data))
        for path, target_path in sorted(links.items()):
            entry = tarfile.TarInfo(prefix + path)
            entry.type, entry.linkname = tarfile.SYMTYPE, target_path
            stream.addfile(entry)
    return Asset(name, archive, f"https://github.com/{spec.repository}/releases/download/prepare-{generation}/{archive_name}",
                 tools.AssetPin(archive_name, archive.stat().st_size, sha256(archive)), spec.bin_dir,
                 {path: File(hashlib.sha256(data).hexdigest(), len(data), mode)
                  for path, (data, mode) in payload.items()}, links)


@dataclass(frozen=True)
class Fixtures:
    root: Path
    sources: tuple[Source, ...]
    alternate_source: Source
    tools: dict[str, dict[str, Asset]]
    alternate_tools: dict[str, Asset]
    transport: Path
    manifest: Path

    def selected(self, target: str, *, changed: bool = False) -> tuple[Source, ...]:
        return tuple(self.alternate_source if changed and item.name == self.alternate_source.name else item
                     for item in self.sources if item.role == ROLE and item.target in (None, target))

    def selected_tools(self, target: str, *, changed: bool = False) -> tuple[Asset, ...]:
        return tuple(self.alternate_tools[target] if changed and name == TOOL_NAMES[0] else self.tools[name][target]
                     for name in TOOL_NAMES)

    def locks(self, project: Path, state: str) -> None:
        write_json(project / "sources.lock.json", {"schema_version": 1, "inputs": [
            (self.alternate_source if state == "changed-source" and source.name == self.alternate_source.name
             else source).record() for source in self.sources
        ]})
        entries = {}
        for name, assets in self.tools.items():
            spec = tools.spec_for(name)
            alternate = state == "changed-tool" and name == TOOL_NAMES[0]
            entries[name] = {"product": spec.product, "repository": spec.repository,
                             "tag": "prepare-2" if alternate else "prepare-1", "version": "1.2.3" if spec.versioned else "",
                             "assets": {target: asdict(self.alternate_tools[target].pin if alternate else asset.pin)
                                        for target, asset in assets.items()}}
        write_json(project / "tools.lock.json", {"schema": 1, "tools": entries})


def create_fixtures(root: Path, probe: Path, *, reduced: bool = False) -> Fixtures:
    root.mkdir()

    def source(name: str, triple: str | None, kib: int, role: str = ROLE, version: str = "1") -> Source:
        size = kib * 1024 if not reduced else kib
        data = fixture_bytes(f"{name}/{version}", size)
        path = root / f"{name}-{version}.bin"
        path.write_bytes(data)
        return Source(name, triple, role, version, f"https://fixture.invalid/{name}/{version}/input.bin",
                      path, hashlib.sha256(data).hexdigest(), size)

    sources = (*[source(f"shared-{i}", None, 256) for i in range(12)],
               *[source(f"{triple}-{i}", triple, 128) for triple in TRIPLES for i in range(8)],
               *[source(f"excluded-{i}", None, 32, "excluded") for i in range(2)])
    alternate_source = source("shared-0", None, 256, version="2")
    native = probe.read_bytes()
    scale = {"count": 12, "size": 192 * 1024, "link_count": 4} if reduced else {}
    assets = {name: {triple: create_tool_asset(root, native, name, triple, **scale) for triple in TRIPLES}
              for name in TOOL_NAMES}
    alternate_tools = {triple: create_tool_asset(root, native, TOOL_NAMES[0], triple, 2, **scale) for triple in TRIPLES}
    all_assets = tuple(asset for by_target in assets.values() for asset in by_target.values()) + tuple(alternate_tools.values())
    transport = root / "transport.json"
    write_json(transport, {item.url: str(item.path) for item in (*sources, alternate_source)} |
                         {item.url: str(item.archive) for item in all_assets})
    manifest = root / "manifest.json"
    write_json(manifest, {"schema": 1, "seed": MATRIX_SEED, "compression": "tar.xz preset 0",
                          "sources": [item.record() for item in (*sources, alternate_source)],
                          "assets": {item.url: {"pin": asdict(item.pin), "files": {p: asdict(f) for p, f in item.files.items()},
                                                "links": item.links} for item in all_assets}})
    return Fixtures(root, sources, alternate_source, assets, alternate_tools, transport, manifest)

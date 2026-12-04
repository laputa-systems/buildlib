"""Byte-built inspection inputs with independently declared expected fields."""

import hashlib
import os
import random
import struct
from collections.abc import Callable
from pathlib import Path

from workloads import MATRIX_SEED

ROW = "binary-tree"
IMAGE_BYTES = 48 * 1024
DATA_BYTES = 4 * 1024
type Fields = dict[str, str | bool | list[str] | None]
type Ranges = list[tuple[int, int]]
type Image = tuple[bytearray, Fields, Ranges]
type Receipt = dict[str, dict[str, dict[str, object]]]
type Builder = Callable[[int, random.Random], Image]


def elf_image(index: int, rng: random.Random) -> Image:
    image = bytearray(rng.randbytes(IMAGE_BYTES))
    arm = bool(index & 1)
    interp = f"/lib/ld-musl-{'aarch64' if arm else 'x86_64'}.so.1" if index % 3 == 0 else None
    link = f"libfixture-{index % 5}.so"
    rpath = "$ORIGIN/../lib" if index % 3 != 1 else ""
    bind_now = bool(index & 2)
    relro = bool(index & 4)
    nx = bool(index & 8)
    has_build_id = index % 4 != 0
    etype = 2 if index % 3 == 1 else 3
    pie = etype == 3 and (interp is not None or index % 2 == 0)
    interp_at, dynamic_at, note_at, strings_at = 1024, 1280, 1600, 2048
    strings = b"\0" + link.encode() + b"\0"
    dynamic = [(1, 1)]
    if rpath:
        dynamic.append((29 if index & 1 else 15, len(strings)))
        strings += rpath.encode() + b"\0"
    if bind_now:
        dynamic.append((30, 8))
    if pie and not interp:
        dynamic.append((0x6FFFFFFB, 0x08000000))
    dynamic.extend(((5, strings_at), (10, len(strings)), (0, 0)))
    dyn_bytes = b"".join(struct.pack("<qQ", *pair) for pair in dynamic)
    segments = [(1, 5, 0, IMAGE_BYTES), (2, 6, dynamic_at, len(dyn_bytes)), (0x6474E551, 6 if nx else 7, 0, 0)]
    if interp:
        data = interp.encode() + b"\0"
        segments.append((3, 4, interp_at, len(data)))
        image[interp_at:interp_at + len(data)] = data
    if relro:
        segments.append((0x6474E552, 4, dynamic_at, len(dyn_bytes)))
    ranges = []
    if has_build_id:
        build_id = rng.randbytes(20)
        note = struct.pack("<III", 4, len(build_id), 3) + b"GNU\0" + build_id
        segments.append((4, 4, note_at, len(note)))
        image[note_at:note_at + len(note)] = note
        ranges.append((note_at + 16, len(build_id)))
    ident = b"\x7fELF\x02\x01\x01" + bytes(9)
    header = ident + struct.pack("<HHIQQQIHHHHHH", etype, 183 if arm else 62, 1, 0, 64, 0, 0, 64, 56, len(segments), 0, 0, 0)
    headers = b"".join(struct.pack("<IIQQQQQQ", kind, flags, start, start, start, size, size, 8)
                       for kind, flags, start, size in segments)
    image[:len(header + headers)] = header + headers
    image[dynamic_at:dynamic_at + len(dyn_bytes)] = dyn_bytes
    image[strings_at:strings_at + len(strings)] = strings
    fields: Fields = {"arch": "aarch64" if arm else "x86_64",
                      "kind": "executable" if etype == 2 else "pie-executable" if pie else "shared-library",
                      "pie": pie, "interpreter": interp, "dependencies": [link], "rpaths": [rpath] if rpath else [],
                      "relro": relro, "bind_now": bind_now, "stack_nx": nx}
    return image, fields, ranges


def mach_command(kind: int, body: bytes) -> bytes:
    payload = body + bytes(-len(body) % 8)
    return struct.pack("<II", kind, 8 + len(payload)) + payload


def string_command(kind: int, text: str, metadata: bytes = b"") -> bytes:
    return mach_command(kind, struct.pack("<I", 12 + len(metadata)) + metadata + text.encode() + b"\0")


def macho_image(index: int, rng: random.Random) -> Image:
    image = bytearray(rng.randbytes(IMAGE_BYTES))
    arm, dylib, pie = bool(index & 1), bool(index & 2), bool(index & 4)
    dependency = f"@rpath/libfixture-{index % 5}.dylib"
    install_name = "@rpath/libself.dylib" if dylib else None
    rpath = "@loader_path/../lib" if index & 8 else ""
    metadata = struct.pack("<III", 0, 0x10000, 0x10000)
    commands = [mach_command(0x32, struct.pack("<IIII", 1, 0x1A0000, 0x1A0401, 0)),
                string_command(0x80000018 if index % 3 == 0 else 0xC, dependency, metadata)]
    if install_name:
        commands.append(string_command(0xD, install_name, metadata))
    if rpath:
        commands.append(string_command(0x8000001C, rpath))
    ranges = []
    if index % 3 != 1:
        ranges.append((32 + sum(map(len, commands)) + 8, 16))
        commands.append(mach_command(0x1B, rng.randbytes(16)))
    if index % 3 != 2:
        ranges.append((IMAGE_BYTES - 96, 96))
        commands.append(mach_command(0x1D, struct.pack("<II", IMAGE_BYTES - 96, 96)))
    body = b"".join(commands)
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x100000C if arm else 0x1000007, 0, 6 if dylib else 2,
                         len(commands), len(body), 0x200000 if pie else 0, 0)
    image[:len(header + body)] = header + body
    fields: Fields = {"arch": "arm64" if arm else "x86_64", "kind": "dylib" if dylib else "execute", "is_64": True,
                      "pie": pie, "platform": "macos", "minos": "26.0", "sdk": "26.4.1", "install_name": install_name,
                      "dependencies": [dependency], "rpaths": [rpath] if rpath else []}
    return image, fields, ranges


def create_tree(root: Path, *, reduced: bool) -> tuple[Receipt, dict[str, str], dict[str, str]]:
    rng = random.Random(MATRIX_SEED)
    count = 8 if reduced else 128
    fixtures: dict[str, Builder] = {"elf": elf_image, "macho": macho_image}
    expected: Receipt = {}
    files = {}
    for format_name, builder in fixtures.items():
        rows: dict[str, dict[str, object]] = {}
        for index in range(count):
            relative = f"images/{index % 8}/tool-{format_name}-{index:03}"
            path = root / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            raw, fields, ranges = builder(index, rng)
            path.write_bytes(raw)
            files[relative] = hashlib.sha256(raw).hexdigest()
            for offset, size in ranges:
                raw[offset:offset + size] = bytes(size)
            rows[relative] = {"fields": fields, "ranges": [list(pair) for pair in ranges],
                              "sha256": hashlib.sha256(raw).hexdigest()}
        expected[format_name] = rows
    for index in range(6 * count):
        relative = f"data/{index % 16}/item-{index:03}"
        path = root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        data = b"data" + rng.randbytes(DATA_BYTES - 4)
        path.write_bytes(data)
        files[relative] = hashlib.sha256(data).hexdigest()
    links = {}
    for index in range(32 if not reduced else 4):
        name = f"link-{index:02}"
        target = next(iter(files)) if index % 2 == 0 else "images"
        (root / name).symlink_to(target)
        links[name] = target
    return expected, files, links


def without_ranges(receipt: Receipt) -> Receipt:
    return {kind: {path: {key: value for key, value in row.items() if key != "ranges"} for path, row in rows.items()}
            for kind, rows in receipt.items()}


def create_rejections(root: Path) -> dict[str, tuple[Path, str]]:
    rng = random.Random(MATRIX_SEED)
    root.mkdir()
    elf, _, _ = elf_image(1, rng)
    mach, _, _ = macho_image(1, rng)
    struct.pack_into("<Q", elf, 32, IMAGE_BYTES + 1)
    struct.pack_into("<I", mach, 36, 1)
    cases = {"truncated": (b"\x7fELF", "not an ELF file"), "offset": (elf, "truncated program headers"),
             "load-command": (mach, "malformed load command size")}
    for name, (data, _) in cases.items():
        (root / name).write_bytes(data)
    return {name: (root / name, reason) for name, (_, reason) in cases.items()}


def snapshot(root: Path) -> tuple[dict[str, str], dict[str, str], set[str]]:
    files = {}
    links = {}
    directories = set()
    for path in root.rglob("*"):
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            links[name] = os.readlink(path)
        elif path.is_file():
            files[name] = hashlib.sha256(path.read_bytes()).hexdigest()
        elif path.is_dir():
            directories.add(name)
        else:
            raise ValueError(f"unexpected binary fixture entry: {path}")
    return files, links, directories

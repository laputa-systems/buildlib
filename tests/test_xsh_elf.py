"""The ELF behavior tests, run against the XSH ``elf_file`` module."""

from __future__ import annotations

import base64
from pathlib import Path

import pytest

from buildlib import elf
from test_elf import *  # noqa: F403
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_elf")]


def reply(operation: str, path: Path, *options: str):
    answer = call("elf", operation, str(path), *options)
    if "unreadable" in answer:
        raise elf.ELFError(answer["unreadable"])
    return answer["value"]


def unsigned(value: int) -> int:
    # XSH Int is signed 64-bit and keeps the bit pattern of unsigned ELF fields.
    return value & 0xFFFFFFFFFFFFFFFF


def header(path: Path) -> elf.ELFHeader:
    value = reply("read_header", path)
    return elf.ELFHeader(path, value["etype"], value["machine"],
                         unsigned(value["phoff"]), value["phnum"], tuple(value["program_types"]),
                         tuple(unsigned(flags) for flags in value["dynamic_flags_1"]))


def segments(path: Path) -> list[elf.ProgramHeader]:
    return [elf.ProgramHeader(item["ptype"], item["flags"], unsigned(item["offset"]), unsigned(item["vaddr"]),
                              unsigned(item["filesz"]), unsigned(item["memsz"]))
            for item in reply("program_headers", path)]


def violations(path: Path, *, machine: int | None = None, require_pie: bool = True) -> list[str]:
    problems = reply("hardening_violations", path, "" if machine is None else str(machine),
                     "true" if require_pie else "false")
    return [str(problem) for problem in problems]


@pytest.fixture
def xsh_elf(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in ("inspect", "interpreter", "dependencies", "soname", "rpaths", "has_relro", "stack_nx",
                 "has_bind_now", "is_elf"):
        monkeypatch.setattr(elf, name, lambda path, name=name: reply(name, path))
    monkeypatch.setattr(elf, "read_header", header)
    monkeypatch.setattr(elf, "program_headers", segments)
    monkeypatch.setattr(elf, "hardening_violations", violations)
    monkeypatch.setattr(elf, "build_id_ranges",
                        lambda path: [(item["offset"], item["size"]) for item in reply("build_id_ranges", path)])
    monkeypatch.setattr(elf, "normalized_bytes", lambda path: base64.b64decode(reply("normalized_bytes", path)))
    monkeypatch.setattr(elf, "find_elfs", lambda root: [Path(found) for found in reply("find_elfs", root)])

"""The target triples the build repositories release, and the strings each one maps to."""

from __future__ import annotations

import platform
from collections.abc import Mapping
from dataclasses import dataclass
from types import MappingProxyType
from typing import Final, Literal

type Family = Literal["macos", "linux-musl"]
type ExecutableFormat = Literal["mach-o", "elf"]

MACOS: Final = "macos"
LINUX_MUSL: Final = "linux-musl"

_EXECUTABLE_FORMATS: Mapping[Family, ExecutableFormat] = MappingProxyType({MACOS: "mach-o", LINUX_MUSL: "elf"})

_MACHINE_ALIASES = {"amd64": "x86_64", "arm64": "aarch64"}


class UnsupportedTargetError(Exception):
    """No target description exists for this triple or machine."""


@dataclass(frozen=True)
class LinuxDetails:
    """The container, package, loader and ELF strings of one Linux target."""

    docker_platform: str
    alpine_arch: str
    musl_loader: str
    elf_machine: int


@dataclass(frozen=True)
class Target:
    """One released target.

    `machine` is the `platform.machine()` spelling on that target ("arm64" on
    macOS, "aarch64" on Linux). `family` selects the executable format, and
    `linux` is present exactly when `family` is "linux-musl"; building a
    `Target` that breaks either rule raises ValueError. Prefer `linux` over the
    `docker_platform`, `alpine_arch`, `musl_loader` and `elf_machine`
    shortcuts, which are None on macOS.
    """

    triple: str
    machine: str
    os: str
    family: Family
    executable_format: ExecutableFormat
    linux: LinuxDetails | None = None

    def __post_init__(self) -> None:
        expected = _EXECUTABLE_FORMATS.get(self.family)
        if expected is None:
            raise ValueError(f"{self.triple}: unknown family {self.family!r}")
        if self.executable_format != expected:
            raise ValueError(f"{self.triple}: family {self.family} requires executable format {expected}")
        if (self.linux is not None) != (self.family == LINUX_MUSL):
            raise ValueError(f"{self.triple}: Linux details belong to exactly the {LINUX_MUSL} family")

    @property
    def is_macos(self) -> bool:
        return self.family == MACOS

    @property
    def is_linux(self) -> bool:
        return self.family == LINUX_MUSL

    @property
    def docker_platform(self) -> str | None:
        return None if self.linux is None else self.linux.docker_platform

    @property
    def alpine_arch(self) -> str | None:
        return None if self.linux is None else self.linux.alpine_arch

    @property
    def musl_loader(self) -> str | None:
        return None if self.linux is None else self.linux.musl_loader

    @property
    def elf_machine(self) -> int | None:
        return None if self.linux is None else self.linux.elf_machine


_DARWIN_ARM64 = Target(
    triple="aarch64-apple-darwin",
    machine="arm64",
    os="darwin",
    family=MACOS,
    executable_format="mach-o",
)

_LINUX_X86_64 = Target(
    triple="x86_64-unknown-linux-musl",
    machine="x86_64",
    os="linux",
    family=LINUX_MUSL,
    executable_format="elf",
    linux=LinuxDetails(
        docker_platform="linux/amd64",
        alpine_arch="x86_64",
        musl_loader="/lib/ld-musl-x86_64.so.1",
        elf_machine=62,
    ),
)

_LINUX_AARCH64 = Target(
    triple="aarch64-unknown-linux-musl",
    machine="aarch64",
    os="linux",
    family=LINUX_MUSL,
    executable_format="elf",
    linux=LinuxDetails(
        docker_platform="linux/arm64",
        alpine_arch="aarch64",
        musl_loader="/lib/ld-musl-aarch64.so.1",
        elf_machine=183,
    ),
)

TARGETS: Mapping[str, Target] = MappingProxyType(
    {target.triple: target for target in (_DARWIN_ARM64, _LINUX_X86_64, _LINUX_AARCH64)}
)
TRIPLES: tuple[str, ...] = tuple(sorted(TARGETS))


def target_for_triple(triple: str) -> Target:
    """Return the description of a supported triple, or raise UnsupportedTargetError."""
    try:
        return TARGETS[triple]
    except KeyError:
        raise UnsupportedTargetError(f"target not supported: {triple!r} (supported: {list(TRIPLES)})") from None


def native_target(system: str | None = None, machine: str | None = None) -> Target:
    """Return the target matching this host, or the given `platform.system()` and `platform.machine()`."""
    system = platform.system() if system is None else system
    machine = platform.machine() if machine is None else machine
    architecture = _MACHINE_ALIASES.get(machine.lower(), machine.lower())
    host_os = system.lower()
    for target in TARGETS.values():
        if target.os == host_os and _MACHINE_ALIASES.get(target.machine, target.machine) == architecture:
            return target
    raise UnsupportedTargetError(f"no target for host {system} {machine}; supported: {list(TRIPLES)}")

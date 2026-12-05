from __future__ import annotations

import dataclasses

import pytest

from buildlib import targets

_MAC = targets.target_for_triple("aarch64-apple-darwin")
_X86 = targets.target_for_triple("x86_64-unknown-linux-musl")


def test_supported_triples_are_exactly_the_released_targets() -> None:
    assert targets.TRIPLES == (
        "aarch64-apple-darwin",
        "aarch64-unknown-linux-musl",
        "x86_64-unknown-linux-musl",
    )
    assert set(targets.TARGETS) == set(targets.TRIPLES)


def test_platform_strings_per_target() -> None:
    mac = targets.target_for_triple("aarch64-apple-darwin")
    assert (mac.os, mac.machine, mac.family, mac.executable_format) == ("darwin", "arm64", "macos", "mach-o")
    assert (mac.docker_platform, mac.alpine_arch, mac.musl_loader, mac.elf_machine) == (None, None, None, None)
    assert mac.is_macos
    arm = targets.target_for_triple("aarch64-unknown-linux-musl")
    assert (arm.os, arm.machine, arm.family, arm.executable_format) == ("linux", "aarch64", "linux-musl", "elf")
    assert (arm.docker_platform, arm.alpine_arch, arm.musl_loader, arm.elf_machine) == (
        "linux/arm64",
        "aarch64",
        "/lib/ld-musl-aarch64.so.1",
        183,
    )
    x86 = targets.target_for_triple("x86_64-unknown-linux-musl")
    assert (x86.docker_platform, x86.alpine_arch, x86.musl_loader, x86.elf_machine) == (
        "linux/amd64",
        "x86_64",
        "/lib/ld-musl-x86_64.so.1",
        62,
    )
    assert x86.is_linux


def test_linux_details_are_one_record_on_exactly_the_linux_targets() -> None:
    assert _MAC.linux is None
    assert _X86.linux == targets.LinuxDetails(
        docker_platform="linux/amd64",
        alpine_arch="x86_64",
        musl_loader="/lib/ld-musl-x86_64.so.1",
        elf_machine=62,
    )
    for target in targets.TARGETS.values():
        assert (target.linux is not None) == target.is_linux == (target.family == targets.LINUX_MUSL)
        assert target.is_macos == (target.family == targets.MACOS)
        assert target.is_macos != target.is_linux


def test_attribute_shortcuts_read_the_linux_record() -> None:
    assert _X86.linux is not None
    assert (_X86.docker_platform, _X86.alpine_arch, _X86.musl_loader, _X86.elf_machine) == dataclasses.astuple(_X86.linux)


def test_every_target_pairs_its_family_with_one_executable_format() -> None:
    formats = {target.family: target.executable_format for target in targets.TARGETS.values()}
    assert formats == {"macos": "mach-o", "linux-musl": "elf"}


def test_target_fields_survive_a_field_by_field_copy() -> None:
    copy = targets.Target(**{field.name: getattr(_X86, field.name) for field in dataclasses.fields(_X86)})
    assert copy == _X86


def _target(**changes: object) -> targets.Target:
    return dataclasses.replace(_X86, **changes)


def test_target_refuses_an_unknown_family() -> None:
    with pytest.raises(ValueError, match=r"^x86_64-unknown-linux-musl: unknown family 'linux-gnu'$"):
        _target(family="linux-gnu")


def test_target_refuses_an_executable_format_its_family_does_not_use() -> None:
    with pytest.raises(ValueError, match=r"^x86_64-unknown-linux-musl: family linux-musl requires executable format elf$"):
        _target(executable_format="mach-o")
    with pytest.raises(ValueError, match=r"^x86_64-unknown-linux-musl: family macos requires executable format mach-o$"):
        _target(family="macos", linux=None)


def test_target_refuses_a_linux_target_without_linux_details() -> None:
    with pytest.raises(ValueError, match=r"^x86_64-unknown-linux-musl: Linux details belong to exactly the linux-musl family$"):
        _target(linux=None)


def test_target_refuses_linux_details_on_macos() -> None:
    assert _X86.linux is not None
    with pytest.raises(ValueError, match=r"^aarch64-apple-darwin: Linux details belong to exactly the linux-musl family$"):
        dataclasses.replace(_MAC, linux=_X86.linux)


@pytest.mark.parametrize("triple", ["x86_64-linux-musl", "aarch64-unknown-linux", "arm64-apple-darwin", "aarch64-apple-darwin ", ""])
def test_unsupported_triples_are_rejected(triple: str) -> None:
    with pytest.raises(targets.UnsupportedTargetError, match="not supported"):
        targets.target_for_triple(triple)


@pytest.mark.parametrize(
    ("system", "machine", "triple"),
    [
        ("Darwin", "arm64", "aarch64-apple-darwin"),
        ("Linux", "aarch64", "aarch64-unknown-linux-musl"),
        ("Linux", "arm64", "aarch64-unknown-linux-musl"),
        ("Linux", "x86_64", "x86_64-unknown-linux-musl"),
        ("Linux", "AMD64", "x86_64-unknown-linux-musl"),
    ],
)
def test_native_target_maps_host_spellings(system: str, machine: str, triple: str) -> None:
    assert targets.native_target(system, machine).triple == triple


@pytest.mark.parametrize(("system", "machine"), [("Darwin", "x86_64"), ("Windows", "AMD64"), ("Linux", "riscv64")])
def test_native_target_rejects_unsupported_hosts(system: str, machine: str) -> None:
    with pytest.raises(targets.UnsupportedTargetError) as error:
        targets.native_target(system, machine)
    assert str(error.value) == (
        f"no target for host {system} {machine}; supported: "
        "['aarch64-apple-darwin', 'aarch64-unknown-linux-musl', 'x86_64-unknown-linux-musl']"
    )


def test_native_target_defaults_to_this_host_or_fails_cleanly() -> None:
    try:
        found = targets.native_target()
    except targets.UnsupportedTargetError:
        return
    assert found.triple in targets.TRIPLES

"""The target behavior tests, run against the XSH ``targets`` module."""

from __future__ import annotations

from typing import Any

import pytest

import test_targets
from buildlib import targets
from test_targets import *  # noqa: F403
from xsh_library import call, needs_xsh

pytestmark = [needs_xsh, pytest.mark.usefixtures("xsh_targets")]

# XSH's Platform enum cannot express these states, so it has no validation to test.
PYTHON_ONLY = {
    "test_target_fields_survive_a_field_by_field_copy",
    "test_target_refuses_an_unknown_family",
    "test_target_refuses_an_executable_format_its_family_does_not_use",
    "test_target_refuses_a_linux_target_without_linux_details",
    "test_target_refuses_linux_details_on_macos",
}


def reply(operation: str, *arguments: str):
    answer = call("targets", operation, *arguments)
    if "unsupported" in answer:
        raise targets.UnsupportedTargetError(answer["unsupported"])
    return answer["value"]


def build(value: dict[str, Any]) -> targets.Target:
    linux = None if value["linux"] is None else targets.LinuxDetails(**value["linux"])
    return targets.Target(value["triple"], value["machine"], value["os"], value["family"],
                          value["executable_format"], linux)


def native_target(system: str | None = None, machine: str | None = None) -> targets.Target:
    if system is None or machine is None:
        return build(reply("native_target"))
    return build(reply("target_for_host", system, machine))


@pytest.fixture
def xsh_targets(request: pytest.FixtureRequest, monkeypatch: pytest.MonkeyPatch) -> None:
    if request.node.originalname in PYTHON_ONLY:
        pytest.skip("state is unrepresentable in the XSH types")
    described = {value["triple"]: build(value) for value in reply("all")}
    monkeypatch.setattr(targets, "TRIPLES", tuple(reply("triples")))
    monkeypatch.setattr(targets, "TARGETS", described)
    monkeypatch.setattr(targets, "target_for_triple", lambda triple: build(reply("target_for_triple", triple)))
    monkeypatch.setattr(targets, "native_target", native_target)
    monkeypatch.setattr(test_targets, "_MAC", described["aarch64-apple-darwin"])
    monkeypatch.setattr(test_targets, "_X86", described["x86_64-unknown-linux-musl"])

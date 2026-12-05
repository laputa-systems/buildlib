"""Local release arguments and differential install fixtures for X2."""

import io
import tarfile
from pathlib import Path

import xsh_product
from workloads import TOOL, Fixture, Project, sha256, targets


def command(
    binary: Path, checkout: Path, project: Project, fixture: Fixture, incoming: Path, *, url: str | None = None,
) -> tuple[str, ...]:
    project.tool_config(fixture, incoming)
    project.env["XSH_MODULE_PATH"] = str(checkout / xsh_product.XSH)
    triple = targets.native_target().triple
    release_url = f"https://github.com/laputa-systems/{TOOL}/releases/download/release-shootout/{TOOL}-{triple}.tar.xz"
    return (
        str(binary), str(checkout / xsh_product.INSTALL_ADAPTER), "--", url or release_url, str(incoming),
        "tools", "install", TOOL, "--lock", str(project.lock), "--cache", str(project.install_root), "--target", triple,
    )


def variations(root: Path, probe: Path) -> dict[str, Fixture]:
    root.mkdir()
    program = f"{TOOL}-{targets.native_target().triple}"
    fixtures = {}
    for label, name, kind, link, valid_program in (
        ("absolute-member", str(root / "archive-escape"), tarfile.REGTYPE, "", True),
        ("link-escape", "escaped", tarfile.SYMTYPE, "../archive-escape", True),
        ("absolute-link", "escaped", tarfile.SYMTYPE, str(root / "archive-escape"), True),
        ("hardlink-escape", "escaped", tarfile.LNKTYPE, "../archive-escape", True),
        ("special-member", "fifo", tarfile.FIFOTYPE, "", True),
        ("publication-conflict", TOOL, tarfile.DIRTYPE, "", True),
        ("wrong-executable-layout", f"nested/{program}", tarfile.REGTYPE, "", False),
    ):
        path = root / f"{label}.tar.xz"
        with tarfile.open(path, "w:xz") as bundle:
            if valid_program:
                executable = tarfile.TarInfo(program)
                data = probe.read_bytes()
                executable.size = len(data)
                executable.mode = 0o700
                bundle.addfile(executable, io.BytesIO(data))
            member = tarfile.TarInfo(name)
            member.type = kind
            member.linkname = link
            bundle.addfile(member, io.BytesIO(b"") if kind == tarfile.REGTYPE else None)
        fixtures[label] = Fixture(path, sha256(path), path.stat().st_size, {})
    return fixtures

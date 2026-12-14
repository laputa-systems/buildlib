"""Admit the pinned XSH runtime and observe the pilot's actual source closure."""

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from workloads import HERE, sha256

ROOT = HERE.parent
XSH = Path("src/buildlib/xsh")
ENTRY = XSH / "buildlib.xsh"
INSTALL_ADAPTER = Path("benchmarks/xsh/local_install.xsh")
INSTALL_CLOSURE = (INSTALL_ADAPTER, *(XSH / f"{name}.xsh" for name in (
    "http_status", "lock_text", "targets", "tool_cache", "tool_install",
)))
SOURCES = (ENTRY, *(XSH / f"{name}.xsh" for name in (
    "check_config", "check_graph", "lifecycle", "lock_text", "readiness", "targets", "tool_cache",
)))
PYTHON_REFERENCE = "2db7d65efa996b344dad979ce2369d3c52dc724b"
QUOTED = r'"(?:[^"\\]|\\.)*"'
EXEC = re.compile(rf'\bexecve\(({QUOTED}),')
OPEN = re.compile(rf'\bopen(?:at2?)?\((?:(?:AT_FDCWD|-?\d+)(?:<([^>]+)>)?, )?({QUOTED}),')


def pinned_source() -> str:
    return (ROOT / XSH / "runtime.lock").read_text().strip()


def shipped_sources() -> frozenset[str]:
    rows = (ROOT / "bootstrap/xsh-runtime.lock").read_text().splitlines()
    return frozenset(row.split()[-1] for row in rows if row.strip())


def runtime_identity(binary: Path, provenance: Path, *, tool: str = "xsh") -> dict[str, object]:
    record = json.loads(provenance.read_text())
    if not isinstance(record, dict) or record.get("source") not in {pinned_source(), *shipped_sources()}:
        raise ValueError("XSH provenance does not identify the pinned runtime source")
    if any(not isinstance(record.get(key), str) or not record[key].strip()
           for key in ("build", "target", "linkage")) or "patch" not in record:
        raise ValueError("XSH provenance requires build, target, linkage and patch")
    digests = record.get("sha256")
    if not isinstance(digests, dict) or any(
        not isinstance(digests.get(name), str) or not re.fullmatch(r"[a-f0-9]{64}", digests[name])
        for name in ("xsh", "xsht")
    ):
        raise ValueError("XSH provenance requires SHA-256 digests for xsh and xsht")
    if not binary.is_file() or not os.access(binary, os.X_OK) or sha256(binary) != digests[tool]:
        raise ValueError(f"{binary} does not match the pinned {tool} product digest")
    return record


DARWIN_UNOBSERVED = "macOS purges DYLD_* variables when SIP-protected /bin/sh starts, so its exec of the probe is proven by the probe marker oracle, not the trace"


@dataclass(frozen=True)
class Tracer:
    """Untimed observation of the files and programs an XSH process opens and launches.

    Linux uses strace. macOS uses ``launch_trace.c`` through DYLD_INSERT_LIBRARIES because dtruss
    requires disabling System Integrity Protection.
    """

    program: Path
    interposer: bool

    @classmethod
    def for_host(cls, workspace: Path) -> Tracer:
        if sys.platform == "linux" and (strace := shutil.which("strace")):
            return cls(Path(strace), interposer=False)
        if sys.platform != "darwin":
            raise ValueError("XSH source/launch admission requires Linux strace or macOS")
        if not (cc := shutil.which("cc", path="/usr/bin:/bin")):
            raise ValueError("macOS XSH admission requires cc to build the launch observer")
        source = HERE / "launch_trace.c"
        library = workspace / f"launch_trace-{sha256(source)[:16]}.dylib"
        if not library.is_file():
            workspace.mkdir(parents=True, exist_ok=True)
            with tempfile.TemporaryDirectory(dir=workspace) as scratch:
                pending = Path(scratch) / library.name
                subprocess.run([cc, "-std=c11", "-O2", "-dynamiclib", "-o", str(pending), str(source)],
                               env={"PATH": "/usr/bin:/bin", "LC_ALL": "C", "TMPDIR": scratch}, check=True)
                pending.replace(library)
        return cls(library, interposer=True)

    def argv(self, trace: Path, argv: tuple[str, ...]) -> tuple[str, ...]:
        if self.interposer:
            return ("/usr/bin/env", f"DYLD_INSERT_LIBRARIES={self.program}", f"BUILDLIB_LAUNCH_TRACE={trace}", *argv)
        return (str(self.program), "-f", "-qq", "-yy", "-s", "4096", "-o", str(trace),
                "-e", "trace=execve,execveat,open,openat,openat2", *argv)

    def observe(self, trace: Path, cwd: Path) -> tuple[list[str], set[Path]]:
        return self.interposed(trace) if self.interposer else self.straced(trace, cwd)

    @staticmethod
    def straced(trace: Path, cwd: Path) -> tuple[list[str], set[Path]]:
        opened = set()
        launched = []
        for line in trace.read_text().splitlines():
            if line.endswith(" = 0") and (match := EXEC.search(line)):
                launched.append(json.loads(match[1]))
            elif "execveat(" in line:
                raise ValueError("unexpected execveat in XSH pilot")
            if match := OPEN.search(line):
                if not re.search(r"\) += [0-9]+(?:<|$)", line):
                    continue
                name = Path(json.loads(match[2]))
                if name.suffix == ".xsh":
                    opened.add((Path(match[1]) if match[1] else cwd).joinpath(name).resolve(strict=True))
        return launched, opened

    @staticmethod
    def interposed(trace: Path) -> tuple[list[str], set[Path]]:
        opened = set()
        launched: list[str] = []
        observed: list[str] = []
        for line in trace.read_text().splitlines():
            event, _, path = line.partition(" ")
            if event == "image":
                if not launched:
                    launched.append(path)
                elif path in observed:
                    observed.remove(path)
                else:
                    launched.append(path)
            elif event in ("exec", "spawn"):
                launched.append(path)
                observed.append(str(Path(path).resolve()))
            elif event == "exec-failed":
                if not launched or launched[-1] != path:
                    raise ValueError(f"unmatched failed exec in launch trace: {path}")
                launched.pop()
                observed.remove(str(Path(path).resolve()))
            elif event == "open":
                if path.endswith(".xsh"):
                    opened.add(Path(path).resolve(strict=True))
            else:
                raise ValueError(f"unexpected launch trace line: {line!r}")
        return launched, opened


@dataclass(frozen=True)
class Product:
    binary: Path
    source: Path
    runtime: dict[str, object]
    sources: dict[str, str]
    tracer: Tracer

    @classmethod
    def admit(cls, binary: Path, source: Path, provenance: Path) -> Product:
        binary = binary.resolve(strict=True)
        source = source.resolve(strict=True)
        runtime = runtime_identity(binary, provenance)
        sources = cls.source_digests(source, SOURCES)
        return cls(binary, source, runtime, sources, Tracer.for_host(ROOT / ".work" / "launch-trace"))

    @staticmethod
    def source_digests(source: Path, closure: tuple[Path, ...]) -> dict[str, str]:
        sources = {}
        for relative in closure:
            path = source / relative
            if path.resolve(strict=True) != path or not path.is_file():
                raise ValueError(f"XSH source must be a regular checkout file: {path}")
            sources[relative.as_posix()] = sha256(path)
        return sources

    def argv(self, argv: tuple[str, ...]) -> tuple[str, ...]:
        return str(self.binary), str(self.source / ENTRY), "--", *argv

    def traced(self, trace: Path, argv: tuple[str, ...]) -> tuple[str, ...]:
        return self.tracer.argv(trace, argv)

    def verify_trace(
        self, trace: Path, cwd: Path, probe: Path | None, *, sources: dict[str, str] | None = None,
    ) -> dict[str, object]:
        launched, opened = self.tracer.observe(trace, cwd)
        sources = self.sources if sources is None else sources
        expected = {self.source / relative: digest for relative, digest in sources.items()}
        if opened != expected.keys() or any(sha256(path) != digest for path, digest in expected.items()):
            raise ValueError(f"XSH opened a different source closure: {sorted(map(str, opened))}")
        chain = ("/bin/sh",) if self.tracer.interposer else ("/bin/sh", str(probe))
        if launched != [str(self.binary), *(chain if probe is not None else ())]:
            raise ValueError(f"XSH launched a different process chain: {launched}")
        return {"sources": sources, "exec": launched,
                **({"observer": "dyld-interpose", "unobserved": DARWIN_UNOBSERVED} if self.tracer.interposer else {})}

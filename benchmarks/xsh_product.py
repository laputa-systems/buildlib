"""Admit the pinned XSH runtime and observe the pilot's actual source closure."""

import json
import os
import re
import shutil
from dataclasses import dataclass
from pathlib import Path

from workloads import HERE, sha256

ROOT = HERE.parent
ENTRY = Path("xsh/buildlib.xsh")
INSTALL_ADAPTER = Path("benchmarks/xsh/local_install.xsh")
INSTALL_CLOSURE = (INSTALL_ADAPTER, Path("xsh/tool_install.xsh"), Path("xsh/tool_cache.xsh"))
SOURCES = (ENTRY, *(Path(f"xsh/{name}.xsh") for name in (
    "check_config", "check_graph", "lifecycle", "readiness", "toml_order", "tool_cache",
)))
PYTHON_REFERENCE = "497ea4481d365510de1bd2afb0a09fa47d203877"
QUOTED = r'"(?:[^"\\]|\\.)*"'
EXEC = re.compile(rf'\bexecve\(({QUOTED}),')
OPEN = re.compile(rf'\bopen(?:at2?)?\((?:(?:AT_FDCWD|-?\d+)(?:<([^>]+)>)?, )?({QUOTED}),')


def pinned_source() -> str:
    return (ROOT / "xsh/runtime.lock").read_text().strip()


def runtime_identity(binary: Path, provenance: Path, *, tool: str = "xsh") -> dict[str, object]:
    record = json.loads(provenance.read_text())
    if not isinstance(record, dict) or record.get("source") != pinned_source():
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


@dataclass(frozen=True)
class Product:
    binary: Path
    source: Path
    runtime: dict[str, object]
    sources: dict[str, str]
    tracer: str

    @classmethod
    def admit(cls, binary: Path, source: Path, provenance: Path) -> Product:
        binary = binary.resolve(strict=True)
        source = source.resolve(strict=True)
        runtime = runtime_identity(binary, provenance)
        sources = cls.source_digests(source, SOURCES)
        if not (tracer := shutil.which("strace")):
            raise ValueError("XSH source/launch admission requires Linux strace")
        return cls(binary, source, runtime, sources, tracer)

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
        return (self.tracer, "-f", "-qq", "-yy", "-s", "4096", "-o", str(trace),
                "-e", "trace=execve,execveat,open,openat,openat2", *argv)

    def verify_trace(
        self, trace: Path, cwd: Path, probe: Path | None, *, sources: dict[str, str] | None = None,
    ) -> dict[str, object]:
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
        sources = self.sources if sources is None else sources
        expected = {self.source / relative: digest for relative, digest in sources.items()}
        if opened != expected.keys() or any(sha256(path) != digest for path, digest in expected.items()):
            raise ValueError(f"XSH opened a different source closure: {sorted(map(str, opened))}")
        if launched != [str(self.binary), *(("/bin/sh", str(probe)) if probe is not None else ())]:
            raise ValueError(f"XSH launched a different process chain: {launched}")
        return {"sources": sources, "exec": launched}

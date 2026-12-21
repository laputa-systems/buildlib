import platform
import shutil
import sys
import tempfile
import tomllib
from pathlib import Path

from buildlib import archive, locks


def main(lock: Path, downloads: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    packages = tomllib.loads(lock.read_text())["package"]
    uv = next(package for package in packages if package["name"] == "uv")
    machine = platform.machine()
    wheel = next(row for row in uv["wheels"] if f"manylinux_2_17_{machine}" in row["url"])
    algorithm, _, digest = wheel["hash"].partition(":")
    if algorithm != "sha256":
        raise SystemExit(f"uv.lock pins the uv wheel with {algorithm}, not sha256")
    pinned = locks.Input(name="uv", version=uv["version"], sha256=digest, urls=(wheel["url"],))
    downloads.mkdir(parents=True, exist_ok=True)
    fetched = locks.fetch_input(pinned, downloads / wheel["url"].rsplit("/", 1)[-1])
    with tempfile.TemporaryDirectory() as staging:
        archive.extract(fetched, staging)
        for program in ("uv", "uvx"):
            installed = destination / program
            shutil.copy2(Path(staging) / f"uv-{uv['version']}.data" / "scripts" / program, installed)
            installed.chmod(0o755)


main(Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3]))

"""Read every discovered ELF/Mach-O image and consume normalized digests."""

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
from pathlib import Path

from buildlib import elf, macho


def elf_entry(path: Path, *, audit: bool = False) -> dict[str, object]:
    return {"fields": elf.inspect(path), **({"ranges": elf.build_id_ranges(path)} if audit else {}),
            "sha256": hashlib.sha256(elf.normalized_bytes(path)).hexdigest()}


def macho_entry(path: Path, *, audit: bool = False) -> dict[str, object]:
    return {"fields": macho.inspect(path), **({"ranges": macho.signature_metadata_ranges(path)} if audit else {}),
            "sha256": hashlib.sha256(macho.normalized_bytes(path)).hexdigest()}


def scan(root: Path, *, audit: bool = False) -> dict[str, object]:
    return {"elf": {path.relative_to(root).as_posix(): elf_entry(path, audit=audit) for path in elf.find_elfs(root)},
            "macho": {path.relative_to(root).as_posix(): macho_entry(path, audit=audit) for path in macho.find_machos(root)}}


def codesign(path: Path) -> dict[str, object]:
    signer = shutil.which("codesign") if sys.platform == "darwin" else None
    if signer is None:
        return {"status": "unavailable", "reason": "native macOS codesign required"}
    subprocess.run((signer, "--force", "--sign", "-", str(path)), check=True, timeout=20, capture_output=True)
    passed, detail = macho.signature_status(path)
    if not passed:
        raise ValueError(f"native codesign rejected the signed probe: {detail}")
    return {"status": "verified"}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("scan", "elf", "macho", "codesign"), help="tree scan or one control")
    parser.add_argument("path", type=Path, help="fixture tree or single control input")
    parser.add_argument("--audit", action="store_true", help="report metadata ranges in the untimed scan control")
    args = parser.parse_args()
    try:
        if args.operation == "codesign":
            result = codesign(args.path)
        else:
            result = {"scan": scan, "elf": elf_entry, "macho": macho_entry}[args.operation](args.path, audit=args.audit)
    except (elf.ELFError, macho.MachOError, OSError, ValueError, subprocess.SubprocessError) as error:
        sys.stderr.write(f"{type(error).__name__}: {error}\n")
        return 1
    sys.stdout.write(json.dumps(result, separators=(",", ":")) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

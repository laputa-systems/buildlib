"""Package the standalone Buildlib XSH modules and optionally emit their consumer lock."""

import argparse
import hashlib
import io
import re
import stat
import sys
import zipfile
from pathlib import Path
from urllib.parse import urlsplit

MODULES = Path(__file__).resolve().parents[1] / "src/buildlib/xsh"
NAME = re.compile(r"[A-Za-z0-9_][A-Za-z0-9_.]*\.xsh")


def package() -> tuple[bytes, dict[str, str]]:
    buffer = io.BytesIO()
    hashes = {}
    with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_STORED) as archive:
        for module in sorted(MODULES.glob("*.xsh")):
            if module.name.endswith("_test.xsh"):
                continue
            if not NAME.fullmatch(module.name) or module.is_symlink() or not module.is_file():
                raise ValueError(f"invalid XSH module: {module}")
            data = module.read_bytes()
            member = zipfile.ZipInfo(module.name, date_time=(1980, 1, 1, 0, 0, 0))
            member.create_system = 3
            member.external_attr = (stat.S_IFREG | 0o644) << 16
            archive.writestr(member, data)
            hashes[module.name] = hashlib.sha256(data).hexdigest()
    if not hashes:
        raise ValueError(f"no XSH modules in {MODULES}")
    return buffer.getvalue(), hashes


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new ZIP file to create")
    parser.add_argument("--url", help="immutable HTTPS asset URL to include in lock output")
    args = parser.parse_args()
    if args.url is not None:
        try:
            url = urlsplit(args.url)
        except ValueError as error:
            parser.error(f"invalid --url: {error}")
        if url.scheme != "https" or not url.hostname or any(character.isspace() for character in args.url):
            parser.error("--url must be an HTTPS URL without whitespace")
    try:
        data, hashes = package()
        with args.output.open("xb") as destination:
            destination.write(data)
    except (OSError, ValueError) as error:
        parser.exit(1, f"package_xsh: {error}\n")
    if args.url is not None:
        rows = [f"archive {args.url} {len(data)} {hashlib.sha256(data).hexdigest()}\n"]
        rows += [f"module {name} {digest}\n" for name, digest in hashes.items()]
        sys.stdout.write("".join(rows))


if __name__ == "__main__":
    main()

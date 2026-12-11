import hashlib
import stat
import subprocess
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODULES = ROOT / "src/buildlib/xsh"
URL = "https://example.invalid/releases/release-example/buildlib-xsh.zip"


def test_standalone_xsh_archive_is_deterministic_and_matches_its_lock(tmp_path: Path) -> None:
    first, second = (tmp_path / name for name in ("first.zip", "second.zip"))
    locks = [subprocess.run([sys.executable, str(ROOT / "scripts/package_xsh.py"), str(path), "--url", URL],
                            check=True, capture_output=True, text=True, timeout=30).stdout for path in (first, second)]
    body = first.read_bytes()
    assert body == second.read_bytes()
    assert locks[0] == locks[1]
    source = {path.name: path.read_bytes() for path in sorted(MODULES.glob("*.xsh"))
              if not path.name.endswith("_test.xsh")}
    assert {"check_graph.xsh", "tool_cache.xsh", "tool_install.xsh", "tool_selection.xsh"} <= source.keys()
    with zipfile.ZipFile(first) as archive:
        assert archive.namelist() == list(source)
        assert {name: archive.read(name) for name in archive.namelist()} == source
        for entry in archive.infolist():
            assert entry.compress_type == zipfile.ZIP_STORED
            assert entry.date_time == (1980, 1, 1, 0, 0, 0)
            assert entry.external_attr >> 16 == stat.S_IFREG | 0o644
    assert locks[0].splitlines() == [
        f"archive {URL} {len(body)} {hashlib.sha256(body).hexdigest()}",
        *(f"module {name} {hashlib.sha256(data).hexdigest()}" for name, data in source.items()),
    ]

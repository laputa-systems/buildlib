"""The wheel ships buildlib's XSH modules, which usr's XSH executor extracts from the pinned release."""

import shutil
import subprocess
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
XSH = ROOT / "src/buildlib/xsh"


def test_wheel_ships_every_xsh_module_byte_for_byte(tmp_path: Path) -> None:
    uv = shutil.which("uv")
    assert uv, "uv is a locked development dependency"
    subprocess.run([uv, "build", "--offline", "--wheel", "--out-dir", str(tmp_path), str(ROOT)],
                   check=True, capture_output=True, timeout=120)
    (wheel,) = tmp_path.glob("*.whl")
    with zipfile.ZipFile(wheel) as archive:
        shipped = {name: archive.read(name) for name in archive.namelist()
                   if name.startswith("buildlib/xsh/") and not name.endswith("/")}
    source = {f"buildlib/xsh/{path.relative_to(XSH).as_posix()}": path.read_bytes()
              for path in XSH.rglob("*") if path.is_file()}
    assert shipped == source
    assert {"buildlib/xsh/check_graph.xsh", "buildlib/xsh/tool_cache.xsh", "buildlib/xsh/tool_install.xsh"} <= shipped.keys()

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


def test_release_stage_uses_the_exact_commit(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    scripts = repo / "scripts"
    scripts.mkdir(parents=True)
    for name in ("package_xsh.py", "stage_xsh_release.sh"):
        (scripts / name).write_bytes((ROOT / "scripts" / name).read_bytes())
    module = repo / "src/buildlib/xsh/tool_cache.xsh"
    module.parent.mkdir(parents=True)
    module.write_bytes(b"## committed module\n")
    runtime = repo / "bootstrap/xsh-runtime.lock"
    runtime.parent.mkdir(parents=True)
    runtime_rows = [f"aarch64-apple-darwin https://example.invalid/xsh 12 {'a' * 64} {'b' * 40}",
                    f"x86_64-unknown-linux-musl https://example.invalid/xsh 13 {'c' * 64} {'d' * 40}"]
    runtime.write_text("".join(f"{row}\n" for row in runtime_rows))
    subprocess.run(["git", "init", "-q", str(repo)], check=True, timeout=30)
    subprocess.run(["git", "-C", str(repo), "add", "."], check=True, timeout=30)
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"], check=True, timeout=30)
    commit = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, timeout=30).strip()
    module.write_bytes(b"## dirty worktree\n")
    out = tmp_path / "stage"
    operation = ["env", f"PYTHON={sys.executable}", "sh", str(scripts / "stage_xsh_release.sh")]
    subprocess.run([*operation, commit, str(out)], check=True, capture_output=True, timeout=30)
    archive = out / "assets/buildlib-xsh.zip"
    with zipfile.ZipFile(archive) as bundle:
        assert bundle.namelist() == ["tool_cache.xsh"]
        assert bundle.read("tool_cache.xsh") == b"## committed module\n"
    receipt = dict(line.split(" ", 1) for line in (out / "promotion-receipt.txt").read_text().splitlines())
    assert receipt["state"] == "staged-only"
    assert receipt["source_revision"] == commit
    assert receipt["archive_url"].endswith(f"/release-{commit}/buildlib-xsh.zip")
    assert receipt["archive_bytes"] == str(archive.stat().st_size)
    assert receipt["archive_sha256"] == hashlib.sha256(archive.read_bytes()).hexdigest()
    assert receipt["library_lock_sha256"] == hashlib.sha256((out / "xsh-library.lock").read_bytes()).hexdigest()
    assert (out / "xsh-library.lock").read_text().splitlines() == [
        *runtime_rows,
        f"archive {receipt['archive_url']} {receipt['archive_bytes']} {receipt['archive_sha256']}",
        f"module tool_cache.xsh {hashlib.sha256(b'## committed module\n').hexdigest()}",
    ]
    subprocess.run(["sha256sum", "-c", "SHA256SUMS"], cwd=archive.parent, check=True, capture_output=True, timeout=30)
    rejected = subprocess.run([*operation, commit, str(out)], capture_output=True, text=True, timeout=30, check=False)
    assert rejected.returncode == 1
    assert "output already exists" in rejected.stderr

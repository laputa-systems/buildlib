import importlib
import tarfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def workloads(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.syspath_prepend(str(ROOT / "benchmarks"))
    return tuple(vars(importlib.import_module(name)) for name in ("release_workloads", "release_driver"))


def test_renamed_reordered_tree_and_mutations(workloads, tmp_path: Path):
    fixture, driver = workloads
    first = tmp_path / "first"
    second = tmp_path / "renamed tree"
    expected = fixture["create_tree"](first, "bundle", 32, reduced=True)
    fixture["repack_tree"](first, second, expected)
    source_output = tmp_path / "output-one"
    renamed_output = tmp_path / "output-two"
    driver["build_tree"](first, source_output, None)
    driver["build_tree"](second, renamed_output, None)
    name = fixture["TREE_NAME"] + ".tar.xz"
    assert (source_output / name).read_bytes() == (renamed_output / name).read_bytes()
    fixture["archive_inventory"](source_output / name, expected, tmp_path / "extract with spaces")
    changed = fixture["repack_tree"](first, tmp_path / "changed", expected, changed=True)
    with pytest.raises(ValueError, match="wrong normalized archive metadata"):
        fixture["archive_inventory"](source_output / name, changed, None)


def test_assembly_validates_embedded_identity_and_staged_copy(workloads, tmp_path: Path):
    fixture, driver = workloads
    source = tmp_path / "input"
    output = tmp_path / "output"
    expected, total = fixture["create_assembly"](source)
    assert driver["assemble"](source, output, corrupt_copy=False) == total
    fixture["checksum_inventory"](output, expected)
    pair = fixture["PAIRS"][0]
    archive, _ = fixture["pair_paths"](source, *pair)
    with tarfile.open(archive) as handle:
        assert len(handle.getmembers()) == 32
        assert sum(member.size for member in handle.getmembers()) == 256 * 1024
    with pytest.raises(driver["release"].ReleaseError, match="copied digest differs"):
        driver["assemble"](source, tmp_path / "corrupt", corrupt_copy=True)
    assert not (tmp_path / "corrupt" / "SHA256SUMS").exists()
    fixture["create_pair"](source, *pair, wrong_revision=True)
    with pytest.raises(driver["release"].ReleaseError, match="wrong embedded identity"):
        driver["assemble"](source, tmp_path / "bad identity", corrupt_copy=False)

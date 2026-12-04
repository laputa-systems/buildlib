"""Fixed identity and size of the release benchmark artifacts."""

from buildlib import targets

VERSION = "1.0.0"
EPOCH = 1_700_000_000
REVISION = "0123456789abcdef" * 2 + "01234567"
LOCK_DIGEST = "a4" * 32
PREFIX = "release-payload"
EMBEDDED = "provenance.json"
TREE_MIB = 16
ASSEMBLY_SIZE = 256 * 1024
TRIPLES = tuple(sorted(targets.TARGETS))
PRODUCTS = ("editor", "server", "utility")
PAIRS = (*((product, target) for product in PRODUCTS for target in TRIPLES), ("fixture", TRIPLES[0]))
TREE_ROWS = {f"release-tree-{layout}-{files}": (layout, files) for layout in ("neutral", "bundle") for files in (32, 2048)}
ASSEMBLY_ROW = "release-assembly"


def identity(product: str, target: str) -> dict[str, str | int]:
    return {"schema_version": 1, "product": product, "version": VERSION, "target": target,
            "source_revision": REVISION, "sources_lock_sha256": LOCK_DIGEST}

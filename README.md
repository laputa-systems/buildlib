# laputa-buildlib

Standard-library-only helpers for the laputa-systems build repositories. Requires Python 3.15 or newer.
Implements the [build repository contract](https://github.com/laputa-systems/stuff/blob/main/docs/build-repos.md).
Import the submodules directly:

```python
from buildlib.locks import fetch_input, load_sources

source = load_sources("sources.lock.json").get("cpython")
fetch_input(source, ".work/downloads/Python.tar.xz")
```

| Module | Provides |
| --- | --- |
| [buildlib.locks](src/buildlib/locks.py) | Source-input validation and verified downloads; budget and bootstrap readers. `LockError` includes the path and reason. |
| [buildlib.archive](src/buildlib/archive.py) | `extract` unpacks a tar or zip archive without writing outside the destination. Regular files, directories, symlinks that stay inside, and hardlinks to earlier files are supported. An `accept` callback sees every validated `Member` before anything is written, for consumer rules such as layouts or size limits. Raises `ArchiveError`. |
| [buildlib.release](src/buildlib/release.py) | Per-target manifests, reproducible `.tar.xz` archives, and a sorted `SHA256SUMS` writer and verifier. |
| [buildlib.macho](src/buildlib/macho.py) | Thin Mach-O metadata and UUID/signature normalization. `signature_status` requires macOS `codesign`. |
| [buildlib.elf](src/buildlib/elf.py) | 64-bit little-endian ELF metadata, hardening checks, and build-id normalization. |
| [buildlib.targets](src/buildlib/targets.py) | Supported release triples and their platform, architecture, and loader mappings. |
| [buildlib.tools](src/buildlib/tools.py) | Pinned installs of owned released tools: `tools.lock.json` validation, release-to-lock entries, and a verified content-addressed cache. `python -m buildlib tools …` manages the tool cache; see [docs/tools.md](docs/tools.md). |
| [buildlib.hashing](src/buildlib/hashing.py) | SHA-256 and byte size of files. |
| [buildlib/xsh](src/buildlib/xsh) | XSH ports of the check graph and the locked-tool cache and installer (`check_graph`, `tool_cache`, `tool_install`) and the readiness pilot. They are XSH modules, not Python; the wheel ships them under `buildlib/xsh/` so an XSH consumer can pin one wheel and extract them without a source checkout. |

`fetch_input` tries an input's `urls` in order. When every URL of a pinned Alpine APK fails, it then
fetches `https://mirror.17166969.xyz/current/sha256-<hex>.apk`, the stuff artifact mirror's copy of the
same bytes, because Alpine's CDN deletes a revision once a newer one is built.

Budget validation checks the schema version, supported target names, and object-shaped limits.
Bootstrap validation checks the object and schema version. Repository-specific fields need caller validation.

## Project readiness

From a repository with a `buildlib.toml`, run `python -m buildlib check dev --json` to inspect the prerequisites for development. Use `python -m buildlib exec --require dev -- make test` to run the tests after those checks pass. Both commands use the project directory and the selected locked tools. See [Project readiness](docs/project.md) for the configuration and report format.

## Pinning

The package is published to the stuff PyPI registry. Pin an exact version and point uv at that index
in the consuming repository's `pyproject.toml`:

```toml
[project]
dependencies = ["laputa-buildlib==0.11.0"]

[[tool.uv.index]]
url = "https://pypi.17166969.xyz/current/simple/"
default = true
```

Then run `uv lock` and commit `uv.lock`. Upgrade by changing the pin.

Licensed under [Apache-2.0](LICENSE). Report problems through [GitHub issues](https://github.com/laputa-systems/buildlib/issues).

To run buildlib without uv or an installed Python 3.15, vendor `bootstrap/` and follow the [bootstrap instructions](docs/bootstrap.md).

## Persist kache in GitHub Actions

Lock both assets from the same Kache release. `setup` installs both executables when you select `kache`.

```sh
python -m buildlib tools lock kache --tag "$KACHE_RELEASE" --lock .github/tools.lock.json
python -m buildlib tools lock kache-engine --tag "$KACHE_RELEASE" --lock .github/tools.lock.json
```

After checkout, add these steps. Replace `BUILDLIB_SHA` with the approved buildlib action SHA
and set `target` to the compilation target for the job.

```yaml
- uses: laputa-systems/buildlib/setup@BUILDLIB_SHA
  with:
    tools: kache
    lock: .github/tools.lock.json
- id: kache
  uses: laputa-systems/buildlib/kache-restore@BUILDLIB_SHA
  with:
    target: x86_64-unknown-linux-musl
- run: cargo test --locked
- uses: laputa-systems/buildlib/kache-save@BUILDLIB_SHA
  with:
    key: ${{ steps.kache.outputs.key }}
    cache-hit: ${{ steps.kache.outputs.cache-hit }}
```

For a Linux container build, mount `KACHE_CACHE_DIR` into the container and pass its
container path as `KACHE_CACHE_DIR`. Set `RUSTC_WRAPPER=kache` and install the locked
Kache binaries inside the container. Stop the daemon with `kache daemon stop` under the
build user before the container exits. Set `container: 'true'` on `kache-save` so it returns
ownership of the store to the runner before saving it.

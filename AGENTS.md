# AGENTS.md

Read the [Buildlib Charter](docs/charter.md) before design or priority decisions.

`laputa-buildlib` is the standard-library-only Python package that the laputa-systems build
repositories share. It implements the [build repository contract](https://github.com/laputa-systems/stuff/blob/main/docs/build-repos.md).

See [docs/roadmap.md](docs/roadmap.md) for active work and [TODO.md](TODO.md) for deferred work.

## Commands

- `make test` runs pytest; `make lint` runs `ruff check` and `ty check`; `make coverage` reports branch coverage; `make clean` removes root build outputs and pytest and ruff caches.
- `uv build` produces the wheel and sdist in `dist/`.
- Create `.work/tmp` and set `TMPDIR="$PWD/.work/tmp"` for commands that create scratch data.

## Invariants

- No runtime dependencies. Add only what at least two build repositories need today.
- Tests use real files, tar/xz archives, and byte-built Mach-O/ELF images from `tests/binaries.py`.
- Lock schema, manifest fields, and target triples follow that contract; change the contract first.

Deferred work is tracked in [TODO.md](TODO.md).

## Verification

| Command | Covers |
| --- | --- |
| `make test` | `tests/` |
| `make lint` | `ruff check`, `ty check` over `src` and `tests` |
| `make coverage` | First-party modules, branches and Python children; terminal/JSON report under `.work/coverage/`, no threshold |

Public API and the tests that guard it:

- `locks`: lock loading and validation in `test_load_*`; fetching (URL order, digest and size checks, atomic publish, symlink refusal, redirects) in `test_fetch_*` and `test_*redirect*`.
- `release`: asset names, manifest ordering and validation, deterministic archives, and `SHA256SUMS` in `tests/test_release.py`, which also invokes a system checksum checker when available.
- `elf` and `macho`: header decoding, hardening, linkage, and normalization over the byte-built images in `tests/binaries.py`.
- `archive`: member validation, tar and zip extraction, hardlink copies, and the `accept` hook in `tests/test_archive.py`; escape attempts through tool installs in `tests/test_tools.py`.
- `task_runner` and `scripts/tasks.xsh`: listing, planning, ordering, exit status, interrupts and removal guards in `tests/test_tasks.py`, which needs `XSH_LIBRARY`; see [docs/tasks.md](docs/tasks.md).
- `targets`: the supported triples and host mapping in `tests/test_targets.py`.
- `release-gate`: the exact-green release decision in `src/buildlib/xsh/release_gate.xsh` and its tests in `release_gate_test.xsh`, run by `make test-release-gate XSHT=…`; `release_gate_run.xsh` holds the `gh` calls, whose host and credential selection `tests/test_release_gate_run.py` proves with a real `gh` and `XSH_LIBRARY` and `release-gate/run` launches it on the pinned XSH runtime. Buildlib's `release.yml` uses it, and the usage is in the [README](README.md#release-each-exact-green-commit).
- `ci-filter`: the path filter, result aggregator and release selector in `src/buildlib/xsh/ci_filter.xsh`, with XSH tests in `ci_filter_test.xsh` run by `make test-ci-filter XSHT=…`; `ci-filter/run` launches it on the pinned XSH runtime, `ci-filter/action.yml` wraps it, and the table format is `ci-filter/example-table.txt`. Buildlib's `ci.yml` runs the action on itself. The usage is in the [README](README.md#filter-ci-by-changed-paths).
- `vm`: QEMU guest supervision in `src/buildlib/xsh/vm.xsh` (start bound to its supervisor and refused outside `/sys/fs/cgroup/experimental` when the host has that tree, marker watching, serial console commands, QMP, stop), with tests in `vm_test.xsh` run by `make test-vm XSHT=…`. They use only the fake QEMU `fixtures/vm/fake-qemu` and the fake guest console `fixtures/vm/fake_console.xsh`, so Buildlib CI never boots a guest; the supervisor-KILL guarantee belongs to real QEMU and is proved in the consumers.
- `.niceforge/workflows/`: `test`, `lint`, `xsh` and `package` run `make test`, `make lint`, `make test-xsh` and `make test-vm`, and `uv build` on a Niceforge runner. They share their pins with the GitHub workflows and are described in the [README](README.md#niceforge); they are proved on a Niceforge instance, not by `make test`.
- `tools` and `__main__`: lock validation, release-to-entry generation, verified cached installs, and the CLI in `tests/test_tools.py`, which serves fake GitHub releases from memory.

Consumers: cmake-build, node-build, ffmpeg-build, chromium-build, pi-build, and python-build pin a released wheel. A change to the public API reaches them only through a new release, so their tests are the consumer check before that release.

Immediate performance work: follow the [offline mise campaign](docs/roadmap.md).
Keep its matched-workload contract, offline guard, and fresh-process measurements
when implementing the shootout or optimizing buildlib.

Mutation gate usage and accepted survivors: [mutation dispositions](docs/mutation-dispositions.md).

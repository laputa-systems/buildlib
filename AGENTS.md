# AGENTS.md

Read the [Buildlib Charter](docs/charter.md) before design or priority decisions.

`laputa-buildlib` is the XSH library and pinned tool installer that the laputa-systems build repositories share. It implements the [build repository contract](https://github.com/laputa-systems/stuff/blob/main/docs/build-repos.md).

See [docs/roadmap.md](docs/roadmap.md) for active work and [work/tickets](work/tickets) for deferred work.

## Commands

- `make test` and `make test-native` run the native XSH tests against the pinned runtime and `xsht`; `make lint` type-checks every XSH source with `xsht check`; `make coverage` runs `xsht test --cov` and writes `.work/coverage/coverage.json`; `make mutate-xsh` disables each refusal in a scratch copy and requires a native test to fail; `make clean` removes generated root outputs and coverage.
- Create `.work/tmp` and set `TMPDIR="$PWD/.work/tmp"` for commands that create scratch data.
- `make stage-xsh-release REVISION=<commit> OUT=<absolute dir>` stages the standalone XSH release with `scripts/stage_xsh_release.xsh` and `scripts/package_xsh.xsh`; it publishes nothing.

## Invariants

- No runtime dependencies. Add only what at least two build repositories need today.
- Tests use real files, byte-built tar/xz and zip archives, and byte-built Mach-O/ELF images from `src/buildlib/xsh/fixtures/`.
- Lock schema, manifest fields, and target triples follow the build repository contract; change the contract first.
- `src/buildlib/xsh/` keeps its path: consumers and the release archive read modules from there.

Deferred work is tracked in [work/tickets](work/tickets).

## Verification

| Command | Covers |
| --- | --- |
| `make test-native` | Every native XSH test under `src/buildlib/xsh/` and `tests/xsh/` |
| `make lint` | `xsht check` over `src/buildlib/xsh/`, `scripts/*.xsh` and `tests/xsh/` |
| `make coverage` | `xsht test --cov --cov-json` over the native tests; report under `.work/coverage/` |
| `make mutate-xsh` | Each refusal in `src/buildlib/xsh/*.xsh` killed by a native test or listed in `scripts/mutate-xsh-accepted.txt` |
| `make compare-zxsh` | The opt-in ZXSH trial against the pinned XSH; see [docs/zxsh.md](docs/zxsh.md) |
| `make test-release-gate XSHT=<xsht>` | `release_gate_test.xsh` |
| `make test-ci-filter XSHT=<xsht>` | `ci_filter_test.xsh` |
| `make test-vm XSHT=<xsht>` | `vm_test.xsh` against the fake QEMU and guest console |

Public XSH modules and their native tests live beside the module:

- `locks`: lock validation, verified fetches and URL fallbacks in `locks_test.xsh`.
- `crates`: crate sources, checksums, limits, offline use, and concurrent or killed unpacks in `crates_test.xsh`.
- `git_checkout`: pinned commits, submodules, hooks, offline use and concurrent checkouts in `git_checkout_test.xsh`.
- `release_assets`: asset names, manifest ordering and validation, deterministic archives, and `SHA256SUMS` in `release_assets_test.xsh`.
- `elf_file` and `macho_file`: header decoding, hardening, linkage and normalization over fixture images in `elf_file_test.xsh` and `macho_file_test.xsh`.
- `darwin_sdk` and `darwin_abi`: table parsing, learning from byte-built images, stub contents and drift in `darwin_sdk_test.xsh`; the entry in `tests/xsh/darwin_sdk_entry_test.xsh`. `darwin_cc_test.xsh` checks the locked Zig environment and entry. `make test-darwin-cc` qualifies a Linux cross-link with supplied tools; macOS execution remains separate. See [docs/darwin-sdk.md](docs/darwin-sdk.md).
- `safe_extract`: member validation, tar and zip extraction, hardlink copies and refusal cases in `safe_extract_test.xsh`; tool-install escape attempts in `tool_install_test.xsh`.
- `hashing`, `targets`, `http_status`, `python_json`, `lock_text`, `image_bytes`, `lifecycle`: native tests beside each module.
- `check_config`, `check_graph`, `readiness`, `buildlib.xsh`: readiness configuration, graph scheduling, native reports, JSON reports and the `check`/`exec` entries in `check_config_test.xsh`, `check_graph_test.xsh`, `readiness_test.xsh` and `buildlib_test.xsh`.
- `c_build`: typed C and C++ build graphs in `c_build_test.xsh`. `make_commands_and_outputs_match_the_recording_of_the_build_epoch` fails when generated commands, outputs or rebuild decisions change without a new `BUILD_EPOCH`; record the new epoch with `fixtures/c_build/record.xsh`.
- `task_runner` and `scripts/tasks.xsh`: listing, planning, ordering, resources, interrupts and removal guards in `task_runner_test.xsh` and `tests/xsh/tasks_test.xsh`; see [docs/tasks.md](docs/tasks.md).
- `tool_cache`, `tool_install`, `tool_lock`, `tool_query`, `tool_selection` and the install entries: lock validation and generation, verified cached installs, manifests, verification/repair, PATH selection receipts and CLI diagnostics in `tool_cache_test.xsh`, `tool_install_test.xsh`, `tool_lock_test.xsh`, `tool_query_test.xsh`, `tool_selection_test.xsh` and `install_test.xsh`. See [docs/tools.md](docs/tools.md).
- `release-gate`: the pure decision in `release_gate_test.xsh`; `release_gate_run.xsh` requests through real `gh` in `release_gate_run_test.xsh`; the action wrapper in `tests/xsh/release_gate_entry_test.xsh`. Buildlib's `release.yml` uses it; usage is in the [README](README.md#release-each-exact-green-commit).
- `ci-filter`: path filtering, result aggregation and release selection in `ci_filter_test.xsh`; `ci-filter/run` and the action contract run in the same suite; table format in `ci-filter/example-table.txt`; usage in the [README](README.md#filter-ci-by-changed-paths).
- `vm`: QEMU guest supervision in `vm.xsh` and `vm_test.xsh` run by `make test-vm XSHT=…`. Tests use the fake QEMU `fixtures/vm/fake-qemu` and the fake guest console `fixtures/vm/fake_console.xsh`, so Buildlib CI never boots a guest; the supervisor-KILL guarantee belongs to real QEMU and is proved in the consumers.
- `scripts/package_xsh.xsh` and `scripts/stage_xsh_release.xsh`: standalone XSH archive packaging and deterministic release staging in `tests/xsh/package_test.xsh`.
- `bootstrap/zxsh-products`, `scripts/compare_zxsh.xsh`: the pinned experimental ZXSH build and the comparison with it in `tests/xsh/zxsh_test.xsh`; known differences in `scripts/zxsh-differences.txt`.
- Bootstrap launchers and consumer acquisition: `bootstrap/buildlib-xsh`, `bootstrap/buildlib-tasks`, `bootstrap/xsh-products`, `setup/run`, Forge and Kache actions in `tests/xsh/bootstrap_test.xsh`, `setup_test.xsh`, `forge_test.xsh` and `kache_test.xsh`.

Consumers install the setup action (`laputa-systems/buildlib/setup`) with `executor: xsh`, or vendor the pinned XSH bootstrap from a release. `executor: python` is refused; v0.16.1 is the last release with the Python executor. A change to the XSH public API reaches consumers through a new release.

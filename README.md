# laputa-buildlib

XSH libraries and pinned tool installers for the laputa-systems build repositories. Buildlib implements the [build repository contract](https://github.com/laputa-systems/stuff/blob/main/docs/build-repos.md) without a Python library or runtime dependency.

The shipped implementation is the modules under [`src/buildlib/xsh/`](src/buildlib/xsh). Each has native tests beside it; `make test-native` runs them against the pinned XSH runtime and `xsht`, `make lint` checks them, `make coverage` reports `xsht test --cov`, and `make mutate-xsh` proves that disabling each refusal fails a native test.

| Module | Provides |
| --- | --- |
| [`locks.xsh`](src/buildlib/xsh/locks.xsh) | Source-input validation and verified downloads; budget and bootstrap readers. |
| [`safe_extract.xsh`](src/buildlib/xsh/safe_extract.xsh) | Archive extraction without writing outside the destination. Regular files, directories, contained symlinks and hardlinks to earlier files are supported; an `accept` callback sees every validated `Member` before writing. |
| [`release_assets.xsh`](src/buildlib/xsh/release_assets.xsh) | Per-target manifests, reproducible `.tar.xz` archives, and sorted `SHA256SUMS` writing and verification. |
| [`macho_file.xsh`](src/buildlib/xsh/macho_file.xsh) | Thin Mach-O metadata and UUID/signature normalization. `signature_status` requires macOS `codesign`. |
| [`elf_file.xsh`](src/buildlib/xsh/elf_file.xsh) | 64-bit little-endian ELF metadata, hardening checks, and build-id normalization. |
| [`targets.xsh`](src/buildlib/xsh/targets.xsh) | Supported release triples and their platform, architecture, and loader mappings. |
| [`hashing.xsh`](src/buildlib/xsh/hashing.xsh) | SHA-256 and byte size of files. |
| [`tool_cache.xsh`](src/buildlib/xsh/tool_cache.xsh), [`tool_install.xsh`](src/buildlib/xsh/tool_install.xsh), [`tool_lock.xsh`](src/buildlib/xsh/tool_lock.xsh), [`tool_query.xsh`](src/buildlib/xsh/tool_query.xsh), [`tool_selection.xsh`](src/buildlib/xsh/tool_selection.xsh) | Pinned installs of owned released tools: lock validation, release-to-lock entries, verified content-addressed cache installs, verification and repair, and PATH selection receipts. See [docs/tools.md](docs/tools.md). |
| [`check_config.xsh`](src/buildlib/xsh/check_config.xsh), [`check_graph.xsh`](src/buildlib/xsh/check_graph.xsh), [`readiness.xsh`](src/buildlib/xsh/readiness.xsh), [`lifecycle.xsh`](src/buildlib/xsh/lifecycle.xsh) | Project readiness configuration, graph scheduling and check execution. Entry points are [`buildlib.xsh`](src/buildlib/xsh/buildlib.xsh) (`check`, `exec --require`). See [Project readiness](docs/project.md). |
| [`c_build.xsh`](src/buildlib/xsh/c_build.xsh) | Typed C and C++ build graphs: compile, archive and link tasks with declared inputs, outputs, compiler depfiles and command stamps, and the scheduler that runs what is out of date. A consumer that caches artifacts hashes `BUILD_EPOCH` into the key of each artifact the module builds. |
| [`task_runner.xsh`](src/buildlib/xsh/task_runner.xsh) | Declared task catalogs with dependencies, exclusive resources, guarded removal and signal handling. Buildlib's own [`scripts/tasks.xsh`](scripts/tasks.xsh) declares `lint` and `clean`. See [Tasks](docs/tasks.md). |
| [`release_gate.xsh`](src/buildlib/xsh/release_gate.xsh), [`release_gate_run.xsh`](src/buildlib/xsh/release_gate_run.xsh) | Exact-green release decision and its `gh` entry. See [Release each exact green commit](#release-each-exact-green-commit). |
| [`ci_filter.xsh`](src/buildlib/xsh/ci_filter.xsh) | Path filtering, result aggregation and release selection for fleet workflows. See [Filter CI by changed paths](#filter-ci-by-changed-paths). |
| [`ci_reuse.xsh`](src/buildlib/xsh/ci_reuse.xsh) | Finds the pull request run that already passed a pushed tree. See [Skip jobs a pull request already passed](#skip-jobs-a-pull-request-already-passed). |
| [`vm.xsh`](src/buildlib/xsh/vm.xsh) | Supervision of QEMU guests for the fleet: starts a consumer's QEMU argv bound to its supervisor (refused on a host that has `/sys/fs/cgroup/experimental` unless the caller runs inside it), watches console logs for markers, runs commands over the serial console, drives QMP, and stops the guest. Hosted here until it needs compiled code, guest images or guest-booting CI. Tests run against a fake QEMU with `make test-vm XSHT=/path/to/xsht`. |

The entry points are `src/buildlib/xsh/install.xsh` (`tools lock|install|cached|receipt|cache-key|verify|repair`) and `src/buildlib/xsh/buildlib.xsh` (`check`, `exec --require`). In a checkout, `bootstrap/buildlib-xsh` acquires the pinned XSH runtime and launches them; `setup/run` uses the same launcher for the setup action.

## Owned tools

The lock a workflow passes to `setup` also serves local work on macOS and Linux. `install` uses the verified cache layout under `${XDG_CACHE_HOME:-~/.cache}/laputa-tools` unless `--cache` names another directory. Put the printed directories first on `PATH`, then check the selection with `receipt`, as the setup action does:

```sh
dirs=$(sh setup/run tools install cpython git --lock .github/tools.lock.json)
PATH="$(printf '%s\n' "$dirs" | paste -sd: -):$PATH"
sh setup/run tools receipt cpython git --lock .github/tools.lock.json --receipt .work/selected.json
make test
```

Name only tools that have an asset for the host. Without `--target`, `install` picks the host's triple and fails for a tool that has none. See [docs/tools.md](docs/tools.md).

To run Buildlib on another machine or repository, vendor the XSH bootstrap files as described in [docs/bootstrap.md](docs/bootstrap.md).

## Project readiness

From a repository with a `buildlib.toml`, run the XSH entry with the pinned runtime to inspect or gate the prerequisites for development:

```sh
xsh /path/to/buildlib/src/buildlib/xsh/buildlib.xsh -- check dev --json
xsh /path/to/buildlib/src/buildlib/xsh/buildlib.xsh -- exec --require dev -- make test
```

Both commands use the project directory and the selected locked tools. See [Project readiness](docs/project.md) for the configuration and report format.

## Tasks

A repository can declare its own tasks in XSH and run them with validated dependencies, exclusive resources and guarded removal. See [Tasks](docs/tasks.md) for the commands and Buildlib's `lint` and `clean` tasks.

## Releases

Buildlib ships an immutable pre-release containing the standalone XSH modules at `release-<full commit SHA>`: `buildlib-xsh.zip` and `SHA256SUMS`, with the consumer lock rows in the release notes. Consumers use [`bootstrap/buildlib-tasks`](bootstrap/buildlib-tasks) with those lock rows; `bootstrap/buildlib-xsh` runs the modules from a checkout. [docs/bootstrap.md](docs/bootstrap.md) describes local staging with `make stage-xsh-release`, packaging with `scripts/package_xsh.xsh`, and publication.

## Persist kache in GitHub Actions

Lock both assets from the same Kache release. `setup` installs both executables when you select `kache`.

```sh
sh setup/run tools lock kache --tag "$KACHE_RELEASE" --lock .github/tools.lock.json
sh setup/run tools lock kache-engine --tag "$KACHE_RELEASE" --lock .github/tools.lock.json
```

After checkout, add these steps. Replace `BUILDLIB_SHA` with the approved buildlib action SHA and set `target` to the compilation target for the job.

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

For a Linux container build, mount `KACHE_CACHE_DIR` into the container and pass its container path as `KACHE_CACHE_DIR`. Set `RUSTC_WRAPPER=kache` and install the locked Kache binaries inside the container. Stop the daemon with `kache daemon stop` under the build user before the container exits. Set `container: 'true'` on `kache-save` so it returns ownership of the store to the runner before saving it.

## Persist the Forge store in GitHub Actions

Forge is a Rust codegen backend with its own build store. It replaces `RUSTC_WRAPPER` caches such as kache for the builds it runs, so a job uses Forge or kache, not both.
Each Forge release is built for one rustc nightly, which its version names (for example `0.2.0.nightly20261109`); pin the release that matches `rust-toolchain.toml`.

```sh
sh setup/run tools lock forge --tag "$FORGE_RELEASE" --lock .github/tools.lock.json
```

Put every `FORGE_*` setting the job builds with in `.github/forge.env`, or another workspace-relative file named by `env-file`, one `FORGE_NAME=value` per line. Blank lines and `#` comments are allowed. Keep the file even with no settings. `forge-restore` exports the settings and adds the file to the cache key, along with `Cargo.lock`, `rust-toolchain.toml` and `.github/tools.lock.json`, which pins Forge; the key reads the lock at that path only. The action sets `FORGE_STORE`, `FORGE_HOME` and `FORGE_BACKEND` itself and rejects them in the file. `FORGE_BACKEND` is the `lib/librustc_codegen_forge.so` (`.dylib` on macOS) beside the `forge` that `PATH` selects, so run `setup` first.

```yaml
- uses: laputa-systems/buildlib/setup@BUILDLIB_SHA
  with:
    tools: forge
    lock: .github/tools.lock.json
- id: forge
  uses: laputa-systems/buildlib/forge-restore@BUILDLIB_SHA
  with:
    target: x86_64-unknown-linux-musl
    env-file: .github/forge.env   # default
- run: cargo test --locked
- uses: laputa-systems/buildlib/forge-save@BUILDLIB_SHA
  with:
    key: ${{ steps.forge.outputs.key }}
    cache-hit: ${{ steps.forge.outputs.cache-hit }}
```

A setting made elsewhere, such as a workflow `env:`, still reaches Forge, which keys its units on it, but leaves the cache key unchanged; keep such settings in the file.

`forge-restore` also outputs `store`, the store directory. It still needs Forge from `setup` on the runner. For a Linux container build, mount the store into the container, install Forge inside the container, and pass the container paths as `FORGE_STORE`, `FORGE_HOME` and `FORGE_BACKEND` with the same settings. Set `container: 'true'` on `forge-save` so it returns ownership of the store to the runner before saving it.

## Release each exact green commit

`release-gate` answers one question for a producer's release workflow: may this exact commit be released now? It runs [`release_gate.xsh`](src/buildlib/xsh/release_gate.xsh) on the pinned XSH runtime that `bootstrap/buildlib-xsh` acquires, so it needs no Python. The caller needs `gh`, which hosted runners provide, and `actions: read` and `contents: read`.

| Input | |
| --- | --- |
| `workflows` | Required. The workflow files that must pass, one per line, such as `.github/workflows/ci.yml` or `.niceforge/workflows/ci.yml`. |
| `sha` | Required. The commit to release. |
| `default-branch` | Required. The branch whose pushes count. |
| `event-name` | Required. `workflow_run` or `workflow_dispatch`. |
| `workflow` | Required. The calling workflow's name, so dispatch does not count the release run itself as CI. |
| `token` | Defaults to `github.token`. |

The output `publish` is `true` only when every required workflow's latest run passed and the tag `release-<sha>` does not exist. A run counts only if it is a push run of that file on exactly `sha` and `default-branch` in this repository, not a fork; the highest `run_number`, then `run_attempt`, is the latest. The decision, in order:

- The tag exists: `false`. The commit is already released.
- A required run failed or was cancelled: the step fails.
- A required run is missing or unfinished: `false` on `workflow_run`, because the other workflow's completion triggers the release again; the step fails on `workflow_dispatch`.
- On `workflow_dispatch`, every other run of the commit must also have passed, been skipped or been neutral, and at least one must exist. Runs of the calling workflow are not counted.
- Otherwise `true`.

A run's `path` is the file that produced it, so a run of `.github/workflows/NAME.yml` never satisfies `.niceforge/workflows/NAME.yml`, which is the path a Niceforge Core forge reports, and the reverse. Both are proved by the same rules. The entry queries through `gh`, which ignores `GITHUB_API_URL`: to gate on a forge that serves the GitHub REST API, set `GH_HOST` to its host and `GH_ENTERPRISE_TOKEN` to its token in the job's environment. `gh` sends `GH_TOKEN` only to github.com and `GH_ENTERPRISE_TOKEN` only to `GH_HOST`, and drops both when a redirect leaves the host (`src/buildlib/xsh/release_gate_run_test.xsh`). Without `GH_HOST` every request goes to github.com as before.

`release_gate.decide` is pure over the facts the entry gathers; its XSH tests run with `make test-release-gate XSHT=/path/to/xsht`.

To adopt it, trigger the release workflow on its required workflows and release the commit they ran on, never `github.sha`, which is the branch head when the run starts:

```yaml
on:
  workflow_dispatch:
  workflow_run:
    workflows: [test, lint]   # the `name:` of each required workflow
    types: [completed]
    branches: [main]
concurrency:
  group: release-${{ github.event.workflow_run.head_sha || github.sha }}
  cancel-in-progress: false
env:
  RELEASE_SHA: ${{ github.event.workflow_run.head_sha || github.sha }}
jobs:
  preflight:
    # workflow_run fires for any conclusion and any branch event: accept only a green push to
    # the default branch from this repository.
    if: ${{ github.event_name == 'workflow_dispatch' || (github.event.workflow_run.conclusion == 'success' && github.event.workflow_run.event == 'push' && github.event.workflow_run.head_branch == github.event.repository.default_branch && github.event.workflow_run.head_repository.full_name == github.repository) }}
    permissions: {contents: read, actions: read}
    outputs:
      publish: ${{ steps.gate.outputs.publish }}
    steps:
      - uses: actions/checkout@FULL_SHA
        with: {persist-credentials: false, ref: "${{ env.RELEASE_SHA }}"}
      - id: gate
        uses: laputa-systems/buildlib/release-gate@BUILDLIB_SHA
        with:
          workflows: |
            .github/workflows/ci.yml
            .github/workflows/lint.yml
          sha: ${{ env.RELEASE_SHA }}
          default-branch: ${{ github.event.repository.default_branch }}
          event-name: ${{ github.event_name }}
          workflow: ${{ github.workflow }}
  build:
    needs: preflight
    if: needs.preflight.outputs.publish == 'true'
    # Check out `RELEASE_SHA` and create `release-${RELEASE_SHA}` there. A tag created by a
    # concurrent run makes the ref creation fail instead of overwriting it.
```

Dispatch from the default branch only; Buildlib's own [`release.yml`](.github/workflows/release.yml) shows the full flow.

## Filter CI by changed paths

`ci-filter` holds the three decisions every fleet workflow repeated in shell, as one XSH module ([`ci_filter.xsh`](src/buildlib/xsh/ci_filter.xsh)) run on the pinned XSH runtime that `bootstrap/buildlib-tasks` acquires, so it needs no Python. It needs `gh` and `git`, which hosted runners provide. `changes` and `release-since` read the table format of [`ci-filter/example-table.txt`](ci-filter/example-table.txt): `@groups NAME...`, then `PATTERN GROUPS` rules, first match wins, a path no rule names runs every group.

| `mode` | Inputs | Result |
| --- | --- | --- |
| `changes` | `table`, `before` (defaults to `github.event.before`) | Output `groups`: a JSON object of `GROUP: true` or `GROUP: false`. |
| `aggregate` | `needs` (`toJSON(needs)`), `skippable` | The step passes or fails. |
| `release-since` | `table`, `sha` | Outputs `skip` and, when `skip` is `true`, `since`. |

`changes` needs `actions: read` and a checkout with `fetch-depth: 2`. A pull request's merge commit is diffed against its first parent. A push is diffed against the tip it replaced, only when that tip is its first parent and the same workflow's push run on it passed, so a filtered push cannot hide a red main. Every other event, a tag, a force-push, a push of several commits, a tip whose run failed or cannot be looked up, a failed diff and a path no rule names turn every group on. Gate a job on a group with `fromJSON(needs.changes.outputs.groups).code`.

`aggregate` is the one required check: run it in a job with `if: always()` that needs every other job. A job passes when it succeeded, or when it was skipped and `skippable` names it (job names separated by spaces, commas or newlines; `*` names every job). Failure, cancellation, an unlisted skip, a `skippable` name that is no job and an empty `needs` all fail.

`release-since` sets `skip` to `true` when every path that differs between the newest published `release-<sha>` and `sha` is one the table marks `-`, so a release would publish the same products. It compares with that release rather than `sha`'s parent, so a code commit behind a prose commit still releases. A manual dispatch, no published release, a release that is not an ancestor of `sha` and any failed lookup all give `skip=false`. It needs `fetch-depth: 0`, `actions: read` and `contents: read`.

```yaml
changes:
  runs-on: ubuntu-26.04-arm
  permissions: {contents: read, actions: read}
  outputs:
    groups: ${{ steps.filter.outputs.groups }}
  steps:
    - uses: actions/checkout@FULL_SHA
      with: {persist-credentials: false, fetch-depth: 2}
    - id: filter
      uses: laputa-systems/buildlib/ci-filter@BUILDLIB_SHA
      with:
        mode: changes
        table: .github/ci-changed-paths.txt
build:
  needs: changes
  if: fromJSON(needs.changes.outputs.groups).code
  # ...
result:
  if: always()
  needs: [changes, build]
  runs-on: ubuntu-26.04-arm
  steps:
    - uses: laputa-systems/buildlib/ci-filter@BUILDLIB_SHA
      with:
        mode: aggregate
        needs: ${{ toJSON(needs) }}
        skippable: ${{ !fromJSON(needs.changes.outputs.groups).code && '*' || '' }}
```

`paths TABLE PATH...` prints the `changes` result for a change of exactly those paths, for a repository's own tests of its table. The action's `entry` output names the script that runs it, in any mode: `"$ENTRY" paths TABLE TODO.md src/main.rs`. The decision logic is pure and its XSH tests run with `make test-ci-filter XSHT=/path/to/xsht`.

## Skip jobs a pull request already passed

`ci-reuse` lets a push skip the jobs a pull request run already passed on the same tree. It runs [`ci_reuse.xsh`](src/buildlib/xsh/ci_reuse.xsh), needs `gh` and `git`, `actions: read`, and a checkout with `fetch-depth: 2`.

A pull request run uploads an artifact named `PREFIX-TREE` for the merge it tested. On a push, the `run` output is the ID of a run that uploaded that name for the pushed tree, tested the pushed commit or one of its parents, came from a branch of the same repository, passed, and passed every job in `require`. Otherwise `run` is empty and the jobs run: a failed query, a squash or rebase merge, a fork, and every event but a push give no run.

```yaml
changes:
  runs-on: ubuntu-26.04-arm
  permissions: {contents: read, actions: read}
  outputs:
    reused: ${{ steps.reuse.outputs.run }}
  steps:
    - uses: actions/checkout@FULL_SHA
      with: {persist-credentials: false, fetch-depth: 2}
    - id: reuse
      uses: laputa-systems/buildlib/ci-reuse@BUILDLIB_SHA
      with:
        workflow: .github/workflows/ci.yml
        prefix: test-tree
        require: |
          build (x86_64)
          build (aarch64)
    - if: github.event_name == 'pull_request'
      uses: actions/upload-artifact@FULL_SHA
      with:
        name: test-tree-${{ steps.reuse.outputs.tree }}
        path: .github/workflows/ci.yml
        retention-days: 3
        overwrite: true
build:
  needs: changes
  if: needs.changes.outputs.reused == ''
  # ...
```

List every job a reuse skips in `require`, by the name GitHub shows. Allow those skips in the result job only when `reused` is set, and print the run there. Do not skip a job that publishes, that later runs take artifacts from, or whose result depends on anything but the tree: an unpinned image or package, a live service, a secret or the time.

## Niceforge

[`.niceforge/workflows/`](.niceforge/workflows) runs GitHub-equivalent checks on a Niceforge runner, a linux/arm64 VM. `lint` runs `make lint`, and `xsh` runs `make test-native` and `make test-vm` on the pinned XSH runtime, on every push. The pins are the repository's own: XSH and xsht from `bootstrap/xsh-runtime.lock` and `bootstrap/xsht-runtime.lock`, and the tool lock in `.github/tools.lock.json`. [`.niceforge/toolchain`](.niceforge/toolchain) restores the shared toolchain archive and makes the checkout writable for the runner user. The VM image is Niceforge's, pinned by digest in [`.niceforge/runner.Smolfile`](.niceforge/runner.Smolfile) and `.niceforge/.smolworld.lock`. See the pattern and the full comparison in Niceforge's `docs/workflows.md`.

Licensed under [Apache-2.0](LICENSE). Report problems through [GitHub issues](https://github.com/laputa-systems/buildlib/issues).

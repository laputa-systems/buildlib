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
| [buildlib/xsh/vm.xsh](src/buildlib/xsh/vm.xsh) | `vm`: supervision of QEMU guests for the fleet. Starts a consumer's QEMU argv bound to its supervisor (refused on a host that has `/sys/fs/cgroup/experimental` unless the caller runs inside it), watches console logs for markers, runs commands over the serial console, drives QMP (`qmp_run` steps and `qmp_query` for a command's parsed reply), and stops the guest. Hosted here until it needs compiled code, guest images or guest-booting CI; then it moves to its own repository. Tests run against a fake QEMU with `make test-vm XSHT=/path/to/xsht`. |
| [buildlib/xsh](src/buildlib/xsh) | XSH ports of the modules above: `locks`, `safe_extract` (archive extraction), `release_assets`, `macho_file`, `elf_file`, `targets`, `tool_cache`, `tool_install`, `tool_selection`, `tool_lock`, `hashing`, `check_graph` and `task_runner`. Entry points are `install.xsh` (`tools lock\|install\|cached\|receipt\|cache-key\|verify\|repair`) and `buildlib.xsh` (`check`, `exec --require`). The launcher runs `cache-key`, `cached` and `install` through `tools_cache_key.xsh`, `tools_cached.xsh` and `tools_install.xsh`, which load less and answer the same. The wheel ships them under `buildlib/xsh/`. Python remains the default; see the [roadmap](docs/roadmap.md#status) for runtime requirements. |

`fetch_input` tries an input's `urls` in order. When every URL of a pinned Alpine APK fails, it then
fetches `https://mirror.17166969.xyz/current/sha256-<hex>.apk`, the stuff artifact mirror's copy of the
same bytes, because Alpine's CDN deletes a revision once a newer one is built.

Budget validation checks the schema version, supported target names, and object-shaped limits.
Bootstrap validation checks the object and schema version. Repository-specific fields need caller validation.

## Project readiness

From a repository with a `buildlib.toml`, run `python -m buildlib check dev --json` to inspect the prerequisites for development. Use `python -m buildlib exec --require dev -- make test` to run the tests after those checks pass. Both commands use the project directory and the selected locked tools. See [Project readiness](docs/project.md) for the configuration and report format.

## Tasks

A repository can declare its own tasks in XSH and run them with validated dependencies, exclusive
resources and guarded removal. See [Tasks](docs/tasks.md) for Buildlib's `lint` and `clean`.

## Pinning

The package is published to the stuff PyPI registry. Pin an exact version and point uv at that index
in the consuming repository's `pyproject.toml`:

```toml
[project]
dependencies = ["laputa-buildlib==0.16.1"]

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

## Persist the Forge store in GitHub Actions

Forge is a Rust codegen backend with its own build store. It replaces `RUSTC_WRAPPER` caches
such as kache for the builds it runs, so a job uses Forge or kache, not both.
Each Forge release is built for one rustc nightly, which its version names (for example
`0.2.0.nightly20261109`); pin the release that matches `rust-toolchain.toml`.

```sh
python -m buildlib tools lock forge --tag "$FORGE_RELEASE" --lock .github/tools.lock.json
```

Put every `FORGE_*` setting the job builds with in `.github/forge.env`, or another
workspace-relative file named by `env-file`, one `FORGE_NAME=value` per line. Blank lines and
`#` comments are allowed. Keep the file even with no settings. `forge-restore` exports the
settings and adds the file to the cache key, along with `Cargo.lock`, `rust-toolchain.toml`
and `.github/tools.lock.json`, which pins Forge; the key reads the lock at that path only.
The action sets `FORGE_STORE`, `FORGE_HOME` and `FORGE_BACKEND` itself and rejects them
in the file. `FORGE_BACKEND` is the `lib/librustc_codegen_forge.so` (`.dylib` on macOS)
beside the `forge` that `PATH` selects, so run `setup` first.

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

A setting made elsewhere, such as a workflow `env:`, still reaches Forge, which keys its
units on it, but leaves the cache key unchanged; keep such settings in the file.

`forge-restore` also outputs `store`, the store directory. It still needs Forge from `setup`
on the runner. For a Linux container build, mount the store into the container, install Forge
inside the container, and pass the container paths as `FORGE_STORE`, `FORGE_HOME` and
`FORGE_BACKEND` with the same settings. Set `container: 'true'` on `forge-save` so it returns
ownership of the store to the runner before saving it.

## Release each exact green commit

`release-gate` answers one question for a producer's release workflow: may this exact commit
be released now? It runs [`release_gate.xsh`](src/buildlib/xsh/release_gate.xsh) on the pinned
XSH runtime that `bootstrap/buildlib-xsh` acquires, so it needs no Python. The caller needs
`gh`, which hosted runners provide, and `actions: read` and `contents: read`.

| Input | |
| --- | --- |
| `workflows` | Required. The workflow files that must pass, one per line, such as `.github/workflows/ci.yml` or `.niceforge/workflows/ci.yml`. |
| `sha` | Required. The commit to release. |
| `default-branch` | Required. The branch whose pushes count. |
| `event-name` | Required. `workflow_run` or `workflow_dispatch`. |
| `workflow` | Required. The calling workflow's name, so dispatch does not count the release run itself as CI. |
| `token` | Defaults to `github.token`. |

The output `publish` is `true` only when every required workflow's latest run passed and the
tag `release-<sha>` does not exist. A run counts only if it is a push run of that file on
exactly `sha` and `default-branch` in this repository, not a fork; the highest `run_number`,
then `run_attempt`, is the latest. The decision, in order:

- The tag exists: `false`. The commit is already released.
- A required run failed or was cancelled: the step fails.
- A required run is missing or unfinished: `false` on `workflow_run`, because the other
  workflow's completion triggers the release again; the step fails on `workflow_dispatch`.
- On `workflow_dispatch`, every other run of the commit must also have passed, been skipped or
  been neutral, and at least one must exist. Runs of the calling workflow are not counted.
- Otherwise `true`.

A run's `path` is the file that produced it, so a run of `.github/workflows/NAME.yml` never
satisfies `.niceforge/workflows/NAME.yml`, which is the path a Niceforge Core forge reports, and the
reverse. Both are proved by the same rules. The entry queries through `gh`, which ignores
`GITHUB_API_URL`: to gate on a forge that serves the GitHub REST API, set `GH_HOST` to its host and
`GH_ENTERPRISE_TOKEN` to its token in the job's environment. `gh` sends `GH_TOKEN` only to github.com and
`GH_ENTERPRISE_TOKEN` only to `GH_HOST`, and drops both when a redirect leaves the host
(`tests/test_release_gate_run.py`). Without `GH_HOST` every request goes to github.com as before.

`release_gate.decide` is pure over the facts the entry gathers; its XSH tests run with
`make test-release-gate XSHT=/path/to/xsht`.

To adopt it, trigger the release workflow on its required workflows and release the commit
they ran on, never `github.sha`, which is the branch head when the run starts:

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

Dispatch from the default branch only; Buildlib's own [`release.yml`](.github/workflows/release.yml)
shows the full flow. Kache is the next producer to adopt it.

## Filter CI by changed paths

`ci-filter` holds the three decisions every fleet workflow repeated in shell, as one XSH module
([`ci_filter.xsh`](src/buildlib/xsh/ci_filter.xsh)) run on the pinned XSH runtime that
`bootstrap/buildlib-tasks` acquires, so it needs no Python. It needs `gh` and `git`, which hosted
runners provide. `changes` and `release-since` read the table format of [`ci-filter/example-table.txt`](ci-filter/example-table.txt):
`@groups NAME...`, then `PATTERN GROUPS` rules, first match wins, a path no rule names runs every group.

| `mode` | Inputs | Result |
| --- | --- | --- |
| `changes` | `table`, `before` (defaults to `github.event.before`) | Output `groups`: a JSON object of `GROUP: true` or `GROUP: false`. |
| `aggregate` | `needs` (`toJSON(needs)`), `skippable` | The step passes or fails. |
| `release-since` | `table`, `sha` | Outputs `skip` and, when `skip` is `true`, `since`. |

`changes` needs `actions: read` and a checkout with `fetch-depth: 2`. A pull request's merge commit is diffed
against its first parent. A push is diffed against the tip it replaced, only when that tip is its
first parent and the same workflow's push run on it passed, so a filtered push cannot hide a red main.
Every other event, a tag, a force-push, a push of several commits, a tip whose run failed or cannot be
looked up, a failed diff and a path no rule names turn every group on. Gate a job on a group with
`fromJSON(needs.changes.outputs.groups).code`.

`aggregate` is the one required check: run it in a job with `if: always()` that needs every other job.
A job passes when it succeeded, or when it was skipped and `skippable` names it (job names separated
by spaces, commas or newlines; `*` names every job). Failure, cancellation, an unlisted skip, a
`skippable` name that is no job and an empty `needs` all fail.

`release-since` sets `skip` to `true` when every path that differs between the newest published
`release-<sha>` and `sha` is one the table marks `-`, so a release would publish the same products. It compares
with that release rather than `sha`'s parent, so a code commit behind a prose commit still releases. A
manual dispatch, no published release, a release that is not an ancestor of `sha` and any failed lookup
all give `skip=false`. It needs `fetch-depth: 0`, `actions: read` and `contents: read`.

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

`paths TABLE PATH...` prints the `changes` result for a change of exactly those paths, for a repository's
own tests of its table. The action's `entry` output names the script that runs it, in any mode:
`"$ENTRY" paths TABLE TODO.md src/main.rs`. The decision logic is pure and its
XSH tests run with `make test-ci-filter XSHT=/path/to/xsht`.

## Niceforge

[`.niceforge/workflows/`](.niceforge/workflows) runs the same commands on a Niceforge runner, a linux/arm64
VM, beside the unchanged GitHub workflows. `test` runs `make test`, `lint` runs `make lint`, and `xsh` runs
`make test-xsh` on the pinned XSH runtime and then `make test-vm`, all on every push. `package` runs
`uv build --out-dir .` on `main` and uploads `*.whl` and `*.tar.gz` as the artifact `dist`, which
Niceforge's `scripts/forge-release-from-run.xsh` turns into a release.

The pins are the repository's own: cpython from `.github/tools.lock.json`, installed and verified by
`setup/run tools install`; XSH and xsht from `bootstrap/xsh-runtime.lock` and `bootstrap/xsht-runtime.lock`;
uv from the wheel hash in `uv.lock`, which [`.niceforge/install_uv.py`](.niceforge/install_uv.py) checks
before it unpacks. [`.niceforge/toolchain`](.niceforge/toolchain) installs them, and each workflow caches
the result as one archive keyed by those four files. The VM image is Niceforge's, pinned by digest in
[`.niceforge/runner.Smolfile`](.niceforge/runner.Smolfile) and `.niceforge/.smolworld.lock`.

Not ported: `mutation` and `ci-filter` (a pull request base and full history), `setup.yml` (macOS, amd64
and container matrix), `release.yml` (`workflow_run`) and `make shootout-check` (needs a Git work tree, and
the sealed checkout has none). See the pattern and the full comparison in Niceforge's
`docs/workflows.md`.

# XSH bootstrap and standalone modules

Buildlib runs without Python. Its bootstrap files acquire a verified XSH runtime and, when a repository consumes a published release, the module archive.

## Files

| File | Purpose |
| --- | --- |
| [`bootstrap/buildlib-xsh`](../bootstrap/buildlib-xsh) | Runs Buildlib's own entries from a checkout: acquires the pinned `xsh` for the host, then launches `scripts/tasks.xsh` or `src/buildlib/xsh/install.xsh` (with narrow entries for `tools cache-key`, `tools cached` and `tools install`). |
| [`bootstrap/buildlib-tasks`](../bootstrap/buildlib-tasks) | Consumer launcher: verifies a repository's `bootstrap/buildlib-tasks.lock` (runtime, archive and module digests), installs the module archive into the shared cache, and runs the consumer's XSH catalog. |
| [`bootstrap/xsh-products`](../bootstrap/xsh-products) | Acquires both the pinned `xsh` and `xsht` for the host and writes the provenance JSON the native test gates use. |
| [`bootstrap/xsh-runtime.lock`](../bootstrap/xsh-runtime.lock), [`bootstrap/xsht-runtime.lock`](../bootstrap/xsht-runtime.lock) | Target, immutable HTTPS URL, byte size, SHA-256 and source revision for the pinned XSH runtime and `xsht`. |
| [`bootstrap/zxsh-products`](../bootstrap/zxsh-products), [`bootstrap/zxsh.lock`](../bootstrap/zxsh.lock) | Builds the experimental ZXSH revision for [opt-in trials](zxsh.md); nothing else uses it. |

The launchers need POSIX `sh`, `curl`, CA certificates and `sha256sum`. They cache verified downloads under `${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-xsh`, or `$RUNNER_TEMP/buildlib-xsh` when set. Keep the cache private to the user running the script. The runtime cache and product are checked for ownership, mode, executable bit and digest on each use; a corrupt or partial entry is rejected and reacquired.

In a checkout, run the entries with:

```sh
sh bootstrap/buildlib-xsh tools cached rg --lock .github/tools.lock.json
sh bootstrap/buildlib-xsh tasks --json
sh setup/run tools install rg --lock .github/tools.lock.json
```

## Consuming a release from another repository

Copy [`bootstrap/buildlib-tasks`](../bootstrap/buildlib-tasks) into the consumer's `bootstrap/` and save the release lock rows as `bootstrap/buildlib-tasks.lock`. The lock combines the pinned runtime rows (the same format as `bootstrap/xsh-runtime.lock`) with the release ZIP's `archive` and `module` rows:

```text
<target> <runtime-url> <size> <sha256> <source-revision>
archive <zip-url> <size> <sha256>
module <name>.xsh <sha256>
```

A nested module archive adds one `runtime <source-revision>` pin row and names its members by slash-separated module path:

```text
<target> <runtime-url> <size> <sha256> <source-revision>
runtime <source-revision>
archive <zip-url> <size> <sha256>
module <directory>/<name>.xsh <sha256>
```

The launcher requires a runtime pin for a lock with nested module rows and refuses a pin that differs from the pinned runtime's source revision. It verifies that the extracted tree is exactly the set of directories and files named by the `module` rows, with no link, extra file or missing file, before checking every module's ownership, mode and digest.

Run the repository's catalog through the launcher:

```sh
bootstrap/buildlib-tasks tasks/tasks.xsh tasks --json
bootstrap/buildlib-tasks tasks/tasks.xsh plan lint --json
bootstrap/buildlib-tasks tasks/tasks.xsh run lint
```

The launcher verifies the runtime and the ZIP's byte count and SHA-256, extracts the modules with the pinned XSH runtime, verifies every module digest, and publishes the module directory atomically under `${XDG_CACHE_HOME:-$HOME/.cache}/buildlib-xsh` (or `$RUNNER_TEMP/buildlib-xsh`). Warm runs verify and run offline; a corrupt or partial cache is rejected and reacquired. Set `BUILDLIB_XSH_LIBRARY_ASSET` to an absolute local `buildlib-xsh.zip` and `BUILDLIB_XSH_RUNTIME_ASSET` to a local runtime to install without the network. A release's notes carry the combined lock rows, so updating a consumer copies the entry and the lock.

## Package the standalone XSH modules

[`scripts/package_xsh.xsh`](../scripts/package_xsh.xsh) builds the release archive from the top-level production modules under `src/buildlib/xsh/`:

```sh
XSH=path/to/pinned/xsh
"$XSH" scripts/package_xsh.xsh -- --url "$ASSET_URL" buildlib-xsh.zip > xsh-library.lock
```

The ZIP contains only the top-level production `.xsh` modules as regular files with fixed metadata and no compression; tests and fixtures are excluded. The emitted lock rows pin the ZIP's byte count and SHA-256 plus each member's SHA-256. The archive includes the installer entry points (`install.xsh`, `tools_install.xsh`, `tools_cached.xsh`, `tools_cache_key.xsh`), so a consumer needs only the archive and its lock rows.

### Package nested modules

Name one or more entries under a module root to package only their transitive import closure:

```sh
XSH=path/to/pinned/xsh
"$XSH" scripts/package_xsh.xsh -- --root path/to/modules --entry mcp.xsh --entry mcp/client.xsh \
  --url "$ASSET_URL" nested-modules.zip > nested-modules.lock
```

Paths are slash-separated module names whose segments are `[A-Za-z_][A-Za-z0-9_]*` and whose last segment ends in `.xsh`; the producer rejects escapes, duplicate entries, symlinks, non-regular files, unknown imports and modules that are not valid UTF-8 or do not parse. It resolves imports beside the importing module first and then from the root, skipping the importing module itself in both places, archives the closure as regular files with fixed metadata and no compression in sorted member order, and with `--url` emits a `runtime <source-revision>` pin row followed by the sorted `module` rows.

**The closure walk is an interim heuristic.** The producer extracts `use` paths from `syntax.inspect` findings with a regex, skips a copied list of standard modules and `stdlib.*` libraries, and searches only the module root. It does not use XSH's resolved module graph, project configuration or `XSH_MODULE_PATH`, does not detect file versus embedded-library conflicts or import cycles, and does not check that an imported file may be imported as a module. [Module graph boundary](module-graph.md) records these limits, the minimal divergence repro, and the upstream XSH proposal that replaces the heuristic. The archive and lock formats stay unchanged.

### Stage a release locally

Stage the ZIP and consumer lock from an exact Git commit into a new absolute output directory. Use the approved Buildlib main commit as the revision when preparing to publish.

```sh
revision=$(git rev-parse --verify HEAD)
mkdir -p .work/tmp
make stage-xsh-release REVISION="$revision" OUT="$PWD/.work/tmp/xsh-release"
(cd .work/tmp/xsh-release/assets && sha256sum -c SHA256SUMS)
```

The target exports the committed producer and module files with `git archive`, runs `scripts/package_xsh.xsh`, and writes the two release attachments under `assets/` (`buildlib-xsh.zip` and `SHA256SUMS`), plus `xsh-library.lock` and `promotion-receipt.txt` for the handoff. The receipt identifies the commit, tag, planned URL and archive and lock hashes. `staged-only` means the receipt is a local candidate. The target makes no network requests and creates no tag or release. Staging the same commit again yields the same bytes; the release workflow requires it.

### Publish a release

The `release` workflow publishes the standalone ZIP automatically for each exact green main commit.

1. Enable immutable releases for the repository. The workflow cannot check the setting before publishing; it fails after publication if the release is not immutable, and a `release-<sha>` tag cannot then be reused.
2. Nothing else is needed. When the `test` and `lint` workflows have both passed on a main push, the `release` workflow runs for that commit, even if main has moved on. The [`release-gate`](../README.md#release-each-exact-green-commit) action requires both, and skips a commit whose `release-<sha>` tag exists. Dispatching `release` on the default branch is the manual fallback. It applies the same checks and also requires every other run of the commit to be green.
3. The workflow stages the ZIP twice from the exact commit and requires identical output, creates `release-<full Buildlib commit SHA>` at that commit, and creates the pre-release with `buildlib-xsh.zip` and `SHA256SUMS` attached in the same step. The release notes carry the consumer lock rows. A concurrent run that finds the tag already created fails at tag creation and overwrites nothing.
4. The workflow then reads the release back: the immutable flag is set, the tag resolves to the commit, and both downloaded attachments equal the staged bytes.

The consumer URL is `https://github.com/laputa-systems/buildlib/releases/download/release-<full Buildlib commit SHA>/buildlib-xsh.zip`. Keep the verified release URL, tag, commit, size and digest in the promotion receipt before handing over the consumer lock.

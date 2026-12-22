# Run buildlib without a Python installation

Copy `bootstrap/` into the consumer repository and commit both files. Run:

```sh
sh bootstrap/buildlib-run -- -c 'import buildlib.locks, sys; print(sys.version)'
```

Pass Python arguments after `--`. The script prepends the pinned wheel to `PYTHONPATH` and executes Python. It caches downloads under `${BUILDLIB_CACHE}` if set, or `${XDG_CACHE_HOME:-$HOME/.cache}/laputa-buildlib` otherwise. Keep the cache private to the user running the script.

Set `BUILDLIB_SRC` to a directory containing the `buildlib` package to run that source instead of the wheel; the script then downloads only Python. The setup action uses this so CI runs buildlib from the action checkout without any package registry.

Install `curl`, CA certificates, `tar`, `xz`, and `sha256sum`, which macOS 27 and every supported Linux host provide. The script runs python-build's CPython on the fleet's supported hosts only: Alpine, or another Linux with musl 1.2.5 or newer at `/lib/ld-musl-<arch>.so.1` (Ubuntu 26.04: `apt-get install musl`), and Apple Silicon on macOS 27 or newer. On macOS the script reads `sw_vers -productVersion` first and exits with an error naming the macOS 27 requirement on older versions, because python-build's CPython records `minos 27.0` and otherwise crashes with exit 139 and no message. Linux x86-64 requires the Broadwell CPU baseline, and Linux ARM64 requires ARMv8-A with crypto extensions. A host without a compatible musl loader fails with an install hint; there is no fallback interpreter.

If the python-build smoke test reports a relocation error on Linux, the script reports that the system musl may be too old and stops.

The lock pins each Python archive and the buildlib wheel with SHA-256. The script verifies archive size and SHA-256 before extraction.

To repin Python, choose a python-build release and update the `release` record and each target's HTTPS archive URL, byte size, and SHA-256 in `bootstrap/python.lock`. Verify the hashes against that release's `SHA256SUMS`. To repin buildlib, update the wheel HTTPS URL and SHA-256 from its published index. Test each supported target after repinning. The lock records use the `url`, `size`, `sha256`, and `target` fields from the source lock contract, in a shell-readable format.

## Standalone XSH modules

Buildlib can package its XSH modules independently of the Python wheel. Run the
producer from the source revision you intend to ship and supply the immutable
HTTPS URL when you need lock rows for a consumer.

```sh
XSH=path/to/pinned/xsh
"$XSH" scripts/package_xsh.xsh -- --url "$ASSET_URL" buildlib-xsh.zip > xsh-library.lock
```

The ZIP contains the top-level production modules as regular files with fixed
metadata and no compression. The lock pins the ZIP's byte count and SHA-256,
plus each member's SHA-256.

### Stage a release locally

Stage the ZIP and a consumer lock from an exact Git commit, with a new absolute
output directory. Use the approved Buildlib main commit as the revision when
preparing to publish.

```sh
revision=$(git rev-parse --verify HEAD)
mkdir -p .work
make stage-xsh-release REVISION="$revision" OUT="$PWD/.work/xsh-release"
(cd .work/xsh-release/assets && sha256sum -c SHA256SUMS)
```

The target exports the committed producer and module files with `git archive`.
It writes the two attachments under `assets/`, plus `xsh-library.lock` and
`promotion-receipt.txt` for the handoff. The receipt identifies the commit, tag,
planned URL and archive and lock hashes. `staged-only` means the receipt is a
local candidate. The target makes no network requests and creates no tag or
release. Staging the same commit again, on any host or Python 3.14 or newer,
yields the same bytes; the release workflow requires it.

### Publish a release

Buildlib's Python package uses the Stuff PyPI release process, which this
workflow does not touch. The `release` workflow publishes only the standalone
ZIP, automatically for each exact green main commit.

1. Enable immutable releases for the repository. The workflow cannot check the
   setting before publishing; it fails after publication if the release is not
   immutable, and a `release-<sha>` tag cannot then be reused.
2. Nothing else is needed. When the `test` and `lint` workflows have both passed on
   a main push, the `release` workflow runs for that commit, even if main has moved
   on. The [`release-gate`](../README.md#release-each-exact-green-commit) action
   requires both, and skips a commit whose `release-<sha>` tag exists. Dispatching
   `release` on the default branch is the manual fallback. It applies the same checks
   and also requires every other run of the commit to be green.
3. The workflow stages the ZIP twice from the exact commit and requires identical
   output, creates `release-<full Buildlib commit SHA>` at that commit, and
   creates the pre-release with `buildlib-xsh.zip` and `SHA256SUMS` attached in the
   same step. The release notes carry the consumer lock rows. A concurrent run that
   finds the tag already created fails at tag creation and overwrites nothing.
4. The workflow then reads the release back: the immutable flag is set, the tag
   resolves to the commit, and both downloaded attachments equal the staged bytes.

The consumer URL is `https://github.com/laputa-systems/buildlib/releases/download/release-<full Buildlib commit SHA>/buildlib-xsh.zip`.
Keep the verified release URL, tag, commit, size and digest in the promotion
receipt before handing over the consumer lock. The Python package release and its
consumers have a separate publication and upgrade process.

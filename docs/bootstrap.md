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
python3 scripts/package_xsh.py buildlib-xsh.zip --url "$ASSET_URL" > xsh-library.lock
```

The ZIP contains the top-level production modules as regular files with fixed
metadata and no compression. The lock pins the ZIP's byte count and SHA-256,
plus each member's SHA-256. Consumers can use those rows after the exact archive
is available at the supplied URL. Packaging does not publish the ZIP.

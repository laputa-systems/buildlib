# Owned tools from pinned releases

## Laputa static C SDK

The `sdk` XSH module acquires the native Laputa SDK, its matching musl loader,
and the owned LLVM compiler as one pinned closure. `sdk.acquire(directory)`
downloads missing archives and verifies their sizes and SHA-256 digests; it
reuses verified files offline. `sdk.compile_static(closure, source, output,
flags)` verifies the archives again, extracts them into temporary directories,
and compiles and links one C source as a static PIE. It invokes Clang and LLD
through the declared loader with an empty PATH. `TMPDIR` must have enough space
for the extracted compiler. Paths and compiler flags are trusted caller input:
flags can add includes or other inputs. This is not a filesystem or network
sandbox.

The module archive carries the version 1 sources lock in `sdk_sources.xsh`.
`locks.decode_sources` validates the embedded document with the same reader
as `locks.load_sources`. Before any download, the SDK requires exactly one
SDK, loader and LLVM archive for the native triple. The SDK and loader must
share a release. The loader row also pins the extracted loader's SHA-256.

Linux x86-64 and ARM64 use the matching `sdk-ARCH-linux-musl-64cb803d`
and `llvm-musl-23.1.5-dc0d9b9` releases. The SDK executes on the native
architecture only. macOS callers keep their native ABI.

`sdk.capture_musl(loader, program, library_dirs, arguments, environment)` runs
a caller-verified program through the matching extracted loader. It verifies the
loader digest, requires explicit library directories, clears the inherited
environment, sets an empty PATH, and returns the exit status and captured
output. The caller must authenticate the program, libraries and other inputs.
`--library-path` controls lookup order but musl can also search its default
paths and executable rpaths. A guest or isolated filesystem is required to
exclude ambient libraries; this API does not provide that isolation. `PATH`, `LD_LIBRARY_PATH` and `LD_PRELOAD`
cannot be supplied in the environment map. Static-only execution retains its
separate checks in `tool_install.capture_static`.

The offline x86-64 Forge qualification uses the pinned nightly-2026-11-09 musl
rustc and standard library, Forge `release-573da094`, and Laputa's compiler-rt
and libunwind implementation of the libgcc ABI. Stage the three archives from
`sdk.acquire` and the following checked inputs in the same directory before
disconnecting the network.

| Name | Source |
| --- | --- |
| `gnu-stubs.tar.gz` | [Laputa gnu-stubs](https://github.com/laputa-systems/laputa/blob/bc253ffb2657ee58ca8b44f2edc3029cc84f208e/packages/gnu-stubs/PKGBUILD.xsh) PM payload |
| `rustc.tar.xz` | [Rust compiler](https://static.rust-lang.org/dist/2026-11-09/rustc-nightly-x86_64-unknown-linux-musl.tar.xz) |
| `rust-std.tar.xz` | [Rust standard library](https://static.rust-lang.org/dist/2026-11-09/rust-std-nightly-x86_64-unknown-linux-musl.tar.xz) |
| `forge-0.2.4.nightly20261109-x86_64-unknown-linux-musl.tar.xz` | [Forge release](https://github.com/laputa-systems/forge/releases/tag/release-573da094b364e94164812d646f507bb4339048d9) |

Until the runtime ships with the SDK, use `make build PKGS=gnu-stubs` in
a seeded x86-64 Laputa checkout at the linked revision. Copy
`.out/artifacts/x86_64/v2/sha256/a8c7ee28ab774e30332fb952a7fa8dc2e4c7a4cada0cf560910a5f470beee865/payload.tar.gz`
as `gnu-stubs.tar.gz`. From the Buildlib repository root, run

```sh
mkdir -p .work/tmp
sh bootstrap/xsh-products .work/tmp/xsh-provenance.json > .work/tmp/xsh.env
. .work/tmp/xsh.env
XSH_MODULE_PATH="$PWD/src/buildlib/xsh" TMPDIR="$PWD/.work/tmp" \
  "$XSH" scripts/qualify_forge_musl.xsh -- INPUT_DIRECTORY "$PWD/.work/tmp/forge-hello"
```

The script compiles and runs a static x86-64 executable, checks its output,
and requires a missing backend and missing runtime to fail. Rustc invokes the
SDK's LLD through a generated `/bin/sh` shim using the same loader and library
directory. This proves direct code generation. Cargo integration remains separate.
To reproduce with a clean glibc filesystem and no network, after preparing the
inputs and the pinned XSH above, run:

```sh
inputs=$(CDPATH='' cd -- INPUT_DIRECTORY && pwd)
docker run --rm --network none --user "$(id -u):$(id -g)" \
  -v "$PWD:/work" -v "$inputs:/inputs:ro" -v "$XSH:/xsh:ro" -w /work \
  -e XSH_MODULE_PATH=/work/src/buildlib/xsh -e TMPDIR=/work/.work/tmp \
  debian:stable-slim /xsh scripts/qualify_forge_musl.xsh -- /inputs /work/.work/tmp/forge-hello
```

The proof used Debian stable-slim image ID
`sha256:09afc6087a444deec19abd798c3329eb75ced50e45e37455e4fe638ef4bc84db`.

The XSH installer in [`src/buildlib/xsh/`](../src/buildlib/xsh) installs owned tools from their GitHub releases, verified against a consumer-pinned lock. The tool table in [`tool_cache.xsh`](../src/buildlib/xsh/tool_cache.xsh) lists the supported products and their producers.

## Offline dev-musl compiler root

The [exporter](../scripts/dev_musl.xsh) builds a filesystem for the native
Linux target from the three cached archives selected by `sdk.native_pins()`.
Use the filenames in [the SDK lock](../src/buildlib/xsh/sdk_sources.xsh).
Populate the cache separately with `sdk.acquire` or copy the pinned files.
From the Buildlib checkout, choose an output directory that does not exist.

```sh
mkdir -p .work/tmp
sh bootstrap/xsh-products .work/tmp/xsh-provenance.json > .work/tmp/xsh.env
. .work/tmp/xsh.env
XSH_MODULE_PATH="$PWD/src/buildlib/xsh" TMPDIR="$PWD/.work/tmp" \
  "$XSH" scripts/dev_musl.xsh -- CACHE "$PWD/.work/tmp/dev-musl"
```

The command prints the same schema 1 manifest it writes to `manifest.json`.
Each input has a role, release version, filename, size and SHA-256. The
manifest also names the target triple and gives the size and digest of
`root.tar`. The materializer copies the three inputs to a private directory,
checks the copies and extracts those same bytes. Missing or damaged inputs
leave the output absent. The exporter publishes the directory with one
rename and refuses to replace a previous export.

The root contains `/opt/laputa/{llvm,sdk,loader}` and the native loader
link in `/lib`. It has no shell. Invoke the compiler and linker by absolute
path. For example, inside an extracted x86-64 root with a writable
`/workspace`, set `TMPDIR=/workspace` and run these commands from the host
with a separate `chroot` invocation for each executable.

```sh
/opt/laputa/llvm/bin/clang-23 --target=x86_64-linux-musl --sysroot=/opt/laputa/sdk \
  -nostdinc -isystem /opt/laputa/llvm/lib/clang/23/include \
  -isystem /opt/laputa/sdk/usr/include -fPIE -O2 -Wall -Werror -c /workspace/run.c -o /workspace/run.o
/opt/laputa/llvm/bin/ld.lld -static -pie --no-dynamic-linker -z relro -z now \
  -o /workspace/run /opt/laputa/sdk/usr/lib/rcrt1.o \
  /opt/laputa/sdk/usr/lib/crti.o /workspace/run.o /opt/laputa/sdk/usr/lib/libc.a \
  /opt/laputa/sdk/usr/lib/libclang_rt.builtins-x86_64.a /opt/laputa/sdk/usr/lib/crtn.o
```

### Optional Boxes tools

For a Boxes development root, acquire the native SDK and tool inputs into two
dedicated directories, then build offline. The acquisition step verifies every
download. The build copies and rechecks the selected bytes and fails without an
output if an archive is missing, incorrect, or an extra archive is present in
either directory. Use separate caches per architecture.

```sh
mkdir -p .work/tmp .work/tmp/sdk-cache .work/tmp/boxes-cache
sh bootstrap/xsh-products "$PWD/.work/tmp/xsh-provenance.json" > .work/tmp/xsh.env
. .work/tmp/xsh.env
export XSH_MODULE_PATH="$PWD/src/buildlib/xsh" TMPDIR="$PWD/.work/tmp"
# Network access is needed only here:
"$XSH" scripts/dev_musl.xsh -- "$PWD/.work/tmp/sdk-cache" "$PWD/.work/tmp/boxes-cache" --acquire
# The output directory must not exist. This command uses only the local caches:
"$XSH" scripts/dev_musl.xsh -- "$PWD/.work/tmp/sdk-cache" "$PWD/.work/tmp/dev-musl" --boxes-dir "$PWD/.work/tmp/boxes-cache"
```

The tool pins are:

| Input | SHA-256 |
| --- | --- |
| `xsh-release-086ec50a9bb82feea909bd6fce8f08732afc6029-x86_64-unknown-linux-musl.tar.xz` | `48b8ee26fcab0f6f5afb293bedd25045fc2d0b111cecea7442b853936e3cc409` |
| `xsh-release-086ec50a9bb82feea909bd6fce8f08732afc6029-aarch64-unknown-linux-musl.tar.xz` | `9663099075baf6f714357b7a0291f3ccda734de3589f32223ed29fd02a8c10b1` |
| `core-release-086ec50a9bb82feea909bd6fce8f08732afc6029.tar.xz` | `a9e9d369749a470a51a743e4c4ea77e61af58e293940a9af56df7059ad0983cf` |
| `epsh-x86_64-unknown-linux-musl-static.tar.xz` | `12fc56af2c64b5f06e803bc15e2fb3904be211bb40b3d39c2df0f07bdff9d097` |
| `epsh-aarch64-unknown-linux-musl-static.tar.xz` | `5de6faf648129bacd3518ac8eae52da99d8d0399cfe9df58e9672f8d66e46dda` |
| `git-2.98.0-x86_64-unknown-linux-musl.tar.xz` | `116bded40bb65d8cec8ea7fd8480b44a2529155824e1b5205c7a306996359458` |
| `git-2.98.0-aarch64-unknown-linux-musl.tar.xz` | `872d0065d241937cf7c0e27fe8111620d1d95f902d8a1d33d268dfb007ab9a93` |
| `jaq-x86_64-unknown-linux-musl.tar.xz` | `47ab25725dd0dc99643bd3151b88fed7105a1ff45da247619f6debde17bd6765` |
| `jaq-aarch64-unknown-linux-musl.tar.xz` | `27e723b7c95775511070d9e9c88206ed1b3fbec8ef1bc35d7b083d357b1a28ed` |
| `cacert-2026-10-20.pem` | `796f1389bfea13c0ed78f663b765baaff54a508e5483786bd6ece73c5e3e3cbe` |

XSH and core come from the [XSH release](https://github.com/laputa-systems/xsh/releases/tag/release-086ec50a9bb82feea909bd6fce8f08732afc6029),
epsh from the [ish release](https://github.com/joshuarli/ish/releases/tag/release-9f6765f838be9fa63bd9e9ea03f1179a51badc70),
Git from [git-build](https://github.com/laputa-systems/git-build/releases/tag/release-1b8bfcc292d62f7238572bd54a50c4ae178d6b14),
jaq from [jaq](https://github.com/laputa-systems/jaq/releases/tag/release-477b0407d558e61531336f9ac5040d200cf5d728),
and Mozilla's CA certificates from the dated [curl export](https://curl.se/docs/caextract.html).
The architecture-specific tools must match the native host; core and the certificates are shared.

The Boxes export contains `root.tar`, `root.tar.xz`, `oci.tar`, and
`manifest.json`. The compressed root decompresses to the exact layer tar.
`oci.tar` is an OCI image layout with one uncompressed layer, epoch creation
time, Linux `amd64` or `arm64`, `PATH=/usr/bin`, working directory `/workspace`,
no entrypoint, and command `/bin/sh`. The manifest records the layer, OCI
manifest, and layout SHA-256s and sizes. Consumers pin the OCI **manifest**
digest, not the outer layout tar digest.

The root links all executable XSH core commands in `/usr/bin` unless a name
is already present, supplies epsh as `/bin/sh`, Git and jaq, and links
`/usr/bin/cc` to Clang configured for static musl, LLD and compiler-rt. Use
`--no-default-config` for a different link mode. Rust's own musl toolchains,
such as the ones rustup installs, load GCC's runtime library. The producer
links `/usr/lib/libgcc_s.so.1` from LLVM's unwinder and builtins with the
root's own compiler. It has `/tmp`, `/workspace`,
`/dev`, and `/proc` mount points and empty `/etc/passwd` and `/etc/group`
mount points for Boxes. Epsh notices and Git and jaq licenses are in
`/usr/share/licenses`; the latter two binary archives omit their license files,
so the exporter retains the pinned source license texts. Git and XSH verify
HTTPS servers with `/etc/ssl/certs/ca-certificates.crt`.
Python, CMake, Make, and Perl are not included.

The dispatch-only [dev-musl workflow](../.github/workflows/dev-musl.yml)
requires green CI for the default-branch commit. It builds twice natively on
x86-64 and ARM64, compares all bytes, and publishes a separate immutable
`dev-musl-COMMIT` prerelease with architecture-specific `.tar.xz`, `.oci.tar`,
manifest JSON, and `SHA256SUMS`, followed by a readback. It then pushes both
layouts unchanged to `ghcr.io/laputa-systems/dev-musl:COMMIT` as one image and
prints that image's digest, the form a Boxes template names. The workflow does
not run as part of the ordinary Buildlib release.

Before switching the Boxes default image, verify the published artifacts in
disposable Boxes sessions on both architectures, record real workloads and
confirm rollback.

## Crabc Linux sysroots

Use `crabc.acquire(lock, triple, linkage, cache, destination)` with a
`locks.SourcesLock` and either `crabc.Static` or `crabc.Dynamic`. Pin the
published `crabc-static-TRIPLE.tar.xz` or `crabc-dynamic-TRIPLE.tar.xz`
by name, target, release version, URL, byte size and SHA-256. The caller
selects the release. Use a fresh destination for each extraction.

The module verifies the archive before extraction, then checks the target,
layout, startup objects, compiler helpers and libc against its manifest.
Dynamic products also require the matching loader. On ARM64, acquisition
checks both packaged copies of the merged loader and libc, then restores
their shared inode before publication. Preserve hard links when relocating
that sysroot. The result supplies
the sysroot path and libc digest. A consumer must still verify its link
inputs and run the resulting executable on the intended target.

### Build a Rust program with Crabc

`crabc_cargo.xsh` runs one Cargo command with the pinned Crabc in
place of the target's libc, startup objects, compiler helpers and unwinder:

```sh
"$XSH" path/to/buildlib/crabc_cargo.xsh -- -- \
  --lock sources.lock.json --target x86_64-unknown-linux-musl \
  --cache "$HOME/.cache/buildlib-crabc" --target-dir target \
  --binary target/x86_64-unknown-linux-musl/release/app \
  -- build --release -Z build-std
```

It needs a nightly Cargo and `mold` on `PATH`, and links statically unless told
otherwise below. Build scripts and procedural macros link with
`CARGO_HOST_LINKER`, or `cc` when it is unset. Pass flags for the target in `CARGO_TARGET_<TRIPLE>_RUSTFLAGS`: `RUSTFLAGS` would replace the
link flags, so the command refuses it. A linker argument that the module does
not know fails the build.

Each `--binary` is checked with `crabc.static_link` after Cargo succeeds, and
its evidence is written to `BINARY.crabc-link.json`. A failed build leaves no
evidence file. The check admits object files and Rust libraries from the
target directory, so it needs `-Z build-std`, and it rejects every other
library except Crabc's own. It also rejects a program with GCC-built objects,
which its `.comment` section names. Omit `--binary` to run tests or to build with the
prebuilt standard library: nothing is checked then.

C code that a build script compiles with the `cc` crate uses `clang` and
Crabc's headers. `CC_<triple>` names another compiler that takes `--sysroot`,
and `CFLAGS_<triple>` adds flags; both spell the triple with underscores. Other
build systems, such as a crate's own CMake or configure run, must be given the
sysroot themselves. A build that links programs with the C compiler, as
jemalloc's configure does, is not supported. C code reaches the link inside a Rust library, so the check
admits it.

Pass `--linkage dynamic` to build a program that loads Crabc's libc at run
time through `/lib/ld-crabc-MACHINE.so.1`. The lock must name both archives of
one release, because only the static one carries the unwinder. Each `--binary`
is then checked with `crabc.shared_link`: it names Crabc's loader, its only
library is `libc.so`, and it may take Rust inputs from `--rust-std DIR` as well
as the target directory. The check does not see which loader the host has at that
path, so install the matching one before running the program. `--linker ld.lld`
links with LLD instead of mold in either mode, whatever `-fuse-ld` Cargo passes.

`--xld NAME` selects the opt-in xld comparison linker instead of mold, and
`--linker xld` must be paired with `--xld NAME`. `NAME` is an input of the
same sources lock that pins the xld source archive by a full 40-hex commit in
`version`, its byte size and SHA-256; it names no target. The archive holds
the xld source tree with `src/main.xsh` at its root. Buildlib verifies the
archive before extracting it under the target directory, installs no symlink
or `PATH` entry, and runs the extracted `src/main.xsh` under the pinned XSH
that started `crabc_cargo.xsh`. The mold default and `--linker` are unchanged;
xld is never used without `--xld`.

A link's trace beside its output starts with a `linker:` header only for the
opt-in provider, `linker: xld COMMIT sha256=ARCHIVE_SHA256 xsh=XSH_SHA256`.
`crabc.static_link` and `crabc.shared_link` parse that header into the
`linker` field of their receipts; the field is null for a trace without the
header, including mold and LLD.

To check a link from another build, call
`crabc.static_link(provider, target_directory, binary)` in the same trusted
build before stripping or moving outputs. Keep the target directory private
and pass the absolute paths used by the linker. Verification requires one
matching output beside a linker trace, the selected target's hardened ELF,
ordered startup objects and members from the acquired libc. It returns
binary, trace and libc digests plus the target and libc member count.
The trace describes link inputs. Record execution tests separately.

## The lock

`tools.lock.json` (schema 1) pins each tool to a producer repository, a release
tag, a product, a version, and one asset per target triple:

```json
{
  "schema": 1,
  "tools": {
    "gluon": {
      "repository": "laputa-systems/gluon",
      "tag": "release-fa8b6aace38683a17ee3f398d8b568341c7192fe",
      "product": "gluon",
      "version": "",
      "assets": {
        "aarch64-apple-darwin": {"name": "gluon-aarch64-apple-darwin.tar.xz", "size": 860740, "sha256": "…"}
      }
    }
  }
}
```

`version` is empty for unversioned products. Some producers
ship several products per release; the tool name selects the product (for
example `ffmpeg-runtime` versus `ffmpeg-play-sdk`, `llvm` versus `llvm-dev`,
`ssh` versus `oxish`). `forge` from laputa-systems/forge installs the `forge` executable
with its codegen backend in the payload's `lib/`, beside `bin/`. mold publishes
`checksums` and uses `<arch>-linux-musl` and `arm64-macos` asset names. Locks of its
releases before 3.1.0 have only the two Linux targets and still work there. Its older releases shipped
`.tar.gz` assets, and a mold lock may name either; the version must match.
`shuck` from joshuarli/shck installs `shuck` and a `shellcheck` link to it,
the name under which shuck runs its ShellCheck compatibility mode. `gh` from joshuarli/gh
locks the three supported targets and ignores the release's Intel macOS archive.
`kache` installs `kache` and `kache-engine` side by side. Every other file in their
archives, such as the license and third-party notices, is kept under
`share/licenses/kache/` and `share/licenses/kache-engine/` in the same directory.
Each tool releases every supported target except `llvm` and `llvm-dev`, which
release the two Linux musl targets (the `triples` of its tool-table entry).

## CLI

```sh
sh setup/run tools lock gluon --tag release-<sha> [--lock tools.lock.json]
sh setup/run tools install gluon ffmpeg-runtime --lock tools.lock.json [--cache DIR] [--target TRIPLE]
sh setup/run tools cache-key gluon ffmpeg-runtime --lock tools.lock.json [--target TRIPLE]
sh setup/run tools receipt gluon ffmpeg-runtime --lock tools.lock.json --receipt selected.json [--cache DIR] [--target TRIPLE]
sh setup/run tools verify gluon ffmpeg-runtime --lock tools.lock.json [--cache DIR] [--target TRIPLE]
sh setup/run tools repair gluon ffmpeg-runtime --lock tools.lock.json [--cache DIR] [--target TRIPLE]
```

`lock` fetches the release's checksum file and the GitHub release API (for asset
sizes) and adds or replaces the entry. It refuses a release whose checksum file lacks an
asset for a target the tool releases and names the missing triples, so a producer that
publishes Linux archives first and appends macOS ones later cannot be locked until the
append is complete. `install` prints one bin directory per
tool. `cache-key` prints a stable SHA-256 over the selected entries' pins for the
target, for CI cache keys. `receipt` checks that `PATH` selects every program of the
installed tools: the first match for each program name must be the copy in the
tool's cache directory. It then records the tools in a JSON receipt and prints one
`TOOL PROGRAM PATH` line per program. Tools that the receipt already records stay
and are checked again, so a later install that shadows one of them fails. A missing
program or another copy ahead of the locked one exits 1 and leaves the receipt
unchanged. Bare invocation prints help; usage errors exit 2.

`verify` checks installed entries offline. It prints `TOOL STATUS ENTRY` in
request order, appending `: DETAIL` for a problem. Status is `verified`,
`failed`, or `unverifiable`. An existing usable entry without a manifest is
`unverifiable`. Either problem status makes `verify` exit 1.
`repair` checks under the per-tool cache lock and uses the staged installer to
replace a failing or unverifiable entry or install a missing entry. It prints
`repaired` after publication and `verified` when the existing entry passes
without a download. A fetch or installation error exits 1.

Diagnostics over JSON objects visit member names in sorted order. This covers
tool lock entries and their target assets, as well as receipt tools and their
recorded programs. The order of tool names supplied to `install` controls the
order of installation and printed directories.

JSON syntax errors in tool locks and selection receipts identify the document
and report a character-based location.

HTTP failure diagnostics use the status code and its standard phrase, such as
`HTTP Error 404 Not Found`. Unassigned status codes appear on their own.

The receipt maps each tool to its locked tag and version and to the absolute path
of each program:

```json
{
  "schema": 1,
  "tools": {
    "cpython": {
      "programs": {"python3": "/home/runner/work/_temp/laputa-tools/cpython/<sha256>/bin/python3"},
      "tag": "release-6f7c0d46e2eda7f66c705022f1950034045f74d0",
      "version": "3.15.1"
    }
  }
}
```

`install` caches under `<cache>/<tool>/<sha256>/`. A cache hit makes no network
request. Cached lookup refuses an entry if its program directory is absent or
a declared program is missing, fails the executable-file check, or resolves
outside the entry. The diagnostic includes the exact target and lock to use
when repairing the entry.

Install verifies asset size and SHA-256 before extraction. Extraction rejects
absolute paths, `..`, escaping links, and device files. Install checks that
each declared executable opens through the filesystem and resolves inside the
entry, both on cache hits and before publication. A per-tool lock covers cache staging,
cleanup, the recheck of any concurrent winner, and publication. Install
refuses a symlink or non-directory at the entry root.

Every new entry includes a `.buildlib-manifest` at its root. The installer writes a versioned UTF-8 format with relative paths, octal modes, byte sizes, and SHA-256 digests for shipped files, plus the targets of shipped symlinks. The format supports up to 16 MiB, the limit of XSH's rooted regular-file reader. Verification checks the recorded paths and permits additional files created by tools at runtime. Ordinary cache hits still check the declared executables without reading the manifest or hashing the payload. XSH verifies file hashes through a rooted copy, using temporary space for one file at a time. The integrity of the manifest depends on the local cache.

Replacement moves the old entry out of the way before publishing the complete
staged directory. An interruption can leave the old entry, the complete new
entry, or a cache miss. The next install removes abandoned cache staging and
quarantine directories under the same lock, even when the entry already
validates. Cleanup adds owner write and search permissions as needed. It is
relative to the open cache directory and never follows links. A cleanup failure
is reported on stderr with the affected path. A valid installed entry can still
be used. It only reaps private directories owned by the caller whose names have
the form `.buildlib-stage-<hostname SHA-256>-<PID>-<32 lowercase hex digits>`
and mode `0700`.
Staging from another hostname, an unparseable owner, or a PID whose absence
cannot be confirmed stays in place. This protects a live stage even if the
pathname was swapped and restored during XSH lock acquisition. The cache path
must still name the opened directory at publication.
[XSH #143](https://github.com/laputa-systems/xsh/issues/143)

Within a checkout, `bootstrap/buildlib-xsh` acquires the pinned XSH runtime and runs the CLI from `src/buildlib/xsh`; `setup/run` uses it for the setup action. Other repositories vendor the XSH bootstrap files described in [bootstrap.md](bootstrap.md).

## Offline static tools

After `tools install`, use the same lock and cache for offline execution.
For example, with the fleet's `docker/owned-tools/tools.lock.json` and a
cached Linux x86-64 jaq, pass the lock path and cache directory as arguments.

```xsh
use tool_install
let spec = tool_install.StaticEnvironment(
  lock: Path(args[0]), cache: Path(args[1]), tools: ["jaq"],
  execution: "x86_64-unknown-linux-musl", compile_target: "aarch64-unknown-linux-musl")
let result = tool_install.capture_static(spec, "jaq", ["-nc", "[env | keys, .BUILDLIB_COMPILE_TARGET, (1+2)]"])?
assert result.status.ok
print (result.stdout.utf8()?)
```

The execution triple must match the Linux host architecture. Each selected
tool needs a valid install manifest and at least one declared executable.
All programs must be native ELF executables without an interpreter or needed
libraries. The child receives only a private PATH with the declared names
and `BUILDLIB_COMPILE_TARGET`. This variable describes the requested output.
The caller still supplies compiler options and any sysroot. Output is captured
as bytes and nonzero exits return status data.

Use a trusted, stable local cache. Manifest checks detect drift against the
installed metadata, which a writer could also replace. There is no download
or repair during selection. A program can still access the host filesystem
and network. Results cannot be treated as confined build actions.

## GitHub action

`laputa-systems/buildlib/setup@<sha>` is a composite action. It runs on the XSH
executor and needs no package registry or Python.

```yaml
- uses: laputa-systems/buildlib/setup@<sha> # vX.Y.Z
  with:
    tools: gluon ffmpeg-runtime
    lock: tools.lock.json        # default; relative to the workspace
    cache-dir: ''                # default: $RUNNER_TEMP/laputa-tools
    executor: xsh                # accepted; python was removed after v0.16.1
    install-musl-loader: 'true'  # default; false skips Linux host package installation
```

With `executor: xsh` (also the default), the action verifies and caches the pinned
XSH executable under `$RUNNER_TEMP/buildlib-xsh` and runs the same cache-key,
install, and receipt steps from the action checkout. Bootstrapping XSH requires POSIX
`sh`, `curl`, CA certificates, and `sha256sum`. Linux x86-64, Linux arm64, and
macOS arm64 have runtime pins. The installer handles every release layout in the
tool table, including the `shellcheck` link for `shuck`. An XSH failure stops setup.
The action still accepts `executor: xsh`; `executor: python` is refused with a
message naming v0.16.1, the last release that contains the Python executor.

XSH verifies everything a script loads on each launch, so the launcher gives
`tools cache-key`, `tools cached` and `tools install` entries of their own.
Each is a `cli` entry, which XSH prunes to what it reaches, and receives the
arguments unparsed after a second `--`. `install.xsh` still answers every command.

The pinned runtime is XSH `57ee69f9`. The setup workflow exercises the XSH executor
on hosted Linux x86-64 and arm64, macOS arm64, and in the Alpine container, and the
static kache tool lock with runner package installation disabled and an exact
tool-cache restore check. Dynamic tools still need a loader, which
`install-musl-loader` provides.

The XSH entry point also supports an offline lookup of an installed tool. It prints
the cache directory and checks that the locked programs are present, executable,
and contained in the cache payload.

```sh
bootstrap/buildlib-xsh tools lock rg --tag release-<sha> --lock .github/tools.lock.json
bootstrap/buildlib-xsh tools cached rg --lock .github/tools.lock.json
bootstrap/buildlib-xsh tools verify rg --lock .github/tools.lock.json
bootstrap/buildlib-xsh tools repair rg --lock .github/tools.lock.json
```

All of these commands accept `--cache` and `--target` and use the same defaults as
`tools install`. `bootstrap/xsh-products` acquires the XSH runtime and `xsht` that
`bootstrap/xsh-runtime.lock` and `bootstrap/xsht-runtime.lock` pin for the host,
verified by size and SHA-256, and writes the provenance record the test gates use.
Run `make test-native`, `make lint`, `make coverage` and `make mutate-xsh` with
them; `ci.yml` runs the native tests on Linux x86-64 and arm64.

The action computes `cache-key` for the locked pins, restores `cache-dir` through
`actions/cache`, runs `install`, and appends each printed bin directory to
`GITHUB_PATH`. A restored cache containing the selected pins avoids downloading
their assets again.

A following step runs `receipt`, once `PATH` includes those directories, and writes
`$RUNNER_TEMP/laputa-tools/selected.json`. The step fails when a copy the runner
already had, or another selected tool, comes ahead of a locked program on `PATH`.
Later steps can read the receipt to prove which executable they ran. It covers one
job: every setup step in the job adds its tools, and the tool cache never stores it.

The Linux builds of cpython, node and the ffmpeg products are musl-dynamic. On a
glibc runner without `/lib/ld-musl-<arch>.so.1`, the action installs the
distribution `musl` package with `apt-get` before installing tools. Set
`install-musl-loader: 'false'` to skip this step entirely. Use that for
static-only jobs with `executor: xsh`, or jobs in a pinned musl image that
already provides the required loader. Skipping installation does not make
CPython, Node or ffmpeg static, or change the Actions runner transport. That loader
is all they need in releases published since 2026-11-25: node links `libstdc++`
and `libgcc` statically, and ffmpeg-runtime ships `libva.so.2` and
`libva-drm.so.2` in `lib/`. Older ffmpeg-runtime releases fail on glibc runners
with a missing `libva.so.2`; relock them.
The action also runs in a container job. Its steps call
`$GITHUB_ACTION_PATH` and `$RUNNER_TEMP`, which the runner translates to the
container's paths, never the `github.action_path` or `runner.temp` contexts,
which name host paths. The container needs `bash` for the steps, the
bootstrap requirements above, and GNU `tar` for `actions/cache`; on Alpine,
`apk add bash curl tar xz` before checkout. GitHub runs JavaScript actions in
Alpine containers only on x64 runners. In a glibc container without the musl
loader, the action runs `apt-get` directly when the job runs as root and
through `sudo` otherwise. `kache-restore`, `kache-save`, `forge-restore` and `forge-save`
take the store path from `$RUNNER_TEMP` the same way. The README shows how to persist
the [kache](../README.md#persist-kache-in-github-actions) and
[Forge](../README.md#persist-the-forge-store-in-github-actions) stores.

python-build's macOS cpython targets macOS 27 (`minos 27.0`), so run it on the
fleet's `xcode-27` runners.

## Docker and scripts

The same entry drives non-GitHub paths. `setup/run` wraps `bootstrap/buildlib-xsh`,
so a checkout of this repository is enough — no registry, no installed Python:

```dockerfile
COPY tools.lock.json /src/tools.lock.json
RUN git clone --depth 1 https://github.com/laputa-systems/buildlib /opt/buildlib \
 && sh /opt/buildlib/setup/run tools install cmake \
      --lock /src/tools.lock.json --cache /opt/laputa-tools > /opt/laputa-bindir \
 && ln -sfn "$(cat /opt/laputa-bindir)" /opt/laputa-bin
ENV PATH="/opt/laputa-bin:${PATH}"
```

`install` prints one bin directory per tool; the symlink gives `PATH` a stable
entry across lock updates (rebuild the image to pick them up). The runner needs
POSIX `sh`, `curl`, CA certificates, and `sha256sum` (see [bootstrap.md](bootstrap.md)).
Scripts and Makefiles call `setup/run tools install …` or run the XSH entry with
the pinned runtime.

## Local development

The lock a workflow passes to `setup` also serves local work on macOS and Linux. `install`
uses the same verified cache layout outside Actions, under `${XDG_CACHE_HOME:-~/.cache}/laputa-tools`
unless `--cache` names another directory. Put the printed directories first on `PATH`, then
check the selection with `receipt`, as the setup action does:

```sh
dirs=$(sh setup/run tools install cpython git --lock .github/tools.lock.json)
PATH="$(printf '%s\n' "$dirs" | paste -sd: -):$PATH"
sh setup/run tools receipt cpython git --lock .github/tools.lock.json --receipt .work/selected.json
make test
```

`make test` then runs on the releases CI selects. Name only tools that have an asset for the host. Without `--target`, `install` picks the host's triple and fails for a tool that has none.

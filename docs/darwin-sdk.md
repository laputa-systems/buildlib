# macOS link stubs

A Rust program needs no Apple developer tool to build for `aarch64-apple-darwin`. Rust ships the linker, `rust-lld`, and the linker needs only each system library's install name, versions and exported symbols. `darwin_sdk.xsh` writes those as text stubs (`.tbd`, which every Mach-O linker reads) from the table in `darwin_abi.xsh`. `rust-lld` also applies the ad-hoc signature that Apple silicon requires.

The table lists only the symbols that owned programs import, each read from the import table of a linked program. It holds no Apple header, library or SDK file, and a full Apple SDK must not be published from this repository.

## Give a repository its stubs

Write the stubs of the libraries the program links. `libSystem` is always included:

```sh
bootstrap/buildlib-xsh darwin-sdk write ~/repos/view/sdk AppKit Foundation libobjc
```

Commit the directory, then select it in the repository's `.cargo/config.toml`:

```toml
[target.aarch64-apple-darwin]
linker = "rust-lld"
rustflags = ["-Clinker-flavor=ld64.lld", "-Clink-args=-platform_version macos 27.0 27.2"]

[env]
SDKROOT = { value = "sdk", relative = true, force = true }
```

`-platform_version` records the oldest supported macOS and the SDK version whose behavior the program expects. AppKit reads the second number at run time, so keep the one the program was tested with. `rustc` runs `xcrun` only when `SDKROOT` is unset.

Run `write` with no names to refresh a repository's existing stubs. `check` fails when a stub differs from the table or a file is not one of its stubs.

## Compile a cc crate's C code

Zig's bundled Darwin libc headers can compile C on Linux and macOS, without Xcode, Command Line Tools or `xcrun`. Install the fleet's Zig using a consumer `tools.lock.json` and the normal digest-verified tool installer. For example, this repository's [qualification lock](../tests/qualification/darwin-cc-tools.lock.json) pins Zig 0.17.1 for all three fleet hosts:

```sh
mkdir -p .work/tmp
export TMPDIR="$PWD/.work/tmp"
lock="$PWD/tests/qualification/darwin-cc-tools.lock.json"
cache="$PWD/.work/tmp/tools"
bootstrap/buildlib-xsh tools install zig --lock "$lock" --cache "$cache"
bootstrap/buildlib-xsh darwin-sdk write "$PWD/.work/tmp/sdk"
bootstrap/buildlib-xsh darwin-cc "$lock" "$cache" "$PWD/.work/tmp/sdk" > .work/tmp/darwin-cc.env
. .work/tmp/darwin-cc.env
cargo build --target aarch64-apple-darwin
```

For a consumer, use its committed lock and cache instead; the command selects the installed Zig by the host's asset digest and refuses a missing executable. Ordinary cache lookup does not rehash installed files: use `tools verify` if cache integrity needs checking. The command prints POSIX shell exports, and `darwin_cc.environment(lock, cache, sdk)` returns the same map to XSH callers. It sets target-specific `CC`, `CXX`, `AR`, `RANLIB`, `CFLAGS`, and `CXXFLAGS`, an absolute `SDKROOT` containing the link stubs, and `MACOSX_DEPLOYMENT_TARGET=11.0`. `cc` reads these names with underscores. The compiler path must contain no whitespace: cc-rs splits a tool command on whitespace. The SDK path may contain spaces. Use a private, trusted directory for the generated exports and do not source output from an untrusted lock or cache.

The explicit deployment target keeps cc-rs from asking `xcrun` for an SDK version. It also avoids Zig's newer default deployment floor. cc-rs adds a Clang-style target after `CC`; target-specific `CFLAGS` and `CXXFLAGS` add Zig's target spelling later so Zig selects it. Zig's default undefined-behavior sanitizer is disabled because its runtime is not part of the stub SDK. Set the Rust link's deployment floor no lower than the C code's. `SDKROOT` also prevents rustc from finding an Apple SDK; Cargo `[env]` settings that force a different value can override this shell setting. This covers cc-rs, not arbitrary build scripts, configure or CMake projects that perform their own tool and SDK discovery. User-provided compiler flags and overrides can change the result. cc-rs may reuse `RUSTC_WRAPPER` for C; a wrapper incompatible with `zig cc` must be disabled or configured separately. cc-rs versions that probe `zig -E` without its `cc` subcommand can emit a compiler-family detection warning and fall back to recognizing Zig by its executable name.

The headers are Zig's bundled libc headers, not Apple's framework or Objective-C headers. Programs compiling against AppKit, Foundation, other frameworks, or Objective-C headers need a separately obtained suitable Apple SDK/toolchain; do not copy or publish its files here. Stub files only describe linker exports. They do not supply framework or C++ headers, a C++ runtime, Swift modules, or Apple's Metal compiler. C++ compilation through Zig is available but linking a C++ runtime is not qualified by this recipe. Programs needing symbols absent from the stub table still fail the link and need their actual imports learned as described below.

The Linux cross-link qualification needs the pinned Zig lock above and a Rust compiler, `rust-lld`, and matching `aarch64-apple-darwin` standard library. Point `DARWIN_CC_SYSROOT` at the sysroot containing that standard library and use absolute paths:

```sh
make test-darwin-cc DARWIN_CC_LOCK="$lock" DARWIN_CC_CACHE="$cache" \
  DARWIN_CC_SYSROOT=/path/to/rust-sysroot DARWIN_CC_RUSTC=/path/to/rustc \
  DARWIN_CC_LLD=/path/to/rust-lld
```

This compiles C and C++, archives the C, links a Rust program to it with rust-lld and the stubs, checks Mach-O load commands and a C import, and checks an executable fake `xcrun` on PATH was not called. It exercises the exported tool commands directly, not a Cargo build script. Actual execution on macOS is pending the coordinator's separate proof; a Linux link does not prove runtime behavior.

## Add a library or symbol

A symbol the table lacks fails the link with `undefined symbol`, and so does a misspelled one. Do not hide that with `-undefined dynamic_lookup`, which moves the failure to the first call on a user's machine.

Learn the symbol from a program that Apple's linker already bound, on a Mac that has the Command Line Tools:

```sh
RUSTFLAGS=-Clink-dead-code cargo build --all-targets
bootstrap/buildlib-xsh darwin-sdk learn src/buildlib/xsh/darwin_abi.xsh path/to/program...
```

`-Clink-dead-code` keeps the imports of functions this build would drop but another profile may keep. Include the build scripts, tests and benchmarks, and each profile the repository links. `learn` merges; it never removes a symbol.

An SDK may have a second name for a library, as `libm` has for `libSystem` and QuickLookUI for Quartz. Add that stub file to the library's line in the table by hand, and it is written as a symlink.

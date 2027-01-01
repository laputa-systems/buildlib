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

## Add a library or symbol

A symbol the table lacks fails the link with `undefined symbol`, and so does a misspelled one. Do not hide that with `-undefined dynamic_lookup`, which moves the failure to the first call on a user's machine.

Learn the symbol from a program that Apple's linker already bound, on a Mac that has the Command Line Tools:

```sh
RUSTFLAGS=-Clink-dead-code cargo build --all-targets
bootstrap/buildlib-xsh darwin-sdk learn src/buildlib/xsh/darwin_abi.xsh path/to/program...
```

`-Clink-dead-code` keeps the imports of functions this build would drop but another profile may keep. Include the build scripts, tests and benchmarks, and each profile the repository links. `learn` merges; it never removes a symbol.

An SDK may have a second name for a library, as `libm` has for `libSystem` and QuickLookUI for Quartz. Add that stub file to the library's line in the table by hand, and it is written as a symlink.

## What stubs cannot replace

Compiling C, C++, Objective-C or Swift needs headers or modules, and compiling Metal shaders needs Apple's `metal` compiler. A crate whose build script runs `cc` still needs a compiler and headers.

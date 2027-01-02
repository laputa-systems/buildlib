##! Cargo cc-rs environment for macOS arm64, using the locked Zig and link stubs.

use tool_cache

## Locate Zig from a consumer's tool lock and build the cc-rs environment.
## The SDK directory contains Buildlib's link stubs, not Apple headers.
export proc environment(lock: Path, cache: Path, sdk: Path) -> Result[Map[Str], Error] {
  let bin = tool_cache.cached_directory(lock, "zig", cache, tool_cache.command_target(null)?)?
  let zig = (bin / "zig").resolve()?.display()
  # cc-rs splits the compiler command on whitespace, even when its path is quoted.
  if rx"\s".matches(zig) { fail "zig path must not contain whitespace: cc-rs splits tool commands" }
  let root = sdk.resolve()?
  if !root.is_dir()? or root == p"/" or !(root / "usr/lib/libSystem.tbd").is_file()? {
    fail "SDKROOT must be a stub directory containing usr/lib/libSystem.tbd"
  }
  for wrong in ["iPhoneOS.platform", "iPhoneSimulator.platform", "AppleTVOS.platform", "AppleTVSimulator.platform", "WatchOS.platform", "WatchSimulator.platform", "XROS.platform", "XRSimulator.platform"] {
    if wrong in root.display() { fail "SDKROOT resembles a non-macOS SDK; cc-rs would ignore it" }
  }
  Ok({
    CC_aarch64_apple_darwin: f"{zig} cc",
    CXX_aarch64_apple_darwin: f"{zig} c++",
    # cc-rs appends its Clang target after CC/CXX. Zig needs its own target spelling,
    # so the last target must come from CFLAGS/CXXFLAGS, which cc-rs adds afterwards.
    CFLAGS_aarch64_apple_darwin: "-target aarch64-macos.11.0 -mmacosx-version-min=11.0 -fno-sanitize=undefined",
    CXXFLAGS_aarch64_apple_darwin: "-target aarch64-macos.11.0 -mmacosx-version-min=11.0 -fno-sanitize=undefined",
    AR_aarch64_apple_darwin: f"{zig} ar",
    RANLIB_aarch64_apple_darwin: f"{zig} ranlib",
    SDKROOT: root.display(),
    MACOSX_DEPLOYMENT_TARGET: "11.0",
  })
}

## Quote a value for a POSIX shell assignment.
export pure shell_quote(value: Str) -> Str {
  "'" + value.replace("'", with: "'\\''") + "'"
}

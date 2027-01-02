##! Print POSIX shell exports for Cargo's cc crate using a locked Zig installation.
use darwin_cc

cli main(lock: Path, cache: Path, sdk: Path) {
  let settings = darwin_cc.environment(lock, cache, sdk)?
  for {key, value} in settings { print f"export {key}={darwin_cc.shell_quote(value)}" }
}

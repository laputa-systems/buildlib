##! Run one Cargo command whose Linux target links the pinned static Crabc release, then check what it linked.
##! Arguments follow `-- --`: the options below, `--`, then the arguments for Cargo.
use crabc
use locks

type Options = {lock: Path, target: Str, target_dir: Path, cache: Path, binary: List[Path], cargo: List[Str]}

pure quoted(word: Path) -> Str { "'" + word.display().replace("'", with: "'\\''") + "'" }

# Cargo takes one executable as the linker, so this file names the running XSH, the linker entry and the sysroot.
proc write_linker(path: Path, provider: crabc.Provider) -> Result[Unit, Error] {
  let xsh = p"/proc/self/exe".readlink()?
  guard let here = module.path() else { fail "expected installed Buildlib modules" }
  let words = [quoted(word) for word in [provider.root, xsh, here.parent() / "crabc_ld.xsh"]]
  path.write(f"#!/bin/sh\nCRABC_SYSROOT={words[0]} exec {words[1]} {words[2]} -- -- \"$@\"\n")?
  path.chmod(0o755)
}

cli main(...args: List[Str]) {
  let options: Options = cli.parse(args, {
    lock: {kind: "Path", required: true},
    target: {kind: "Str", required: true},
    target_dir: {kind: "Path", default: p"target"},
    cache: {kind: "Path", required: true},
    binary: {kind: "Path", repeated: true},
    cargo: {kind: "Str", repeated: true, positional: true, required: true},
  }, "crabc_cargo")?
  for name in ["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"] {
    guard env.get(name) is Err(_) else { fail f"{name} would replace the Crabc link flags" }
  }
  let build = path.absolute(options.target_dir)?
  build.mkdir(parents: true)?
  # Extraction replaces the sysroot, so a second build in this directory waits for the first.
  let _lock = fs.lock(build / ".crabc-lock")?
  let lock = locks.load_sources(options.lock)?
  let archive = locks.find_input(lock, f"crabc-static-{options.target}.tar.xz")?
  # Cargo relinks when the linker's path changes, so the path names the release.
  let product = build / "crabc" / archive.sha256
  product.remove()?
  let provider = crabc.acquire(lock, options.target, crabc.Static, path.absolute(options.cache)?, product)?
  let linker = product / "linker"
  write_linker(linker, provider)?
  let flags = f"CARGO_TARGET_{options.target.upper().replace("-", with: "_")}_RUSTFLAGS"
  var settings = crabc.cargo_environment(provider, linker, env.get_or("CARGO_HOST_LINKER", "cc")?, env.get_or(flags, "")?)?
  settings["CARGO_TARGET_DIR"] = build.display()
  settings["CARGO_BUILD_TARGET"] = options.target
  # A failed build must not leave a receipt for the binary it was replacing.
  let receipts = [{binary, path: Path(f"{binary}.crabc-link.json")} for binary in options.binary]
  for receipt in receipts { receipt.path.remove()? }
  let status = env (settings) {
    process.run(process.command_argv("cargo", ["cargo"] + options.cargo))?
  }?
  exit status.shell_code()? unless status.ok
  for receipt in receipts { json.write(receipt.path, crabc.static_link(provider, build, receipt.binary)?)? }
}

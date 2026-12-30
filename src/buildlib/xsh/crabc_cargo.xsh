##! Run one Cargo command whose Linux target links the pinned Crabc release, then check what it linked.
##! Arguments follow `-- --`: the options below, `--`, then the arguments for Cargo.
use crabc
use locks

type Options = {
  lock: Path, target: Str, target_dir: Path, cache: Path, binary: List[Path], cargo: List[Str],
  linker: Str, rust_std: Path?, linkage: Str,
}

pure quoted(word: Str) -> Str { "'" + word.replace("'", with: "'\\''") + "'" }

# Cargo takes one executable as the linker, so this file names the running XSH, the linker entry and its inputs.
proc write_linker(path: Path, inputs: crabc.LinkInputs, linker: Str) -> Result[Unit, Error] {
  let xsh = p"/proc/self/exe".readlink()?
  guard let here = module.path() else { fail "expected installed Buildlib modules" }
  let settings = [
    f"CRABC_SYSROOT={quoted(inputs.sysroot.display())}", f"CRABC_UNWINDER={quoted(inputs.unwinder.display())}",
    f"CRABC_INTERPRETER={inputs.interpreter ?? ""}", f"CRABC_LINKER={quoted(linker)}",
  ].join(" ")
  let entry = quoted((here.parent() / "crabc_ld.xsh").display())
  path.write(f"#!/bin/sh\n{settings} exec {quoted(xsh.display())} {entry} -- -- \"$@\"\n")?
  path.chmod(0o755)
}

# Extract one product of the release into a directory that names its archive.
proc install(lock: locks.SourcesLock, target: Str, linkage: crabc.Linkage, cache: Path, build: Path) -> Result[crabc.Provider, Error] {
  let product = crabc.products(build) / locks.find_input(lock, f"crabc-{linkage}-{target}.tar.xz")?.sha256
  product.remove()?
  crabc.acquire(lock, target, linkage, cache, product)
}

cli main(...args: List[Str]) {
  let options: Options = cli.parse(args, {
    lock: {kind: "Path", required: true},
    target: {kind: "Str", required: true},
    target_dir: {kind: "Path", default: p"target"},
    cache: {kind: "Path", required: true},
    linkage: {kind: "Str", default: "static"},
    linker: {kind: "Str", default: "mold"},
    rust_std: {kind: "Path"},
    binary: {kind: "Path", repeated: true},
    cargo: {kind: "Str", repeated: true, positional: true, required: true},
  }, "crabc_cargo")?
  for name in ["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"] {
    guard env.get(name) is Err(_) else { fail f"{name} would replace the Crabc link flags" }
  }
  let shared = match options.linkage {
    "static" => false
    "dynamic" => true
    else => { fail f"unknown linkage: {options.linkage}" }
  }
  let build = path.absolute(options.target_dir)?
  build.mkdir(parents: true)?
  # Extraction replaces the sysroot, so a second build in this directory waits for the first.
  let _lock = fs.lock(build / ".crabc-lock")?
  let lock = locks.load_sources(options.lock)?
  let cache = path.absolute(options.cache)?
  let static = install(lock, options.target, crabc.Static, cache, build)?
  let runtime = if shared { install(lock, options.target, crabc.Dynamic, cache, build)? } else { null }
  let provider = runtime ?? static
  # Cargo relinks when the linker's path changes, so the path names the release and the linkage.
  let linker = static.root.parent() / f"{options.linkage}-linker"
  write_linker(linker, crabc.link_inputs(static, runtime)?, options.linker)?
  let flags = f"CARGO_TARGET_{options.target.upper().replace("-", with: "_")}_RUSTFLAGS"
  var settings = crabc.cargo_environment(provider, linker, env.get_or("CARGO_HOST_LINKER", "cc")?, env.get_or(flags, "")?)?
  let triple = options.target.replace("-", with: "_")
  let c = crabc.c_environment(static, env.get_or(f"CC_{triple}", "clang")?, env.get_or(f"CFLAGS_{triple}", "")?)
  for name in c.keys() { settings[name] = c.get(name)? }
  settings["CARGO_TARGET_DIR"] = build.display()
  settings["CARGO_BUILD_TARGET"] = options.target
  # A failed build must not leave a receipt for the binary it was replacing.
  let receipts = [{binary, path: Path(f"{binary}.crabc-link.json")} for binary in options.binary]
  for receipt in receipts { receipt.path.remove()? }
  let status = env (settings) {
    process.run(process.command_argv("cargo", ["cargo"] + options.cargo))?
  }?
  exit status.shell_code()? unless status.ok
  for receipt in receipts {
    if let provider = runtime {
      json.write(receipt.path, crabc.shared_link(static, provider, build, receipt.binary, options.rust_std)?)?
    } else { json.write(receipt.path, crabc.static_link(static, build, receipt.binary)?)? }
  }
}

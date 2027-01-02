##! Run one Cargo command whose Linux target links the pinned Crabc release, then check what it linked.
##! Arguments follow `-- --`: the options below, `--`, then the arguments for Cargo.
use crabc
use hashing
use locks

type Options = {
  lock: Path, target: Str, target_dir: Path, cache: Path, binary: List[Path], cargo: List[Str],
  linker: Str?, xld: Str?, rust_std: Path?, linkage: Str,
}

pure quoted(word: Str) -> Str { "'" + word.replace("'", with: "'\\''") + "'" }

proc xsh_executable() -> Result[Path, Error] {
  match p"/proc/self/exe".readlink() {
    Ok(path) => Ok(path)
    Err(_) => match env.get("CARGO_BIN_EXE_xsh") {
      Ok(value) if value != "" => Ok(Path(value))
      else => match env.get("XSH") {
        Ok(value) if value != "" => Ok(Path(value))
        else => process.which("xsh")
      }
    }
  }
}

proc base_settings(inputs: crabc.LinkInputs) -> List[Str] {
  [
    f"CRABC_SYSROOT={quoted(inputs.sysroot.display())}", f"CRABC_UNWINDER={quoted(inputs.unwinder.display())}",
    f"CRABC_INTERPRETER={inputs.interpreter ?? ""}",
  ]
}

proc write_wrapper(path: Path, settings: List[Str], xsh: Path) -> Result[Unit, Error] {
  guard let here = module.path() else { fail "expected installed Buildlib modules" }
  let entry = quoted((here.parent() / "crabc_ld.xsh").display())
  path.write(f"#!/bin/sh\n{settings.join(" ")} exec {quoted(xsh.display())} {entry} -- -- \"$@\"\n")?
  path.chmod(0o755)
}

# Cargo takes one executable as the linker, so this file names the running XSH, the linker entry and its inputs.
proc write_linker(path: Path, inputs: crabc.LinkInputs, linker: Str, xsh: Path) -> Result[Unit, Error] {
  write_wrapper(path, base_settings(inputs) + [f"CRABC_LINKER={quoted(linker)}"], xsh)
}

# The opt-in wrapper runs xld's source entry under the pinned XSH, with no PATH entry or global symlink.
proc write_xld_linker(path: Path, inputs: crabc.LinkInputs, provider: crabc.XldProvider, xsh: Path,
                      xsh_sha256: Str) -> Result[Unit, Error] {
  let settings = base_settings(inputs) + [
    f"CRABC_XLD_ROOT={quoted(provider.root.display())}",
    f"CRABC_XLD_REVISION={provider.revision}",
    f"CRABC_XLD_SHA256={provider.source_sha256}",
    f"CRABC_XSH={quoted(xsh.display())}",
    f"CRABC_XSH_SHA256={xsh_sha256}",
  ]
  write_wrapper(path, settings, xsh)
}

# Extract one product of the release into a directory that names its archive.
proc install(lock: locks.SourcesLock, target: Str, linkage: crabc.Linkage, cache: Path, build: Path) -> Result[crabc.Provider, Error] {
  let product = crabc.products(build) / locks.find_input(lock, f"crabc-{linkage}-{target}.tar.xz")?.sha256
  product.remove()?
  crabc.acquire(lock, target, linkage, cache, product)
}

proc install_xld(lock: locks.SourcesLock, name: Str, cache: Path, build: Path) -> Result[crabc.XldProvider, Error] {
  let product = crabc.products(build) / f"xld-{locks.find_input(lock, name)?.sha256}"
  product.remove()?
  crabc.acquire_xld(lock, name, cache, product)
}

cli main(...args: List[Str]) {
  let options: Options = cli.parse(args, {
    lock: {kind: "Path", required: true},
    target: {kind: "Str", required: true},
    target_dir: {kind: "Path", default: p"target"},
    cache: {kind: "Path", required: true},
    linkage: {kind: "Str", default: "static"},
    linker: {kind: "Str"},
    xld: {kind: "Str"},
    rust_std: {kind: "Path"},
    binary: {kind: "Path", repeated: true},
    cargo: {kind: "Str", repeated: true, positional: true, required: true},
  }, "crabc_cargo")?
  for name in ["RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS"] {
    guard env.get(name) is Err(_) else { fail f"{name} would replace the Crabc link flags" }
  }
  if let name = options.xld {
    guard options.linker == null or options.linker == "xld" else { fail "--xld cannot be combined with --linker" }
  } else {
    guard options.linker != "xld" else { fail "--linker xld requires --xld naming the pinned xld source input" }
  }
  let mold_linker = options.linker ?? "mold"
  let shared = match options.linkage {
    "static" => false
    "dynamic" => true
    else => { fail f"unknown linkage: {options.linkage}" }
  }
  let build = path.absolute(options.target_dir)?
  build.mkdir(parents: true)?
  # A failed build must not leave a receipt for the binary it was replacing.
  let receipts = [{binary, path: Path(f"{binary}.crabc-link.json")} for binary in options.binary]
  for receipt in receipts { receipt.path.remove()? }
  # Extraction replaces the sysroot, so a second build in this directory waits for the first.
  let _lock = fs.lock(build / ".crabc-lock")?
  let lock = locks.load_sources(options.lock)?
  let cache = path.absolute(options.cache)?
  let static = install(lock, options.target, crabc.Static, cache, build)?
  let runtime = if shared { install(lock, options.target, crabc.Dynamic, cache, build)? } else { null }
  let provider = runtime ?? static
  let inputs = crabc.link_inputs(static, runtime)?
  let xsh = xsh_executable()?
  var linker = p""
  if let name = options.xld {
    let xld = install_xld(lock, name, cache, build)?
    let xsh_sha256 = hashing.sha256_file(xsh)?
    let path = static.root.parent() / f"{options.linkage}-xld-{xld.revision[0..12]}-linker"
    write_xld_linker(path, inputs, xld, xsh, xsh_sha256)?
    linker = path
  } else {
    let path = static.root.parent() / f"{options.linkage}-linker"
    write_linker(path, inputs, mold_linker, xsh)?
    linker = path
  }
  let flags = f"CARGO_TARGET_{options.target.upper().replace("-", with: "_")}_RUSTFLAGS"
  var settings = crabc.cargo_environment(provider, linker, env.get_or("CARGO_HOST_LINKER", "cc")?, env.get_or(flags, "")?)?
  let triple = options.target.replace("-", with: "_")
  let c = crabc.c_environment(static, env.get_or(f"CC_{triple}", "clang")?, env.get_or(f"CFLAGS_{triple}", "")?)
  for name in c.keys() { settings[name] = c.get(name)? }
  settings["CARGO_TARGET_DIR"] = build.display()
  settings["CARGO_BUILD_TARGET"] = options.target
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

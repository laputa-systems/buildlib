##! Compile a static C executable using a verified Laputa SDK closure.

use hashing
use locks
use safe_extract
use sdk_sources
use targets

## The closure or its compiler invocation is invalid.
export error SdkError = Invalid

## Local archives for the published SDK, matching loader, and compiler.
export type Closure = {sdk: Path, loader: Path, llvm: Path}

## Verified native SDK root, extracted loader, and compiler root.
export type Installation = {sdk: Path, loader: Path, llvm: Path}

## Archive and loader identities selected together for a single SDK target.
export type Pins = {sdk: locks.Input, loader: locks.Input, llvm: locks.Input, loader_sha256: Str}

proc select_input(lock: locks.SourcesLock, target: Str, role: Str) -> Result[locks.Input, Error] {
  let rows = [item for item in lock.inputs if item.target == target and item.role == role]
  if rows.len() != 1 {
    return Err(SdkError.Invalid(f"expected one {role} input for {target}"))
  }
  let item = rows[0]
  if item.size == null or Path(item.name).name != item.name or item.name in [".", ".."] {
    return Err(SdkError.Invalid(f"invalid {role} archive for {target}"))
  }
  Ok(item)
}

proc pins(host: targets.Target, text: Str) -> Result[Pins, Error] {
  if targets.linux_details(host) == null {
    return Err(SdkError.Invalid(f"no Linux SDK for {host.triple}"))
  }
  let lock = locks.decode_sources(p"sdk_sources.xsh", text)?
  let sdk = select_input(lock, host.triple, "sdk")?
  let loader = select_input(lock, host.triple, "loader")?
  let llvm = select_input(lock, host.triple, "llvm")?
  let digest = loader.extra.get("loader_sha256")?.require(Str)?
  if sdk.version != loader.version or !hashing.is_sha256(digest) {
    return Err(SdkError.Invalid(f"invalid loader pin for {host.triple}"))
  }
  Ok(Pins(sdk:, loader:, llvm:, loader_sha256: digest))
}

## Read the native SDK identities without fetching any archives.
export proc native_pins() -> Result[Pins, Error] {
  pins(targets.native_target()?, sdk_sources.LOCK)
}

## A musl process result; nonzero exits remain status data.
export type MuslOutput = {status: Status, stderr: Bytes, stdout: Bytes}

## Run a caller-verified executable through the pinned loader with explicit libraries and environment.
export proc capture_musl(loader: Path, program: Path, library_dirs: List[Path], arguments: List[Str],
                         environment: Map[Str]) -> Result[MuslOutput, Error] {
  let inputs = native_pins()?
  verify(loader, inputs.loader_sha256)?
  if library_dirs.len() == 0 {
    return Err(SdkError.Invalid("musl execution requires explicit library directories"))
  }
  if "PATH" in environment or "LD_LIBRARY_PATH" in environment or "LD_PRELOAD" in environment {
    return Err(SdkError.Invalid("musl execution controls PATH and loader environment"))
  }
  var libraries: List[Str] = []
  for directory in library_dirs {
    let absolute = path.absolute(directory)?
    if ":" in absolute.display() or !absolute.is_dir()? {
      return Err(SdkError.Invalid(f"invalid library directory {absolute}"))
    }
    libraries += [absolute.display()]
  }
  let executable = path.absolute(program)?
  let entry = path.absolute(loader)?
  let argv = [entry.display(), "--library-path", libraries.join(separator: ":"), executable.display()] + arguments
  var process_env: Map[Bytes] = {PATH: bytes.from_text("")}
  for {key, value} in environment {
    process_env = process_env.set(key, bytes.from_text(value))
  }
  Ok(process.capture(process.command_argv(entry, argv, env: process_env, env_clear: true))?)
}

## Acquire the native Laputa SDK release and its paired compiler and loader.
export proc acquire(directory: Path) -> Result[Closure, Error] {
  let inputs = native_pins()?
  let sdk = locks.fetch_input(inputs.sdk, directory / inputs.sdk.name)?
  let loader = locks.fetch_input(inputs.loader, directory / inputs.loader.name)?
  let llvm = locks.fetch_input(inputs.llvm, directory / inputs.llvm.name)?
  Ok(Closure(sdk:, loader:, llvm:))
}

proc verify(source: Path, expected: Str) -> Result[Unit, Error] {
  if hashing.sha256_file(source)? != expected {
    return Err(SdkError.Invalid(f"{source}: SHA-256 mismatch"))
  }
  Ok()
}

proc require_archive(file: Path, pin: locks.Input, follow_symlinks: Bool) -> Result[Unit, Error] {
  let info = fs.stat(file, follow_symlinks:)?
  guard info.kind == "file" and info.size == pin.size else {
    return Err(SdkError.Invalid(f"{file}: expected a regular archive of the pinned size"))
  }
  Ok()
}

proc snapshot(source: Path, pin: locks.Input, directory: Path) -> Result[Path, Error] {
  require_archive(source, pin, follow_symlinks: true)?
  let archive = directory / pin.name
  let _ = fs.copy_file(source, archive, overwrite: false)?
  require_archive(archive, pin, follow_symlinks: false)?
  verify(archive, pin.sha256)?
  Ok(archive)
}

proc extract_closure(spec: Closure, destination: Path, host: targets.Target, inputs: Pins) -> Result[Installation, Error] {
  let root = path.absolute(destination)?
  if root.exists(follow_symlinks: false)? { return Err(SdkError.Invalid(f"{root}: SDK destination already exists")) }
  let stage = fs.tempdir_in(root.parent())?
  defer { stage.close()? }
  let staging = stage.host_path()?
  let sdk_archive = snapshot(spec.sdk, inputs.sdk, staging)?
  let loader_archive = snapshot(spec.loader, inputs.loader, staging)?
  let llvm_archive = snapshot(spec.llvm, inputs.llvm, staging)?
  let tree = staging / "closure"
  tree.mkdir()?
  let sdk = tree / "sdk"
  let loader_root = tree / "loader"
  let llvm_root = tree / "llvm"
  safe_extract.extract(sdk_archive, sdk)?
  safe_extract.extract(loader_archive, loader_root)?
  safe_extract.extract(llvm_archive, llvm_root)?
  let loader_name = f"ld-musl-{host.machine}.so.1"
  let loader = loader_root / loader_name
  guard fs.stat(loader, follow_symlinks: false)?.kind == "file" else {
    return Err(SdkError.Invalid("extracted SDK loader is not a regular file"))
  }
  verify(loader, inputs.loader_sha256)?
  let llvm_name = inputs.llvm.name.replace(".tar.xz", with: "")
  guard fs.stat(llvm_root / llvm_name, follow_symlinks: false)?.kind == "dir" else {
    return Err(SdkError.Invalid("extracted LLVM root is not a directory"))
  }
  fs.rename_noreplace(tree, root)?
  Ok(Installation(sdk: root / "sdk", loader: root / "loader" / loader_name, llvm: root / "llvm" / llvm_name))
}

## Verify and extract the native closure into a new destination, leaving it absent on failure.
export proc materialize(spec: Closure, root: Path) -> Result[Installation, Error] {
  let host = targets.native_target()?
  let inputs = pins(host, sdk_sources.LOCK)?
  extract_closure(spec, root, host, inputs)
}

proc invoke(loader: Path, program: Path, args: List[Str]) -> Result[Unit, Error] {
  let command = process.command_argv(loader, [loader.display(), program.display()] + args, env: {PATH: ""}, env_clear: true)
  let result = process.capture(command)?
  if !result.status.ok {
    return Err(SdkError.Invalid(f"{program}: {result.stderr.utf8()?}"))
  }
  Ok()
}

## Verify the archives and compile and link one source as a static PIE. Flags are trusted caller input.
export proc compile_static(spec: Closure, source: Path, output: Path, extra_flags: List[Str]) -> Result[Unit, Error] {
  let host = targets.native_target()?
  let inputs = pins(host, sdk_sources.LOCK)?
  let target = f"{host.machine}-linux-musl"
  let temporary = fs.tempdir_in(path.absolute(env.path("TMPDIR", fallback: p"/tmp")?)?)?
  defer { temporary.close()? }
  let root = temporary.host_path()?
  let installation = extract_closure(spec, root / "closure", host, inputs)?
  let sdk = installation.sdk
  let loader = installation.loader
  let llvm = installation.llvm
  let object = fp"{root}/input.o"
  let lib = fp"{sdk}/usr/lib"
  let src = path.absolute(source)?
  let dest = path.absolute(output)?
  invoke(loader, fp"{llvm}/bin/clang-23", extra_flags + [f"--target={target}", f"--sysroot={sdk}", "-nostdinc", "-isystem", f"{llvm}/lib/clang/23/include", "-isystem", f"{sdk}/usr/include", "-fPIE", "-c", src.display(), "-o", object.display()])?
  invoke(loader, fp"{llvm}/bin/ld.lld", ["-static", "-pie", "--no-dynamic-linker", "-z", "relro", "-z", "now", "-o", dest.display(), f"{lib}/rcrt1.o", f"{lib}/crti.o", object.display(), f"{lib}/libc.a", f"{lib}/libclang_rt.builtins-{host.machine}.a", f"{lib}/crtn.o"])
}

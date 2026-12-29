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

type Pins = {sdk: locks.Input, loader: locks.Input, llvm: locks.Input, loader_sha256: Str}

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

## A musl process result; nonzero exits remain status data.
export type MuslOutput = {status: Status, stderr: Bytes, stdout: Bytes}

## Run a caller-verified executable through the pinned loader with explicit libraries and environment.
export proc capture_musl(loader: Path, program: Path, library_dirs: List[Path], arguments: List[Str],
                         environment: Map[Str]) -> Result[MuslOutput, Error] {
  let inputs = pins(targets.native_target()?, sdk_sources.LOCK)?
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
  let inputs = pins(targets.native_target()?, sdk_sources.LOCK)?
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
  verify(spec.sdk, inputs.sdk.sha256)?
  verify(spec.loader, inputs.loader.sha256)?
  verify(spec.llvm, inputs.llvm.sha256)?
  let temporary = fs.tempdir_in(path.absolute(env.path("TMPDIR", fallback: p"/tmp")?)?)?
  defer { temporary.close()? }
  let root = temporary.host_path()?
  let sdk = fp"{root}/sdk"
  let loader_root = fp"{root}/loader"
  let llvm_root = fp"{root}/llvm"
  safe_extract.extract(spec.sdk, sdk)?
  safe_extract.extract(spec.loader, loader_root)?
  safe_extract.extract(spec.llvm, llvm_root)?
  let loader = fp"{loader_root}/ld-musl-{host.machine}.so.1"
  let llvm = llvm_root / inputs.llvm.name.replace(".tar.xz", with: "")
  let object = fp"{root}/input.o"
  let lib = fp"{sdk}/usr/lib"
  let src = path.absolute(source)?
  let dest = path.absolute(output)?
  invoke(loader, fp"{llvm}/bin/clang-23", extra_flags + [f"--target={target}", f"--sysroot={sdk}", "-nostdinc", "-isystem", f"{llvm}/lib/clang/23/include", "-isystem", f"{sdk}/usr/include", "-fPIE", "-c", src.display(), "-o", object.display()])?
  invoke(loader, fp"{llvm}/bin/ld.lld", ["-static", "-pie", "--no-dynamic-linker", "-z", "relro", "-z", "now", "-o", dest.display(), f"{lib}/rcrt1.o", f"{lib}/crti.o", object.display(), f"{lib}/libc.a", f"{lib}/libclang_rt.builtins-{host.machine}.a", f"{lib}/crtn.o"])
}

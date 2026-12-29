##! Compile a static C executable using a verified Laputa SDK closure.

use hashing
use locks
use safe_extract
use targets

## The closure or its compiler invocation is invalid.
export error SdkError = Invalid

## Local archives for the published SDK, matching loader, and compiler.
export type Closure = {sdk: Path, loader: Path, llvm: Path}

const TARGET = "x86_64-unknown-linux-musl"
const SDK_SHA = "bce6a2831c926360ecc8cdde7bc216930207d863c0a2989918ec25a2acc7ab9f"
const LOADER_SHA = "02ba6c068e11c9b152026c7927ef0641dee0eb1320a3eb1d5bf6913d0ff9ebd8"
const LLVM_SHA = "c43f18f143cc17f49814b6c5dda8a1122d17b6bcdff9848b6f77e97b33026dfe"
const LOADER_FILE_SHA = "cd97123d7ef859a60f4587042965d6f11008769809f174d359081593c661328a"

## A musl process result; nonzero exits remain status data.
export type MuslOutput = {status: Status, stderr: Bytes, stdout: Bytes}

## Run a caller-verified executable through the pinned loader with explicit libraries and environment.
export proc capture_musl(loader: Path, program: Path, library_dirs: List[Path], arguments: List[Str],
                         environment: Map[Str]) -> Result[MuslOutput, Error] {
  let host = targets.native_target()?
  if host.triple != TARGET {
    return Err(SdkError.Invalid(f"x86-64 loader cannot execute on {host.triple}"))
  }
  verify(loader, LOADER_FILE_SHA)?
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

proc input(name: Str, sha256: Str, url: Str, size: Int) -> locks.Input {
  locks.Input(name:, version: "", sha256:, urls: [url], size:, role: null, target: null, license: null, purpose: null, extra: {})
}

## Acquire the x86-64 Laputa SDK release and its paired compiler and loader.
export proc acquire(directory: Path) -> Result[Closure, Error] {
  let release = "https://github.com/laputa-systems/laputa/releases/download/sdk-x86_64-linux-musl-64cb803d"
  let sdk_name = "laputa-sdk-x86_64-linux-musl.tar.gz"
  let loader_name = "laputa-loader-x86_64-linux-musl.tar.gz"
  let llvm_name = "clang+llvm-23.1.5-x86_64-linux-musl.tar.xz"
  let llvm_url = "https://github.com/laputa-systems/llvm-prebuilt-musl/releases/download/llvm-musl-23.1.5-dc0d9b9/clang%2Bllvm-23.1.5-x86_64-linux-musl.tar.xz"
  let sdk = locks.fetch_input(input(sdk_name, SDK_SHA, f"{release}/{sdk_name}", 2749330), fp"{directory}/{sdk_name}")?
  let loader = locks.fetch_input(input(loader_name, LOADER_SHA, f"{release}/{loader_name}", 486932), fp"{directory}/{loader_name}")?
  let llvm = locks.fetch_input(input(llvm_name, LLVM_SHA, llvm_url, 100671508), fp"{directory}/{llvm_name}")?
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
  if host.triple != TARGET {
    return Err(SdkError.Invalid(f"x86-64 SDK cannot execute on {host.triple}"))
  }
  verify(spec.sdk, SDK_SHA)?
  verify(spec.loader, LOADER_SHA)?
  verify(spec.llvm, LLVM_SHA)?
  let temporary = fs.tempdir_in(path.absolute(env.path("TMPDIR", fallback: p"/tmp")?)?)?
  defer { temporary.close()? }
  let root = temporary.host_path()?
  let sdk = fp"{root}/sdk"
  let loader_root = fp"{root}/loader"
  let llvm_root = fp"{root}/llvm"
  safe_extract.extract(spec.sdk, sdk)?
  safe_extract.extract(spec.loader, loader_root)?
  safe_extract.extract(spec.llvm, llvm_root)?
  let loader = fp"{loader_root}/ld-musl-x86_64.so.1"
  let llvm = fp"{llvm_root}/clang+llvm-23.1.5-x86_64-linux-musl"
  let object = fp"{root}/input.o"
  let lib = fp"{sdk}/usr/lib"
  let src = path.absolute(source)?
  let dest = path.absolute(output)?
  invoke(loader, fp"{llvm}/bin/clang-23", extra_flags + ["--target=x86_64-linux-musl", f"--sysroot={sdk}", "-nostdinc", "-isystem", f"{llvm}/lib/clang/23/include", "-isystem", f"{sdk}/usr/include", "-fPIE", "-c", src.display(), "-o", object.display()])?
  invoke(loader, fp"{llvm}/bin/ld.lld", ["-static", "-pie", "--no-dynamic-linker", "-z", "relro", "-z", "now", "-o", dest.display(), f"{lib}/rcrt1.o", f"{lib}/crti.o", object.display(), f"{lib}/libc.a", f"{lib}/libclang_rt.builtins-x86_64.a", f"{lib}/crtn.o"])
}

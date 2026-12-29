##! Qualify a pinned Forge backend through the declared musl runtime on x86-64 Linux.

use hashing
use elf_file
use safe_extract
use sdk

proc pinned(file: Path, expected: Str) -> Result[Unit, Error] {
  if hashing.sha256_file(file)? != expected {
    fail f"{file}: SHA-256 mismatch"
  }
  Ok()
}

proc qualify(inputs: Path, output: Path) -> Result[Unit, Error] {
  let closure = sdk.acquire(inputs)?
  let gcc_archive = inputs / "gnu-stubs.tar.gz"
  let rustc_archive = inputs / "rustc.tar.xz"
  let std_archive = inputs / "rust-std.tar.xz"
  let forge_archive = inputs / "forge-0.2.4.nightly20261109-x86_64-unknown-linux-musl.tar.xz"
  pinned(gcc_archive, "c3e19e47526bfd25a119a69d8b38e6d4c9033969d04c0856a3e19e9f71cd94ce")?
  pinned(rustc_archive, "e36cfb908d79b18bbdf389a4a0cdfa76e8681bd9c7780a5c8b674e6b76a0f75d")?
  pinned(std_archive, "365cba2a2125f2209f0489de27cfb6761f7f95a635206257ebfc8466b3d4c6b7")?
  pinned(forge_archive, "c9e6cee1f6fedb6f795a93d63b9c848ca27b13ae906637d5fcd971c0e3078088")?
  let temporary = fs.tempdir_in(path.absolute(env.path("TMPDIR", fallback: p"/tmp")?)?)?
  defer { temporary.close()? }
  let root = temporary.host_path()?
  if !rx"^/[A-Za-z0-9_./+-]+$".matches(root.display()) {
    fail f"unsupported temporary path {root}"
  }
  let loader_root = root / "loader"
  let gcc_root = root / "gcc"
  let toolchain = root / "toolchain"
  let standard = root / "standard"
  let forge = root / "forge"
  safe_extract.extract(closure.loader, loader_root)?
  safe_extract.extract(closure.llvm, root / "llvm")?
  archive.extract(gcc_archive, gcc_root, .Tar, compression: .Gzip)?
  archive.extract(rustc_archive, toolchain, .Tar, compression: .Xz, strip_components: 2)?
  archive.extract(std_archive, standard, .Tar, compression: .Xz, strip_components: 2)?
  let _ = fs.copy_tree(standard / "lib/rustlib/x86_64-unknown-linux-musl/lib",
    toolchain / "lib/rustlib/x86_64-unknown-linux-musl/lib")?
  safe_extract.extract(forge_archive, forge)?
  let loader = loader_root / "ld-musl-x86_64.so.1"
  let gcc = gcc_root / "usr/lib"
  let rustc = toolchain / "bin/rustc"
  let llvm = root / "llvm" / closure.llvm.name.replace(".tar.xz", with: "")
  let lld = llvm / "bin/ld.lld"
  let plugin = forge / "forge-0.2.4.nightly20261109-x86_64-unknown-linux-musl/lib/librustc_codegen_forge.so"
  let shim = root / "sdk-lld-loader"
  shim.write(f"#!/bin/sh\nexec '{loader}' --library-path '{gcc}' '{lld}' \"$@\"\n", mode: 0o755)?
  let source = root / "hello.rs"
  source.write("fn main() { let mut a = 0u64; let mut b = 1u64; for _ in 0..30 { (a, b) = (b, a + b); } println!(\"{} {}\", a, 29); }\n")?
  let destination = path.absolute(output)?
  let environment: Map[Str] = {FORGE_NO_LLVM_FALLBACK: "1"}
  let empty = root / "empty-libraries"
  empty.mkdir()?
  let without_gcc = sdk.capture_musl(loader, rustc, [empty], ["--version"], environment)?
  if without_gcc.status.ok {
    fail "rustc ran without its declared libgcc"
  }
  assert "libgcc_s.so.1" in without_gcc.stderr.utf8()?, "missing libgcc failed for another reason"
  let options = [source.display(), "-O", "-C", f"linker={shim}", "-C", "linker-flavor=ld.lld", "-C", "link-self-contained=yes"]
  let negative = sdk.capture_musl(loader, rustc, [gcc], options + [f"-Zcodegen-backend={root}/missing.so", "-o", f"{root}/missing"], environment)?
  if negative.status.ok or (root / "missing").exists()? {
    fail "missing Forge backend was accepted"
  }
  assert "couldn't load codegen backend" in negative.stderr.utf8()?, "missing backend failed for another reason"
  let result = sdk.capture_musl(loader, rustc, [gcc], options + [f"-Zcodegen-backend={plugin}", "-o", destination.display()], environment)?
  if !result.status.ok {
    fail f"Forge compilation failed: {result.stderr.utf8()?}"
  }
  let header = elf_file.read_header(destination)?
  if header.machine != 62 or elf_file.PT_INTERP in header.program_types or elf_file.dependencies(destination)?.len() != 0 {
    fail "Forge output is not a static x86-64 executable"
  }
  let ran = process.capture(process.command_argv(destination, [destination.display()], env: {PATH: ""}, env_clear: true))?
  if !ran.status.ok or ran.stdout.utf8()? != "832040 29\n" {
    fail "Forge output did not match"
  }
  print "Forge output: 832040 29"
  Ok()
}

cli main(inputs: Path, output: Path) {
  qualify(inputs, output)?
}

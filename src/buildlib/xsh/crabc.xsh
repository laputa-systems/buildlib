##! Acquire a released Crabc sysroot from a consumer's Buildlib sources lock.
use hashing
use locks
use safe_extract
use targets

## The two published Linux archive layouts.
export enum Linkage: Str { Static = "static", Dynamic = "dynamic" }

## Target-specific link inputs measured against the manifest in the locked archive.
export type Provider = {root: Path, target: targets.Target, linkage: Linkage, libc_sha256: Str}

type Manifest = {format: Str, target: Str}
type Files = {files: Map[Str]}
type StaticManifest = {installed: Files}

proc verify(root: Path, target: targets.Target, linkage: Linkage) -> Result[Provider, Error] {
  let triple = target.triple
  let arch = target.machine.replace("_", with: "-")
  let document = json.read(root / "share/crabc/manifest.json")?
  let manifest = document.require(Manifest)?
  guard manifest.target == triple and manifest.format == f"crabc-{arch}-owned-{linkage}-sysroot-v1" else { fail "wrong Crabc target or linkage" }
  let files = if linkage == Static { document.require(StaticManifest)?.installed.files } else { document.require(Files)?.files }
  let libc = if linkage == Static { "usr/lib/libc.a" } else { "usr/lib/libc.so" }
  let startup = if linkage == Static { ["usr/lib/rcrt1.o"] } else {
    ["usr/lib/Scrt1.o", "usr/lib/crabc-dynamic-attach.o", f"lib/ld-crabc-{target.machine}.so.1"]
  }
  for name in [libc, "usr/lib/crti.o", "usr/lib/crtn.o", "usr/lib/libcrabc-builtins.a", @startup] {
    guard fs.stat(root / name, follow_symlinks: false)?.kind == "file" else { fail f"expected regular Crabc input: {name}" }
    guard hashing.sha256_file(root / name)? == files.get(name)? else { fail f"Crabc digest mismatch: {name}" }
  }
  if linkage == Dynamic and target.machine == "aarch64" {
    # Crabc's owned_dynamic_package extractor restores the merged ELF from two regular tar entries.
    let loader = "lib/ld-crabc-aarch64.so.1"
    guard files.get(loader)? == files.get(libc)? else { fail "Crabc loader differs from libc" }
    (root / loader).unlink()?
    fs.link(root / libc, root / loader, follow_symlinks: false)?
  }
  Ok(Provider(root:, target:, linkage:, libc_sha256: files.get(libc)?))
}

## Extract into a fresh directory. The sources lock authenticates the archive before extraction.
export proc acquire(lock: locks.SourcesLock, triple: Str, linkage: Linkage, cache: Path, destination: Path) -> Result[Provider, Error] {
  let target = targets.target_for_triple(triple)?
  if targets.linux_details(target) == null { return Err(targets.TargetError.Unsupported(f"Crabc requires a Linux target: {triple}")) }
  let stem = f"crabc-{linkage}-{triple}"
  let input = locks.find_input(lock, f"{stem}.tar.xz")?
  guard input.target == triple and input.size != null else { fail "wrong Crabc lock target or missing size" }
  let source = locks.fetch_input(input, cache / input.name)?
  let parent = path.absolute(destination)?.parent()
  parent.mkdir(parents: true)?
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let tree = stage.host_path()? / "product"
  safe_extract.extract(source, tree)?
  let provider = verify(if linkage == Static { tree / stem / "sysroot" } else { tree }, target, linkage)?
  tree.rename(to: destination, overwrite: false)?
  Ok({...provider, root: if linkage == Static { destination / stem / "sysroot" } else { destination }})
}

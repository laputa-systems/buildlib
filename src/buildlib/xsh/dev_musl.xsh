##! Assemble a deterministic compiler root from the pinned, locally cached SDK closure.

use hashing
use locks
use sdk
use sdk_sources
use targets

## The three roles in the pinned SDK closure.
export enum Role: Str { Sdk = "sdk", Loader = "loader", Llvm = "llvm" }
## A selected input's immutable identity, independent of its host location.
export type Input = {role: Role, name: Str, version: Str, size: Int, sha256: Str}
## The archive identity and selected inputs of a compiler root.
export type Manifest = {schema: Int, target: Str, inputs: List[Input], archive: Archive}
## The exported tar's content identity.
export type Archive = {name: Str, size: Int, sha256: Str}

proc input(rows: List[locks.Input], target: Str, role: Role) -> Result[locks.Input, Error] {
  let role_name = f"{role}"
  let found = [item for item in rows if item.target == target and item.role == role_name]
  if found.len() != 1 { fail f"expected one {role} input for {target}" }
  let item = found[0]
  if item.size == null or item.name in [".", ".."] or Path(item.name).name() != item.name {
    fail f"invalid {role} input name or size"
  }
  Ok(item)
}

proc identity(item: locks.Input, role: Role) -> Result[Input, Error] {
  guard let size = item.size else { fail f"missing size for {role}" }
  Ok(Input(role:, name: item.name, version: item.version, size:, sha256: item.sha256))
}

# safe_extract materializes directory modes under the host umask and parent setgid.
# The exported root uses accessible, stable directory modes regardless of either.
proc normalize_directories(root: Path) -> Result[Unit, Error] {
  root.chmod(0o755)?
  for entry in fs.walk(root, gitignore: false, hidden: true)? {
    if entry.kind == "dir" { entry.path.chmod(0o755)? }
  }
  Ok()
}

## Export the native compiler root to an absent directory, without downloading inputs.
export proc build(cache: Path, output: Path) -> Result[Manifest, Error] {
  let host = targets.native_target()?
  if targets.linux_details(host) == null { fail "dev-musl requires a native Linux target" }
  let lock = locks.decode_sources(p"sdk_sources.xsh", sdk_sources.LOCK)?
  let sdk_input = input(lock.inputs, host.triple, .Sdk)?
  let loader_input = input(lock.inputs, host.triple, .Loader)?
  let llvm_input = input(lock.inputs, host.triple, .Llvm)?
  let spec = sdk.Closure(sdk: cache / sdk_input.name, loader: cache / loader_input.name, llvm: cache / llvm_input.name)
  let destination = path.absolute(output)?
  if destination.exists(follow_symlinks: false)? { fail f"output already exists: {destination}" }
  let parent = destination.parent()
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let scratch = stage.host_path()?
  let installed = sdk.materialize(spec, scratch / "closure")?
  let root = scratch / "root"
  let laputa = root / "opt/laputa"
  laputa.mkdir()?
  (root / "lib").mkdir()?
  fs.rename_noreplace(installed.sdk, laputa / "sdk")?
  fs.rename_noreplace(installed.llvm, laputa / "llvm")?
  let loader_dir = laputa / "loader"
  loader_dir.mkdir()?
  let loader_name = f"ld-musl-{host.machine}.so.1"
  fs.rename_noreplace(installed.loader, loader_dir / loader_name)?
  (root / "lib" / loader_name).symlink(to: fp"../opt/laputa/loader/{loader_name}")?
  normalize_directories(root)?
  let product = scratch / "product"
  product.mkdir()?
  product.chmod(0o755)?
  let tar = product / "root.tar"
  archive.create(dest: tar, root:, entries: [p"lib", p"opt"], format: .Tar, compression: .Plain)?
  tar.chmod(0o644)?
  let manifest = Manifest(schema: 1, target: host.triple,
    inputs: [identity(sdk_input, .Sdk)?, identity(loader_input, .Loader)?, identity(llvm_input, .Llvm)?],
    archive: Archive(name: "root.tar", size: fs.stat(tar)?.size, sha256: hashing.sha256_file(tar)?))
  let manifest_file = product / "manifest.json"
  manifest_file.write(json.encode(manifest)? + "\n")?
  manifest_file.chmod(0o644)?
  fs.rename_noreplace(product, destination)?
  Ok(manifest)
}

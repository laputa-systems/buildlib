##! Install a revision-bound native kit using Buildlib's verified archive acquisition and safe extraction.
use hashing
use locks
use native_kit
use safe_extract

## A verified installed tree, distinct from its archive receipt.
## Installation is "hit" for a reverified existing tree or "publish" for a fresh tree.
export type InstalledReceipt = {
  path: Path, identity: native_kit.Identity, archive_sha256: Str,
  manifest_sha256: Str, acquisition: Str, installation: Str,
}

type Member = {name: Str, size: Int, sha256: Str, mode: Int}
type Tool = {path: Str, sha256: Str}
type Recipe = {
  source_revision: Str, target: Str, profile: Str, features: Str,
  source_root: Str, target_root: Str, crabc_root: Str, crabc_archive_sha256: Str,
  compiler: Tool, backend: Tool, linker: Tool, compiler_version: Str, sysroot: Str,
  envelope: Str, argv: List[Str], output_name: Str, producer_output_sha256: Str,
  members: List[Member], crabc: List[Member],
}

const MANIFEST = "manifest.json"
const EXECUTABLES = ["bin/native-lex", "bin/xsh", "source/dev/crabc-linker.sh"]
const REQUIRED = [
  "source/experiments/native-lex/program.rs", "source/src/entrypoints/xsh.rs",
  "source/src/entrypoints/owned-help.txt", "source/Cargo.lock", "source/rust-toolchain.toml",
  "source/dev/crabc.lock", "source/.github/tools.lock.json",
]
const MAX_OUTPUT = 2147483648
const MAX_MEMBERS = 65536

proc invalid(message: Str) -> Error {
  native_kit.NativeKitError.Invalid(message)
}

pure name_ok(name: Str) -> Bool {
  let parts = name.split("/")
  !("" in parts or "." in parts or ".." in parts or "\0" in name or "\r" in name or "\n" in name or "\t" in name or "@" in name or "\\" in name)
}

proc archive_members(members: List[safe_extract.Member]) -> Result[Unit, Error] {
  var seen: Map[Bool] = {}
  for row in members {
    if !name_ok(row.name) or row.name in seen {
      return Err(invalid(f"native kit archive has a duplicate or invalid path: {row.name}"))
    }
    seen = seen.set(row.name, true)
    if row.kind != safe_extract.File and row.kind != safe_extract.Directory {
      return Err(invalid(f"native kit archive member is not a regular file or directory: {row.name}"))
    }
  }
  Ok()
}

proc regular(root: Path, name: Str) -> Result[Path, Error] {
  let file = root / name
  if fs.stat(file, follow_symlinks: false)?.kind != "file" or file.resolve()? != file {
    return Err(invalid(f"native kit member is not a canonical regular file: {name}"))
  }
  Ok(file)
}

proc verify_tree(root: Path, receipt: native_kit.ArchiveReceipt) -> Result[Unit, Error] {
  if fs.stat(root, follow_symlinks: false)?.kind != "dir" or root.resolve()? != root {
    return Err(invalid("native kit installation is not a canonical directory"))
  }
  let manifest_path = regular(root, MANIFEST)?
  let manifest_stat = fs.stat(manifest_path, follow_symlinks: false)?
  if manifest_stat.mode.bit_and(0o7777) != 0o644 or hashing.sha256_file(manifest_path)? != receipt.manifest_sha256 {
    return Err(invalid("native kit manifest digest or mode mismatch"))
  }
  let recipe = json.read(manifest_path)?.require(Recipe)?
  let expected = receipt.identity
  if recipe.source_revision != expected.runtime_revision or recipe.target != expected.target or recipe.profile != expected.profile or recipe.envelope != expected.toolchain_envelope {
    return Err(invalid("native kit installed manifest identity mismatch"))
  }
  var wanted: Map[Member] = {}
  var directories: Map[Bool] = {}
  for row in recipe.members {
    if !name_ok(row.name) or row.name == MANIFEST or row.name in wanted or row.size < 0 or !hashing.is_sha256(row.sha256) or (row.mode != 0o644 and row.mode != 0o755) {
      return Err(invalid(f"native kit manifest has an invalid member: {row.name}"))
    }
    wanted = wanted.set(row.name, row)
    let parts = row.name.split("/")
    for length in range(1, parts.len()) {
      directories = directories.set(parts[0..length].join(separator: "/"), true)
    }
  }
  for name in [@EXECUTABLES, @REQUIRED] {
    if name not in wanted {
      return Err(invalid(f"native kit manifest lacks required member: {name}"))
    }
  }
  for name in EXECUTABLES {
    if wanted.get(name)?.mode != 0o755 {
      return Err(invalid(f"native kit manifest has a non-executable tool: {name}"))
    }
  }
  if wanted.get("bin/native-lex")?.sha256 != expected.translator_sha256 {
    return Err(invalid("native kit translator digest mismatch"))
  }
  let prefix = f"{root}/"
  var observed = 0
  for item in fs.walk(root, gitignore: false, hidden: true)? {
    continue when item.path == root
    let shown = item.path.display()
    if !shown.starts_with(prefix) { return Err(invalid("native kit member is outside the installed tree")) }
    let name = shown.byte_slice(prefix.byte_len())
    if item.kind == "dir" {
      if name not in directories or item.path.resolve()? != item.path {
        return Err(invalid(f"native kit has an unexpected directory: {name}"))
      }
      continue
    }
    if name == MANIFEST { continue }
    let file = regular(root, name)?
    if name not in wanted {
      return Err(invalid(f"native kit has an unexpected member: {name}"))
    }
    let row = wanted.get(name)?
    let info = fs.stat(file, follow_symlinks: false)?
    if info.size != row.size or info.mode.bit_and(0o7777) != row.mode or hashing.sha256_file(file)? != row.sha256 {
      return Err(invalid(f"native kit member digest, size or mode mismatch: {name}"))
    }
    observed += 1
  }
  if observed != wanted.len() {
    return Err(invalid("native kit is missing a manifest member"))
  }
  Ok()
}

proc installed(root: Path, receipt: native_kit.ArchiveReceipt, installation: Str) -> Result[InstalledReceipt, Error] {
  verify_tree(root, receipt)?
  Ok(InstalledReceipt(path: root, identity: receipt.identity, archive_sha256: receipt.archive_sha256,
                      manifest_sha256: receipt.manifest_sha256, acquisition: receipt.acquisition, installation:))
}

## Acquire and verify an archive, then verify or atomically publish the complete installed tree.
## Both cache directories must be trusted. A corrupt published tree is refused, never replaced.
## The manifest's external toolchain paths and compiler invocation are the builder's independent
## qualification boundary; this receipt only proves the installed kit and its pinned identity.
export proc acquire_installed(pin: native_kit.Pin, expected: native_kit.Identity, archive_cache: Path, installed_cache: Path,
                              offline: Bool) -> Result[InstalledReceipt, Error] {
  let receipt = native_kit.acquire_archive(pin, expected, archive_cache, offline)?
  installed_cache.mkdir(parents: true)?
  let cache = installed_cache.resolve()?
  let destination = cache / receipt.archive_sha256
  if destination.exists(follow_symlinks: false)? {
    return installed(destination, receipt, "hit")
  }
  let stage = fs.tempdir_in(cache)?
  defer { stage.close()? }
  let scratch = stage.host_path()?
  let snapshot = scratch / "archive"
  # Extraction reads the archive more than once. The verified private copy is not
  # published or shared with another fetcher, and is discarded with the stage.
  fs.install(receipt.path, snapshot, 0o400, overwrite: false)?
  locks.verify_file(snapshot, pin.archive)?
  let tree = scratch / "kit"
  safe_extract.extract(snapshot, tree, accept: archive_members,
                       limits: safe_extract.Limits(output: MAX_OUTPUT, members: MAX_MEMBERS))?
  locks.verify_file(snapshot, pin.archive)?
  verify_tree(tree, receipt)?
  match tree.rename(to: destination, overwrite: false) {
    Ok(_) => installed(destination, receipt, "publish")
    Err(failure) => if destination.exists(follow_symlinks: false)? {
      installed(destination, receipt, "hit")
    } else {
      Err(failure)
    }
  }
}

##! Install locked single-program bare tar.xz releases.

use tool_cache

## Obtain only the response body for a validated release request.
export type Fetch = proc(url: Str, size: Int) -> Result[Bytes, Error]

# On macOS, XSH cannot remove a temporary root that holds a directory without
# search permission (XSH-215); untrusted archives can create one. Remove this
# once the pinned runtime closes such roots itself.
proc searchable(staging: Path) -> Result[Unit, Error] {
  var pending = [staging]
  var cursor = 0
  while cursor < pending.len() {
    let directory = pending[cursor]
    cursor += 1
    directory.chmod(448, follow_symlinks: false)?
    for entry in fs.children(directory)? {
      if entry.kind == "dir" {
        pending += [entry.path]
      }
    }
  }
  Ok()
}

## Return the valid-directory fast path or publish a verified installation.
export proc install(lock: Path, tool: Str, cache: Path, triple: Str, fetch: Fetch) -> Result[Path, Error] {
  let asset = tool_cache.installation_asset(lock, tool, triple)?
  let parent = fp"{cache}/{tool}"
  let final = fp"{parent}/{asset.sha256}"
  if (final.is_symlink() ?? false) or (final.exists()? and !(final.is_dir() ?? false)) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} is not a directory"))
  }
  if final.is_dir() ?? false {
    return Ok(final)
  }
  parent.mkdir(parents: true)?
  let temporary = fs.tempdir_in(parent)?
  let staging = temporary.host_path()?
  defer {
    let closed = temporary.close()
    let released = if closed is Err(_) { searchable(staging) } else { Ok() }
    staging.remove()?
    closed?
    released?
  }
  let source = fp"{staging}/{asset.name}"
  let body = fetch(asset.url, asset.size)?
  if body.len() != asset.size {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: served {body.len()} bytes, pinned {asset.size}"))
  }
  let digest = body.sha256().hex()
  if digest != asset.sha256 {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: served sha256 {digest}, pinned {asset.sha256}"))
  }
  source.write_atomic(body)?
  let tree = fp"{staging}/tree"
  tree.mkdir()?
  archive.extract(source, tree, .Tar, compression: .Xz, collision: .Replace, links: .Refuse, special: .Refuse)?
  let stem = f"{tool}-{triple}"
  let original = fp"{tree}/{stem}"
  let program = fp"{tree}/{tool}"
  if (original.is_file() ?? false) and !(original.is_symlink() ?? false) {
    original.rename(to: program, overwrite: true)?
    program.chmod(493)?
  }
  match fs.rename_noreplace(tree, final) {
    Ok(_) => Ok(final)
    Err(failure) => {
      if (final.is_dir() ?? false) and !(final.is_symlink() ?? false) {
        Ok(final)
      } else {
        Err(failure)
      }
    }
  }
}

## Parse the spike's explicit tool, lock, cache and target invocation.
export proc install_command(arguments: List[Str], fetch: Fetch) -> Result[Path, Error] {
  if arguments.len() != 9 or arguments[0] != "tools" or arguments[1] != "install" or
     arguments[3] != "--lock" or arguments[5] != "--cache" or arguments[7] != "--target" {
    return Err(tool_cache.CacheError.Invalid("usage: tools install TOOL --lock PATH --cache PATH --target TRIPLE"))
  }
  install(Path(arguments[4]), arguments[2], Path(arguments[6]), arguments[8], fetch)
}

##! Install locked single-asset tool releases into buildlib's tool cache.

use tool_cache

## Obtain only the response body for a validated release request.
export type Fetch = proc(url: Str, size: Int) -> Result[Bytes, Error]

proc program_dir(payload: Path, asset: tool_cache.InstallAsset) -> Path {
  let candidate = if asset.bin == "" { payload } else { fp"{payload}/{asset.bin}" }
  if asset.flat_fallback and !(candidate.is_dir() ?? false) { payload } else { candidate }
}

proc published(directory: Path) -> Bool {
  (directory.is_dir() ?? false) and !(directory.is_symlink() ?? false)
}

proc payload_root(tree: Path, tool: Str, asset: tool_cache.InstallAsset) -> Result[Path, Error] {
  return Ok(tree) when asset.prefix == "flat"
  let entries = fs.children(tree)? |> collect()
  if entries.len() != 1 or entries[0].kind != "dir" {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: archive lacks a single top-level directory"))
  }
  Ok(entries[0].path)
}

proc publish_binaries(directory: Path, tool: Str, asset: tool_cache.InstallAsset) -> Result[Unit, Error] {
  return Ok() when asset.layout != "bare" and asset.layout != "bare-static"
  let stem = if asset.name.ends_with(".tar.xz") { asset.name[0..asset.name.count_chars() - 7] } else { asset.name }
  let source = fp"{directory}/{stem}"
  if !(source.is_file() ?? false) or (source.is_symlink() ?? false) {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: missing executable {stem}")) when asset.layout == "bare-static"
    return Ok()
  }
  let program = fp"{directory}/{tool}"
  source.rename(to: program, overwrite: true)?
  program.chmod(493)
}

## Return the valid-directory fast path or publish a verified installation; returns the program directory.
export proc install(lock: Path, tool: Str, cache: Path, triple: Str, fetch: Fetch) -> Result[Path, Error] {
  let asset = tool_cache.installation_asset(lock, tool, triple)?
  let parent = fp"{cache}/{tool}"
  let final = fp"{parent}/{asset.sha256}"
  if (final.is_symlink() ?? false) or (final.exists()? and !(final.is_dir() ?? false)) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} is not a directory"))
  }
  let damaged = final.is_dir() ?? false
  if damaged {
    return Ok(program_dir(final, asset)) when program_dir(final, asset).is_dir() ?? false
  }
  parent.mkdir(parents: true)?
  let temporary = fs.tempdir_in(parent)?
  let staging = temporary.host_path()?
  defer {
    temporary.close()?
  }
  if damaged {
    let aside = fp"{staging}/damaged"
    match final.rename(to: aside, overwrite: false) {
      Ok(_) => {
        if program_dir(aside, asset).is_dir() ?? false {
          aside.rename(to: final, overwrite: false)?
          return Ok(program_dir(final, asset))
        }
      }
      Err(failure) => { return Err(failure) when failure.errno != 2 }
    }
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
  if asset.name.ends_with(".tar.gz") {
    archive.extract(source, tree, .Tar, compression: .Gzip, collision: .Replace, links: .Contained, special: .Refuse)?
  } else {
    archive.extract(source, tree, .Tar, compression: .Xz, collision: .Replace, links: .Contained, special: .Refuse)?
  }
  let payload = payload_root(tree, tool, asset)?
  let programs = program_dir(payload, asset)
  if !published(programs) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: archive has no {asset.bin} directory"))
  }
  publish_binaries(programs, tool, asset)?
  match fs.rename_noreplace(payload, final) {
    Ok(_) => Ok(program_dir(final, asset))
    Err(failure) => {
      return Ok(program_dir(final, asset)) when published(final) and (program_dir(final, asset).is_dir() ?? false)
      return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} appeared during install")) when (final.exists() ?? false) or (final.is_symlink() ?? false)
      Err(failure)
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

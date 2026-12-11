##! Install locked tool releases into buildlib's tool cache.

use tool_cache

## Write a validated release request's response body to `dest`, a new file, reading at most `size + 1` bytes.
export type Fetch = proc(url: Str, size: Int, dest: Path) -> Result[Unit, Error]
type InstallOptions = {lock: Path, cache: Path?, target: Str?, tools: List[Str]}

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

proc walk_link(payload: Path, parts: List[Str], target: Str, depth: Int) -> Result[List[Str]?, Error] {
  return Ok(null) when depth > 40 or target.starts_with("/")
  var current = parts
  for component in target.split("/") {
    if component == "" or component == "." { continue }
    if component == ".." {
      return Ok(null) when current.len() == 0
      current = current[0..current.len() - 1]
      continue
    }
    let candidate = Path(([payload.display()] + current + [component]).join(separator: "/"))
    if candidate.is_symlink() ?? false {
      let reached = walk_link(payload, current, candidate.readlink()?.display(), depth + 1)?
      if let found = reached { current = found } else { return Ok(null) }
    } else {
      current = current + [component]
    }
  }
  Ok(current)
}

proc contain_links(payload: Path, directory: Path, parts: List[Str], tool: Str) -> Result[Unit, Error] {
  let entries = fs.children(directory)? |> collect()
  for entry in entries {
    let name = entry.path.name()
    if entry.kind == "symlink" {
      if walk_link(payload, parts, entry.path.readlink()?.display(), 0)? == null {
        let shown = (parts + [name]).join(separator: "/")
        return Err(tool_cache.CacheError.Invalid(f"{tool}: link {shown} leaves the payload"))
      }
    } else if entry.kind == "dir" {
      contain_links(payload, entry.path, parts + [name], tool)?
    }
  }
  Ok()
}

proc separate_hardlinks(directory: Path, scratch: Path) -> Result[Unit, Error] {
  let entries = fs.children(directory)? |> collect()
  for entry in entries {
    if entry.kind == "dir" {
      separate_hardlinks(entry.path, scratch)?
    } else if entry.kind == "file" {
      let stat = fs.stat(entry.path)?
      if stat.nlink > 1 {
        let copy = fp"{scratch}/copy"
        let _ = fs.copy_file(entry.path, copy, reflink: "never", mode: stat.mode.bit_and(511))?
        copy.chmod(stat.mode.bit_and(511))?
        copy.rename(to: entry.path, overwrite: true)?
      }
    }
  }
  Ok()
}

proc stage_asset(staging: Path, tool: Str, asset: tool_cache.InstallAsset, fetch: Fetch) -> Result[Path, Error] {
  let source = fp"{staging}/{asset.name}"
  fetch(asset.url, asset.size, source)?
  let served = fs.stat(source)?
  if served.kind != "file" or served.size != asset.size {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: served {served.size} bytes, pinned {asset.size}"))
  }
  let digest = hash.sha256(source)?.hex()
  if digest != asset.sha256 {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: served sha256 {digest}, pinned {asset.sha256}"))
  }
  let tree = fp"{staging}/{tool}"
  tree.mkdir()?
  if asset.name.ends_with(".tar.gz") {
    archive.extract(source, tree, .Tar, compression: .Gzip, collision: .Replace, links: .Contained, special: .Refuse)?
  } else {
    archive.extract(source, tree, .Tar, compression: .Xz, collision: .Replace, links: .Contained, special: .Refuse)?
  }
  let separated = fs.tempdir_in(staging)?
  defer {
    separated.close()?
  }
  separate_hardlinks(tree, separated.host_path()?)?
  let payload = payload_root(tree, tool, asset)?
  let programs = program_dir(payload, asset)
  if !published(programs) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: archive has no {asset.bin} directory"))
  }
  publish_binaries(programs, tool, asset)?
  contain_links(payload, payload, [], tool)?
  Ok(payload)
}

proc stage_install(staging: Path, plan: tool_cache.InstallPlan, fetch: Fetch) -> Result[Path, Error] {
  let primary = stage_asset(staging, plan.tool, plan.primary, fetch)?
  guard let engine = plan.engine else { return Ok(primary) }
  let engine_payload = stage_asset(staging, "kache-engine", engine, fetch)?
  let pair = fp"{staging}/pair"
  pair.mkdir()?
  fp"{primary}/kache".rename(to: fp"{pair}/kache", overwrite: false)?
  fp"{engine_payload}/kache-engine".rename(to: fp"{pair}/kache-engine", overwrite: false)?
  for name in plan.primary.programs {
    let executable = fp"{pair}/{name}"
    let stat = fs.stat(executable, follow_symlinks: false)?
    if stat.kind != "file" or !(fs.access(executable, execute: true) ?? false) {
      return Err(tool_cache.CacheError.Invalid(f"{plan.tool}: staged program {name} is not a regular executable"))
    }
  }
  Ok(pair)
}

proc install_one(lock: Path, cache: Path, plan: tool_cache.InstallPlan, fetch: Fetch) -> Result[Path, Error] {
  let tool = plan.tool
  let asset = plan.primary
  let parent = fp"{cache}/{tool}"
  let final = fp"{parent}/{plan.key}"
  if (final.is_symlink() ?? false) or (final.exists()? and !(final.is_dir() ?? false)) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} is not a directory"))
  }
  let damaged = final.is_dir() ?? false
  if damaged {
    if plan.engine != null {
      return tool_cache.cached_program_directory(lock, tool, cache, plan.key)
    }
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
  let payload = stage_install(staging, plan, fetch)?
  match fs.rename_noreplace(payload, final) {
    Ok(_) => Ok(program_dir(final, asset))
    Err(failure) => {
      if plan.engine != null and published(final) {
        return tool_cache.cached_program_directory(lock, tool, cache, plan.key)
      }
      return Ok(program_dir(final, asset)) when published(final) and (program_dir(final, asset).is_dir() ?? false)
      return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} appeared during install")) when (final.exists() ?? false) or (final.is_symlink() ?? false)
      Err(failure)
    }
  }
}

## Install one locked tool and return its program directory.
export proc install(lock: Path, tool: Str, cache: Path, triple: Str, fetch: Fetch) -> Result[Path, Error] {
  let plans = tool_cache.installation_plans(lock, [tool], triple)?
  install_one(lock, cache, plans[0]?, fetch)
}

## Install and report each tool in input order, stopping at the first failure.
export proc install_command(arguments: List[Str], fetch: Fetch) -> Result[Unit, Error] {
  if arguments.len() < 2 or arguments[0] != "tools" or arguments[1] != "install" {
    return Err(tool_cache.CacheError.Invalid("usage: tools install TOOL... --lock PATH [--cache PATH] [--target TRIPLE]"))
  }
  let options: InstallOptions = cli.parse(arguments[2..], {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, "buildlib tools install")?
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let target = if options.target != null { options.target } else { tool_cache.native_target()? }
  guard let triple = target else {
    return Err(tool_cache.CacheError.Invalid("no native tool target; pass --target TRIPLE"))
  }
  let plans = tool_cache.installation_plans(options.lock, options.tools, triple)?
  for plan in plans {
    let directory = install_one(options.lock, cache, plan?, fetch)?
    print $directory
  }
  Ok()
}

##! Install locked tool releases into buildlib's tool cache.

use tool_cache
use http_status
use elf_file
use targets

let MANIFEST: RelPath = p".buildlib-manifest"
let HEADER = "buildlib-manifest 1"
let HEX = "0123456789ABCDEF"
let LIMIT = 16777216
let MAX_ENTRIES = 65536

enum ManifestCheck { Verified, Unverifiable, Failed(Str), Repaired }

pure mode_text(mode: Int) -> Str {
  let bits = mode.bit_and(0o7777)
  f"{bits / 512}{bits / 64 % 8}{bits / 8 % 8}{bits % 8}"
}

proc escape(value: Str) -> Result[Str, Error] {
  if !rx"[\x00-\x20%\x7f]".matches(value) { return Ok(value) }
  var result = value
  if "%" in result { result = result.replace("%", with: "%25") }
  for byte in range(33) {
    let ch = bytes.from_ints([byte])?.utf8()?
    if ch in result {
      result = result.replace(ch, with: "%" + HEX[byte / 16..byte / 16 + 1] + HEX[byte % 16..byte % 16 + 1])
    }
  }
  let delete = bytes.from_ints([127])?.utf8()?
  if delete in result { result = result.replace(delete, with: "%7F") }
  Ok(result)
}

proc unescape(value: Str) -> Result[Str, Error] {
  if !rx"^(?:[^%\x00-\x20\x7f]|%(?:[01][0-9A-F]|20|25|7F))+$".matches(value) {
    return Err(invalid_manifest())
  }
  let parts = value.split("%")
  var result = parts[0]
  for index in range(1, parts.len()) {
    let part = parts[index]
    let high = HEX.find(part[0..1]) ?? 0
    let low = HEX.find(part[1..2]) ?? 0
    result += bytes.pack_be(high * 16 + low, 1)?.utf8()? + part[2..]
  }
  Ok(result)
}

proc write_manifest(root: FsRoot, rows: List[Str]) -> Result[Unit, Error] {
  let text = ([HEADER] + rows + [f"end {rows.len()}", ""]).join(separator: "\n")
  if text.byte_len() > LIMIT {
    return Err(tool_cache.CacheError.Invalid(f"{MANIFEST}: manifest too large"))
  }
  root.write(MANIFEST, text)?
  root.chmod(MANIFEST, 0o644)
}

proc invalid_manifest() -> Error {
  tool_cache.CacheError.Invalid(f"{MANIFEST}: not a buildlib manifest")
}

proc check_row(root: FsRoot, scratch: FsRoot, location: RelPath, parts: List[Str], row: List[Str]) -> Result[Str?, Error] {
  for length in range(1, parts.len()) {
    let parent = Path(parts[0..length].join(separator: "/")).require(RelPath)?
    let kind = match root.stat(parent, follow_symlinks: false) {
      Ok(info) => info.kind
      Err(_) => ""
    }
    return Ok(f"{location}: missing") when kind != "dir"
  }
  let info = match root.stat(location, follow_symlinks: false) {
    Ok(value) => value
    Err(_) => { return Ok(f"{location}: missing") }
  }
  if row[0] == "l" {
    return Ok(f"{location}: not a symlink") when info.kind != "symlink"
    let expected = unescape(row[3])?
    match root.readlink(location) {
      Ok(target) => Ok(if target.bytes() == bytes.from_text(expected) { null } else { f"{location}: link target changed" })
      Err(_) => Ok(f"{location}: unreadable")
    }
  } else {
    return Ok(f"{location}: not a regular file") when info.kind != "file"
    let mode = mode_text(info.mode)
    return Ok(f"{location}: mode {mode}, expected {row[1]}") when mode != row[1]
    return Ok(f"{location}: size {info.size}, expected {row[2]}") when f"{info.size}" != row[2]
    # The bootstrap runtime hashes rooted files through the copy API.
    match fs.root_install_file_sha256(root, location, scratch, p"file", mode: 0o600) {
      Ok(digest) => {
        scratch.remove(p"file")?
        Ok(if digest.hex() == row[3] { null } else { f"{location}: sha256 mismatch" })
      }
      Err(_) => Ok(f"{location}: unreadable")
    }
  }
}

proc check_rows(root: FsRoot, text: Str) -> Result[ManifestCheck, Error] {
  let lines = text.split("\n")
  let count = lines.len() - 3
  if count < 1 or lines[0] != HEADER or lines[count + 1] != f"end {count}" or lines[count + 2] != "" {
    return Err(invalid_manifest())
  }
  let scratch = fs.tempdir()?
  defer { scratch.close()? }
  var paths: Map[Bool] = {}
  var first: Str? = null
  var problems = 0
  for line in lines[1..count + 1] {
    if !rx"^(?:f [0-7]{4} (?:0|[1-9][0-9]*) [0-9a-f]{64}|l - - [^ \n]+) [^ \n]+$".matches(line) {
      return Err(invalid_manifest())
    }
    let row = line.split(" ")
    let name = unescape(row[4])?
    let parts = name.split("/")
    if "" in parts or "." in parts or ".." in parts or name == MANIFEST.display() or name in paths or "\0" in name {
      return Err(invalid_manifest())
    }
    paths = paths.set(name, true)
    if let problem = check_row(root, scratch, Path(name).require(RelPath)?, parts, row)? {
      if problems == 0 { first = problem }
      problems += 1
    }
  }
  if let detail = first {
    let suffix = if problems > 1 { f" (and {problems - 1} more)" } else { "" }
    return Ok(Failed(detail + suffix))
  }
  Ok(Verified)
}

proc read_manifest(root: FsRoot) -> ManifestCheck {
  match root.stat(MANIFEST, follow_symlinks: false) {
    Err(failure) if failure.errno == 2 => {
      return Unverifiable
    }
    else => {}
  }
  let result = match root.read_regular(MANIFEST, max_bytes: LIMIT) {
    Ok(snapshot) => {
      match snapshot.data.utf8() {
        Ok(text) => check_rows(root, text)
        Err(_) => Err(invalid_manifest())
      }
    }
    Err(_) => Err(invalid_manifest())
  }
  match result {
    Ok(report) => report
    Err(_) => Failed(invalid_manifest().message)
  }
}

## Write a validated release request's response body to `dest`, a new file, reading at most `size + 1` bytes.
export type Fetch = proc(url: Str, size: Int, dest: Path) -> Result[Unit, Error]
## Arguments accepted by `tools install`.
export type InstallOptions = {lock: Path, cache: Path?, target: Str?, tools: List[Str]}


## Download a bounded release response to the installer staging directory.
export proc fetch_release(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  match net.download({url: url, dest: dest, max_body_bytes: size, fail_status: true, timeout: 120s,
                      headers: [{name: "User-Agent", value: "laputa-buildlib/0.1"}]}) {
    Ok(_) => Ok()
    Err(NetError.Status {status}) => {
      guard let code = status else { return Err(tool_cache.CacheError.Unavailable("HTTP Error")) }
      Err(tool_cache.CacheError.Unavailable(f"HTTP Error {code}{http_status.suffix(code)}"))
    }
    Err(failure) => Err(failure)
  }
}

proc program_dir(payload: Path, asset: tool_cache.InstallAsset) -> Path {
  let candidate = if asset.bin == "" { payload } else { fp"{payload}/{asset.bin}" }
  if asset.flat_fallback and !(candidate.is_dir() ?? false) { payload } else { candidate }
}

proc payload_root(tree: Path, tool: Str, asset: tool_cache.InstallAsset) -> Result[Path, Error] {
  return Ok(tree) when asset.prefix == tool_cache.Flat
  let entries = fs.children(tree)? |> collect()
  if entries.len() != 1 or entries[0].kind != "dir" {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: archive lacks a single top-level directory"))
  }
  Ok(entries[0].path)
}

proc publish_binaries(directory: Path, tool: Str, asset: tool_cache.InstallAsset) -> Result[Unit, Error] {
  return Ok() when asset.layout != tool_cache.Bare and asset.layout != tool_cache.BareStatic
  let stem = if asset.name.ends_with(".tar.xz") { asset.name[0..asset.name.count_chars() - 7] } else { asset.name }
  let source = fp"{directory}/{stem}"
  if !(source.is_file() ?? false) or (source.is_symlink() ?? false) {
    return Err(tool_cache.CacheError.Invalid(f"{asset.name}: missing executable {stem}")) when asset.layout == tool_cache.BareStatic
    return Ok()
  }
  let program = fp"{directory}/{tool}"
  source.rename(to: program, overwrite: true)?
  program.chmod(493)?
  if tool == "shuck" {
    let alias = fp"{directory}/shellcheck"
    if alias.exists()? or (alias.is_symlink() ?? false) {
      return Err(tool_cache.CacheError.Invalid(f"{asset.name}: archive already has shellcheck"))
    }
    alias.symlink(to: Path(tool))?
  }
  Ok()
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

proc normalize_payload(directory: Path, scratch: Path, directory_mode: Int) -> Result[Unit, Error] {
  let entries = fs.children(directory)? |> collect()
  for entry in entries {
    if entry.kind == "dir" {
      entry.path.chmod(directory_mode)?
      normalize_payload(entry.path, scratch, directory_mode)?
    } else if entry.kind == "file" {
      let stat = fs.stat(entry.path)?
      let original_mode = stat.mode.bit_and(0o777)
      let mode = if original_mode == 0 { 0o644 } else { original_mode }
      if stat.nlink > 1 {
        if original_mode != mode { entry.path.chmod(mode)? }
        let copy = fp"{scratch}/copy"
        let _ = fs.copy_file(entry.path, copy, reflink: "never", mode: mode)?
        copy.chmod(mode)?
        copy.rename(to: entry.path, overwrite: true)?
      } else if original_mode != mode {
        entry.path.chmod(mode)?
      }
    }
  }
  Ok()
}

proc stage_asset(staging: Path, tool: Str, asset: tool_cache.InstallAsset, fetch: Fetch) -> Result[Path, Error] {
  let source = fp"{staging}/{asset.name}"
  let prefix = f"{asset.name}: no URL served the pinned bytes: {asset.name}: {asset.url}"
  match fetch(asset.url, asset.size, source) {
    Ok(_) => {}
    Err(failure) => {
      if let NetError.Other {message} = failure {
        if message == f"response body exceeds {asset.size} bytes" {
          return Err(tool_cache.CacheError.Invalid(f"{prefix} served more than the pinned {asset.size} bytes"))
        }
      }
      return Err(tool_cache.CacheError.Invalid(f"{prefix}: {failure.message}"))
    }
  }
  let served = fs.stat(source)?
  if served.size > asset.size {
    return Err(tool_cache.CacheError.Invalid(f"{prefix} served more than the pinned {asset.size} bytes"))
  }
  if served.kind != "file" or served.size != asset.size {
    return Err(tool_cache.CacheError.Invalid(f"{prefix} served {served.size} bytes, pinned {asset.size}"))
  }
  let digest = hash.sha256(source)?.hex()
  if digest != asset.sha256 {
    return Err(tool_cache.CacheError.Invalid(f"{prefix} served sha256 {digest}, pinned {asset.sha256}"))
  }
  let tree = fp"{staging}/{tool}"
  tree.mkdir()?
  let directory_mode = (fs.stat(tree)?).mode.bit_and(0o2777)
  if asset.name.ends_with(".tar.gz") {
    archive.extract(source, tree, .Tar, compression: .Gzip, collision: .Replace, links: .Contained, special: .Refuse)?
  } else {
    archive.extract(source, tree, .Tar, compression: .Xz, collision: .Replace, links: .Contained, special: .Refuse)?
  }
  let separated = fs.tempdir_in(staging)?
  defer {
    separated.close()?
  }
  normalize_payload(tree, separated.host_path()?, directory_mode)?
  let payload = payload_root(tree, tool, asset)?
  let programs = program_dir(payload, asset)
  if !(programs.is_dir() ?? false) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: archive has no {asset.bin} directory"))
  }
  publish_binaries(programs, tool, asset)?
  contain_links(payload, payload, [], tool)?
  Ok(payload)
}

proc keep_notices(payload: Path, pair: Path, product: Str) -> Result[Unit, Error] {
  return Ok() when (fs.children(payload)? |> collect()).len() == 0
  let licenses = fp"{pair}/share/licenses"
  licenses.mkdir(parents: true)?
  payload.rename(to: fp"{licenses}/{product}", overwrite: false)?
}

proc stage_install(staging: Path, plan: tool_cache.InstallPlan, fetch: Fetch) -> Result[Path, Error] {
  let primary = stage_asset(staging, plan.tool, plan.primary, fetch)?
  guard let engine = plan.engine else { return Ok(primary) }
  let engine_payload = stage_asset(staging, "kache-engine", engine, fetch)?
  let pair = fp"{staging}/pair"
  pair.mkdir()?
  fp"{primary}/kache".rename(to: fp"{pair}/kache", overwrite: false)?
  fp"{engine_payload}/kache-engine".rename(to: fp"{pair}/kache-engine", overwrite: false)?
  keep_notices(primary, pair, "kache")?
  keep_notices(engine_payload, pair, "kache-engine")?
  for name in plan.primary.programs {
    let executable = fp"{pair}/{name}"
    let stat = fs.stat(executable, follow_symlinks: false)?
    if stat.kind != "file" or stat.mode.bit_and(0o111) == 0 {
      return Err(tool_cache.CacheError.Invalid(f"{plan.tool}: staged program {name} is not a regular executable"))
    }
  }
  Ok(pair)
}

proc installed_directory(tool: Str, root: Path) -> Result[Path?, Error] {
  if (root.is_symlink() ?? false) or (root.exists()? and !(root.is_dir() ?? false)) {
    return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {root} is not a directory"))
  }
  match tool_cache.validate_program_directory(tool, root) {
    Ok(directory) => Ok(directory)
    Err(tool_cache.CacheError.Unavailable) => Ok(null)
    Err(failure) => Err(failure)
  }
}

proc require_cache_directory(parent: Path, root: FsRoot) -> Result[Unit, Error] {
  let opened = root.stat(p".")?
  match fs.stat(parent, follow_symlinks: false) {
    Ok(named) if named.kind == "dir" and named.dev == opened.dev and named.ino == opened.ino => Ok()
    else => Err(tool_cache.CacheError.Invalid(f"cache directory {parent} changed during install"))
  }
}

proc copy_payload(source: FsRoot, cache: FsRoot, from: RelPath, max_entries: Int) -> Result[List[Str], Error] {
  let entries = source.children(from, max_entries:)?
  if !entries.enumeration_succeeded {
    return Err(tool_cache.CacheError.Invalid("could not enumerate the staged cache payload"))
  }
  var rows: List[Str] = []
  for child in entries.children {
    if child == MANIFEST {
      return Err(tool_cache.CacheError.Invalid(f"archive already has {MANIFEST}"))
    }
    let info = source.stat(child, follow_symlinks: false)?
    let name = escape(child.bytes().utf8()?)?
    match info.kind {
      "dir" => {
        cache.mkdir(child)?
        rows += copy_payload(source, cache, child, max_entries)?
        cache.chmod(child, info.mode.bit_and(0o7777))?
      }
      "symlink" => {
        let target = source.readlink(child)?
        cache.symlink(target: target, path: child)?
        rows += [f"l - - {escape(target.bytes().utf8()?)?} {name}"]
      }
      "file" => {
        let mode = info.mode.bit_and(0o777)
        let digest = fs.root_install_file_sha256(source, child, cache, child, mode: mode)?
        rows += [f"f {mode_text(mode)} {info.size} {digest.hex()} {name}"]
      }
      else => { return Err(tool_cache.CacheError.Invalid(f"{child}: not a regular file, directory or link")) }
    }
  }
  Ok(rows)
}

proc remove_tree(root: FsRoot, directory: RelPath, max_entries: Int) -> Result[Unit, Error] {
  let named = root.stat(directory, follow_symlinks: false)?
  if named.kind != "dir" {
    return Err(tool_cache.CacheError.Invalid(f"cache stage directory {directory} was replaced"))
  }
  let opened = root.open_root(directory)?
  defer { opened.close()? }
  let info = opened.stat(p".")?
  if info.dev != named.dev or info.ino != named.ino {
    return Err(tool_cache.CacheError.Invalid(f"cache stage directory {directory} was replaced"))
  }
  let mode = info.mode.bit_and(0o7777)
  if mode.bit_and(0o300) != 0o300 {
    opened.chmod(p".", mode.bit_or(0o300))?
  }
  let children = opened.children(p".", max_entries:)?
  if !children.enumeration_succeeded {
    return Err(tool_cache.CacheError.Invalid(f"could not enumerate cache stage {directory}"))
  }
  for child in children.children {
    if (opened.stat(child, follow_symlinks: false)?).kind == "dir" {
      remove_tree(opened, child, max_entries)?
    } else {
      opened.remove(child)?
    }
  }
  root.remove(directory, dir: true)
}

proc warn_stage_cleanup(location: Path, failure: Error) {
  eprint f"buildlib: could not clean cache staging at {location}: {failure.message}"
}

proc discard_stage(root: FsRoot, parent: Path, name: RelPath, max_entries: Int) {
  match remove_tree(root, name, max_entries) {
    Err(failure) => warn_stage_cleanup(fp"{parent}/{name}", failure)
    Ok(_) => {}
  }
}

proc stage_owner_gone(name: Str, host: Str) -> Bool {
  let owner = rx"^\.buildlib-stage-([0-9a-f]{64})-([1-9][0-9]{0,9})-[0-9a-f]{32}$".captures(name)
  if owner.len() != 3 or owner[1] != host { return false }
  let parsed = json.decode(owner[2]) ?? null
  let process_id = parsed.require(Int) ?? 0
  if process_id < 1 or process_id > 2147483647 { return false }
  match process.kill(process_id, signal: "0") {
    Err(failure) => failure.errno == 3
    Ok(_) => false
  }
}

proc reap_stages(root: FsRoot, parent: Path, host: Str, max_entries: Int) -> Result[Unit, Error] {
  let names = root.children(p".", max_entries:)?
  if !names.enumeration_succeeded {
    return Err(tool_cache.CacheError.Invalid("could not enumerate cache stages"))
  }
  let owner = (unix.id()?).euid
  for name in names.children {
    if !stage_owner_gone(name.name(), host) { continue }
    match root.stat(name, follow_symlinks: false) {
      Ok(info) if info.kind == "dir" and info.mode.bit_and(0o777) == 0o700 and info.uid == owner => {
        discard_stage(root, parent, name, max_entries)
      }
      Err(failure) if failure.errno != 2 => warn_stage_cleanup(fp"{parent}/{name}", failure)
      else => {}
    }
  }
  Ok()
}

proc prepare_cache_stage(stage: FsRoot, plan: tool_cache.InstallPlan, fetch: Fetch, max_entries: Int) -> Result[Unit, Error] {
  # net.download only takes ambient paths. Keep its scratch outside the cache until xsh#142.
  let temporary = fs.tempdir()?
  defer { temporary.close()? }
  let payload = stage_install(temporary.host_path()?, plan, fetch)?
  let source = fs.open_root(payload)?
  defer { source.close()? }
  stage.mkdir(p"payload")?
  let destination = stage.open_root(p"payload")?
  defer { destination.close()? }
  let rows = copy_payload(source, destination, p".", max_entries)?
  write_manifest(destination, rows)?
  destination.chmod(p".", (source.stat(p".")?).mode.bit_and(0o7777))
}

type Installation = {directory: Path, published: Bool}

proc check_manifest(parent: FsRoot, key: RelPath) -> Result[ManifestCheck, Error] {
  let entry = parent.open_root(key)?
  defer { entry.close()? }
  Ok(read_manifest(entry))
}

proc verify_one(final: Path, tool: Str) -> Result[ManifestCheck, Error] {
  if let Err(failure) = tool_cache.validate_program_directory(tool, final) {
    return Ok(Failed(failure.message))
  }
  match fs.open_root(final) {
    Ok(entry) => {
      defer { entry.close()? }
      Ok(read_manifest(entry))
    }
    Err(failure) => Ok(Failed(failure.message))
  }
}

proc install_one(cache: Path, plan: tool_cache.InstallPlan, fetch: Fetch, repair: Bool, max_entries: Int = MAX_ENTRIES) -> Result[Installation, Error] {
  let tool = plan.tool
  let parent = fp"{cache}/{tool}"
  let final = fp"{parent}/{plan.key}"
  let key = Path(plan.key).require(RelPath)?
  parent.mkdir(parents: true)?
  let owned = fs.open_root(parent)?
  defer { owned.close()? }
  require_cache_directory(parent, owned)?
  # fs.lock only takes an ambient path. Verify the named directory before and after until xsh#143.
  let publication = fs.lock(parent)?
  defer fs.unlock(publication)
  require_cache_directory(parent, owned)?
  let host = hash.sha256(bytes.from_text(system.hostname()?)).hex()
  match reap_stages(owned, parent, host, max_entries) {
    Err(failure) => warn_stage_cleanup(parent, failure)
    Ok(_) => {}
  }
  if let installed = installed_directory(tool, final)? {
    if !repair or check_manifest(owned, key)? == Verified {
      require_cache_directory(parent, owned)?
      return Ok(Installation(directory: installed, published: false))
    }
  }
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..32]
  let pid = process.current_pid()?
  let name = fp".buildlib-stage-{host}-{pid}-{nonce}".require(RelPath)?
  owned.mkdir(name, mode: 0o700)?
  defer discard_stage(owned, parent, name, max_entries)
  let stage = owned.open_root(name)?
  defer { stage.close()? }
  prepare_cache_stage(stage, plan, fetch, max_entries)?
  require_cache_directory(parent, owned)?
  if let installed = installed_directory(tool, final)? {
    return Ok(Installation(directory: installed, published: false)) when !repair
  }
  match tool_cache.validate_program_directory(tool, fp"{parent}/{name}/payload") {
    Ok(_) => {}
    Err(tool_cache.CacheError.Unavailable) => {
      return Err(tool_cache.CacheError.Invalid(f"{tool}: verified archive lacks a usable declared executable"))
    }
    Err(failure) => { return Err(failure) }
  }
  require_cache_directory(parent, owned)?
  match owned.stat(key, follow_symlinks: false) {
    Ok(info) if info.kind == "dir" => {
      owned.rename(from: key, to: fp"{name}/invalid".require(RelPath)?)?
    }
    Ok(_) => { return Err(tool_cache.CacheError.Invalid(f"{tool}: cache path {final} is not a directory")) }
    Err(failure) if failure.errno != 2 => { return Err(failure) }
    else => {}
  }
  owned.rename(from: fp"{name}/payload".require(RelPath)?, to: key)?
  require_cache_directory(parent, owned)?
  Ok(Installation(directory: program_dir(final, plan.primary), published: true))
}

## Install one locked tool and return its program directory. A payload or cache directory with more
## than `max_entries` entries is refused.
export proc install(
  lock: Path,
  tool: Str,
  cache: Path,
  triple: Str,
  fetch: Fetch,
  max_entries: Int = MAX_ENTRIES,
) -> Result[Path, Error] {
  let plans = tool_cache.installation_plans(lock, [tool], triple)?
  Ok(install_one(cache, plans[0]?, fetch, false, max_entries)?.directory)
}

## Parse install, verify or repair operands, preserving the runtime's usage exit status.
export proc parse_options(arguments: List[Str], action: Str) -> Result[InstallOptions, Error] {
  let options: InstallOptions = cli.parse(arguments, {
    lock: {kind: "Path", required: true},
    cache: {kind: "Path", required: false},
    target: {kind: "Str", required: false},
    tools: {kind: "Str", repeated: true, positional: true, required: true},
  }, f"buildlib tools {action}")?
  Ok(options)
}

## Parse the install command, preserving the runtime's usage exit status.
export proc parse_install(arguments: List[Str]) -> Result[InstallOptions, Error] {
  if arguments.len() < 2 or arguments[0] != "tools" or arguments[1] != "install" {
    return Err(tool_cache.CacheError.Invalid("usage: tools install TOOL... --lock PATH [--cache PATH] [--target TRIPLE]"))
  }
  parse_options(arguments[2..], "install")
}

## Install and report each tool in input order, stopping at the first failure.
export proc install_selected(options: InstallOptions, fetch: Fetch) -> Result[Unit, Error] {
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let plans = tool_cache.installation_plans(options.lock, options.tools, options.target)?
  for plan in plans {
    let directory = install_one(cache, plan?, fetch, false)?.directory
    print $directory
  }
  Ok()
}

## Report each selected entry's integrity, repairing it first when requested.
export proc check_selected(options: InstallOptions, fetch: Fetch, repair: Bool) -> Result[Bool, Error] {
  let cache = if options.cache != null { options.cache } else { tool_cache.default_cache_directory()? }
  let plans = tool_cache.installation_plans(options.lock, options.tools, options.target)?
  var healthy = true
  for selected in plans {
    let plan = selected?
    let final = fp"{cache}/{plan.tool}/{plan.key}"
    let report = if repair {
      let result = install_one(cache, plan, fetch, true)?
      if result.published { Repaired } else { Verified }
    } else {
      verify_one(final, plan.tool)?
    }
    let status = match report {
      Verified => f"verified {final}"
      Repaired => f"repaired {final}"
      Unverifiable => f"unverifiable {final}: no {MANIFEST}"
      Failed(detail) => f"failed {final}: {detail}"
    }
    print f"{plan.tool} {status}"
    healthy = healthy and report in [Verified, Repaired]
  }
  Ok(healthy)
}

## Run install with an explicit fetcher from an embedded invocation.
export proc install_command(arguments: List[Str], fetch: Fetch) -> Result[Unit, Error] {
  install_selected(parse_install(arguments)?, fetch)
}

## Static executable inputs only. The compile triple describes output, never program selection.
export type StaticEnvironment = {lock: Path, cache: Path, tools: List[Str], execution: Str, compile_target: Str}

## Process output with nonzero exit preserved as status data.
export type CapturedTool = {status: Status, stderr: Bytes, stdout: Bytes}

## Execute one declared program offline from a trusted local cache, with a private PATH.
## The host filesystem, network and working directory remain accessible.
export proc capture_static(spec: StaticEnvironment, program: Str, arguments: List[Str]) -> Result[CapturedTool, Error] {
  let host = targets.native_target()?
  guard let linux = targets.linux_details(host) else {
    return Err(tool_cache.CacheError.Invalid(f"static execution requires Linux, host {host.triple}"))
  }
  if host.triple != spec.execution {
    return Err(tool_cache.CacheError.Invalid(f"static execution requires native Linux, host {host.triple}, requested {spec.execution}"))
  }
  let output = targets.target_for_triple(spec.compile_target)?
  if targets.linux_details(output) == null {
    return Err(tool_cache.CacheError.Invalid(f"unsupported compile target {output.triple}"))
  }
  let plans = tool_cache.installation_plans(spec.lock, spec.tools, spec.execution)?
  let cache = path.absolute(spec.cache)?
  let temporary = fs.tempdir_in(path.absolute(env.path("TMPDIR", fallback: p"/tmp")?)?)?
  defer { temporary.close()? }
  let bin = temporary.host_path()?
  if ":" in bin.display() {
    return Err(tool_cache.CacheError.Invalid(f"invalid PATH directory {bin}"))
  }
  var commands: Map[Path] = {}
  for selected in plans {
    let plan = selected?
    let root = fp"{cache}/{plan.tool}/{plan.key}"
    let names = tool_cache.program_names(plan.tool)?
    if names.len() == 0 {
      return Err(tool_cache.CacheError.Invalid(f"{plan.tool}: no executable programs"))
    }
    let directory = tool_cache.validate_program_directory(plan.tool, root)?
    let entry = fs.open_root(root)?
    defer { entry.close()? }
    match read_manifest(entry) {
      Verified => {}
      Failed(reason) => { return Err(tool_cache.CacheError.Invalid(f"{plan.tool}: {reason}")) }
      else => { return Err(tool_cache.CacheError.Invalid(f"{plan.tool}: missing {MANIFEST}")) }
    }
    for name in names {
      if name in commands {
        return Err(tool_cache.CacheError.Invalid(f"duplicate program {name}"))
      }
      let executable = fp"{directory}/{name}"
      let header = elf_file.read_header(executable)?
      if header.machine != linux.elf_machine or elf_file.image_kind(header) not in [elf_file.Executable, elf_file.PieExecutable] or
          elf_file.PT_INTERP in header.program_types or elf_file.dependencies(executable)?.len() != 0 {
        return Err(tool_cache.CacheError.Invalid(f"{executable}: expected static {host.machine} executable"))
      }
      fs.symlink(executable, fp"{bin}/{name}")?
      commands = commands.set(name, executable)
    }
  }
  if program not in commands {
    return Err(tool_cache.CacheError.Invalid(f"undeclared program {program}"))
  }
  let executable = commands.get(program)?
  let command = process.command_argv(executable, [executable.display()] + arguments,
    env: {PATH: bin.display(), BUILDLIB_COMPILE_TARGET: output.triple}, env_clear: true)
  Ok(process.capture(command)?)
}

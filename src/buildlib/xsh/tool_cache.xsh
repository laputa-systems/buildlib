##! Validate tool locks and locate installed payloads without modifying the cache.

type Spec = {repository: Str, layout: Str, prefix: Str, bin: Str, programs: List[Str], flat_fallback: Bool}
type Pin = {name: Str, size: Int, sha256: Str}
type Entry = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[Pin]}
type Lock = {schema: Int, tools: Map[Entry]}
type Identity = {tool: Str, name: Str, size: Int, sha256: Str}

## A missing or unusable tool has a distinct public readiness hint.
export error CacheError = Invalid | Unavailable

## Validated inputs to the single-asset installer and the payload layout it publishes.
export type InstallAsset = {url: Str, name: Str, size: Int, sha256: Str, layout: Str, prefix: Str, bin: Str,
                            flat_fallback: Bool, programs: List[Str]}

## Validated assets and the key of the directory they publish together.
export type InstallPlan = {tool: Str, key: Str, primary: InstallAsset, engine: InstallAsset?}

const TARGETS = ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]
const TOOLS: Map[Spec] = {
  gluon: Spec(repository: "laputa-systems/gluon", layout: "bare", prefix: "flat", bin: "", programs: ["gluon-build", "meson", "ninja"], flat_fallback: false),
  rg: Spec(repository: "laputa-systems/rg", layout: "bare", prefix: "flat", bin: "", programs: ["rg"], flat_fallback: false),
  fd: Spec(repository: "laputa-systems/fd", layout: "bare", prefix: "flat", bin: "", programs: ["fd"], flat_fallback: false),
  jaq: Spec(repository: "laputa-systems/jaq", layout: "bare", prefix: "flat", bin: "", programs: ["jaq"], flat_fallback: false),
  "ast-grep": Spec(repository: "laputa-systems/ast-grep", layout: "bare", prefix: "flat", bin: "", programs: ["ast-grep"], flat_fallback: false),
  bun: Spec(repository: "laputa-systems/bun-build", layout: "std", prefix: "top", bin: "bin", programs: ["bun"], flat_fallback: false),
  kache: Spec(repository: "joshuarli/kache", layout: "bare-static", prefix: "flat", bin: "", programs: ["kache", "kache-engine"], flat_fallback: false),
  "kache-engine": Spec(repository: "joshuarli/kache", layout: "bare-static", prefix: "flat", bin: "", programs: ["kache-engine"], flat_fallback: false),
  git: Spec(repository: "laputa-systems/git-build", layout: "std", prefix: "flat", bin: "bin", programs: ["git"], flat_fallback: true),
  ssh: Spec(repository: "laputa-systems/ssh-build", layout: "std", prefix: "flat", bin: "", programs: ["ssh"], flat_fallback: false),
  oxish: Spec(repository: "laputa-systems/ssh-build", layout: "std", prefix: "flat", bin: "bin", programs: ["oxish"], flat_fallback: false),
  cmake: Spec(repository: "laputa-systems/cmake-build", layout: "std", prefix: "top", bin: "bin", programs: ["cmake"], flat_fallback: false),
  node: Spec(repository: "laputa-systems/node-build", layout: "std", prefix: "top", bin: "bin", programs: ["node"], flat_fallback: false),
  cpython: Spec(repository: "laputa-systems/python-build", layout: "std", prefix: "top", bin: "bin", programs: ["python3"], flat_fallback: false),
  llvm: Spec(repository: "laputa-systems/llvm-prebuilt-musl", layout: "std", prefix: "top", bin: "bin", programs: ["clang"], flat_fallback: false),
  "llvm-dev": Spec(repository: "laputa-systems/llvm-prebuilt-musl", layout: "std", prefix: "top", bin: "bin", programs: ["llvm-config"], flat_fallback: false),
  zig: Spec(repository: "laputa-systems/zig-build", layout: "std", prefix: "top", bin: "bin", programs: ["zig"], flat_fallback: false),
  forge: Spec(repository: "laputa-systems/forge", layout: "std", prefix: "top", bin: "bin", programs: ["forge"], flat_fallback: false),
  "ffmpeg-runtime": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  "ffmpeg-tools": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  "ffmpeg-play-sdk": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "", programs: [], flat_fallback: false),
  "ffmpeg-fixtures": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  mold: Spec(repository: "joshuarli/mold", layout: "mold", prefix: "top", bin: "bin", programs: ["mold"], flat_fallback: false),
}

# These lock entries contribute to keys even while installation is Python-only.
const CACHE_KEY_ONLY_TOOLS: Map[Spec] = {
  gh: Spec(repository: "joshuarli/gh", layout: "bare", prefix: "flat", bin: "", programs: [], flat_fallback: false),
  shuck: Spec(repository: "joshuarli/shck", layout: "bare-static", prefix: "flat", bin: "", programs: [], flat_fallback: false),
}

## List the programs selected by an installed tool.
export proc program_names(tool: Str) -> Result[List[Str], Error] {
  Ok(TOOLS.get(tool)?.programs)
}

## Resolve the native tool target.
export proc native_target() -> Result[Str?, Error] {
  let host = system.uname()?
  match host.sysname {
    "Linux" => match host.machine {
      "x86_64" | "amd64" => Ok("x86_64-unknown-linux-musl")
      "aarch64" | "arm64" => Ok("aarch64-unknown-linux-musl")
      else => Ok(null)
    }
    "Darwin" => if host.machine == "arm64" { Ok("aarch64-apple-darwin") } else { Ok(null) }
    else => Ok(null)
  }
}

proc asset_name(tool: Str, spec: Spec, version: Str, triple: Str) -> Str {
  let suffix = if spec.layout == "bare-static" and triple.ends_with("-linux-musl") { "-static" } else { "" }
  let architecture = if triple == "aarch64-apple-darwin" { "arm64" } else { triple.split("-")[0] }
  match spec.layout {
    "bare" | "bare-static" => f"{tool}-{triple}{suffix}.tar.xz"
    "mold" => f"{tool}-{version}-{architecture}-linux-musl.tar.xz"
    else => f"{tool}-{version}-{triple}.tar.xz"
  }
}

proc read_key_lock(source: Path) -> Result[Any, Error] {
  let resolved = source.resolve()?
  let parent = resolved.parent()
  let root = fs.open_root(parent)?
  defer { root.close()? }
  let text = root.read_regular(resolved.strip_prefix(parent)?, max_bytes: 16777216)?.data.utf8()?
  # XSH folds integral floats into Int. Schema and size require integer tokens.
  let strings = regex.compile("\"(?:[^\"\\\\]|\\\\.)*\"")?
  if rx"[0-9][.eE]".matches(strings.replace(text, with: "")) {
    return Err(CacheError.Invalid("tool lock numbers must be JSON integers"))
  }
  json.decode(text)
}

proc load(source: Path, for_cache_key = false) -> Result[Lock, Error] {
  let value = if for_cache_key { read_key_lock(source)? } else { json.read(source)? }
  let lock = value.require(Lock)?
  let fields = value.require(Map[Any])?
  if lock.schema != 1 or fields.keys() != ["schema", "tools"] {
    return Err(CacheError.Invalid("invalid tool lock schema"))
  }
  let entries = fields.get("tools")?.require(Map[Map[Any]])?
  let valid_digest = regex.compile("^[0-9a-f]{64}$")?
  let valid_version = if for_cache_key { rx"^[A-Za-z0-9][A-Za-z0-9._+-]*$" } else { rx"^[0-9][A-Za-z0-9._+-]*$" }
  for pair in lock.tools {
    let item = pair.value
    if !for_cache_key and pair.key in CACHE_KEY_ONLY_TOOLS {
      return Err(CacheError.Invalid(f"{pair.key}: native install and selection do not support this lock entry; use executor: python"))
    }
    let spec = if pair.key in CACHE_KEY_ONLY_TOOLS {
      CACHE_KEY_ONLY_TOOLS.get(pair.key)?
    } else {
      TOOLS.get(pair.key)?
    }
    let entry = entries.get(pair.key)?
    let bare = spec.layout.starts_with("bare")
    if entry.keys() != ["assets", "product", "repository", "tag", "version"] or
       item.repository != spec.repository or item.product != pair.key or item.tag == "" or item.assets.len() == 0 or
       (if bare { item.version != "" } else { !valid_version.matches(item.version) }) {
      return Err(CacheError.Invalid("invalid tool lock entry"))
    }
    let assets = entry.get("assets")?.require(Map[Map[Any]])?
    for asset in item.assets {
      if asset.key not in TARGETS or assets.get(asset.key)?.keys() != ["name", "sha256", "size"] or
         (asset.value.name != asset_name(pair.key, spec, item.version, asset.key) and
          (for_cache_key or spec.layout != "mold" or
           asset.value.name != asset_name(pair.key, spec, item.version, asset.key).replace(".tar.xz", with: ".tar.gz"))) or
         asset.value.size < 0 or !valid_digest.matches(asset.value.sha256) {
        return Err(CacheError.Invalid("invalid asset pin"))
      }
    }
  }
  Ok(lock)
}

proc shell_quote(value: Str) -> Result[Str, Error] {
  if regex.compile(r"^[A-Za-z0-9_@%+=:,./-]+$")?.matches(value) {
    return Ok(value)
  }
  Ok("'" + value.replace("'", with: "'\"'\"'") + "'")
}

proc entry(lock: Lock, lock_path: Path, tool: Str) -> Result[Entry, Error] {
  if tool not in lock.tools {
    return Err(CacheError.Unavailable(f"{lock_path}: no entry for tool '{tool}'"))
  }
  Ok(lock.tools.get(tool)?)
}

proc pin(item: Entry, triple: Str) -> Result[Pin, Error] {
  if triple not in item.assets {
    return Err(CacheError.Unavailable(f"{item.product} {item.tag}: no asset for target '{triple}'"))
  }
  Ok(item.assets.get(triple)?)
}

proc paired_engine(lock: Lock, lock_path: Path, item: Entry) -> Result[Entry, Error] {
  let engine = entry(lock, lock_path, "kache-engine")?
  if item.tag != engine.tag {
    return Err(CacheError.Unavailable("kache and kache-engine must pin the same release tag"))
  }
  Ok(engine)
}

proc engine_identity(lock: Lock, lock_path: Path, item: Entry, triple: Str) -> Result[Identity, Error] {
  let engine = paired_engine(lock, lock_path, item)?
  let selected = pin(engine, triple)?
  Ok(Identity(tool: "kache-engine", ...selected))
}

proc digest(identities: List[Identity]) -> Result[Str, Error] {
  Ok(hash.sha256(bytes.from_text(json.encode(identities)?)).hex())
}

## Compute the CI cache key for the selected target without opening the tool cache.
export proc cache_key(lock_path: Path, names: List[Str], target: Str?) -> Result[Str, Error] {
  let lock = load(lock_path, for_cache_key: true)?
  let selected_target = if target != null { target } else { native_target()? }
  guard let triple = selected_target else {
    return Err(CacheError.Invalid("no native tool target; pass --target TRIPLE"))
  }
  if triple not in TARGETS {
    return Err(CacheError.Invalid(f"target not supported: {triple}"))
  }
  let identities: List[Identity] = collect {
    for name in names |> sort {
      let item = entry(lock, lock_path, name)?
      let selected = pin(item, triple)?
      yield Identity(tool: name, ...selected)
      if name == "kache" {
        yield engine_identity(lock, lock_path, item, triple)?
      }
    }
  }
  digest(identities)
}

proc url_tag(tag: Str) -> Result[Str, Error] {
  let data = bytes.from_text(tag)
  let hex = "0123456789ABCDEF".split("")
  var offset = 0
  var quoted = ""
  while offset < data.len() {
    let byte = bytes.unpack_be(data.slice(offset, 1), 1)?
    if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or
       (byte >= 48 and byte <= 57) or byte in [45, 46, 47, 95, 126] {
      quoted += data.slice(offset, 1).utf8()?
    } else {
      quoted += "%" + hex[byte / 16] + hex[byte % 16]
    }
    offset += 1
  }
  Ok(quoted)
}

proc install_asset(item: Entry, triple: Str) -> Result[InstallAsset, Error] {
  let spec = TOOLS.get(item.product)?
  let selected = pin(item, triple)?
  Ok(InstallAsset(url: f"https://github.com/{item.repository}/releases/download/{url_tag(item.tag)?}/{selected.name}",
                  layout: spec.layout, prefix: spec.prefix, bin: spec.bin, flat_fallback: spec.flat_fallback,
                  programs: spec.programs, ...selected))
}

## Resolve the release asset for a single-asset tool from its lock.
export proc installation_asset(lock_path: Path, tool: Str, triple: Str) -> Result[InstallAsset, Error] {
  let lock = load(lock_path)?
  let item = entry(lock, lock_path, tool)?
  if tool == "kache" {
    return Err(CacheError.Invalid("kache: installation requires both release assets"))
  }
  install_asset(item, triple)
}

proc install_plan(lock: Lock, lock_path: Path, tool: Str, triple: Str) -> Result[InstallPlan, Error] {
  let item = entry(lock, lock_path, tool)?
  let primary = install_asset(item, triple)?
  if tool != "kache" {
    return Ok(InstallPlan(tool:, key: primary.sha256, primary:, engine: null))
  }
  let engine = install_asset(paired_engine(lock, lock_path, item)?, triple)?
  let key = digest([Identity(tool:, name: primary.name, size: primary.size, sha256: primary.sha256),
                    Identity(tool: "kache-engine", name: engine.name, size: engine.size, sha256: engine.sha256)])?
  Ok(InstallPlan(tool:, key:, primary:, engine:))
}

## Resolve each requested tool against one lock snapshot in input order.
export proc installation_plans(lock_path: Path, names: List[Str], triple: Str) -> Result[List[Result[InstallPlan, Error]], Error] {
  let lock = load(lock_path)?
  if triple not in TARGETS {
    return Err(CacheError.Invalid(f"target not supported: {triple}"))
  }
  Ok([install_plan(lock, lock_path, name, triple) for name in names])
}

proc followed(location: Path, kind: Str) -> Bool {
  match fs.stat(location, follow_symlinks: true) {
    Ok(stat) => stat.kind == kind
    Err(_) => false
  }
}

proc cached(lock: Lock, lock_path: Path, tool: Str, cache: Path, triple: Str) -> Result[Path, Error] {
  let item = entry(lock, lock_path, tool)?
  let selected = pin(item, triple)?
  let key = if tool == "kache" {
    digest([Identity(tool:, ...selected), engine_identity(lock, lock_path, item, triple)?])?
  } else {
    selected.sha256
  }
  cached_program_directory(lock_path, tool, cache, key)
}

## Check a published payload when the installation key is already known.
export proc cached_program_directory(lock_path: Path, tool: Str, cache: Path, key: Str) -> Result[Path, Error] {
  let spec = TOOLS.get(tool)?
  let root = fp"{cache}/{tool}/{key}"
  let candidate = if spec.bin == "" { root } else { fp"{root}/{spec.bin}" }
  let directory = if spec.flat_fallback and !(candidate.is_dir() ?? false) { root } else { candidate }
  if (root.is_symlink() ?? false) or !followed(root, "dir") or !followed(directory, "dir") {
    return Err(CacheError.Unavailable(f"{tool}: locked tool is not installed; run buildlib tools install"))
  }
  let resolved = root.resolve()?
  let recover = f"remove {shell_quote(root.display())?} and run buildlib tools install {shell_quote(tool)?} --lock {shell_quote(lock_path.display())?} --cache {shell_quote(cache.display())?}"
  if !(directory.resolve()?).starts_with(resolved) {
    return Err(CacheError.Unavailable(f"{tool}: locked program directory {directory} escapes {root}; {recover}"))
  }
  for name in spec.programs {
    let program = fp"{directory}/{name}"
    if !followed(program, "file") or !(fs.access(program, execute: true) ?? false) or !(program.resolve()?).starts_with(resolved) {
      return Err(CacheError.Unavailable(f"{tool}: locked executable {program} is missing or not executable; {recover}"))
    }
  }
  Ok(directory)
}

## Locate a locked executable directory without installing or repairing it.
export proc cached_directory(lock_path: Path, tool: Str, cache: Path, triple: Str) -> Result[Path, Error] {
  cached(load(lock_path)?, lock_path, tool, cache, triple)
}

## Locate the default tool cache for this environment.
export proc default_cache_directory() -> Result[Path, Error] {
  let xdg = env.get_or("XDG_CACHE_HOME", "")?
  let home = env.get_or("HOME", "")?
  let cache_home = if xdg != "" { Path(xdg) } else {
    let home_dir = if home != "" { Path(home) } else { (user.current()?).home }
    fp"{home_dir}/.cache"
  }
  Ok(fp"{cache_home}/laputa-tools")
}

## Resolve the ordered PATH prefix using the selected lock and cache roots.
export proc search_path(names: List[Str], lock_path: Path, triple: Str) -> Result[Str, Error] {
  let lock = load(lock_path)?
  let cache = default_cache_directory()?
  var search = ""
  for name in names {
    search += cached(lock, lock_path, name, cache, triple)?.display() + ":"
  }
  Ok(search + env.get_or("PATH", "")?)
}

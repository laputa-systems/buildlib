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
  "ffmpeg-runtime": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  "ffmpeg-tools": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  "ffmpeg-play-sdk": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "", programs: [], flat_fallback: false),
  "ffmpeg-fixtures": Spec(repository: "laputa-systems/ffmpeg-build", layout: "std", prefix: "top", bin: "bin", programs: ["ffmpeg", "ffprobe"], flat_fallback: false),
  mold: Spec(repository: "joshuarli/mold", layout: "mold", prefix: "top", bin: "bin", programs: ["mold"], flat_fallback: false),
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

proc load(source: Path) -> Result[Lock, Error] {
  let value = json.read(source)?
  let lock = value.require(Lock)?
  let fields = value.require(Map[Any])?
  if lock.schema != 1 or fields.keys() != ["schema", "tools"] {
    return Err(CacheError.Invalid("invalid tool lock schema"))
  }
  let entries = fields.get("tools")?.require(Map[Map[Any]])?
  let valid_digest = regex.compile("^[0-9a-f]{64}$")?
  let valid_version = regex.compile("^[0-9][A-Za-z0-9._+-]*$")?
  for pair in lock.tools {
    let item = pair.value
    let spec = TOOLS.get(pair.key)?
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
          (spec.layout != "mold" or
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

## Resolve the release asset for a supported bare tool from its lock.
export proc installation_asset(lock_path: Path, tool: Str, triple: Str) -> Result[InstallAsset, Error] {
  let lock = load(lock_path)?
  let item = entry(lock, lock_path, tool)?
  let spec = TOOLS.get(tool)?
  if tool == "kache" {
    return Err(CacheError.Invalid(f"{tool}: paired release assets are outside the XSH installation subset"))
  }
  let selected = pin(item, triple)?
  Ok(InstallAsset(url: f"https://github.com/{item.repository}/releases/download/{url_tag(item.tag)?}/{selected.name}",
                  layout: spec.layout, prefix: spec.prefix, bin: spec.bin, flat_fallback: spec.flat_fallback,
                  programs: spec.programs, ...selected))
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
  let spec = TOOLS.get(tool)?
  var digest = selected.sha256
  if tool == "kache" {
    let engine = entry(lock, lock_path, "kache-engine")?
    if item.tag != engine.tag {
      return Err(CacheError.Unavailable("kache and kache-engine must pin the same release tag"))
    }
    let other = pin(engine, triple)?
    let identities = [Identity(tool: tool, ...selected), Identity(tool: "kache-engine", ...other)]
    digest = hash.sha256(bytes.from_text(json.encode(identities)?)).hex()
  }
  let root = fp"{cache}/{tool}/{digest}"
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

## Resolve the ordered PATH prefix using the selected lock and cache roots.
export proc search_path(names: List[Str], lock_path: Path, triple: Str) -> Result[Str, Error] {
  let lock = load(lock_path)?
  let xdg = env.get_or("XDG_CACHE_HOME", "")?
  let home = env.get_or("HOME", "")?
  let cache_home = if xdg != "" { Path(xdg) } else {
    let home_dir = if home != "" { Path(home) } else { (user.current()?).home }
    fp"{home_dir}/.cache"
  }
  let cache = fp"{cache_home}/laputa-tools"
  var search = ""
  for name in names {
    search += cached(lock, lock_path, name, cache, triple)?.display() + ":"
  }
  Ok(search + env.get_or("PATH", "")?)
}

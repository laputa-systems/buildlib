##! Validate tool locks and locate installed payloads without modifying the cache.

type Spec = {repository: Str, layout: Str, prefix: Str, bin: Str, programs: List[Str], flat_fallback: Bool}
type Pin = {name: Str, size: Int, sha256: Str}
type Entry = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[Pin]}
type Lock = {schema: Int, tools: Map[Entry]}
type Identity = {tool: Str, name: Str, size: Int, sha256: Str}
type CachedSelection = {tag: Str, version: Str, directory: Path, programs: List[Str]}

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
  gh: Spec(repository: "joshuarli/gh", layout: "bare", prefix: "flat", bin: "", programs: ["gh"], flat_fallback: false),
  shuck: Spec(repository: "joshuarli/shck", layout: "bare-static", prefix: "flat", bin: "", programs: ["shuck", "shellcheck"], flat_fallback: false),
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

## Resolve a command's explicit target or the native target.
export proc command_target(target: Str?) -> Result[Str, Error] {
  if let triple = target {
    if triple not in TARGETS {
      return Err(CacheError.Invalid(f"target not supported: {quoted(triple)} (supported: {listed(TARGETS)})"))
    }
    return Ok(triple)
  }
  guard let triple = native_target()? else {
    let host = system.uname()?
    return Err(CacheError.Invalid(f"no target for host {host.sysname} {host.machine}; supported: {listed(TARGETS)}"))
  }
  Ok(triple)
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

proc read_lock_text(source: Path) -> Result[Str, Error] {
  let resolved = source.resolve()?
  let parent = resolved.parent()
  let root = fs.open_root(parent)?
  defer { root.close()? }
  root.read_regular(resolved.strip_prefix(parent)?, max_bytes: 16777216)?.data.utf8()
}

proc suffix_start(pattern: Regex, prefix: Str, fallback: Int) -> Int {
  let matches = pattern.find(prefix)
  if matches.len() == 0 { fallback } else { matches[0].start }
}

proc character_boundary(data: Bytes, offset: Int) -> Result[Int, Error] {
  var boundary = offset
  while boundary > 0 and boundary < data.len() {
    let byte = bytes.unpack_be(data.slice(boundary, 1), 1)?
    if byte < 128 or byte >= 192 { break }
    boundary -= 1
  }
  Ok(boundary)
}

proc syntax_detail(text: Str, message: Str, offset: Int) -> Result[Str, Error] {
  let data = bytes.from_text(text)
  let boundary = character_boundary(data, offset)?
  let prefix = data.slice(0, boundary).utf8()?
  let kind = if message == "unexpected end of file" {
    # A sentinel makes the decoder disclose which token it expected at EOF.
    match json.decode(text + "?") {
      Err(CodecError.Syntax {message: expected}) => expected
      else => message
    }
  } else { message }
  let rest = data.slice(boundary).utf8()?
  let comma = suffix_start(rx",[ \t\r\n]*$", prefix, offset)
  let problem = match kind {
    "expected map key" => if rest.starts_with("}") and comma < offset {
      {message: "Illegal trailing comma before end of object", offset: comma}
    } else {
      {message: "Expecting property name enclosed in double quotes", offset: offset}
    }
    "expected colon" => {message: "Expecting ':' delimiter", offset: offset}
    "garbage after input" => {message: "Extra data", offset: offset}
    "expected a comma" | "unexpected end of seq" | "unexpected end of map" | "only a single leading 0 is allowed" => {
      {message: "Expecting ',' delimiter", offset: offset}
    }
    "expected a digit" => {
      {message: "Expecting ',' delimiter", offset: suffix_start(rx"\.$", prefix, offset)}
    }
    "expected digit after exponent" => {
      {message: "Expecting ',' delimiter", offset: suffix_start(rx"[eE][+-]?[^\r\n]?$", prefix, offset)}
    }
    "unexpected character in string" => {message: "Invalid control character at", offset: boundary}
    "invalid hex escape" => {
      let escape = rx"\\u[0-9a-fA-F]{0,3}[^0-9a-fA-F]?$"
      {message: "Invalid \\uXXXX escape", offset: suffix_start(escape, prefix, boundary - 1) + 1}
    }
    "invalid escape in string" if message == kind => {
      {message: "Invalid \\escape", offset: suffix_start(rx"\\[^\\]*$", prefix, boundary)}
    }
    "invalid escape in string" | "unexpected end of string" => {
      let strings = regex.compile("\"(?:[^\"\\\\]|\\\\[\\s\\S])*(?:\"|\\\\?$)")?
      let spans = strings.find(prefix)
      let start = if spans.len() == 0 { offset } else { spans[spans.len() - 1].start }
      {message: "Unterminated string starting at", offset: start}
    }
    "expected a value" if rest.starts_with("]") and comma < offset => {
      {message: "Illegal trailing comma before end of array", offset: comma}
    }
    "invalid integer" => {message: "Expecting value", offset: suffix_start(rx"-[^0-9]?$", prefix, offset)}
    "unexpected character" => {
      let prior = if message == "unexpected end of file" or prefix == "" { prefix } else { prefix[0..prefix.count_chars() - 1] }
      let literal = rx"(?:t(?:r(?:u)?)?|f(?:a(?:l(?:s)?)?)?|n(?:u(?:l)?)?)$"
      {message: "Expecting value", offset: suffix_start(literal, prior, offset)}
    }
    "expected a value" | "unexpected comma" | "unexpected colon" | "unexpected end of file" => {
      {message: "Expecting value", offset: offset}
    }
    else => {message: message, offset: offset}
  }
  let before = data.slice(0, problem.offset).utf8()?
  let lines = before.split("\n")
  let column = lines[lines.len() - 1].count_chars() + 1
  Ok(f"{problem.message}: line {lines.len()} column {column} (char {before.count_chars()})")
}

## Decode a JSON document with its path and a character-based syntax diagnostic.
export proc decode_tool_json(source: Path, text: Str) -> Result[Any, Error] {
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(CodecError.Syntax {message, offset}) => {
      let detail = if let location = offset { syntax_detail(text, message, location) ?? message } else { message }
      Err(invalid(source, f"invalid JSON: {detail}"))
    }
    Err(failure) => Err(failure)
  }
}

proc read_lock(source: Path) -> Result[Any, Error] {
  let text = match read_lock_text(source) {
    Ok(value) => value
    Err(failure) => {
      if let errno = failure.errno {
        let message = failure.message.replace(f" (os error {errno})", with: "")
        return Err(invalid(source, f"cannot read: [Errno {errno}] {message}: {quoted(source.display())}"))
      }
      return Err(invalid(source, f"cannot read: {failure.message}"))
    }
  }
  let value = decode_tool_json(source, text)?
  # XSH folds integral floats into Int. Schema and size require integer tokens.
  let strings = regex.compile("\"(?:[^\"\\\\]|\\\\.)*\"")?
  if rx"[0-9][.eE]".matches(strings.replace(text, with: "")) {
    return Err(invalid(source, "tool lock numbers must be JSON integers"))
  }
  Ok(value)
}

proc invalid(source: Path, message: Str) -> Error {
  CacheError.Invalid(f"{source}: {message}")
}

proc quoted(value: Str) -> Str {
  let quote = if "'" in value and !("\"" in value) { "\"" } else { "'" }
  let escaped = value.replace("\\", with: "\\\\").replace("\n", with: "\\n").replace("\r", with: "\\r").replace("\t", with: "\\t")
  quote + escaped.replace(quote, with: "\\" + quote) + quote
}

proc listed(values: List[Str]) -> Str {
  "[" + [quoted(value) for value in values].join(separator: ", ") + "]"
}

proc check_fields(source: Path, where: Str, fields: Map[Any], expected: List[Str]) -> Result[Unit, Error] {
  let missing = [key for key in expected if key not in fields]
  let unexpected = [key for key in fields.keys() if key not in expected]
  var reasons: List[Str] = []
  if missing.len() > 0 { reasons += [f"missing {listed(missing)}"] }
  if unexpected.len() > 0 { reasons += [f"unexpected {listed(unexpected)}"] }
  if reasons.len() > 0 {
    let detail = reasons.join(separator: "; ")
    return Err(invalid(source, f"{where}: {detail}"))
  }
  Ok()
}

proc text_field(source: Path, where: Str, fields: Map[Any], key: Str) -> Result[Str, Error] {
  if let Ok(value) = fields.get(key)?.require(Str) {
    return Ok(value) when value != ""
  }
  Err(invalid(source, f"{where}: {key} must be a nonempty string"))
}

proc read_entry(source: Path, tool: Str, raw: Any) -> Result[Entry, Error] {
  let where = "tools." + tool
  let spec = match TOOLS.get(tool) {
    Ok(value) => value
    Err(_) => { return Err(invalid(source, f"{where}: unknown tool (known: {listed(TOOLS.keys())})")) }
  }
  let fields = match raw.require(Map[Any]) {
    Ok(value) => value
    Err(_) => { return Err(invalid(source, f"{where}: expected an object")) }
  }
  check_fields(source, where, fields, ["assets", "product", "repository", "tag", "version"])?
  let repository = text_field(source, where, fields, "repository")?
  if repository != spec.repository {
    return Err(invalid(source, f"{where}: repository {quoted(repository)} != {quoted(spec.repository)}"))
  }
  let tag = text_field(source, where, fields, "tag")?
  let product = text_field(source, where, fields, "product")?
  if product != tool {
    return Err(invalid(source, f"{where}: product {quoted(product)} != {quoted(tool)}"))
  }
  let version = match fields.get("version")?.require(Str) {
    Ok(value) => value
    Err(_) => { return Err(invalid(source, f"{where}: version must be a string")) }
  }
  let bare = spec.layout.starts_with("bare")
  if bare and version != "" {
    return Err(invalid(source, f"{where}: {tool} is unversioned; version must be empty"))
  }
  if !bare and version == "" {
    return Err(invalid(source, f"{where}: version must be nonempty for {tool}"))
  }
  if !bare and !rx"^[A-Za-z0-9][A-Za-z0-9._+-]*$".matches(version) {
    return Err(invalid(source, f"invalid version for an asset name: {quoted(version)}"))
  }
  let raw_assets = fields.get("assets")?.require(Map[Any]) ?? {}
  if raw_assets.len() == 0 {
    return Err(invalid(source, f"{where}: assets must be a nonempty object"))
  }
  var assets: Map[Pin] = {}
  for asset in raw_assets {
    let location = f"{where}.assets.{asset.key}"
    if asset.key not in TARGETS {
      return Err(invalid(source, f"{location}: unsupported target {quoted(asset.key)}"))
    }
    let pin = match asset.value.require(Map[Any]) {
      Ok(value) => value
      Err(_) => { return Err(invalid(source, f"{location}: expected an object")) }
    }
    check_fields(source, location, pin, ["name", "sha256", "size"])?
    let name = text_field(source, location, pin, "name")?
    let expected = asset_name(tool, spec, version, asset.key)
    if name != expected {
      return Err(invalid(source, f"{location}: name {quoted(name)} != {quoted(expected)}"))
    }
    let size = pin.get("size")?.require(Int) ?? -1
    if size < 0 {
      return Err(invalid(source, f"{location}: size must be a nonnegative integer"))
    }
    let sha256 = pin.get("sha256")?.require(Str) ?? ""
    if !rx"^[0-9a-f]{64}$".matches(sha256) {
      return Err(invalid(source, f"{location}: sha256 must be 64 lowercase hex digits"))
    }
    assets = assets.set(asset.key, Pin(name:, size:, sha256:))
  }
  Ok(Entry(repository:, product:, tag:, version:, assets:))
}

proc load(source: Path) -> Result[Lock, Error] {
  let value = read_lock(source)?
  let fields = match value.require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid(source, "expected a JSON object")) }
  }
  check_fields(source, "lock", fields, ["schema", "tools"])?
  let schema = fields.get("schema")?
  if (schema.require(Int) ?? 0) != 1 {
    let found = match schema {
      text is Str => quoted(text)
      flag is Bool => if flag { "True" } else { "False" }
      null => "None"
      else => json.encode(schema)?
    }
    return Err(invalid(source, f"schema must be 1, found {found}"))
  }
  let entries = match fields.get("tools")?.require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid(source, "tools must be an object")) }
  }
  var tools: Map[Entry] = {}
  for item in entries {
    tools = tools.set(item.key, read_entry(source, item.key, item.value)?)
  }
  Ok(Lock(schema: 1, tools:))
}

proc shell_quote(value: Str) -> Result[Str, Error] {
  if regex.compile(r"^[A-Za-z0-9_@%+=:,./-]+$")?.matches(value) {
    return Ok(value)
  }
  Ok("'" + value.replace("'", with: "'\"'\"'") + "'")
}

proc entry(lock: Lock, lock_path: Path, tool: Str) -> Result[Entry, Error] {
  if tool not in lock.tools {
    return Err(CacheError.Unavailable(f"{lock_path}: no entry for tool {quoted(tool)}"))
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
  let lock = load(lock_path)?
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
  Ok(InstallAsset(url: f"https://github.com/{item.repository}/releases/download/{url_tag(item.tag)?}/{url_tag(selected.name)?}",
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
export proc installation_plans(lock_path: Path, names: List[Str], target: Str?) -> Result[List[Result[InstallPlan, Error]], Error] {
  let lock = load(lock_path)?
  let triple = command_target(target)?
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
  cached_program_directory(lock_path, tool, cache, key, triple)
}

proc cached_program_directory(lock_path: Path, tool: Str, cache: Path, key: Str, triple: Str) -> Result[Path, Error] {
  let root = fp"{cache}/{tool}/{key}"
  match validate_program_directory(tool, root) {
    Ok(directory) => Ok(directory)
    Err(failure) => {
      let action = if (root.is_symlink() ?? false) or ((root.exists() ?? false) and !followed(root, "dir")) {
        f"remove {shell_quote(root.display())?} and run"
      } else { "replace this entry with" }
      let command = f"buildlib tools install {shell_quote(tool)?} --lock {shell_quote(lock_path.display())?} --cache {shell_quote(cache.display())?} --target {triple}"
      Err(CacheError.Unavailable(f"{failure.message}; {action} {command}"))
    }
  }
}

## Check that an entry contains every executable declared for the tool.
export proc validate_program_directory(tool: Str, root: Path) -> Result[Path, Error] {
  let spec = TOOLS.get(tool)?
  let candidate = if spec.bin == "" { root } else { fp"{root}/{spec.bin}" }
  let directory = if spec.flat_fallback and !(candidate.is_dir() ?? false) { root } else { candidate }
  if (root.is_symlink() ?? false) or !followed(root, "dir") {
    return Err(CacheError.Unavailable(f"{tool}: locked tool is not installed at {root}"))
  }
  if !followed(directory, "dir") {
    return Err(CacheError.Unavailable(f"{tool}: locked program directory {directory} is missing from {root}"))
  }
  let resolved = root.resolve()?
  if !(directory.resolve()?).starts_with(resolved) {
    return Err(CacheError.Unavailable(f"{tool}: locked program directory {directory} escapes {root}"))
  }
  for name in spec.programs {
    let program = fp"{directory}/{name}"
    if !followed(program, "file") or !(fs.access(program, execute: true) ?? false) or !(program.resolve()?).starts_with(resolved) {
      return Err(CacheError.Unavailable(f"{tool}: locked executable {program} is missing or not executable in {root}"))
    }
  }
  Ok(directory)
}

## Locate a locked executable directory without installing or repairing it.
export proc cached_directory(lock_path: Path, tool: Str, cache: Path, triple: Str) -> Result[Path, Error] {
  cached(load(lock_path)?, lock_path, tool, cache, triple)
}

proc selection(lock: Lock, lock_path: Path, tool: Str, cache: Path, triple: Str) -> Result[CachedSelection, Error] {
  let item = entry(lock, lock_path, tool)?
  let directory = cached(lock, lock_path, tool, cache, triple)?
  Ok(CachedSelection(tag: item.tag, version: item.version, directory:, programs: program_names(tool)?))
}

## Validate the lock, then inspect each requested tool using the same snapshot.
export proc cached_selections(lock_path: Path, names: List[Str], cache: Path, triple: Str) -> Result[List[Result[CachedSelection, Error]], Error] {
  let lock = load(lock_path)?
  Ok([selection(lock, lock_path, name, cache, triple) for name in names])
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

##! Readers and validators for the pinned-input files build repositories share, and verified downloads.
##!
##! `sources.lock.json`, `release-budgets.json`, and `bootstrap.lock.json` require integer schema version 1.
##! Source input extras, per-target budget values, and the bootstrap object are preserved.

use hashing
use http_status
use lock_text
use targets

## The only schema version the pinned-input files use.
export const SCHEMA_VERSION = 1

## The User-Agent buildlib sends with every request.
export const USER_AGENT = "laputa-buildlib/0.1"

## Alpine's CDN deletes a package revision once a newer one is built. The stuff artifact
## mirror keeps every APK the fleet pins, named by its SHA-256, so a pin whose CDN copy is
## gone still resolves to the same bytes.
export const APK_MIRROR = "https://mirror.17166969.xyz/current/"

const ALPINE_CDNS = ["https://dl-cdn.alpinelinux.org/alpine/", "https://cdn.alpinelinux.org/alpine/"]
const INPUT_KEYS = ["name", "version", "sha256", "url", "urls", "size", "role", "target", "license", "purpose"]

## A lock file is unreadable or violates its schema.
export error LockError = Invalid(path: Path, reason: Str, message: Str)

## No URL served the pinned bytes for an input.
export error FetchError = Unserved

## One pinned upstream input. `urls` lists mirrors that serve identical bytes, in the order to
## try them, and `extra` holds fields the contract does not name.
export type Input = {name: Str, version: Str, sha256: Str, urls: List[Str], size: Int?, role: Str?, target: Str?,
                     license: Str?, purpose: Str?, extra: Map[Any]}

## A validated `sources.lock.json`.
export type SourcesLock = {path: Path, inputs: List[Input]}

## A validated `release-budgets.json`: per-target limits keyed by target triple.
export type ReleaseBudgets = {path: Path, targets: Map[Map[Any]]}

## Write the response body of `url` to `dest`, a new file, giving up past `limit` bytes.
export type Download = proc(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error]

type Document = {path: Path, fields: Map[Any], typed: Map[Any]}

proc invalid(source: Path, reason: Str) -> Error {
  LockError.Invalid(message: f"{source}: {reason}", path: source, reason:)
}

# XSH folds integral floats into Int, so validation reads a copy of the document in which
# every float token is a marked string holding its source text.
const FLOAT_MARK = "\u{1}float:"

proc mark_floats(text: Str) -> Result[Str, Error] {
  let token = regex.compile("\"(?:[^\"\\\\]|\\\\[\\s\\S])*\"|-?[0-9]+(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?")?
  let data = bytes.from_text(text)
  var marked: List[Str] = []
  var copied = 0
  for span in token.find(text) {
    let found = data.slice(span.start, span.end - span.start).utf8()?
    if found.starts_with("\"") or !("." in found or "e" in found or "E" in found) { continue }
    marked += [data.slice(copied, span.start - copied).utf8()?, f"\"\\u0001float:{found}\""]
    copied = span.end
  }
  marked += [data.slice(copied).utf8()?]
  Ok(marked.join(separator: ""))
}

## Render a decoded JSON value the way Python's `repr` renders it.
export proc python_repr(value: Any) -> Result[Str, Error] {
  match value {
    null => Ok("None")
    flag is Bool => Ok(if flag { "True" } else { "False" })
    number is Int => Ok(f"{number}")
    text is Str => Ok(if text.starts_with(FLOAT_MARK) { text.replace(FLOAT_MARK, with: "") } else { targets.quoted(text) })
    items is List[Any] => Ok("[" + [python_repr(item)? for item in items].join(separator: ", ") + "]")
    fields is Map[Any] => {
      var parts: List[Str] = []
      for field in fields {
        parts += [targets.quoted(field.key) + ": " + python_repr(field.value)?]
      }
      Ok("{" + parts.join(separator: ", ") + "}")
    }
    else => Ok(json.encode(value)?)
  }
}

proc read_object(source: Path) -> Result[Document, Error] {
  let text = match lock_text.read_document(source) {
    Ok(value) => value
    Err(lock_text.LockDocumentError.Invalid {reason}) => { return Err(invalid(source, reason)) }
    Err(failure) => { return Err(failure) }
  }
  decode_object(source, text)
}

proc decode_object(source: Path, text: Str) -> Result[Document, Error] {
  let value = match lock_text.decode_json(source, text) {
    Ok(document) => document
    Err(lock_text.LockDocumentError.Invalid {reason}) => { return Err(invalid(source, reason)) }
    Err(failure) => { return Err(failure) }
  }
  let fields = match value.require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid(source, "expected a JSON object")) }
  }
  let typed = json.decode(mark_floats(text)?)?.require(Map[Any])?
  let version = typed.get("schema_version") ?? null
  let supported = match version {
    number is Int => number == SCHEMA_VERSION
    else => false
  }
  if !supported {
    return Err(invalid(source, f"schema_version must be {SCHEMA_VERSION}, found {python_repr(version)?}"))
  }
  Ok(Document(path: source, fields:, typed:))
}

proc required_text(source: Path, where: Str, fields: Map[Any], key: Str) -> Result[Str, Error] {
  match fields.get(key) ?? null {
    text is Str if text != "" and !text.starts_with(FLOAT_MARK) => Ok(text)
    else => Err(invalid(source, f"{where}: {key} must be a nonempty string"))
  }
}

proc optional_text(source: Path, where: Str, fields: Map[Any], key: Str) -> Result[Str?, Error] {
  return Ok(null) when key not in fields
  Ok(required_text(source, where, fields, key)?)
}

pure hextet(digits: Str) -> Bool {
  rx"^[0-9a-fA-F]{1,4}$".matches(digits)
}

pure ipv4(address: Str) -> Bool {
  let parts = address.split(".")
  let octets = [part for part in parts if rx"^(?:0|[1-9][0-9]{0,2})$".matches(part) and (part.parse_int() ?? 256) <= 255]
  parts.len() == 4 and octets.len() == 4
}

pure ipv6(address: Str) -> Bool {
  let zone = address.split("%", maxsplit: 1)
  if zone.len() == 2 and (zone[1] == "" or "%" in zone[1]) { return false }
  var text = zone[0]
  var width = 8
  let tail = text.split(":")
  if tail.len() > 1 and "." in tail[tail.len() - 1] {
    let last = tail[tail.len() - 1]
    if !ipv4(last) { return false }
    text = text[0..text.count_chars() - last.count_chars()] + "0"
    width = 7
  }
  let halves = text.split("::")
  if halves.len() > 2 { return false }
  var count = 0
  for half in halves {
    if half == "" { continue }
    for digits in half.split(":") {
      if !hextet(digits) { return false }
      count += 1
    }
  }
  if halves.len() == 2 { count < width } else { count == width }
}

# The host and port rules `urllib.parse.urlsplit` applies to an https URL.
pure url_problem(url: Str) -> Str? {
  let cleaned = url.replace("\t", with: "").replace("\r", with: "").replace("\n", with: "")
  let rest = cleaned.byte_slice(8)
  var end = rest.byte_len()
  for delimiter in ["/", "?", "#"] {
    let found = rest.find(delimiter)
    if found != null and found < end { end = found }
  }
  let netloc = rest.byte_slice(0, end)
  if "[" in netloc != "]" in netloc { return "Invalid IPv6 URL" }
  let users = netloc.split("@")
  let location = users[users.len() - 1]
  var host = ""
  var port = ""
  if "[" in netloc {
    let opening = location.split("[", maxsplit: 1)
    if opening.len() == 2 {
      if opening[0] != "" { return "Invalid IPv6 URL" }
      let closing = opening[1].split("]", maxsplit: 1)
      host = closing[0]
      let after = if closing.len() == 2 { closing[1] } else { "" }
      if after != "" and !after.starts_with(":") { return "Invalid IPv6 URL" }
      port = if after == "" { "" } else { after.byte_slice(1) }
    } else {
      host = location.split(":", maxsplit: 1)[0]
    }
    if host.starts_with("v") {
      if !rx"^v[a-fA-F0-9]+\..+$".matches(host) { return "IPvFuture address is invalid" }
    } else if ipv4(host) {
      return "An IPv4 address cannot be in brackets"
    } else if !ipv6(host) {
      return f"{targets.quoted(host)} does not appear to be an IPv4 or IPv6 address"
    }
  } else {
    let pieces = location.split(":", maxsplit: 1)
    host = pieces[0]
    port = if pieces.len() == 2 { pieces[1] } else { "" }
  }
  if host == "" { return "missing host" }
  if port != "" {
    if !rx"^[0-9]+$".matches(port) { return f"Port could not be cast to integer value as {targets.quoted(port)}" }
    let number = port.parse_int() ?? 65536
    if number > 65535 { return "Port out of range 0-65535" }
  }
  null
}

proc input_urls(source: Path, where: Str, fields: Map[Any]) -> Result[List[Str], Error] {
  if "url" in fields == "urls" in fields {
    return Err(invalid(source, f"{where}: exactly one of url and urls is required"))
  }
  let raw = if "url" in fields { [fields.get("url")?] } else { fields.get("urls")?.require(List[Any]) ?? [] }
  if raw.len() == 0 {
    return Err(invalid(source, f"{where}: urls must be a nonempty list"))
  }
  var urls: List[Str] = []
  for value in raw {
    let url = match value {
      text is Str if text.starts_with("https://") => text
      else => {
        return Err(invalid(source, f"{where}: every URL must be an https:// string, found {python_repr(value)?}"))
      }
    }
    urls += [url]
    let problem = url_problem(url)
    if problem != null {
      return Err(invalid(source, f"{where}: invalid URL {targets.quoted(url)}: {problem}"))
    }
  }
  if urls.to_set().len() != urls.len() {
    return Err(invalid(source, f"{where}: urls repeat a mirror"))
  }
  Ok(urls)
}

proc read_input(source: Path, index: Int, raw: Any, typed: Any) -> Result[Input, Error] {
  let fields = match typed.require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid(source, f"inputs[{index}]: expected an object")) }
  }
  let where = match fields.get("name") ?? null {
    text is Str if text != "" and !text.starts_with(FLOAT_MARK) => f"input {targets.quoted(text)}"
    else => f"inputs[{index}]"
  }
  let name = required_text(source, where, fields, "name")?
  let sha256 = match fields.get("sha256") ?? null {
    text is Str if hashing.is_sha256(text) => text
    else => { return Err(invalid(source, f"{where}: sha256 must be 64 lowercase hex digits")) }
  }
  var size: Int? = null
  if "size" in fields {
    size = match fields.get("size")? {
      number is Int if number >= 0 => number
      else => { return Err(invalid(source, f"{where}: size must be a nonnegative integer")) }
    }
  }
  let target = optional_text(source, where, fields, "target")?
  var extra: Map[Any] = {}
  for field in raw.require(Map[Any])? {
    if field.key not in INPUT_KEYS {
      extra = extra.set(field.key, field.value)
    }
  }
  let version = required_text(source, where, fields, "version")?
  let urls = input_urls(source, where, fields)?
  let role = optional_text(source, where, fields, "role")?
  let license = optional_text(source, where, fields, "license")?
  let purpose = optional_text(source, where, fields, "purpose")?
  Ok(Input(name:, version:, sha256:, urls:, size:, role:, target:, license:, purpose:, extra:))
}

## Load and validate `sources.lock.json`; input names must be unique.
export proc load_sources(source: Path) -> Result[SourcesLock, Error] {
  source_inputs(read_object(source)?)
}

## Validate a sources lock shipped as text inside a pinned XSH module.
export proc decode_sources(source: Path, text: Str) -> Result[SourcesLock, Error] {
  source_inputs(decode_object(source, text)?)
}

proc source_inputs(document: Document) -> Result[SourcesLock, Error] {
  let source = document.path
  let typed = match (document.typed.get("inputs") ?? null).require(List[Any]) {
    Ok(entries) => entries
    Err(_) => { return Err(invalid(source, "inputs must be a list")) }
  }
  let raw = document.fields.get("inputs")?.require(List[Any])?
  let inputs: List[Input] = collect {
    for index in range(typed.len()) {
      yield read_input(source, index, raw[index], typed[index])?
    }
  }
  var seen: Set[Str] = set.empty()
  for item in inputs {
    if item.name in seen {
      return Err(invalid(source, f"duplicate input {targets.quoted(item.name)}"))
    }
    seen = seen.add(item.name)
  }
  Ok(SourcesLock(path: source, inputs:))
}

## Return the input called `name`.
export proc find_input(lock: SourcesLock, name: Str) -> Result[Input, Error] {
  for item in lock.inputs {
    return Ok(item) when item.name == name
  }
  Err(invalid(lock.path, f"no input named {targets.quoted(name)}"))
}

## Load and validate `release-budgets.json`; every key of `targets` must be a supported triple.
export proc load_budgets(source: Path) -> Result[ReleaseBudgets, Error] {
  let document = read_object(source)?
  let section = match (document.fields.get("targets") ?? null).require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid(source, "targets must be an object")) }
  }
  var limits: Map[Map[Any]] = {}
  for entry in section {
    if entry.key not in targets.TRIPLES {
      return Err(invalid(source, f"targets: unsupported target {targets.quoted(entry.key)}"))
    }
    let budget = match entry.value.require(Map[Any]) {
      Ok(object) => object
      Err(_) => { return Err(invalid(source, f"targets.{entry.key}: expected an object")) }
    }
    limits = limits.set(entry.key, budget)
  }
  Ok(ReleaseBudgets(path: source, targets: limits))
}

## Return the limits recorded for `triple`.
export proc budget_for(budgets: ReleaseBudgets, triple: Str) -> Result[Map[Any], Error] {
  if triple not in budgets.targets {
    return Err(invalid(budgets.path, f"no budget recorded for target {targets.quoted(triple)}"))
  }
  Ok(budgets.targets.get(triple)?)
}

## Load `bootstrap.lock.json`, checking only the schema version; the rest belongs to the repository.
export proc load_bootstrap(source: Path) -> Result[Map[Any], Error] {
  Ok(read_object(source)?.fields)
}

## Fail unless the file at `source` has the input's pinned size and SHA-256.
export proc verify_file(source: Path, item: Input) -> Result[Unit, Error] {
  if (source.is_symlink() ?? false) or !(source.is_file() ?? false) {
    return Err(FetchError.Unserved(f"{item.name}: {source} is not a regular file"))
  }
  let found = hashing.digest_file(source)?
  if let size = item.size {
    if found.size != size {
      return Err(FetchError.Unserved(f"{item.name}: size {found.size} != pinned {size}"))
    }
  }
  if found.sha256 != item.sha256 {
    return Err(FetchError.Unserved(f"{item.name}: sha256 {found.sha256} != pinned {item.sha256}"))
  }
  Ok()
}

## Download over the network, as buildlib's Python client does: up to ten redirects, and
## `timeout` bounding each network step rather than the whole transfer.
export proc download(url: Str, limit: Int?, dest: Path, timeout: Duration) -> Result[Unit, Error] {
  var request = {url: url, dest: dest, fail_status: true, redirects: 10, connect_timeout: timeout,
                 headers_timeout: timeout, body_idle_timeout: timeout,
                 headers: [{name: "User-Agent", value: USER_AGENT}]}
  let outcome = if let bound = limit {
    net.download({...request, max_body_bytes: bound})
  } else {
    net.download(request)
  }
  match outcome {
    Ok(_) => Ok()
    Err(failure) => Err(failure)
  }
}

# XSH reports a body over `max_body_bytes` only as `NetError.Other` with this wording; a
# changed wording falls through to the generic download failure and fails
# test_download_reports_real_http_failures.
pure over_limit(message: Str) -> Bool {
  message.starts_with("response body exceeds")
}

proc attempt(item: Input, url: Str, scratch: Path, timeout: Duration, fetch: Download,
             unsized: Int?) -> Result[Unit, Error] {
  let limit = if let size = item.size { size + 1 } else { unsized }
  match fetch(url, limit, scratch, timeout) {
    Ok(_) => {}
    Err(NetError.Status {status}) => {
      let code = status ?? 0
      return Err(FetchError.Unserved(f"{item.name}: {url}: HTTP Error {code}{http_status.suffix(code)}"))
    }
    Err(NetError.Redirect {message}) => {
      return Err(FetchError.Unserved(f"{item.name}: {url}: invalid URL or redirect: {message}"))
    }
    Err(FetchError.Unserved {message}) => { return Err(FetchError.Unserved(message)) }
    Err(NetError.Other {message}) if over_limit(message) and item.size != null => {
      return Err(FetchError.Unserved(f"{item.name}: {url} served more than the pinned {item.size ?? 0} bytes"))
    }
    Err(failure) => { return Err(FetchError.Unserved(f"{item.name}: {url}: {failure.message}")) }
  }
  let found = hashing.digest_file(scratch)?
  if let size = item.size {
    if found.size > size {
      return Err(FetchError.Unserved(f"{item.name}: {url} served more than the pinned {size} bytes"))
    }
    if found.size != size {
      return Err(FetchError.Unserved(f"{item.name}: {url} served {found.size} bytes, pinned {size}"))
    }
  }
  if found.sha256 != item.sha256 {
    return Err(FetchError.Unserved(f"{item.name}: {url} served sha256 {found.sha256}, pinned {item.sha256}"))
  }
  Ok()
}

pure fallbacks(item: Input, mirror: Str) -> List[Str] {
  let retired = item.urls |> any { |url| url.ends_with(".apk") and (ALPINE_CDNS |> any { |cdn| url.starts_with(cdn) }) }
  if !retired { return [] }
  let mirrored = f"{mirror}sha256-{item.sha256}.apk"
  if mirrored in item.urls { [] } else { [mirrored] }
}

proc publish(item: Input, url: Str, destination: Path, timeout: Duration, fetch: Download,
             unsized: Int?) -> Result[Unit, Error] {
  let parent = destination.parent()
  parent.mkdir(parents: true)?
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..16]
  let scratch = fp"{parent}/.{destination.name()}.{nonce}.part"
  defer scratch.remove(missing_ok: true)
  attempt(item, url, scratch, timeout, fetch, unsized)?
  fs.fsync(scratch)?
  scratch.chmod(0o644)?
  scratch.rename(to: destination, overwrite: true)?
  Ok()
}

## Download an input to `destination` through `fetch`, trying `item.urls` in order. `unsized` is the most
## bytes to accept for an input whose size is not pinned.
export proc fetch_input_with(item: Input, destination: Path, fetch: Download, timeout: Duration = 120s,
                             mirror: Str = APK_MIRROR, unsized: Int? = null) -> Result[Path, Error] {
  if verify_file(destination, item) is Ok(_) {
    return Ok(destination)
  }
  if destination.is_symlink() ?? false {
    return Err(FetchError.Unserved(f"{item.name}: refusing to replace symlink {destination}"))
  }
  var failures: List[Str] = []
  for url in item.urls + fallbacks(item, mirror) {
    match publish(item, url, destination, timeout, fetch, unsized) {
      Ok(_) => { return Ok(destination) }
      Err(FetchError.Unserved {message}) => { failures += [message] }
      Err(failure) => { failures += [f"{item.name}: {url}: {failure.message}"] }
    }
  }
  let listed = failures.join(separator: "; ")
  Err(FetchError.Unserved(f"{item.name}: no URL served the pinned bytes: {listed}"))
}

## Download an input to `destination`, trying `item.urls` in order.
##
## A pinned Alpine APK whose URLs all fail is then fetched from the stuff artifact mirror by
## its SHA-256. The file is published atomically and only when its size and SHA-256 match the
## pin; a destination that already verifies is returned untouched.
export proc fetch_input(item: Input, destination: Path, timeout: Duration = 120s) -> Result[Path, Error] {
  fetch_input_with(item, destination, download, timeout:)
}

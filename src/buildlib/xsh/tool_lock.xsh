##! Generate and update `tools.lock.json` entries from published releases.

use http_status
use lock_text
use locks
use python_json
use targets
use tool_cache

## Fetch one complete HTTP response body.
export type Fetch = proc(url: Str) -> Result[Bytes, Error]

## One locked release asset.
export type Pin = {name: Str, size: Int, sha256: Str}
## The locked release of one tool, as the lock file records it.
export type LockedEntry = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[Pin]}

## Fetch a release file or API document over HTTPS.
export proc fetch_https(url: Str) -> Result[Bytes, Error] {
  let response = net.request({method: "GET", url: url, redirects: 10, fail_status: true, connect_timeout: 120s,
                              headers_timeout: 120s, body_idle_timeout: 120s,
                              headers: [{name: "User-Agent", value: locks.USER_AGENT}]})?
  Ok(response.body)
}

proc request_error(failure: Error) -> Str {
  match failure {
    NetError.Status {status} => {
      let code = status ?? 0
      f"HTTP Error {code}{http_status.suffix(code)}"
    }
    else => failure.message
  }
}

# Percent-encode as Python's `urllib.parse.quote` does with its default safe characters.
proc quoted_path(text: Str) -> Result[Str, Error] {
  let data = bytes.from_text(text)
  let hex = "0123456789ABCDEF".split("")
  var encoded = ""
  for offset in range(data.len()) {
    let byte = data.byte_at(offset) ?? 0
    if (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or (byte >= 48 and byte <= 57) or
       byte in [45, 46, 47, 95, 126] {
      encoded += data.slice(offset, 1).utf8()?
    } else {
      encoded += "%" + hex[byte / 16] + hex[byte % 16]
    }
  }
  Ok(encoded)
}

proc checksums(text: Str, source: Str) -> Result[Map[Str], Error] {
  var lines = text.replace("\r\n", with: "\n").replace("\r", with: "\n").split("\n")
  if lines[lines.len() - 1] == "" {
    lines = lines[0..lines.len() - 1]
  }
  var sums: Map[Str] = {}
  var number = 0
  for line in lines {
    number += 1
    if !rx"^[0-9a-f]{64}  .+$".matches(line) {
      return Err(tool_cache.CacheError.Invalid(f"{source}: line {number}: malformed checksum line {targets.quoted(line)}"))
    }
    let name = line.byte_slice(66)
    if name in sums {
      return Err(tool_cache.CacheError.Invalid(f"{source}: line {number}: duplicate asset {targets.quoted(name)}"))
    }
    sums = sums.set(name, line.byte_slice(0, 64))
  }
  if sums.len() == 0 {
    return Err(tool_cache.CacheError.Invalid(f"{source}: checksum file lists no assets"))
  }
  Ok(sums)
}

# The version `name` carries when it is this tool's asset for `triple`, or null.
proc asset_version(tool: Str, layout: tool_cache.Layout, name: Str, triple: Str) -> Result[Str?, Error] {
  if layout == tool_cache.Bare or layout == tool_cache.BareStatic {
    return Ok(if name == tool_cache.expected_asset(tool, "", triple)? { "" } else { null })
  }
  let pattern = tool_cache.expected_asset(tool, "\n", triple)?.split("\n")
  let head = pattern[0]
  let tails = if layout == tool_cache.Mold { [pattern[1], pattern[1].replace(".tar.xz", with: ".tar.gz")] } else { [pattern[1]] }
  for tail in tails {
    if name.starts_with(head) and name.ends_with(tail) and name.byte_len() > head.byte_len() + tail.byte_len() {
      let version = name.byte_slice(head.byte_len(), name.byte_len() - head.byte_len() - tail.byte_len())
      return Ok(version) when rx"^[0-9][A-Za-z0-9._+-]*$".matches(version)
    }
  }
  Ok(null)
}

proc release_sizes(document: Any) -> Result[Map[Int], Error] {
  var sizes: Map[Int] = {}
  let fields = document.require(Map[Any]) ?? {}
  let assets = if "assets" in fields { fields.get("assets")?.require(List[Any])? } else { [] }
  for item in assets {
    let asset = item.require(Map[Any])?
    if "name" in asset and "size" in asset {
      if let Ok(name) = asset.get("name")?.require(Str) {
        if let Ok(size) = asset.get("size")?.require(Int) {
          sizes = sizes.set(name, size)
        }
      }
    }
  }
  Ok(sizes)
}

## Build the lock entry for `tool` at release `tag` from the release's checksum file.
##
## Every asset the tool table matches for a supported target is pinned with the size the
## GitHub release API reports and the digest the checksum file lists. A release that lacks
## an asset for any target the tool releases is refused, so a lock never records a
## release whose other-platform assets are not uploaded yet.
export proc lock_entry(tool: Str, tag: Str, fetch: Fetch) -> Result[LockedEntry, Error] {
  let rules = tool_cache.release_rules(tool)?
  if tag == "" {
    return Err(tool_cache.CacheError.Unavailable(f"{tool}: tag must be nonempty"))
  }
  let checksum_name = if rules.layout == tool_cache.Mold { "checksums" } else { "SHA256SUMS" }
  let base = quoted_path(f"{rules.repository}/releases/download/{tag}")?
  let sums_url = f"https://github.com/{base}/{quoted_path(checksum_name)?}"
  let sums_text = match fetch(sums_url) {
    Ok(body) => match body.utf8() {
      Ok(text) => text
      Err(failure) => {
        return Err(tool_cache.CacheError.Unavailable(f"{tool}: cannot fetch {sums_url}: {failure.message}"))
      }
    }
    Err(failure) => {
      return Err(tool_cache.CacheError.Unavailable(f"{tool}: cannot fetch {sums_url}: {request_error(failure)}"))
    }
  }
  let sums = checksums(sums_text, sums_url)?
  let api_url = f"https://api.github.com/repos/{rules.repository}/releases/tags/{quoted_path(tag)?}"
  let unreadable = f"{tool}: cannot fetch release API for {rules.repository}@{tag}"
  let document = match fetch(api_url) {
    Ok(body) => match json.decode(body.utf8()?) {
      Ok(value) => value
      Err(failure) => { return Err(tool_cache.CacheError.Unavailable(f"{unreadable}: {failure.message}")) }
    }
    Err(failure) => { return Err(tool_cache.CacheError.Unavailable(f"{unreadable}: {request_error(failure)}")) }
  }
  let sizes = release_sizes(document)?
  var pins: Map[Pin] = {}
  var versions: Set[Str] = set.empty()
  for triple in targets.TRIPLES {
    for asset in sums {
      let version = asset_version(tool, rules.layout, asset.key, triple)?
      if version == null { continue }
      if asset.key not in sizes {
        return Err(tool_cache.CacheError.Unavailable(
          f"{tool}: release API has no size for asset {targets.quoted(asset.key)}"))
      }
      pins = pins.set(triple, Pin(name: asset.key, size: sizes.get(asset.key)?, sha256: asset.value))
      versions = versions.add(version ?? "")
      break
    }
  }
  if pins.len() == 0 {
    return Err(tool_cache.CacheError.Unavailable(f"{tool} {tag}: no assets match the tool table in {checksum_name}"))
  }
  if versions.len() > 1 {
    let found = versions.to_list() |> sort |> collect()
    return Err(tool_cache.CacheError.Unavailable(f"{tool} {tag}: assets disagree on version: {lock_text.listed(found)}"))
  }
  let missing = [triple for triple in rules.triples if triple not in pins]
  if missing.len() > 0 {
    return Err(tool_cache.CacheError.Unavailable(
      f"{tool} {tag}: {checksum_name} lacks assets for targets: {lock_text.listed(missing)}"))
  }
  Ok(LockedEntry(repository: rules.repository, product: tool, tag:, version: versions.to_list()[0], assets: pins))
}

## Add or replace the entry for `tool` in the lock at `destination`, then validate the result.
##
## The existing lock must be valid. The file is written atomically with sorted keys.
export proc write_lock(destination: Path, tool: Str, entry: LockedEntry) -> Result[Unit, Error] {
  var entries: Map[Any] = if destination.exists()? { tool_cache.validated_entries(destination)? } else { {} }
  entries = entries.set(tool, entry)
  let document: Map[Any] = {schema: 1, tools: entries}
  let text = python_json.render(document)? + "\n"
  destination.parent().mkdir(parents: true)?
  let staged = fs.temp_sibling(destination)?
  defer staged.remove(missing_ok: true)
  staged.write(text)?
  fs.fsync(staged)?
  staged.chmod(0o644)?
  staged.rename(to: destination, overwrite: true)?
  let _ = tool_cache.validated_entries(destination)?
  Ok()
}

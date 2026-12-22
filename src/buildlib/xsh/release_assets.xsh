##! Release assets: the per-target manifest, a reproducible `.tar.xz`, and `SHA256SUMS`.

use hashing
use lock_text
use python_json
use targets

## The schema version written to manifests.
export const MANIFEST_SCHEMA_VERSION = 1
## The default checksum file name.
export const CHECKSUMS_NAME = "SHA256SUMS"
## The manifest fields every release carries, in the order they are written.
export const REQUIRED_MANIFEST_FIELDS = ["schema_version", "product", "version", "target", "source_revision",
                                         "sources_lock_sha256"]

## Release assets cannot be built or do not verify.
export error ReleaseError = Invalid

const BLOCK = 512
const RECORD = 10240
const XZ_LEVEL = 6

enum Node { Folder, Alias, Blob, Special }
enum Flag { Reg, Sym, Dir, Pax }
type Entry = {name: Str, location: Path, kind: Node, mode: Int, size: Int}
type Header = {name: Str, mode: Int, size: Int, mtime: Int, typeflag: Flag, linkname: Str}

pure node(kind: Str) -> Node {
  match kind {
    "dir" => Folder
    "symlink" => Alias
    "file" => Blob
    else => Special
  }
}

pure flag_text(flag: Flag) -> Str {
  match flag {
    Reg => "0"
    Sym => "2"
    Dir => "5"
    Pax => "x"
  }
}

# `Path.name()` is lossy, so a name that is not UTF-8 no longer matches the path's own bytes.
pure spelled(location: Path, name: Str) -> Bool {
  match location.bytes().utf8() {
    Ok(_) => true
    Err(_) => {
      let full = location.bytes()
      let leaf = bytes.from_text(name)
      let tail = bytes.concat([bytes.from_text("/"), leaf])
      full == leaf or (full.len() >= tail.len() and full.slice(full.len() - tail.len()) == tail)
    }
  }
}

proc refuse(message: Str) -> Error {
  ReleaseError.Invalid(message)
}

proc stem(product: Str, version: Str, target: Str) -> Result[Str, Error] {
  for part in [{label: "product", value: product}, {label: "version", value: version}] {
    if !rx"^[A-Za-z0-9][A-Za-z0-9._+-]*$".matches(part.value) {
      return Err(refuse(f"invalid {part.label} for an asset name: {targets.quoted(part.value)}"))
    }
  }
  let _ = targets.target_for_triple(target)?
  Ok(f"{product}-{version}-{target}")
}

## The standard archive name, `<product>-<version>-<target>.tar.xz`.
export proc archive_name(product: Str, version: Str, target: Str) -> Result[Str, Error] {
  Ok(f"{stem(product, version, target)?}.tar.xz")
}

## The standard manifest name, `<product>-<version>-<target>.manifest.json`.
export proc manifest_name(product: Str, version: Str, target: Str) -> Result[Str, Error] {
  Ok(f"{stem(product, version, target)?}.manifest.json")
}

## Build a manifest from the required fields and `extra`, which may not redefine them.
##
## `source_revision` is the full commit SHA and `sources_lock_sha256` the digest of
## `sources.lock.json` at that commit. `manifest_text` orders the fields.
export proc build_manifest(product: Str, version: Str, target: Str, source_revision: Str, sources_lock_sha256: Str,
                           extra: Map[Any]) -> Result[Map[Any], Error] {
  let _ = stem(product, version, target)?
  if !rx"^(?:[0-9a-f]{40}|[0-9a-f]{64})$".matches(source_revision) {
    return Err(refuse(f"source_revision must be a full lowercase commit SHA: {targets.quoted(source_revision)}"))
  }
  if !hashing.is_sha256(sources_lock_sha256) {
    return Err(refuse(f"sources_lock_sha256 must be 64 lowercase hex digits: {targets.quoted(sources_lock_sha256)}"))
  }
  let clash = [name for name in extra.keys() if name in REQUIRED_MANIFEST_FIELDS]
  if clash.len() > 0 {
    return Err(refuse(f"extra manifest fields redefine required fields: {lock_text.listed(clash)}"))
  }
  var manifest: Map[Any] = extra
  manifest = manifest.set("schema_version", MANIFEST_SCHEMA_VERSION)
  manifest = manifest.set("product", product)
  manifest = manifest.set("version", version)
  manifest = manifest.set("target", target)
  manifest = manifest.set("source_revision", source_revision)
  manifest = manifest.set("sources_lock_sha256", sources_lock_sha256)
  Ok(manifest)
}

proc required_text(manifest: Map[Any], key: Str) -> Result[Str, Error] {
  match manifest.get(key)? {
    text is Str => Ok(text)
    else => Err(refuse(f"manifest {key} must be a string"))
  }
}

proc checked(manifest: Map[Any]) -> Result[Map[Any], Error] {
  let missing = [key for key in REQUIRED_MANIFEST_FIELDS if key not in manifest]
  if missing.len() > 0 {
    return Err(refuse(f"manifest lacks required fields: {lock_text.listed(missing)}"))
  }
  let supported = match manifest.get("schema_version")? {
    number is Int => number == MANIFEST_SCHEMA_VERSION
    else => false
  }
  if !supported {
    return Err(refuse(f"manifest schema_version must be {MANIFEST_SCHEMA_VERSION}"))
  }
  var extra: Map[Any] = manifest
  for key in REQUIRED_MANIFEST_FIELDS {
    extra = extra.remove(key)
  }
  build_manifest(required_text(manifest, "product")?, required_text(manifest, "version")?,
                 required_text(manifest, "target")?, required_text(manifest, "source_revision")?,
                 required_text(manifest, "sources_lock_sha256")?, extra)
}

## The bytes of a manifest file: indented JSON with the required fields first, every other key
## sorted at every depth, and a trailing newline. Fails when a required field is missing or bad.
export proc manifest_text(manifest: Map[Any]) -> Result[Str, Error] {
  let rebuilt = checked(manifest)?
  let order = REQUIRED_MANIFEST_FIELDS + [key for key in rebuilt.keys() if key not in REQUIRED_MANIFEST_FIELDS]
  Ok(python_json.render_object(rebuilt, order)? + "\n")
}

# Publish `data` under `destination` only once it is complete and on stable storage.
proc publish(staged: Path, destination: Path) -> Result[Unit, Error] {
  fs.fsync(staged)?
  staged.chmod(0o644)?
  staged.rename(to: destination, overwrite: true)?
  Ok()
}

proc publish_text(text: Str, destination: Path) -> Result[Unit, Error] {
  destination.parent().mkdir(parents: true)?
  let staged = fs.temp_sibling(destination)?
  defer staged.remove(missing_ok: true)
  staged.write(text)?
  publish(staged, destination)
}

## Write `manifest` as `<product>-<version>-<target>.manifest.json` in `directory`, atomically.
export proc write_manifest(directory: Path, manifest: Map[Any]) -> Result[Path, Error] {
  let text = manifest_text(manifest)?
  let name = manifest_name(required_text(manifest, "product")?, required_text(manifest, "version")?,
                           required_text(manifest, "target")?)?
  let destination = fp"{directory}/{name}"
  publish_text(text, destination)?
  Ok(destination)
}

proc not_utf8(text: Str) -> Error {
  refuse(f"archive entry name is not UTF-8: {text}")
}

proc tree(root: Path, prefix: Str) -> Result[List[Entry], Error] {
  var found: List[Entry] = []
  let base = if prefix == "" { "" } else { f"{prefix}/" }
  for child in fs.children(root)? {
    let leaf = child.path.name()
    if !spelled(child.path, leaf) { return Err(not_utf8(leaf)) }
    let name = f"{base}{leaf}"
    let status = fs.stat(child.path, follow_symlinks: false)?
    let kind = node(status.kind)
    found += [Entry(name:, location: child.path, kind:, mode: status.mode, size: status.size)]
    if kind == Folder {
      found += tree(child.path, name)?
    }
  }
  Ok(found)
}

# A ustar name field: one byte per character, with `?` for anything outside ASCII.
proc ascii_field(text: Str, width: Int) -> Result[Bytes, Error] {
  let data = bytes.from_text(text)
  var values: List[Int] = []
  var index = 0
  while index < data.len() and values.len() < width {
    let lead = data.byte_at(index) ?? 0
    values += [if lead < 128 { lead } else { 63 }]
    index += if lead < 128 { 1 } else if lead < 224 { 2 } else if lead < 240 { 3 } else { 4 }
  }
  Ok(bytes.concat([bytes.from_ints(values)?, bytes.zero(width - values.len())?]))
}

pure fits_octal(value: Int, width: Int) -> Bool {
  let limit = if width == 7 { 262144 } else if width == 8 { 2097152 } else if width == 12 { 8589934592 } else { 0 }
  value >= 0 and value < limit
}

pure octal_digit_sum(value: Int) -> Int {
  value / 1073741824 % 8 + value / 134217728 % 8 + value / 16777216 % 8 +
    value / 2097152 % 8 + value / 262144 % 8 + value / 32768 % 8 +
    value / 4096 % 8 + value / 512 % 8 + value / 64 % 8 + value / 8 % 8 + value % 8
}

proc octal_field(value: Int, width: Int) -> Result[Bytes, Error] {
  let digits = if width == 7 {
    f"{value / 32768 % 8}{value / 4096 % 8}{value / 512 % 8}{value / 64 % 8}{value / 8 % 8}{value % 8}"
  } else if width == 8 {
    f"{value / 262144 % 8}{value / 32768 % 8}{value / 4096 % 8}{value / 512 % 8}{value / 64 % 8}{value / 8 % 8}{value % 8}"
  } else {
    f"{value / 1073741824 % 8}{value / 134217728 % 8}{value / 16777216 % 8}{value / 2097152 % 8}{value / 262144 % 8}{value / 32768 % 8}{value / 4096 % 8}{value / 512 % 8}{value / 64 % 8}{value / 8 % 8}{value % 8}"
  }
  Ok(bytes.concat([bytes.from_text(digits), bytes.zero(1)?]))
}

pure byte_sum(text: Str) -> Int {
  var total = 0
  for byte in bytes.from_text(text) {
    total += byte
  }
  total
}

# A symlink header whose name and target fit ustar; the common case avoids the
# generic field and PAX checks.
proc symlink_block(name: Str, linkname: Str, mtime: Int) -> Result[Bytes, Error] {
  let nul = bytes.zero(1)?
  let name_field = bytes.concat([bytes.from_text(name), bytes.zero(100 - name.byte_len())?])
  let link_field = bytes.concat([bytes.from_text(linkname), bytes.zero(100 - linkname.byte_len())?])
  let mtime_field = bytes.concat([bytes.from_text(f"{mtime / 1073741824 % 8}{mtime / 134217728 % 8}{mtime / 16777216 % 8}{mtime / 2097152 % 8}{mtime / 262144 % 8}{mtime / 32768 % 8}{mtime / 4096 % 8}{mtime / 512 % 8}{mtime / 64 % 8}{mtime / 8 % 8}{mtime % 8}"), nul])
  let checksum = 256 + byte_sum(name) + 48 * 7 + 21 + 48 * 7 + 48 * 7 + 48 * 11 + 48 * 11 + octal_digit_sum(mtime) + 50 + byte_sum(linkname) + 559 + 96
  let sum_field = bytes.concat([bytes.from_text(f"{checksum / 32768 % 8}{checksum / 4096 % 8}{checksum / 512 % 8}{checksum / 64 % 8}{checksum / 8 % 8}{checksum % 8}"), nul])
  let flag = bytes.from_text("2")
  Ok(bytes.concat([name_field, bytes.from_text("0000777"), nul, bytes.from_text("0000000"), nul, bytes.from_text("0000000"), nul,
                   bytes.from_text("00000000000"), nul, mtime_field, sum_field, bytes.from_text(" "), flag, link_field,
                   bytes.from_text("ustar"), nul, bytes.from_text("00"), bytes.zero(247)?]))
}

pure prefix_sum(data: Bytes) -> Int {
  var total = 0
  for byte in data {
    if byte == 0 { break }
    total += byte
  }
  total
}

proc ustar_block(header: Header) -> Result[Bytes, Error] {
  let name_field = ascii_field(header.name, 100)?
  let mode_field = octal_field(header.mode, 8)?
  let uid_field = octal_field(0, 8)?
  let gid_field = octal_field(0, 8)?
  let size_field = octal_field(header.size, 12)?
  let mtime_field = octal_field(header.mtime, 12)?
  let flag_field = bytes.from_text(flag_text(header.typeflag))
  let link_field = ascii_field(header.linkname, 100)?
  let before = bytes.concat([name_field, mode_field, uid_field, gid_field, size_field, mtime_field])
  let after = bytes.concat([
    flag_field,
    link_field,
    bytes.from_text("ustar"),
    bytes.zero(1)?,
    bytes.from_text("00"),
    bytes.zero(BLOCK - 265)?,
  ])
  let checksum = 256 + prefix_sum(name_field) + 48 * 7 + octal_digit_sum(header.mode) + 48 * 7 + 48 * 7 +
    48 * 11 + octal_digit_sum(header.size) + 48 * 11 + octal_digit_sum(header.mtime) +
    prefix_sum(flag_field) + prefix_sum(link_field) + 559 + 96
  let field = bytes.concat([octal_field(checksum, 7)?, bytes.from_text(" ")])
  Ok(bytes.concat([before, field, after]))
}

proc pax_record(keyword: Str, value: Str) -> Str {
  let base = keyword.byte_len() + value.byte_len() + 3
  var total = 0
  var digits = 0
  loop {
    total = base + f"{digits}".byte_len()
    if total == digits { break }
    digits = total
  }
  f"{total} {keyword}={value}\n"
}

pure padded(size: Int) -> Int {
  (size + BLOCK - 1) / BLOCK * BLOCK
}

pure ascii(text: Str) -> Bool {
  text.byte_len() == text.count_chars()
}

# The header blocks of one member, preceded by a PAX record block for whatever ustar cannot hold.
pure short_ascii(text: Str) -> Bool {
  text.byte_len() <= 100 and text.byte_len() == text.count_chars()
}

proc member_header(header: Header) -> Result[Bytes, Error] {
  if header.typeflag == Sym and header.mtime >= 0 and header.mtime < 8589934592 and short_ascii(header.name) and short_ascii(header.linkname) {
    return symlink_block(header.name, header.linkname, header.mtime)
  }
  var records = ""
  if !ascii(header.name) or header.name.byte_len() > 100 {
    records += pax_record("path", header.name)
  }
  if !ascii(header.linkname) or header.linkname.byte_len() > 100 {
    records += pax_record("linkpath", header.linkname)
  }
  var plain = header
  if !fits_octal(header.size, 12) {
    records += pax_record("size", f"{header.size}")
    plain = Header(name: plain.name, mode: plain.mode, size: 0, mtime: plain.mtime, typeflag: plain.typeflag,
                   linkname: plain.linkname)
  }
  if !fits_octal(header.mtime, 12) {
    records += pax_record("mtime", f"{header.mtime}")
    plain = Header(name: plain.name, mode: plain.mode, size: plain.size, mtime: 0, typeflag: plain.typeflag,
                   linkname: plain.linkname)
  }
  if records == "" {
    return ustar_block(plain)
  }
  let payload = bytes.from_text(records)
  let extended = Header(name: "././@PaxHeader", mode: 0, size: payload.len(), mtime: 0, typeflag: Pax, linkname: "")
  Ok(bytes.concat([
    ustar_block(extended)?,
    payload,
    bytes.zero(padded(payload.len()) - payload.len())?,
    ustar_block(plain)?,
  ]))
}

proc member(entry: Entry, mtime: Int) -> Result[Header, Error] {
  match entry.kind {
    Folder => Ok(Header(name: entry.name + "/", mode: 0o755, size: 0, mtime:, typeflag: Dir, linkname: ""))
    Alias => {
      let target = entry.location.readlink()?
      let linkname = match target.bytes().utf8() {
        Ok(text) => text
        Err(_) => { return Err(not_utf8(target.display())) }
      }
      Ok(Header(name: entry.name, mode: 0o777, size: 0, mtime:, typeflag: Sym, linkname:))
    }
    Blob => {
      let mode = if entry.mode.bit_and(0o111) != 0 { 0o755 } else { 0o644 }
      Ok(Header(name: entry.name, mode:, size: entry.size, mtime:, typeflag: Reg, linkname: ""))
    }
    Special => Err(refuse(f"unsupported file type in archive tree: {entry.location}"))
  }
}

# Write the members as a PAX tar. Untouched ranges stay zero, which supplies the block padding
# and the end-of-archive records.
proc write_tar(entries: List[Entry], mtime: Int, destination: Path) -> Result[Unit, Error] {
  destination.write("")?
  var offset = 0
  for entry in entries {
    let header = member(entry, mtime)?
    let blocks = member_header(header)?
    let _ = bytes.write_at(destination, offset, blocks)?
    offset += blocks.len()
    if header.size > 0 {
      let copied = bytes.copy_file(entry.location, destination, dest_offset: offset, length: header.size)?
      if copied.bytes != header.size {
        return Err(refuse(f"file changed while being archived: {entry.location}"))
      }
      offset += padded(header.size)
    }
  }
  let end = offset + 2 * BLOCK
  bytes.resize(destination, (end + RECORD - 1) / RECORD * RECORD)?
  Ok()
}

## Create a deterministic `.tar.xz` of the tree at `source` at `destination`.
##
## Entries are sorted by relative path. Ownership is root with empty names, every mtime is
## `mtime` (typically SOURCE_DATE_EPOCH), directories are 0755, symlinks 0777, and files 0755
## when any execute bit is set and 0644 otherwise. With `prefix`, the tree sits under that
## top-level directory, which gets its own entry. The archive is written atomically; identical
## trees and arguments give identical bytes. File names must be UTF-8.
export proc create_archive(source: Path, destination: Path, mtime: Int, prefix: Str? = null) -> Result[Path, Error] {
  let directory = match fs.stat(source, follow_symlinks: false) {
    Ok(status) => node(status.kind) == Folder
    Err(is NotFound) => false
    Err(failure) => { return Err(failure) }
  }
  if !directory {
    return Err(refuse(f"archive source is not a directory: {source}"))
  }
  if mtime < 0 {
    return Err(refuse(f"mtime must be a nonnegative integer: {mtime}"))
  }
  var top = ""
  if let name = prefix {
    if name == "" or name.starts_with("/") or ".." in name.split("/") {
      return Err(refuse(f"invalid archive prefix: {targets.quoted(name)}"))
    }
    top = name
  }
  let root = if top == "" { [] } else { [Entry(name: top, location: source, kind: Folder, mode: 0o755, size: 0)] }
  let found = tree(source, "")? |> sort-by { |entry| entry.name } |> collect()
  let members = if top == "" {
    found
  } else {
    root + [Entry(name: f"{top}/{entry.name}", location: entry.location, kind: entry.kind, mode: entry.mode,
                  size: entry.size) for entry in found]
  }
  destination.parent().mkdir(parents: true)?
  let tar = fs.temp_sibling(destination)?
  defer tar.remove(missing_ok: true)
  write_tar(members, mtime, tar)?
  let compressed = fs.temp_sibling(destination)?
  defer compressed.remove(missing_ok: true)
  archive.compress(tar, compressed, format: .Xz, level: XZ_LEVEL)?
  publish(compressed, destination)?
  Ok(destination)
}

proc checksum_assets(directory: Path, name: Str) -> Result[List[Str], Error] {
  var found: List[Str] = []
  let children = fs.children(directory)? |> sort-by { |child| child.path.name() } |> collect()
  for child in children {
    let asset = child.path.name()
    if asset == name { continue }
    if child.kind != "file" {
      return Err(refuse(f"release asset is not a regular file: {directory}/{asset}"))
    }
    if !spelled(child.path, asset) or "\n" in asset or "\\" in asset {
      return Err(refuse(f"release asset name cannot be listed in {name}: {targets.quoted(asset)}"))
    }
    found += [asset]
  }
  Ok(found)
}

## Write `SHA256SUMS` covering every other file in `directory`, sorted by file name.
##
## Lines are `<hex>  <name>`, the format `sha256sum -c` reads. The directory must be flat and
## hold only regular files.
export proc write_sha256sums(directory: Path, name: Str = CHECKSUMS_NAME) -> Result[Path, Error] {
  let assets = checksum_assets(directory, name)?
  if assets.len() == 0 {
    return Err(refuse(f"no assets to list in {directory}"))
  }
  var lines: List[Str] = []
  for asset in assets {
    let digest = hashing.sha256_file(fp"{directory}/{asset}")?
    lines += [f"{digest}  {asset}\n"]
  }
  let destination = fp"{directory}/{name}"
  publish_text(lines.join(separator: ""), destination)?
  Ok(destination)
}

# The line boundaries Python's `str.splitlines` recognizes.
pure split_lines(text: Str) -> List[Str] {
  var unified = text.replace("\r\n", with: "\n")
  for separator in ["\r", "\u{b}", "\u{c}", "\u{1c}", "\u{1d}", "\u{1e}", "\u{85}", "\u{2028}", "\u{2029}"] {
    unified = unified.replace(separator, with: "\n")
  }
  let parts = unified.split("\n")
  parts[0..parts.len() - 1]
}

## Check `SHA256SUMS` against `directory`, failing on the first problem.
##
## The file must be sorted by name, list each asset once, match every digest, and cover every
## other file in the directory.
export proc verify_sha256sums(directory: Path, name: Str = CHECKSUMS_NAME) -> Result[Unit, Error] {
  let sums = fp"{directory}/{name}"
  let text = match sums.read_text() {
    Ok(found) => found
    Err(failure) => { return Err(refuse(f"cannot read {sums}: {failure.message}")) }
  }
  if !text.ends_with("\n") {
    return Err(refuse(f"{sums}: missing trailing newline"))
  }
  var names: List[Str] = []
  var digests: Map[Str] = {}
  var number = 0
  for line in split_lines(text) {
    number += 1
    let malformed = refuse(f"{sums}:{number}: malformed line {targets.quoted(line)}")
    return Err(malformed) when !rx"^[0-9a-f]{64}  .+$".matches(line)
    let asset = line.byte_slice(66)
    return Err(malformed) when "/" in asset or "\\" in asset
    names += [asset]
    digests = digests.set(asset, line.byte_slice(0, 64))
  }
  if names.to_set().len() != names.len() {
    return Err(refuse(f"{sums}: an asset is listed twice"))
  }
  if names != (names |> sort |> collect()) {
    return Err(refuse(f"{sums}: entries are not sorted by file name"))
  }
  let present = checksum_assets(directory, name)?
  for asset in names {
    if !(asset in present) {
      return Err(refuse(f"{sums}: lists missing asset {asset}"))
    }
    if hashing.sha256_file(fp"{directory}/{asset}")? != digests.get(asset)? {
      return Err(refuse(f"{sums}: digest mismatch for {asset}"))
    }
  }
  let unlisted = [asset for asset in present if !(asset in names)]
  if unlisted.len() > 0 {
    return Err(refuse(f"{sums}: does not cover {lock_text.listed(unlisted)}"))
  }
  Ok()
}

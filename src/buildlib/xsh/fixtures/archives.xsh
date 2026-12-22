##! Byte builders for tar and zip test archives, including malformed and unusual members.

## What a test archive member is.
export enum Kind { File, Directory, Symlink(Str), Hardlink(Str), CharDevice, BlockDevice, Fifo }

## One tar member to write into an archive.
export type Member = {name: Str, kind: Kind, data: Bytes, mode: Int}

## One zip member to write into an archive.
export type ZipMember = {name: Str, data: Bytes, unix: Int}

## A regular file member.
export pure file(name: Str, data: Bytes, mode: Int = 0o644) -> Member {
  Member(name:, kind: .File, data:, mode:)
}

## A directory member.
export pure directory(name: Str, mode: Int = 0o700) -> Member {
  Member(name:, kind: .Directory, data: bytes.from_text(""), mode:)
}

## A symlink member.
export pure symlink(name: Str, target: Str) -> Member {
  Member(name:, kind: .Symlink(target), data: bytes.from_text(""), mode: 0o777)
}

## A hardlink member naming an earlier member.
export pure hardlink(name: Str, target: Str) -> Member {
  Member(name:, kind: .Hardlink(target), data: bytes.from_text(""), mode: 0o755)
}

## A character device member.
export pure char_device(name: Str) -> Member {
  Member(name:, kind: .CharDevice, data: bytes.from_text(""), mode: 0o644)
}

## A block device member.
export pure block_device(name: Str) -> Member {
  Member(name:, kind: .BlockDevice, data: bytes.from_text(""), mode: 0o644)
}

## A FIFO member.
export pure fifo(name: Str) -> Member {
  Member(name:, kind: .Fifo, data: bytes.from_text(""), mode: 0o644)
}

## One zip member with a regular file mode and content.
export pure zipped(name: Str, data: Bytes, unix: Int = 0) -> ZipMember {
  ZipMember(name:, data:, unix:)
}

proc octals(value: Int, digits: Int) -> Result[Bytes, Error] {
  var text = ""
  var rest = value
  for _ in range(digits) {
    text = f"{rest % 8}{text}"
    rest = rest / 8
  }
  Ok(bytes.from_text(text))
}

proc ascii_bytes(text: Str) -> Bool {
  text.byte_len() == text.count_chars()
}

proc safe_name(name: Str) -> Bool {
  ascii_bytes(name) and name.byte_len() <= 100 and "\u{0}" not in name
}

proc octal_field(value: Int, width: Int) -> Result[Bytes, Error] {
  Ok(bytes.concat([octals(value, width - 1)?, bytes.from_ints([0])?]))
}

proc header_block(name: Str, mode: Int, size: Int, typeflag: Int, linkname: Str) -> Result[Bytes, Error] {
  let shown_name = if safe_name(name) { name } else { "placeholder" }
  let shown_link = if safe_name(linkname) { linkname } else { "" }
  let before = bytes.concat([
    bytes.concat([bytes.from_text(shown_name), bytes.zero(100 - shown_name.byte_len())?]),
    octal_field(mode, 8)?,
    octal_field(0, 8)?,
    octal_field(0, 8)?,
    octal_field(size, 12)?,
    octal_field(0, 12)?,
  ])
  let after = bytes.concat([
    bytes.from_ints([typeflag])?,
    bytes.concat([bytes.from_text(shown_link), bytes.zero(100 - shown_link.byte_len())?]),
    bytes.from_text("ustar"),
    bytes.from_ints([0])?,
    bytes.from_text("00"),
    bytes.zero(64)?,
    octal_field(0, 8)?,
    octal_field(0, 8)?,
    bytes.zero(167)?,
  ])
  let filled = bytes.concat([before, bytes.zero(8)?, after])
  var checksum = 256
  for index in range(filled.len()) {
    checksum += filled.byte_at(index) ?? 0
  }
  let sum = bytes.concat([octals(checksum, 6)?, bytes.from_ints([0, 32])?])
  Ok(bytes.concat([before, sum, after]))
}

proc pad512(data: Bytes) -> Bytes {
  let remainder = data.len() % 512
  if remainder == 0 { data } else { bytes.concat([data, bytes.zero(512 - remainder)?]) }
}

proc pax_record(keyword: Str, value: Str) -> Result[Str, Error] {
  let base = keyword.byte_len() + value.byte_len() + 3
  var total = 0
  var digits = 0
  loop {
    total = base + f"{digits}".byte_len()
    if total == digits { break }
    digits = total
  }
  Ok(f"{total} {keyword}={value}\n")
}

proc member_header(member: Member) -> Result[Bytes, Error] {
  let needs_path = !safe_name(member.name) or !ascii_bytes(member.name)
  var link = ""
  var link_bytes = 0
  var needs_link = false
  match member.kind {
    Symlink(target) => { link = target; link_bytes = target.byte_len(); needs_link = !safe_name(target) }
    Hardlink(target) => { link = target; link_bytes = target.byte_len(); needs_link = !safe_name(target) }
    else => {}
  }
  if !needs_path and !needs_link {
    return header_block(member.name, member.mode, member.data.len(), typeflag(member.kind), link)
  }
  var records = ""
  if needs_path { records += pax_record("path", member.name)? }
  if needs_link { records += pax_record("linkpath", link)? }
  let payload = bytes.from_text(records)
  let extended = header_block("PaxHeaders.X/placeholder", 0o644, payload.len(), 120, "")?
  let entry = header_block(member.name, member.mode, member.data.len(), typeflag(member.kind), link)?
  Ok(bytes.concat([extended, pad512(payload), entry]))
}

pure typeflag(kind: Kind) -> Int {
  match kind {
    File => 48
    Directory => 53
    Symlink(_) => 50
    Hardlink(_) => 49
    CharDevice => 51
    BlockDevice => 52
    Fifo => 54
  }
}

## Build the uncompressed bytes of a tar archive.
export proc tar_bytes(members: List[Member]) -> Result[Bytes, Error] {
  var data = bytes.from_text("")
  for member in members {
    let header = member_header(member)?
    data = bytes.concat([data, header])
    if member.data.len() > 0 {
      data = bytes.concat([data, pad512(member.data)])
    }
  }
  Ok(bytes.concat([data, bytes.zero(1024)?]))
}

## Write a tar archive at `path`, gzip-compressed when `gzip` is true and plain otherwise.
export proc write_tar(path: Path, members: List[Member], gzip: Bool = true) -> Result[Path, Error] {
  let raw = fs.temp_sibling(path)?
  defer raw.remove(missing_ok: true)
  raw.write(tar_bytes(members)?)
  if gzip {
    archive.compress(raw, path, format: .Gzip)?
  } else {
    raw.rename(to: path, overwrite: true)?
  }
  Ok(path)
}

## Write an xz-compressed tar archive at `path`.
export proc write_xz_tar(path: Path, members: List[Member]) -> Result[Path, Error] {
  let raw = fs.temp_sibling(path)?
  defer raw.remove(missing_ok: true)
  raw.write(tar_bytes(members)?)
  archive.compress(raw, path, format: .Xz)?
  Ok(path)
}

## Build the bytes of a zip archive with stored entries.
export proc zip_bytes(entries: List[ZipMember]) -> Result[Bytes, Error] {
  var local = bytes.from_text("")
  var central = bytes.from_text("")
  var offset = 0
  for entry in entries {
    let name = bytes.from_text(entry.name)
    let crc = hash.crc32(entry.data)
    let flags = if ascii_bytes(entry.name) { 0 } else { 2048 }
    let header = bytes.concat([
      bytes.pack_le(67324752, 4)?, bytes.pack_le(20, 2)?, bytes.pack_le(flags, 2)?, bytes.pack_le(0, 2)?,
      bytes.pack_le(0, 2)?, bytes.pack_le(33, 2)?, bytes.pack_le(crc, 4)?, bytes.pack_le(entry.data.len(), 4)?,
      bytes.pack_le(entry.data.len(), 4)?, bytes.pack_le(name.len(), 2)?, bytes.pack_le(0, 2)?,
    ])
    let external = if entry.unix != 0 { entry.unix * 65536 } else { 32 }
    let directory = bytes.concat([
      bytes.pack_le(33639248, 4)?, bytes.pack_le(788, 2)?, bytes.pack_le(20, 2)?, bytes.pack_le(flags, 2)?,
      bytes.pack_le(0, 2)?, bytes.pack_le(0, 2)?, bytes.pack_le(33, 2)?, bytes.pack_le(crc, 4)?,
      bytes.pack_le(entry.data.len(), 4)?, bytes.pack_le(entry.data.len(), 4)?, bytes.pack_le(name.len(), 2)?,
      bytes.pack_le(0, 2)?, bytes.pack_le(0, 2)?, bytes.pack_le(0, 2)?, bytes.pack_le(0, 2)?,
      bytes.pack_le(external, 4)?, bytes.pack_le(offset, 4)?,
    ])
    local = bytes.concat([local, header, name, entry.data])
    central = bytes.concat([central, directory, name])
    offset += header.len() + name.len() + entry.data.len()
  }
  let end = bytes.concat([
    bytes.pack_le(101010256, 4)?, bytes.pack_le(0, 2)?, bytes.pack_le(0, 2)?,
    bytes.pack_le(entries.len(), 2)?, bytes.pack_le(entries.len(), 2)?,
    bytes.pack_le(central.len(), 4)?, bytes.pack_le(offset, 4)?, bytes.pack_le(0, 2)?,
  ])
  Ok(bytes.concat([local, central, end]))
}

## Write a zip archive at `path`.
export proc write_zip(path: Path, entries: List[ZipMember]) -> Result[Path, Error] {
  path.write(zip_bytes(entries)?)
  Ok(path)
}

##! Byte builders for minimal ELF and Mach-O test fixtures.

use elf_file
use macho_file

const DT_FLAGS_1 = 1879048187
const NT_GNU_BUILD_ID = 3

proc power256(width: Int) -> Int {
  var value = 1
  for _ in range(width) {
    value = value * 256
  }
  value
}

proc normalized_mod(value: Int, modulo: Int) -> Int {
  let remainder = value % modulo
  if remainder < 0 { remainder + modulo } else { remainder }
}

proc low_word(low: Int, index: Int) -> Int {
  normalized_mod(low / power256(index), 256)
}

## Pack a signed Int bit pattern as little-endian bytes of the given width.
export proc le(value: Int, width: Int) -> Result[Bytes, Error] {
  let low32 = normalized_mod(value, 4294967296)
  let high = (value - low32) / 4294967296
  var values: List[Int] = []
  for index in range(width) {
    if index < 4 {
      values += [low_word(low32, index)]
    } else {
      values += [low_word(high, index - 4)]
    }
  }
  Ok(bytes.from_ints(values)?)
}

## Pack a signed Int bit pattern as big-endian bytes of the given width.
export proc be(value: Int, width: Int) -> Result[Bytes, Error] {
  let little = le(value, width)?
  var reversed: List[Int] = []
  for index in range(width) {
    reversed += [little.byte_at(width - 1 - index) ?? 0]
  }
  Ok(bytes.from_ints(reversed)?)
}

proc pad(data: Bytes, multiple: Int) -> Bytes {
  let remainder = data.len() % multiple
  if remainder == 0 { data } else { bytes.concat([data, bytes.zero(multiple - remainder)?]) }
}

## Build a Mach-O load command with its payload padded to eight bytes.
export proc macho_command(cmd: Int, payload: Bytes) -> Result[Bytes, Error] {
  let body = pad(payload, 8)
  Ok(bytes.concat([le(cmd, 4)?, le(8 + body.len(), 4)?, body]))
}

## Build a load command carrying a NUL-terminated string after an offset word.
export proc macho_string_command(cmd: Int, text: Str, prefix: Bytes = bytes.from_text("")) -> Result[Bytes, Error] {
  let offset = 8 + 4 + prefix.len()
  Ok(macho_command(cmd, bytes.concat([le(offset, 4)?, prefix, bytes.from_text(text), bytes.from_ints([0])?]))?)
}

## Build an LC_LOAD_DYLIB-style command naming a library.
export proc dylib_command(cmd: Int, name: Str) -> Result[Bytes, Error] {
  let prefix = bytes.concat([le(2, 4)?, le(65536, 4)?, le(65536, 4)?])
  Ok(macho_string_command(cmd, name, prefix: prefix)?)
}

## Build an LC_BUILD_VERSION command.
export proc build_version_command(platform: Int, minos: Int, sdk: Int) -> Result[Bytes, Error] {
  Ok(macho_command(macho_file.LC_BUILD_VERSION, bytes.concat([le(platform, 4)?, le(minos, 4)?, le(sdk, 4)?, le(0, 4)?]))?)
}

## Build an LC_UUID command.
export proc uuid_command(value: Bytes) -> Result[Bytes, Error] {
  Ok(macho_command(macho_file.LC_UUID, value)?)
}

## Build an LC_CODE_SIGNATURE command.
export proc signature_command(offset: Int, size: Int) -> Result[Bytes, Error] {
  Ok(macho_command(macho_file.LC_CODE_SIGNATURE, bytes.concat([le(offset, 4)?, le(size, 4)?]))?)
}

## Pack a major, minor and patch version the way load commands carry build versions.
export pure version(major: Int, minor: Int, patch: Int = 0) -> Int {
  major * 65536 + minor * 256 + patch
}

## Build one little-endian 64-bit Mach-O image around a list of load commands.
export proc macho_image(
  commands: List[Bytes],
  cputype: Int = macho_file.CPU_TYPE_ARM64,
  filetype: Int = macho_file.MH_EXECUTE,
  flags: Int = macho_file.MH_PIE,
  trailer: Bytes = bytes.from_text(""),
) -> Result[Bytes, Error] {
  let body = bytes.concat(commands)
  let header = bytes.concat([
    le(4277009103, 4)?,
    le(cputype, 4)?,
    le(0, 4)?,
    le(filetype, 4)?,
    le(commands.len(), 4)?,
    le(body.len(), 4)?,
    le(flags, 4)?,
    le(0, 4)?,
  ])
  Ok(bytes.concat([header, body, trailer]))
}

type ProgramSpec = {flags: Int, offset: Int, size: Int}
type ElfLayout = {interp_bytes: Bytes, interp_at: Int, strtab: Bytes, strtab_at: Int, dynamic: Bytes,
                  dynamic_at: Int, note_at: Int, total: Int}

proc elf_offsets(kind_count: Int, needed: List[Str], runpath: Str?, soname: Str?, bind_now: Bool, flags_1: Int,
                 interp: Str?, note: Bytes) -> Result[ElfLayout, Error] {
  var strtab = bytes.concat([bytes.from_ints([0])?])
  var offsets: Map[Str, Int] = {}
  for name in needed {
    offsets = offsets.set(name, strtab.len())
    strtab = bytes.concat([strtab, bytes.from_text(name), bytes.from_ints([0])?])
  }
  if let value = runpath {
    offsets = offsets.set(value, strtab.len())
    strtab = bytes.concat([strtab, bytes.from_text(value), bytes.from_ints([0])?])
  }
  if let value = soname {
    offsets = offsets.set(value, strtab.len())
    strtab = bytes.concat([strtab, bytes.from_text(value), bytes.from_ints([0])?])
  }
  var entries: List[List[Int]] = []
  for name in needed {
    entries += [[elf_file.DT_NEEDED, offsets.get(name)?]]
  }
  if let value = runpath {
    entries += [[elf_file.DT_RUNPATH, offsets.get(value)?]]
  }
  if let value = soname {
    entries += [[elf_file.DT_SONAME, offsets.get(value)?]]
  }
  if bind_now {
    entries += [[elf_file.DT_FLAGS, elf_file.DF_BIND_NOW]]
  }
  if flags_1 != 0 {
    entries += [[DT_FLAGS_1, flags_1]]
  }
  var cursor = 64 + 56 * kind_count
  let interp_bytes = if let value = interp { bytes.concat([bytes.from_text(value), bytes.from_ints([0])?]) } else { bytes.from_text("") }
  let interp_at = cursor
  cursor += interp_bytes.len()
  let strtab_at = cursor
  cursor += strtab.len()
  let aligned = cursor % 8
  if aligned != 0 { cursor += 8 - aligned }
  let dynamic_at = cursor
  entries += [[elf_file.DT_STRTAB, strtab_at], [elf_file.DT_STRSZ, strtab.len()], [elf_file.DT_NULL, 0]]
  var dynamic = bytes.from_text("")
  for entry in entries {
    dynamic = bytes.concat([dynamic, le(entry[0], 8)?, le(entry[1], 8)?])
  }
  cursor += dynamic.len()
  let mod4 = cursor % 4
  if mod4 != 0 { cursor += 4 - mod4 }
  let note_at = cursor
  Ok(ElfLayout(interp_bytes:, interp_at:, strtab:, strtab_at:, dynamic:, dynamic_at:, note_at:, total: note_at + note.len()))
}

# The image followed by a .comment section, its section names and three section headers.
proc with_comment(image: Bytes, text: Str) -> Result[Bytes, Error] {
  let content = bytes.concat([bytes.from_text(text), bytes.zero(1)?])
  let names = bytes.concat([bytes.zero(1)?, bytes.from_text(".comment"), bytes.zero(1)?])
  let content_at = image.len()
  let names_at = content_at + content.len()
  let headers_at = names_at + names.len()
  var headers = bytes.zero(64)?
  for section in [{name: 1, offset: content_at, size: content.len()}, {name: 0, offset: names_at, size: names.len()}] {
    headers = bytes.concat([headers, le(section.name, 4)?, le(1, 4)?, bytes.zero(16)?, le(section.offset, 8)?, le(section.size, 8)?, bytes.zero(24)?])
  }
  let start = bytes.concat([image.slice(0, 40), le(headers_at, 8)?, image.slice(48, 10), le(64, 2)?, le(3, 2)?, le(2, 2)?])
  Ok(bytes.concat([start, image.slice(64), content, names, headers]))
}

## Build one 64-bit little-endian ELF image with the named layout knobs.
export proc elf_image(
  machine: Int = elf_file.EM_X86_64,
  etype: Int = elf_file.ET_DYN,
  interp: Str? = "/lib/ld-musl-x86_64.so.1",
  needed: List[Str] = [],
  runpath: Str? = null,
  soname: Str? = null,
  bind_now: Bool = true,
  flags_1: Int = 0,
  relro: Bool = true,
  stack_flags: Int? = elf_file.PF_R + elf_file.PF_W,
  build_id: Bytes? = null,
  load_flags: Int = elf_file.PF_R + elf_file.PF_X,
  comment: Str? = null,
) -> Result[Bytes, Error] {
  var note = bytes.from_text("")
  if let identifier = build_id {
    note = bytes.concat([
      le(4, 4)?, le(identifier.len(), 4)?, le(NT_GNU_BUILD_ID, 4)?, bytes.from_text("GNU"), bytes.from_ints([0])?,
      pad(identifier, 4),
    ])
  }
  var kinds: List[Int] = [elf_file.PT_LOAD, elf_file.PT_DYNAMIC]
  if interp != null { kinds += [elf_file.PT_INTERP] }
  if stack_flags != null { kinds += [elf_file.PT_GNU_STACK] }
  if relro { kinds += [elf_file.PT_GNU_RELRO] }
  if note.len() > 0 { kinds += [elf_file.PT_NOTE] }
  let layout = elf_offsets(kinds.len(), needed, runpath, soname, bind_now, flags_1, interp, note)?
  let segments: Map[Int, ProgramSpec] = {
    [elf_file.PT_LOAD]: ProgramSpec(flags: load_flags, offset: 0, size: layout.total),
    [elf_file.PT_DYNAMIC]: ProgramSpec(flags: elf_file.PF_R + elf_file.PF_W, offset: layout.dynamic_at, size: layout.dynamic.len()),
    [elf_file.PT_INTERP]: ProgramSpec(flags: elf_file.PF_R, offset: layout.interp_at, size: layout.interp_bytes.len()),
    [elf_file.PT_GNU_STACK]: ProgramSpec(flags: stack_flags ?? 0, offset: 0, size: 0),
    [elf_file.PT_GNU_RELRO]: ProgramSpec(flags: elf_file.PF_R, offset: layout.dynamic_at, size: layout.dynamic.len()),
    [elf_file.PT_NOTE]: ProgramSpec(flags: elf_file.PF_R, offset: layout.note_at, size: note.len()),
  }
  var headers = bytes.from_text("")
  for kind in kinds {
    let segment = segments.get(kind)?
    headers = bytes.concat([
      headers,
      le(kind, 4)?, le(segment.flags, 4)?, le(segment.offset, 8)?, le(segment.offset, 8)?, le(0, 8)?,
      le(segment.size, 8)?, le(segment.size, 8)?, le(8, 8)?,
    ])
  }
  let ident = bytes.concat([bytes.from_text("\u{7f}ELF"), bytes.from_ints([2, 1, 1, 0])?, bytes.zero(8)?])
  let header = bytes.concat([
    ident,
    le(etype, 2)?, le(machine, 2)?, le(1, 4)?, le(0, 8)?, le(64, 8)?, le(0, 8)?, le(0, 4)?,
    le(64, 2)?, le(56, 2)?, le(kinds.len(), 2)?, le(0, 2)?, le(0, 2)?, le(0, 2)?,
  ])
  var image = bytes.concat([header, headers])
  image = bytes.concat([image, layout.interp_bytes, layout.strtab])
  if layout.dynamic_at > image.len() { image = bytes.concat([image, bytes.zero(layout.dynamic_at - image.len())?]) }
  image = bytes.concat([image, layout.dynamic])
  if layout.note_at > image.len() { image = bytes.concat([image, bytes.zero(layout.note_at - image.len())?]) }
  image = bytes.concat([image, note])
  assert image.len() == layout.total, f"{image.len()} != {layout.total}"
  if let text = comment { with_comment(image, text) } else { Ok(image) }
}

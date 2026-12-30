##! ELF inspection for build outputs.
##!
##! Parses 64-bit little-endian ELF images directly (program headers and the dynamic
##! section), so hardening and linkage claims come from the bytes that ship. Other ELF
##! classes and byte orders are rejected. Unsigned 64-bit fields are carried in `Int` with
##! their bit pattern preserved, so a value of 2^63 or more reads as negative.

use image_bytes

## A file could not be read as a supported ELF image.
export error ElfError = Unreadable

## `e_type` of a relocatable object.
export const ET_REL = 1
## `e_type` of a fixed-address executable.
export const ET_EXEC = 2
## `e_type` of a shared object, which includes position-independent executables.
export const ET_DYN = 3
## `e_machine` of x86-64.
export const EM_X86_64 = 62
## `e_machine` of AArch64.
export const EM_AARCH64 = 183

## Program header type `PT_LOAD`.
export const PT_LOAD = 1
## Program header type `PT_DYNAMIC`.
export const PT_DYNAMIC = 2
## Program header type `PT_INTERP`.
export const PT_INTERP = 3
## Program header type `PT_NOTE`.
export const PT_NOTE = 4
## Program header type `PT_GNU_STACK`.
export const PT_GNU_STACK = 1685382481
## Program header type `PT_GNU_RELRO`.
export const PT_GNU_RELRO = 1685382482

## Dynamic section tag `DT_NULL`.
export const DT_NULL = 0
## Dynamic section tag `DT_NEEDED`.
export const DT_NEEDED = 1
## Dynamic section tag `DT_STRTAB`.
export const DT_STRTAB = 5
## Dynamic section tag `DT_STRSZ`.
export const DT_STRSZ = 10
## Dynamic section tag `DT_SONAME`.
export const DT_SONAME = 14
## Dynamic section tag `DT_RPATH`.
export const DT_RPATH = 15
## Dynamic section tag `DT_RUNPATH`.
export const DT_RUNPATH = 29
## Dynamic section tag `DT_FLAGS`.
export const DT_FLAGS = 30
## Dynamic section tag `DT_FLAGS_1`.
export const DT_FLAGS_1 = 1879048187
## Dynamic flag bit `DF_BIND_NOW`.
export const DF_BIND_NOW = 8
## Dynamic flag bit `DF_1_NOW`.
export const DF_1_NOW = 1
## Dynamic flag bit `DF_1_PIE`.
export const DF_1_PIE = 134217728

## Segment permission bit `PF_X`.
export const PF_X = 1
## Segment permission bit `PF_W`.
export const PF_W = 2
## Segment permission bit `PF_R`.
export const PF_R = 4

const NT_GNU_BUILD_ID = 3
const EHDR_SIZE = 64
const PHDR_SIZE = 56
const SHDR_SIZE = 64
const SHT_NOBITS = 8
# Segments are read whole, so a header claiming more than this is refused as truncated.
const SEGMENT_LIMIT = 1073741824

## The kind-defining metadata of one image.
export type Header = {path: Path, etype: Int, machine: Int, phoff: Int, phnum: Int, program_types: List[Int],
                      dynamic_flags_1: List[Int]}

## One program header.
export type ProgramHeader = {ptype: Int, flags: Int, offset: Int, vaddr: Int, filesz: Int, memsz: Int}

## What an image's type and metadata make it.
export enum ImageKind { PieExecutable, SharedLibrary, Executable, Relocatable, OtherType(Int) }

## A report-ready summary of one image.
export type Report = {arch: Str, kind: Str, pie: Bool, interpreter: Str?, dependencies: List[Str], rpaths: List[Str],
                      relro: Bool, bind_now: Bool, stack_nx: Bool}

## A file range holding GNU build-id bytes.
export type Range = {offset: Int, size: Int}

type DynamicEntry = {tag: Int, value: Int}
type Image = {header: Header, segments: List[ProgramHeader]}
type Dynamic = {entries: List[DynamicEntry], strings: Bytes}

proc unreadable(message: Str) -> Error {
  ElfError.Unreadable(message)
}

# The low 63 bits, which hold every flag bit the dynamic section defines here.
pure low_bits(value: Int) -> Int {
  if value < 0 { value + 9223372036854775807 + 1 } else { value }
}

pure has_bits(value: Int, mask: Int) -> Bool {
  low_bits(value).bit_and(mask) != 0
}

pure unsigned_at_most(left: Int, right: Int) -> Bool {
  if (left < 0) == (right < 0) { left <= right } else { right < 0 }
}

## Name an `e_machine` value.
export pure machine_name(machine: Int) -> Str {
  if machine == EM_X86_64 { "x86_64" } else if machine == EM_AARCH64 { "aarch64" } else { f"machine-{machine}" }
}

## True when the image is a position-independent executable.
export pure pie(header: Header) -> Bool {
  header.etype == ET_DYN and
    (PT_INTERP in header.program_types or (header.dynamic_flags_1 |> any { |flags| has_bits(flags, DF_1_PIE) }))
}

## Classify an image: ET_DYN is a PIE executable when PT_INTERP or DF_1_PIE is present.
export pure image_kind(header: Header) -> ImageKind {
  if header.etype == ET_DYN {
    if pie(header) { PieExecutable } else { SharedLibrary }
  } else if header.etype == ET_EXEC {
    Executable
  } else if header.etype == ET_REL {
    Relocatable
  } else {
    OtherType(header.etype)
  }
}

## The report spelling of an image kind.
export pure kind_name(kind: ImageKind) -> Str {
  match kind {
    PieExecutable => "pie-executable"
    SharedLibrary => "shared-library"
    Executable => "executable"
    Relocatable => "relocatable"
    OtherType(etype) => f"type-{etype}"
  }
}

## True when the file starts with the ELF magic.
export proc is_elf(source: Path) -> Bool {
  match source.read_prefix(4) {
    Ok(magic) => magic == (bytes.from_ints([127, 69, 76, 70]) ?? bytes.from_text(""))
    Err(_) => false
  }
}

proc read_range(source: Path, offset: Int, size: Int, what: Str) -> Result[Bytes, Error] {
  if offset < 0 or size < 0 {
    return Err(unreadable(f"{source}: truncated {what}"))
  }
  if size > SEGMENT_LIMIT {
    return Err(unreadable(f"{source}: truncated {what}"))
  }
  if size == 0 { return Ok(bytes.from_text("")) }
  match bytes.read_at(source, offset, size) {
    Ok(data) => Ok(data)
    Err(failure) => {
      if failure.errno != null { return Err(failure) }
      Err(unreadable(f"{source}: truncated {what}"))
    }
  }
}

proc dynamic_entries(source: Path, segments: List[ProgramHeader]) -> Result[List[DynamicEntry], Error] {
  for segment in segments {
    if segment.ptype != PT_DYNAMIC { continue }
    let blob = read_range(source, segment.offset, segment.filesz, "dynamic section")?
    var entries: List[DynamicEntry] = []
    for index in range(blob.len() / 16) {
      let tag = bytes.unpack_le(blob, 8, offset: index * 16)?
      let value = bytes.unpack_le(blob, 8, offset: index * 16 + 8)?
      entries += [DynamicEntry(tag:, value:)]
      if tag == DT_NULL { break }
    }
    return Ok(entries)
  }
  Ok([])
}

proc read_image(source: Path) -> Result[Image, Error] {
  # A prefix read, unlike a positioned read, also works on a FIFO.
  let raw = source.read_prefix(EHDR_SIZE)?
  if raw.len() < EHDR_SIZE {
    return Err(unreadable(f"{source}: not an ELF file"))
  }
  if !raw.starts_with(bytes.from_ints([127, 69, 76, 70])?) {
    return Err(unreadable(f"{source}: not an ELF file"))
  }
  let class = raw.byte_at(4) ?? 0
  let order = raw.byte_at(5) ?? 0
  let version = raw.byte_at(6) ?? 0
  if class != 2 { return Err(unreadable(f"{source}: only 64-bit ELF is supported (class {class})")) }
  if order != 1 { return Err(unreadable(f"{source}: only little-endian ELF is supported")) }
  if version != 1 { return Err(unreadable(f"{source}: bad ELF version {version}")) }
  let etype = bytes.unpack_le(raw, 2, offset: 16)?
  let machine = bytes.unpack_le(raw, 2, offset: 18)?
  let phoff = bytes.unpack_le(raw, 8, offset: 32)?
  let phentsize = bytes.unpack_le(raw, 2, offset: 54)?
  let phnum = bytes.unpack_le(raw, 2, offset: 56)?
  if phnum != 0 and phentsize != PHDR_SIZE {
    return Err(unreadable(f"{source}: unexpected program header size {phentsize}"))
  }
  let table = if phnum == 0 { bytes.from_text("") } else { read_range(source, phoff, phnum * PHDR_SIZE, "program headers")? }
  var segments: List[ProgramHeader] = []
  for index in range(phnum) {
    let base = index * PHDR_SIZE
    segments += [ProgramHeader(
      ptype: bytes.unpack_le(table, 4, offset: base)?,
      flags: bytes.unpack_le(table, 4, offset: base + 4)?,
      offset: bytes.unpack_le(table, 8, offset: base + 8)?,
      vaddr: bytes.unpack_le(table, 8, offset: base + 16)?,
      filesz: bytes.unpack_le(table, 8, offset: base + 32)?,
      memsz: bytes.unpack_le(table, 8, offset: base + 40)?,
    )]
  }
  let flags = [entry.value for entry in dynamic_entries(source, segments)? if entry.tag == DT_FLAGS_1]
  let header = Header(path: source, etype:, machine:, phoff:, phnum:, program_types: [segment.ptype for segment in segments],
                      dynamic_flags_1: flags)
  Ok(Image(header:, segments:))
}

## Parse an image's header and kind-defining metadata.
export proc read_header(source: Path) -> Result[Header, Error] {
  Ok(read_image(source)?.header)
}

## Return every program header in file order.
export proc program_headers(source: Path) -> Result[List[ProgramHeader], Error] {
  Ok(read_image(source)?.segments)
}

## The PT_INTERP path, or null when the image has no interpreter segment.
export proc interpreter(source: Path) -> Result[Str?, Error] {
  for segment in program_headers(source)? {
    if segment.ptype == PT_INTERP {
      let data = read_range(source, segment.offset, segment.filesz, "segment")?
      return Ok(image_bytes.decode_lossy(image_bytes.until_nul(data))?)
    }
  }
  Ok(null)
}

proc file_offset(segments: List[ProgramHeader], address: Int, size: Int) -> Int? {
  for segment in segments {
    if segment.ptype != PT_LOAD or !unsigned_at_most(segment.vaddr, address) { continue }
    let delta = address - segment.vaddr
    if delta >= 0 and size >= 0 and segment.filesz >= 0 and delta <= segment.filesz and size <= segment.filesz - delta {
      return segment.offset + delta
    }
  }
  null
}

proc read_dynamic(source: Path) -> Result[Dynamic, Error] {
  let image = read_image(source)?
  let entries = dynamic_entries(source, image.segments)?
  var table = 0
  var size = 0
  for entry in entries {
    if entry.tag == DT_STRTAB {
      table = entry.value
      break
    }
  }
  for entry in entries {
    if entry.tag == DT_STRSZ {
      size = entry.value
      break
    }
  }
  if table == 0 or size == 0 {
    return Ok(Dynamic(entries:, strings: bytes.from_text("")))
  }
  let offset = file_offset(image.segments, table, size)
  guard let start = offset else {
    return Err(unreadable(f"{source}: STRTAB {table} is not mapped by any LOAD segment"))
  }
  Ok(Dynamic(entries:, strings: read_range(source, start, size, "string table")?))
}

proc dynamic_string(strings: Bytes, offset: Int) -> Result[Str, Error] {
  if offset < 0 or offset >= strings.len() {
    return Err(unreadable(f"string offset {offset} outside its table"))
  }
  image_bytes.decode_lossy(image_bytes.until_nul(strings.slice(offset)))
}

proc section_data(source: Path, table: Bytes, base: Int) -> Result[Bytes, Error] {
  if base + SHDR_SIZE > table.len() { return Err(unreadable(f"{source}: truncated section headers")) }
  read_range(source, bytes.unpack_le(table, 8, offset: base + 24)?, bytes.unpack_le(table, 8, offset: base + 32)?, "section")
}

proc strings_for(source: Path, tags: List[Int]) -> Result[List[Str], Error] {
  let dynamic = read_dynamic(source)?
  var found: List[Str] = []
  for entry in dynamic.entries {
    if entry.tag in tags {
      found += [dynamic_string(dynamic.strings, entry.value)?]
    }
  }
  Ok(found)
}

## Every DT_NEEDED library name, in file order.
export proc dependencies(source: Path) -> Result[List[Str], Error] {
  strings_for(source, [DT_NEEDED])
}

## The DT_SONAME value, or null when the image declares none.
export proc soname(source: Path) -> Result[Str?, Error] {
  let dynamic = read_dynamic(source)?
  for entry in dynamic.entries {
    if entry.tag == DT_SONAME {
      return Ok(dynamic_string(dynamic.strings, entry.value)?)
    }
  }
  Ok(null)
}

## Every DT_RPATH and DT_RUNPATH value, in file order.
export proc rpaths(source: Path) -> Result[List[Str], Error] {
  strings_for(source, [DT_RPATH, DT_RUNPATH])
}

## True when the image has a PT_GNU_RELRO segment.
export proc has_relro(source: Path) -> Result[Bool, Error] {
  Ok(program_headers(source)? |> any { |segment| segment.ptype == PT_GNU_RELRO })
}

## True when PT_GNU_STACK exists and does not request an executable stack.
export proc stack_nx(source: Path) -> Result[Bool, Error] {
  for segment in program_headers(source)? {
    if segment.ptype == PT_GNU_STACK {
      return Ok(!has_bits(segment.flags, PF_X))
    }
  }
  Ok(false)
}

## True when DT_FLAGS or DT_FLAGS_1 requests eager binding.
export proc has_bind_now(source: Path) -> Result[Bool, Error] {
  for entry in read_dynamic(source)?.entries {
    if entry.tag == DT_FLAGS and has_bits(entry.value, DF_BIND_NOW) { return Ok(true) }
    if entry.tag == DT_FLAGS_1 and has_bits(entry.value, DF_1_NOW) { return Ok(true) }
  }
  Ok(false)
}

## Summarize one image.
export proc inspect(source: Path) -> Result[Report, Error] {
  let header = read_header(source)?
  Ok(Report(
    arch: machine_name(header.machine),
    kind: kind_name(image_kind(header)),
    pie: pie(header),
    interpreter: interpreter(source)?,
    dependencies: dependencies(source)?,
    rpaths: rpaths(source)?,
    relro: has_relro(source)?,
    bind_now: has_bind_now(source)?,
    stack_nx: stack_nx(source)?,
  ))
}

## The strings of the `.comment` section, one for each compiler or linker that named itself.
export proc comments(source: Path) -> Result[List[Str], Error] {
  let raw = read_range(source, 0, EHDR_SIZE, "ELF header")?
  let count = bytes.unpack_le(raw, 2, offset: 60)?
  if count == 0 { return Ok([]) }
  let size = bytes.unpack_le(raw, 2, offset: 58)?
  if size != SHDR_SIZE { return Err(unreadable(f"{source}: unexpected section header size {size}")) }
  let table = read_range(source, bytes.unpack_le(raw, 8, offset: 40)?, count * SHDR_SIZE, "section headers")?
  let names_at = bytes.unpack_le(raw, 2, offset: 62)? * SHDR_SIZE
  let names = section_data(source, table, names_at)?
  var found: List[Str] = []
  for index in range(count) {
    let base = index * SHDR_SIZE
    if bytes.unpack_le(table, 4, offset: base + 4)? == SHT_NOBITS { continue }
    if dynamic_string(names, bytes.unpack_le(table, 4, offset: base)?)? != ".comment" { continue }
    let text = image_bytes.decode_lossy(section_data(source, table, base)?)?
    found += [entry for entry in text.split("\u{0}") if entry != ""]
  }
  Ok(found)
}

## List the ways an image falls short of the release hardening baseline.
##
## The baseline is a PIE executable with a non-executable PT_GNU_STACK, a PT_GNU_RELRO
## segment, eager binding, and no writable-and-executable LOAD segment. When `machine` (an
## `EM_*` value) is given, the image must also be built for it. An empty list means the
## image passes. Set `require_pie` to false to check the remaining properties on a shared
## library or other image.
export proc hardening_violations(source: Path, machine: Int? = null, require_pie: Bool = true) -> Result[List[Str], Error] {
  let image = read_image(source)?
  let header = image.header
  var problems: List[Str] = []
  if let expected = machine {
    if header.machine != expected {
      problems += [f"machine is {machine_name(header.machine)}, expected {machine_name(expected).replace("machine-", with: "")}"]
    }
  }
  if require_pie and !pie(header) {
    problems += [f"image is {kind_name(image_kind(header))}, not a PIE"]
  }
  let stacks = [segment for segment in image.segments if segment.ptype == PT_GNU_STACK]
  if stacks.len() == 0 {
    problems += ["missing PT_GNU_STACK"]
  } else if has_bits(stacks[0].flags, PF_X) {
    problems += ["executable stack requested"]
  }
  if !(image.segments |> any { |segment| segment.ptype == PT_GNU_RELRO }) {
    problems += ["missing PT_GNU_RELRO"]
  }
  if !has_bind_now(source)? {
    problems += ["lazy binding: neither DF_BIND_NOW nor DF_1_NOW is set"]
  }
  if image.segments |> any { |segment|
    segment.ptype == PT_LOAD and has_bits(segment.flags, PF_W) and has_bits(segment.flags, PF_X)
  } {
    problems += ["writable and executable LOAD segment"]
  }
  Ok(problems)
}

## File ranges holding GNU build-id bytes.
export proc build_id_ranges(source: Path) -> Result[List[Range], Error] {
  let gnu = bytes.from_text("GNU")
  var ranges: List[Range] = []
  for segment in program_headers(source)? {
    if segment.ptype != PT_NOTE { continue }
    let blob = read_range(source, segment.offset, segment.filesz, "note segment")?
    var cursor = 0
    while cursor + 12 <= blob.len() {
      let namesz = bytes.unpack_le(blob, 4, offset: cursor)?
      let descsz = bytes.unpack_le(blob, 4, offset: cursor + 4)?
      let note_type = bytes.unpack_le(blob, 4, offset: cursor + 8)?
      let name_start = cursor + 12
      let desc_start = name_start + (namesz + 3) / 4 * 4
      let desc_end = desc_start + (descsz + 3) / 4 * 4
      if desc_end > blob.len() { break }
      var name = blob.slice(name_start, namesz)
      while name.len() > 0 and name.byte_at(name.len() - 1) == 0 {
        name = name.slice(0, name.len() - 1)
      }
      if note_type == NT_GNU_BUILD_ID and name == gnu {
        ranges += [Range(offset: segment.offset + desc_start, size: descsz)]
      }
      cursor = desc_end
    }
  }
  Ok(ranges)
}

## The image with its GNU build-id bytes zeroed.
export proc normalized_bytes(source: Path) -> Result[Bytes, Error] {
  var data = source.read_bytes()?
  for region in build_id_ranges(source)? {
    if region.offset >= 0 and region.offset < data.len() {
      let end = if region.size < data.len() - region.offset { region.offset + region.size } else { data.len() }
      data = bytes.concat([data.slice(0, region.offset), bytes.zero(end - region.offset)?, data.slice(end)])
    }
  }
  Ok(data)
}

## Real (non-symlink) ELF images under a tree, sorted by path component.
export proc find_elfs(root: Path) -> Result[List[Path], Error] {
  let magic = bytes.from_ints([127, 69, 76, 70])?
  var found: List[Path] = []
  for candidate in image_bytes.regular_files(root)? {
    if candidate.read_prefix(4)? == magic {
      found += [candidate]
    }
  }
  Ok(found)
}

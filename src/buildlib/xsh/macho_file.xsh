##! Mach-O inspection for build outputs.
##!
##! Parses the header and load commands directly, so claims about a shipped binary come
##! from its bytes: the encoded architecture, the deployment floor the loader enforces,
##! the libraries loaded by name, and the search paths. Fat/universal images are rejected:
##! build repositories ship a single thin slice.

use image_bytes

## A file could not be read as a Mach-O image.
export error MachOError = Unreadable

## `cputype` of x86-64.
export const CPU_TYPE_X86_64 = 16777223
## `cputype` of arm64.
export const CPU_TYPE_ARM64 = 16777228
## `cputype` of arm64_32.
export const CPU_TYPE_ARM64_32 = 33554444

## `filetype` of an object file.
export const MH_OBJECT = 1
## `filetype` of an executable.
export const MH_EXECUTE = 2
## `filetype` of a dynamic library.
export const MH_DYLIB = 6
## `filetype` of a bundle.
export const MH_BUNDLE = 8
## Header flag of a position-independent executable.
export const MH_PIE = 2097152

## Load command `LC_SYMTAB`.
export const LC_SYMTAB = 2
## Load command `LC_DYSYMTAB`.
export const LC_DYSYMTAB = 11
## Load command `LC_ID_DYLIB`.
export const LC_ID_DYLIB = 13
## Load command `LC_LOAD_DYLIB`.
export const LC_LOAD_DYLIB = 12
## Load command `LC_LOAD_WEAK_DYLIB`.
export const LC_LOAD_WEAK_DYLIB = 2147483672
## Load command `LC_REEXPORT_DYLIB`.
export const LC_REEXPORT_DYLIB = 2147483679
## Load command `LC_RPATH`.
export const LC_RPATH = 2147483676
## Load command `LC_UUID`.
export const LC_UUID = 27
## Load command `LC_CODE_SIGNATURE`.
export const LC_CODE_SIGNATURE = 29
## Load command `LC_VERSION_MIN_MACOSX`.
export const LC_VERSION_MIN_MACOSX = 36
## Load command `LC_BUILD_VERSION`.
export const LC_BUILD_VERSION = 50
## Load command `LC_LOAD_UPWARD_DYLIB`.
export const LC_LOAD_UPWARD_DYLIB = 2147483683

## Platform number of macOS in a build version.
export const PLATFORM_MACOS = 1

## The header of one thin image.
export type Header = {path: Path, magic: Int, cputype: Int, cpusubtype: Int, filetype: Int, flags: Int, is_64: Bool}

## One load command: its number, the bytes after the eight-byte command header, and its file offset.
export type LoadCommand = {cmd: Int, payload: Bytes, offset: Int}

## The deployment floor and SDK of an image.
export type BuildVersion = {platform: Int, minos: Str, sdk: Str}

## One library an image loads, with the versions its linker recorded.
export type LinkedLibrary = {install_name: Str, current: Str, compatibility: Str}

## One undefined symbol and the library the linker bound it to.
export type Import = {symbol: Str, install_name: Str}

## A report-ready summary of one image.
export type Report = {arch: Str, kind: Str, is_64: Bool, pie: Bool, platform: Str?, minos: Str?, sdk: Str?,
                      install_name: Str?, dependencies: List[Str], rpaths: List[Str]}

## A byte range of signing metadata.
export type Range = {offset: Int, size: Int}

## Whether `codesign` accepted an image, and what it said.
export type Signature = {valid: Bool, detail: Str}

type Layout = {big: Bool, is_64: Bool, header_size: Int, fields: List[Int]}
type Commands = {big: Bool, commands: List[LoadCommand]}
type Magic = {bytes: Bytes, big: Bool, is_64: Bool}

proc unreadable(message: Str) -> Error {
  MachOError.Unreadable(message)
}

## Name a `cputype` value.
export pure arch_name(cputype: Int) -> Str {
  if cputype == CPU_TYPE_X86_64 {
    "x86_64"
  } else if cputype == CPU_TYPE_ARM64 {
    "arm64"
  } else if cputype == CPU_TYPE_ARM64_32 {
    "arm64_32"
  } else {
    f"cputype-{cputype}"
  }
}

## Name a `filetype` value.
export pure kind_name(filetype: Int) -> Str {
  match filetype {
    1 => "object"
    2 => "execute"
    5 => "core"
    6 => "dylib"
    8 => "bundle"
    11 => "dylib_stub"
    else => f"filetype-{filetype}"
  }
}

## True when the header flags mark a position-independent executable.
export pure pie(header: Header) -> Bool {
  header.flags.bit_and(MH_PIE) != 0
}

## Name a build-version platform number.
export pure platform_name(platform: Int) -> Str {
  match platform {
    1 => "macos"
    2 => "ios"
    3 => "tvos"
    4 => "watchos"
    5 => "bridgeos"
    6 => "maccatalyst"
    7 => "ios-simulator"
    8 => "tvos-simulator"
    9 => "watchos-simulator"
    10 => "driverkit"
    11 => "visionos"
    12 => "visionos-simulator"
    else => f"platform-{platform}"
  }
}

## Decode a packed version into `major.minor[.patch]`.
export pure format_version(raw: Int) -> Str {
  let major = raw / 65536 % 65536
  let minor = raw / 256 % 256
  let revision = raw % 256
  if revision != 0 { f"{major}.{minor}.{revision}" } else { f"{major}.{minor}" }
}

proc known_magics() -> Result[List[Magic], Error] {
  Ok([
    Magic(bytes: bytes.from_ints([207, 250, 237, 254])?, big: false, is_64: true),
    Magic(bytes: bytes.from_ints([254, 237, 250, 207])?, big: true, is_64: true),
    Magic(bytes: bytes.from_ints([206, 250, 237, 254])?, big: false, is_64: false),
    Magic(bytes: bytes.from_ints([254, 237, 250, 206])?, big: true, is_64: false),
  ])
}

proc is_thin_magic(prefix: Bytes) -> Result[Bool, Error] {
  Ok(known_magics()? |> any { |known| known.bytes == prefix })
}

## True for a thin Mach-O of either bitness; false for fat images, other files and unreadable paths.
export proc is_macho(source: Path) -> Result[Bool, Error] {
  match source.read_prefix(4) {
    Ok(prefix) => is_thin_magic(prefix)
    Err(_) => Ok(false)
  }
}

proc word(data: Bytes, offset: Int, big: Bool) -> Result[Int, Error] {
  if big {
    bytes.unpack_be(data, 4, offset: offset)
  } else {
    bytes.unpack_le(data, 4, offset: offset)
  }
}

pure signed_word(value: Int) -> Int {
  if value >= 2147483648 { value - 4294967296 } else { value }
}

proc hex_text(data: Bytes) -> Str {
  var text = ""
  for index in range(data.len()) {
    let value = data.byte_at(index) ?? 0
    let digits = image_bytes.hex_digits(value)
    text = text + (if value < 16 { "0" + digits } else { digits })
  }
  text
}

proc layout(source: Path) -> Result[Layout, Error] {
  let prefix = match source.read_prefix(4) {
    Ok(data) => data
    Err(failure) => {
      return Err(unreadable(f"cannot read {source}: {failure.message}"))
    }
  }
  let fat = [
    bytes.from_ints([202, 254, 186, 190])?,
    bytes.from_ints([190, 186, 254, 202])?,
    bytes.from_ints([202, 254, 186, 191])?,
    bytes.from_ints([191, 186, 254, 202])?,
  ]
  if prefix in fat {
    return Err(unreadable(f"{source}: fat/universal Mach-O is not supported; build outputs are thin images"))
  }
  let matching = [known for known in known_magics()? if known.bytes == prefix]
  if matching.len() == 0 {
    return Err(unreadable(f"{source}: not a Mach-O file (magic {hex_text(prefix)})"))
  }
  let magic = matching[0]
  let size = if magic.is_64 { 32 } else { 28 }
  let raw = source.read_prefix(size)?
  if raw.len() < size {
    return Err(unreadable(f"{source}: truncated Mach-O header"))
  }
  var fields: List[Int] = []
  for index in range(size / 4) {
    let value = word(raw, index * 4, magic.big)?
    fields += [if index == 1 or index == 2 { signed_word(value) } else { value }]
  }
  Ok(Layout(big: magic.big, is_64: magic.is_64, header_size: size, fields:))
}

## Parse the header, rejecting malformed or fat images.
export proc read_header(source: Path) -> Result[Header, Error] {
  let found = layout(source)?
  Ok(Header(path: source, magic: found.fields[0], cputype: found.fields[1], cpusubtype: found.fields[2],
            filetype: found.fields[3], flags: found.fields[6], is_64: found.is_64))
}

proc commands_of(source: Path) -> Result[Commands, Error] {
  let found = layout(source)?
  let count = found.fields[4]
  let extent = found.fields[5]
  if fs.stat(source, follow_symlinks: true)?.size < found.header_size + extent {
    return Err(unreadable(f"{source}: truncated load commands"))
  }
  let blob = if extent == 0 { bytes.from_text("") } else { bytes.read_at(source, found.header_size, extent)? }
  var commands: List[LoadCommand] = []
  var offset = 0
  for _ in range(count) {
    if offset + 8 > blob.len() {
      return Err(unreadable(f"{source}: load command {commands.len()} runs past the header"))
    }
    let cmd = word(blob, offset, found.big)?
    let size = word(blob, offset + 4, found.big)?
    if size < 8 or offset + size > blob.len() {
      return Err(unreadable(f"{source}: malformed load command size {size}"))
    }
    commands += [LoadCommand(cmd:, payload: blob.slice(offset + 8, size - 8), offset: found.header_size + offset)]
    offset += size
  }
  Ok(Commands(big: found.big, commands:))
}

## Return every load command, in file order.
export proc load_commands(source: Path) -> Result[List[LoadCommand], Error] {
  Ok(commands_of(source)?.commands)
}

proc words(source: Path, command: LoadCommand, big: Bool, count: Int) -> Result[List[Int], Error] {
  if command.payload.len() < count * 4 {
    return Err(unreadable(f"{source}: load command 0x{image_bytes.hex_digits(command.cmd)} is too short for its fields"))
  }
  var values: List[Int] = []
  for index in range(count) {
    values += [word(command.payload, index * 4, big)?]
  }
  Ok(values)
}

# `lc_str` offsets count from the start of the command, including the eight-byte
# header that `payload` excludes; reading one unrebased yields a truncated name.
proc command_string(source: Path, command: LoadCommand, big: Bool) -> Result[Str, Error] {
  let offset = words(source, command, big, 1)?[0]
  let rebased = offset - 8
  if rebased < 0 or rebased >= command.payload.len() {
    return Err(unreadable(f"load command string offset {offset} is outside the command"))
  }
  image_bytes.decode_lossy(image_bytes.until_nul(command.payload.slice(rebased)))
}

proc command_strings(source: Path, kinds: List[Int]) -> Result[List[Str], Error] {
  let parsed = commands_of(source)?
  var found: List[Str] = []
  for command in parsed.commands {
    if command.cmd in kinds {
      found += [command_string(source, command, parsed.big)?]
    }
  }
  Ok(found)
}

## The `LC_BUILD_VERSION` (or legacy `LC_VERSION_MIN_MACOSX`) floor, if present.
export proc build_version(source: Path) -> Result[BuildVersion?, Error] {
  let parsed = commands_of(source)?
  for command in parsed.commands {
    if command.cmd == LC_BUILD_VERSION {
      let values = words(source, command, parsed.big, 3)?
      return Ok(BuildVersion(platform: values[0], minos: format_version(values[1]), sdk: format_version(values[2])))
    }
    if command.cmd == LC_VERSION_MIN_MACOSX {
      let values = words(source, command, parsed.big, 2)?
      return Ok(BuildVersion(platform: PLATFORM_MACOS, minos: format_version(values[0]), sdk: format_version(values[1])))
    }
  }
  Ok(null)
}

## Every library this image loads by name (`LC_LOAD_DYLIB` and friends).
export proc dependencies(source: Path) -> Result[List[Str], Error] {
  command_strings(source, LOADED_DYLIBS)
}

# The commands that load a library, each of which takes the next symbol ordinal.
const LOADED_DYLIBS = [LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LOAD_UPWARD_DYLIB]

## Every library this image loads, in the order that symbol ordinals count them.
export proc linked_libraries(source: Path) -> Result[List[LinkedLibrary], Error] {
  let parsed = commands_of(source)?
  var found: List[LinkedLibrary] = []
  for command in parsed.commands {
    if command.cmd in LOADED_DYLIBS {
      let values = words(source, command, parsed.big, 4)?
      found += [LinkedLibrary(
        install_name: command_string(source, command, parsed.big)?,
        current: format_version(values[2]),
        compatibility: format_version(values[3]),
      )]
    }
  }
  Ok(found)
}

proc only_command(source: Path, parsed: Commands, kind: Int, name: Str) -> Result[LoadCommand, Error] {
  let found = [command for command in parsed.commands if command.cmd == kind]
  if found.len() != 1 {
    return Err(unreadable(f"{source}: expected one {name}, found {found.len()}"))
  }
  Ok(found[0])
}

## Every undefined symbol of a linked 64-bit image that names its library, in symbol table order.
##
## Symbols left to dynamic lookup or to the main executable name no library and are refused:
## a caller that records who exports what cannot use them.
export proc imports(source: Path) -> Result[List[Import], Error] {
  let found = layout(source)?
  if !found.is_64 {
    return Err(unreadable(f"{source}: imports are read from 64-bit images only"))
  }
  let parsed = commands_of(source)?
  let libraries = linked_libraries(source)?
  let symtab = words(source, only_command(source, parsed, LC_SYMTAB, "LC_SYMTAB")?, parsed.big, 4)?
  let dynamic = words(source, only_command(source, parsed, LC_DYSYMTAB, "LC_DYSYMTAB")?, parsed.big, 6)?
  let first = dynamic[4]
  let count = dynamic[5]
  let file_size = fs.stat(source, follow_symlinks: true)?.size
  if first + count > symtab[1] or symtab[0] + symtab[1] * 16 > file_size or symtab[2] + symtab[3] > file_size {
    return Err(unreadable(f"{source}: symbol table runs past the file"))
  }
  if count == 0 { return Ok([]) }
  let entries = bytes.read_at(source, symtab[0] + first * 16, count * 16)?
  let strings = bytes.read_at(source, symtab[2], symtab[3])?
  var symbols: List[Import] = []
  for index in range(count) {
    let name_at = word(entries, index * 16, parsed.big)?
    if name_at >= strings.len() {
      return Err(unreadable(f"{source}: symbol name offset {name_at} is outside the string table"))
    }
    let symbol = image_bytes.until_nul(strings.slice(name_at)).utf8()?
    # Undefined symbols keep the library's one-based position in the high byte of n_desc.
    let ordinal = entries.byte_at(index * 16 + (if parsed.big { 6 } else { 7 })) ?? 0
    if ordinal == 0 or ordinal > libraries.len() {
      return Err(unreadable(f"{source}: {symbol} names no library (ordinal {ordinal})"))
    }
    symbols += [Import(symbol:, install_name: libraries[ordinal - 1].install_name)]
  }
  Ok(symbols)
}

## This image's own install name, for a dylib (`LC_ID_DYLIB`).
export proc dylib_id(source: Path) -> Result[Str?, Error] {
  let parsed = commands_of(source)?
  for command in parsed.commands {
    if command.cmd == LC_ID_DYLIB {
      return Ok(command_string(source, command, parsed.big)?)
    }
  }
  Ok(null)
}

## Every `LC_RPATH` search path, in file order.
export proc rpaths(source: Path) -> Result[List[Str], Error] {
  command_strings(source, [LC_RPATH])
}

## Summarize one image.
export proc inspect(source: Path) -> Result[Report, Error] {
  let header = read_header(source)?
  let version = build_version(source)?
  var platform: Str? = null
  var minos: Str? = null
  var sdk: Str? = null
  if let found = version {
    platform = platform_name(found.platform)
    minos = found.minos
    sdk = found.sdk
  }
  Ok(Report(
    arch: arch_name(header.cputype),
    kind: kind_name(header.filetype),
    is_64: header.is_64,
    pie: pie(header),
    platform:,
    minos:,
    sdk:,
    install_name: dylib_id(source)?,
    dependencies: dependencies(source)?,
    rpaths: rpaths(source)?,
  ))
}

## Ask `codesign` on `PATH` whether one image's signature is valid.
export proc signature_status(source: Path) -> Result[Signature, Error] {
  let report = within 120s { run.capture --text codesign --verify --strict $source }?
  let said = if report.stderr != "" { report.stderr } else { report.stdout }
  Ok(Signature(valid: report.status.success, detail: said.trim()))
}

## Byte ranges that are signing metadata rather than compiled content.
##
## An ad-hoc signature covers the whole image and therefore changes whenever anything
## does, and `LC_UUID` is regenerated per link. Signatures must occupy the file tail
## after the header and load commands; malformed ranges fail with `MachOError`.
export proc signature_metadata_ranges(source: Path) -> Result[List[Range], Error] {
  let found = layout(source)?
  let commands_end = found.header_size + found.fields[5]
  let file_size = fs.stat(source, follow_symlinks: true)?.size
  var ranges: List[Range] = []
  var signature_seen = false
  for command in load_commands(source)? {
    if command.cmd == LC_UUID {
      if command.payload.len() != 16 {
        return Err(unreadable(f"{source}: LC_UUID must contain exactly sixteen UUID bytes"))
      }
      ranges += [Range(offset: command.offset + 8, size: 16)]
    } else if command.cmd == LC_CODE_SIGNATURE {
      if signature_seen or command.payload.len() != 8 {
        return Err(unreadable(f"{source}: malformed or duplicate LC_CODE_SIGNATURE"))
      }
      signature_seen = true
      let data_offset = word(command.payload, 0, found.big)?
      let data_size = word(command.payload, 4, found.big)?
      if data_offset < commands_end or data_size == 0 or data_offset + data_size != file_size {
        return Err(unreadable(f"{source}: code signature must follow load commands and occupy the file tail"))
      }
      ranges += [Range(offset: data_offset, size: data_size)]
    }
  }
  Ok(ranges)
}

## The image with its UUID and signature ranges zeroed.
export proc normalized_bytes(source: Path) -> Result[Bytes, Error] {
  var data = source.read_bytes()?
  for region in signature_metadata_ranges(source)? {
    if region.offset < 0 or region.offset + region.size > data.len() {
      return Err(unreadable(f"{source}: normalization range outside file"))
    }
    data = bytes.concat([data.slice(0, region.offset), bytes.zero(region.size)?, data.slice(region.offset + region.size)])
  }
  Ok(data)
}

## Real (non-symlink) thin Mach-O images under a tree, sorted by path component.
export proc find_machos(root: Path) -> Result[List[Path], Error] {
  var found: List[Path] = []
  for candidate in image_bytes.regular_files(root)? {
    if is_thin_magic(candidate.read_prefix(4)?)? {
      found += [candidate]
    }
  }
  Ok(found)
}

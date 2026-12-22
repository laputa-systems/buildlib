##! Package the standalone Buildlib XSH modules and optionally emit their consumer lock.

const NAME_PATTERN = "^[A-Za-z0-9_][A-Za-z0-9_.]*\\.xsh$"
const SYSTEM_ATTRIBUTES = 2175008768

error PackageError = Invalid(message: Str)

type ModuleRow = {name: Str, digest: Str}
type Archive = {data: Bytes, rows: List[ModuleRow]}

proc fail(message: Str) -> Result[Unit, Error] {
  Err(PackageError.Invalid(message:))
}

proc usage() -> Str {
  "usage: package_xsh.xsh [-h] [--url URL] output"
}

proc valid_url(url: Str) -> Result[Bool, Error] {
  if !url.starts_with("https://") {
    return Ok(false)
  }
  if " " in url or "\t" in url or "\n" in url or "\r" in url {
    return Ok(false)
  }
  let rest = url.byte_slice(8)
  var end = rest.byte_len()
  for delimiter in ["/", "?", "#"] {
    let found = rest.find(delimiter)
    if found != null and found < end { end = found }
  }
  Ok(end > 0)
}

proc root() -> Result[Path, Error] {
  Ok(process.script_path()?.resolve()?.parent().parent())
}

proc modules() -> Result[Path, Error] {
  Ok(fp"{root()?.display()}/src/buildlib/xsh")
}

proc pack(value: Int, width: Int) -> Result[Bytes, Error] {
  bytes.pack_le(value, width)
}

proc names(directory: Path) -> Result[List[Str], Error] {
  let entries = fs.children(directory)? |> collect()
  let wanted = [entry.name for entry in entries if entry.name.ends_with(".xsh") and !entry.name.ends_with("_test.xsh")]
  let ordered = wanted |> sort |> collect()
  Ok(ordered)
}

proc member_name(source: Path, name: Str) -> Result[Unit, Error] {
  if !regex.compile(NAME_PATTERN)?.matches(name) {
    return fail(f"invalid XSH module: {source}")
  }
  if (source.is_symlink() ?? false) or !(source.is_file() ?? false) {
    return fail(f"invalid XSH module: {source}")
  }
  Ok()
}

proc package_archive() -> Result[Archive, Error] {
  let directory = modules()?
  let ordered = names(directory)?
  var local = bytes.from_text("")
  var central = bytes.from_text("")
  var rows: List[ModuleRow] = []
  var offset = 0
  for name in ordered {
    let source = fp"{directory}/{name}"
    member_name(source, name)?
    let data = source.read_bytes()?
    let digest = hash.sha256(data).hex()
    rows += [ModuleRow(name:, digest:)]
    let encoded = bytes.from_text(name)
    let crc_value = hash.crc32(data)
    let header = bytes.concat([
      pack(67324752, 4)?, pack(20, 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(33, 2)?,
      pack(crc_value, 4)?, pack(data.len(), 4)?, pack(data.len(), 4)?, pack(encoded.len(), 2)?, pack(0, 2)?,
    ])
    let directory_entry = bytes.concat([
      pack(33639248, 4)?, pack(788, 2)?, pack(20, 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(33, 2)?,
      pack(crc_value, 4)?, pack(data.len(), 4)?, pack(data.len(), 4)?, pack(encoded.len(), 2)?, pack(0, 2)?,
      pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(SYSTEM_ATTRIBUTES, 4)?, pack(offset, 4)?,
    ])
    local = bytes.concat([local, header, encoded, data])
    central = bytes.concat([central, directory_entry, encoded])
    offset += header.len() + encoded.len() + data.len()
  }
  if rows.len() == 0 {
    return Err(PackageError.Invalid(message: f"no XSH modules in {directory}"))
  }
  let end = bytes.concat([
    pack(101010256, 4)?, pack(0, 2)?, pack(0, 2)?, pack(rows.len(), 2)?, pack(rows.len(), 2)?,
    pack(central.len(), 4)?, pack(offset, 4)?, pack(0, 2)?,
  ])
  Ok(Archive(data: bytes.concat([local, central, end]), rows:))
}

proc write_new(output: Path, data: Bytes) -> Result[Unit, Error] {
  if (output.is_symlink() ?? false) or (output.exists() ?? false) {
    return fail(f"[Errno 17] File exists: '{output.display()}'")
  }
  output.write(data, mode: 0o644)?
  Ok()
}

proc execute(arguments: List[Str]) -> Result[Unit, Error] {
  var output: Str? = null
  var url: Str? = null
  var index = 0
  while index < arguments.len() {
    let word = arguments[index]
    if word == "-h" or word == "--help" {
      print $usage()
      return Ok()
    } else if word == "--url" {
      if index + 1 >= arguments.len() {
        return fail("argument --url: expected one argument")
      }
      url = arguments[index + 1]
      index += 2
    } else if word.starts_with("--url=") {
      url = word.byte_slice(6)
      index += 1
    } else if word.starts_with("-") {
      return fail(f"unrecognized arguments: {word}")
    } else if output == null {
      output = word
      index += 1
    } else {
      return fail(f"unrecognized arguments: {word}")
    }
  }
  if let selected = url {
    if !valid_url(selected)? {
      return fail("--url must be an HTTPS URL without whitespace")
    }
  }
  guard let destination = output else {
    return fail("the following arguments are required: output")
  }
  let built = package_archive()?
  let data = built.data
  let rows = built.rows
  write_new(Path(destination), data)?
  if let selected = url {
    print f"archive {selected} {data.len()} {hash.sha256(data).hex()}"
    for row in rows {
      print f"module {row.name} {row.digest}"
    }
  }
  Ok()
}

match execute(args) {
  Ok(_) => {}
  Err(PackageError.Invalid {message}) => {
    eprint f"usage: {usage()}"
    eprint f"package_xsh.xsh: error: {message}"
    exit 2
  }
  Err(failure) => {
    eprint f"package_xsh: {failure.message}"
    exit 1
  }
}

use macho_file

proc header(source: Path) -> Result[Any, Error] {
  let value = macho_file.read_header(source)?
  Ok({magic: value.magic, cputype: value.cputype, cpusubtype: value.cpusubtype, filetype: value.filetype,
      flags: value.flags, is_64: value.is_64})
}

proc commands(source: Path) -> Result[Any, Error] {
  let found = macho_file.load_commands(source)?
  Ok([{cmd: command.cmd, payload: command.payload.base64(), offset: command.offset} for command in found])
}

proc signature(source: Path) -> Result[Any, Error] {
  Ok(macho_file.signature_status(source)?)
}

proc found(root: Path) -> Result[Any, Error] {
  let images = macho_file.find_machos(root)?
  Ok([image.display() for image in images])
}

proc zeroed(source: Path) -> Result[Any, Error] {
  let data = macho_file.normalized_bytes(source)?
  Ok(data.base64())
}

proc report(source: Path) -> Result[Any, Error] {
  Ok(macho_file.inspect(source)?)
}

proc version(source: Path) -> Result[Any, Error] {
  Ok(macho_file.build_version(source)?)
}

proc ranges(source: Path) -> Result[Any, Error] {
  Ok(macho_file.signature_metadata_ranges(source)?)
}

proc install_name(source: Path) -> Result[Any, Error] {
  Ok(macho_file.dylib_id(source)?)
}

proc names(source: Path) -> Result[Any, Error] {
  Ok(macho_file.dependencies(source)?)
}

proc search_paths(source: Path) -> Result[Any, Error] {
  Ok(macho_file.rpaths(source)?)
}

proc thin(source: Path) -> Result[Any, Error] {
  Ok(macho_file.is_macho(source)?)
}

let source = Path(args[1])
let outcome: Result[Any, Error] = match args[0] {
  "read_header" => header(source)
  "load_commands" => commands(source)
  "inspect" => report(source)
  "build_version" => version(source)
  "dylib_id" => install_name(source)
  "dependencies" => names(source)
  "rpaths" => search_paths(source)
  "signature_status" => signature(source)
  "signature_metadata_ranges" => ranges(source)
  "normalized_bytes" => zeroed(source)
  "find_machos" => found(source)
  "is_macho" => thin(source)
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { print json.encode({value: value})? }
  Err(macho_file.MachOError.Unreadable {message}) => { print json.encode({unreadable: message})? }
  Err(failure) => { print json.encode({errno: failure.errno, message: failure.message})? }
}

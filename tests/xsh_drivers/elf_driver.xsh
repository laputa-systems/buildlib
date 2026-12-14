use elf_file

proc answer(value: Any) -> Result[Unit, Error] {
  print json.encode({value: value})?
  Ok()
}

proc header(source: Path) -> Result[Any, Error] {
  let value = elf_file.read_header(source)?
  Ok({etype: value.etype, machine: value.machine, phoff: value.phoff, phnum: value.phnum,
      program_types: value.program_types, dynamic_flags_1: value.dynamic_flags_1})
}

proc found(root: Path) -> Result[Any, Error] {
  let images = elf_file.find_elfs(root)?
  Ok([image.display() for image in images])
}

proc zeroed(source: Path) -> Result[Any, Error] {
  let data = elf_file.normalized_bytes(source)?
  Ok(data.base64())
}

let source = Path(args[1])
let outcome: Result[Any, Error] = match args[0] {
  "read_header" => header(source)
  "program_headers" => elf_file.program_headers(source)
  "inspect" => elf_file.inspect(source)
  "interpreter" => elf_file.interpreter(source)
  "dependencies" => elf_file.dependencies(source)
  "soname" => elf_file.soname(source)
  "rpaths" => elf_file.rpaths(source)
  "has_relro" => elf_file.has_relro(source)
  "stack_nx" => elf_file.stack_nx(source)
  "has_bind_now" => elf_file.has_bind_now(source)
  "build_id_ranges" => elf_file.build_id_ranges(source)
  "normalized_bytes" => zeroed(source)
  "is_elf" => Ok(elf_file.is_elf(source))
  "find_elfs" => found(source)
  "hardening_violations" => elf_file.hardening_violations(
    source,
    machine: if args[2] == "" { null } else { args[2].parse_int()? },
    require_pie: args[3] == "true",
  )
  else => error.fail(f"unknown operation {args[0]}")
}
match outcome {
  Ok(value) => { answer(value)? }
  Err(elf_file.ElfError.Unreadable {message}) => {
    print json.encode({unreadable: message})?
  }
  Err(failure) => {
    print json.encode({errno: failure.errno, message: failure.message})?
  }
}

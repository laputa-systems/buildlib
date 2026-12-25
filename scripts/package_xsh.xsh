##! Package the standalone Buildlib XSH modules and optionally emit their consumer lock.
##!
##! Nested closure discovery is provisional: it reconstructs imports from syntax findings
##! and a copied builtin list until XSH exposes its resolved module graph. See
##! docs/module-graph.md.

const NAME_PATTERN = "^[A-Za-z0-9_][A-Za-z0-9_.]*\\.xsh$"
const SYSTEM_ATTRIBUTES = 2175008768
const DIRECTORY_SEGMENT = "^[A-Za-z_][A-Za-z0-9_]*$"
const FILE_SEGMENT = "^[A-Za-z_][A-Za-z0-9_]*\\.xsh$"
const USE_STATEMENT = "^use\\s+([A-Za-z_][A-Za-z0-9_-]*(?:\\s*\\.\\s*[A-Za-z_][A-Za-z0-9_-]*)*)"
const RUNTIME_VERSION = "\\(([0-9a-f]{40})\\)"
const STDLIB_LIBRARIES = ["stdlib.git"]
const STANDARD_MODULES = [
  "applet", "archive", "bytes", "cli", "codec", "compression", "cpu", "crypto", "csv", "diff",
  "dns", "elf", "env", "error", "fs", "group", "hash", "ini", "io", "json", "linux", "map",
  "mime", "module", "net", "patch", "path", "process", "random", "regex", "set", "shlex",
  "sqlite", "ssh", "syntax", "system", "template", "test", "time", "toml", "tui", "unix",
  "user", "utils", "yaml",
]

error PackageError = Invalid(message: Str)

type ModuleRow = {path: Str, digest: Str}
type Member = {path: Str, data: Bytes}
type Archive = {data: Bytes, rows: List[ModuleRow]}
type Options = {output: Str?, url: Str?, root: Str?, entries: List[Str]}

proc invalid(message: Str) -> Error {
  PackageError.Invalid(message:)
}

proc fail(message: Str) -> Result[Unit, Error] {
  Err(invalid(message))
}

proc usage() -> Str {
  "usage: package_xsh.xsh [-h] [--url URL] [--root DIR --entry MODULE ...] output"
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

proc matches(pattern_text: Str, candidate: Str) -> Bool {
  match regex.compile(pattern_text) {
    Ok(compiled) => compiled.matches(candidate)
    Err(_) => false
  }
}

proc valid_path(path: Str) -> Bool {
  if path == "" or path.starts_with("/") or path.ends_with("/") {
    return false
  }
  let segments = path.split("/")
  for index in range(segments.len()) {
    let segment = segments[index]
    let expected = if index + 1 == segments.len() { FILE_SEGMENT } else { DIRECTORY_SEGMENT }
    if !matches(expected, segment) {
      return false
    }
  }
  true
}

proc parent_of(path: Str) -> Str {
  let parts = path.split("/")
  if parts.len() <= 1 {
    return ""
  }
  parts[0..parts.len() - 1].join(separator: "/")
}

proc pack(value: Int, width: Int) -> Result[Bytes, Error] {
  bytes.pack_le(value, width)
}

proc zip_bytes(members: List[Member]) -> Result[Bytes, Error] {
  var local = bytes.from_text("")
  var central = bytes.from_text("")
  var offset = 0
  for item in members {
    let encoded = bytes.from_text(item.path)
    let crc_value = hash.crc32(item.data)
    let header = bytes.concat([
      pack(67324752, 4)?, pack(20, 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(33, 2)?,
      pack(crc_value, 4)?, pack(item.data.len(), 4)?, pack(item.data.len(), 4)?,
      pack(encoded.len(), 2)?, pack(0, 2)?,
    ])
    let directory_entry = bytes.concat([
      pack(33639248, 4)?, pack(788, 2)?, pack(20, 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(33, 2)?,
      pack(crc_value, 4)?, pack(item.data.len(), 4)?, pack(item.data.len(), 4)?,
      pack(encoded.len(), 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?, pack(0, 2)?,
      pack(SYSTEM_ATTRIBUTES, 4)?, pack(offset, 4)?,
    ])
    local = bytes.concat([local, header, encoded, item.data])
    central = bytes.concat([central, directory_entry, encoded])
    offset += header.len() + encoded.len() + item.data.len()
  }
  let end = bytes.concat([
    pack(101010256, 4)?, pack(0, 2)?, pack(0, 2)?, pack(members.len(), 2)?, pack(members.len(), 2)?,
    pack(central.len(), 4)?, pack(offset, 4)?, pack(0, 2)?,
  ])
  Ok(bytes.concat([local, central, end]))
}

proc names(directory: Path) -> Result[List[Str], Error> {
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

proc flat_archive() -> Result[Archive, Error] {
  let directory = modules()?
  let ordered = names(directory)?
  var members: List[Member] = []
  var rows: List[ModuleRow] = []
  for name in ordered {
    let source = fp"{directory}/{name}"
    member_name(source, name)?
    let data = source.read_bytes()?
    rows += [ModuleRow(path: name, digest: hash.sha256(data).hex())]
    members += [Member(path: name, data:)]
  }
  if rows.len() == 0 {
    return Err(PackageError.Invalid(message: f"no XSH modules in {directory}"))
  }
  Ok(Archive(data: zip_bytes(members)?, rows:))
}

proc file_state(module_root: Path, relative: Str) -> Result[Bool, Error] {
  let segments = relative.split("/")
  var prefix = module_root.display()
  for index in range(segments.len()) {
    prefix = f"{prefix}/{segments[index]}"
    let node = Path(prefix)
    if (node.is_symlink() ?? false) {
      return Err(PackageError.Invalid(message: f"module path is a symlink: {relative}"))
    }
    if index + 1 == segments.len() {
      if node.is_file() ?? false {
        return Ok(true)
      }
      if node.exists() ?? false {
        return Err(PackageError.Invalid(message: f"module path is not a regular file: {relative}"))
      }
      return Ok(false)
    }
    if !(node.is_dir() ?? false) {
      if node.exists() ?? false {
        return Err(PackageError.Invalid(message: f"module path component is not a directory: {relative}"))
      }
      return Ok(false)
    }
  }
  Ok(false)
}

proc imports_of(text: Str, path: Str) -> Result[List[Str], Error] {
  let inspected = match syntax.inspect(text, false) {
    Ok(value) => value
    Err(_) => { return Err(invalid(f"module has syntax errors: {path}")) }
  }
  if inspected.diagnostics.len() > 0 {
    return Err(invalid(f"module has syntax errors: {path}"))
  }
  let use_pattern = regex.compile(USE_STATEMENT)?
  var imported: List[Str] = []
  for finding in inspected.findings {
    if finding.kind == "use" {
      let statement = text.byte_slice(finding.start, finding.end - finding.start)
      let captured = use_pattern.captures(statement)?
      if captured.len() > 1 and captured[1] != "" {
        let parts = [segment.trim() for segment in captured[1].split(".")]
        imported += [parts.join(separator: ".")]
      }
    }
  }
  Ok(imported)
}

proc is_standard(name: Str) -> Bool {
  !( "." in name ) and name in STANDARD_MODULES
}

proc is_builtin(name: Str) -> Bool {
  is_standard(name) or name in STDLIB_LIBRARIES
}

proc nested_archive(module_root: Str, entries: List[Str]) -> Result[Archive, Error] {
  let base = Path(module_root)
  if (base.is_symlink() ?? false) or !(base.is_dir() ?? false) {
    return Err(PackageError.Invalid(message: f"module root is not a directory: {base.display()}"))
  }
  if entries.len() == 0 {
    return Err(PackageError.Invalid(message: "nested package needs at least one --entry"))
  }
  var queued: Set[Str] = set.empty()
  var queue: List[Str] = []
  for entry in entries {
    if !valid_path(entry) {
      return Err(PackageError.Invalid(message: f"invalid module path: {entry}"))
    }
    if entry in queued {
      return Err(PackageError.Invalid(message: f"duplicate module name: {entry}"))
    }
    queued = queued.add(entry)
    queue += [entry]
  }
  var members: List[Member] = []
  var rows: List[ModuleRow] = []
  var index = 0
  while index < queue.len() {
    let path = queue[index]
    if !file_state(base, path)? {
      return Err(PackageError.Invalid(message: f"missing module file: {path}"))
    }
    let data = fp"{base.display()}/{path}".read_bytes()?
    let text = match data.utf8() {
      Ok(value) => value
      Err(_) => { return Err(invalid(f"module is not valid UTF-8: {path}")) }
    }
    for name in imports_of(text, path)? {
      if is_builtin(name) {
        continue
      }
      let relative = name.split(".").join(separator: "/") + ".xsh"
      if !valid_path(relative) {
        return Err(PackageError.Invalid(message: f"module {path} imports an invalid module name: {name}"))
      }
      let parent = parent_of(path)
      var resolved: Str? = null
      if parent != "" {
        let beside = f"{parent}/{relative}"
        if beside != path and file_state(base, beside)? {
          resolved = beside
        }
      }
      if resolved == null and relative != path and file_state(base, relative)? {
        resolved = relative
      }
      guard let chosen = resolved else {
        return Err(PackageError.Invalid(message: f"module {path} imports unknown module: {name}"))
      }
      if !(chosen in queued) {
        queued = queued.add(chosen)
        queue += [chosen]
      }
    }
    members += [Member(path:, data:)]
    rows += [ModuleRow(path:, digest: hash.sha256(data).hex())]
    index += 1
  }
  let ordered_paths = [item.path for item in members] |> sort |> collect()
  var by_path: Map[Member] = {}
  for item in members {
    by_path = by_path.set(item.path, item)
  }
  var ordered_members: List[Member] = []
  for path in ordered_paths {
    ordered_members += [by_path.get(path)?]
  }
  var by_row: Map[ModuleRow] = {}
  for row in rows {
    by_row = by_row.set(row.path, row)
  }
  var ordered_rows: List[ModuleRow] = []
  for path in ordered_paths {
    ordered_rows += [by_row.get(path)?]
  }
  Ok(Archive(data: zip_bytes(ordered_members)?, rows: ordered_rows))
}

proc runtime_revision() -> Result[Str, Error] {
  let exe = applet.current_exe()?
  let version = run.capture --text $exe --version
  if !version.status.ok {
    return Err(invalid("cannot read XSH runtime version"))
  }
  let pattern = regex.compile(RUNTIME_VERSION)?
  let captured = pattern.captures(version.stdout.trim())?
  if captured.len() < 2 or captured[1] == "" {
    return Err(invalid("XSH runtime does not report a pinned source revision"))
  }
  Ok(captured[1])
}

proc write_new(output: Path, data: Bytes) -> Result[Unit, Error] {
  if (output.is_symlink() ?? false) or (output.exists() ?? false) {
    return fail(f"[Errno 17] File exists: '{output.display()}'")
  }
  output.write(data, mode: 0o644)?
  Ok()
}

proc parse_options(arguments: List[Str]) -> Result[Options, Error] {
  var output: Str? = null
  var url: Str? = null
  var module_root: Str? = null
  var entries: List[Str] = []
  var index = 0
  while index < arguments.len() {
    let word = arguments[index]
    if word == "-h" or word == "--help" {
      print $usage()
      exit 0
    } else if word == "--url" or word == "--root" or word == "--entry" {
      if index + 1 >= arguments.len() {
        return Err(invalid(f"argument {word}: expected one argument"))
      }
      let value = arguments[index + 1]
      if word == "--url" {
        url = value
      } else if word == "--root" {
        if module_root != null {
          return Err(invalid("argument --root: repeated"))
        }
        module_root = value
      } else {
        entries += [value]
      }
      index += 2
    } else if word.starts_with("--url=") {
      url = word.byte_slice(6)
      index += 1
    } else if word.starts_with("--root=") {
      if module_root != null {
        return Err(invalid("argument --root: repeated"))
      }
      module_root = word.byte_slice(7)
      index += 1
    } else if word.starts_with("--entry=") {
      entries += [word.byte_slice(8)]
      index += 1
    } else if word.starts_with("-") {
      return Err(invalid(f"unrecognized arguments: {word}"))
    } else if output == null {
      output = word
      index += 1
    } else {
      return Err(invalid(f"unrecognized arguments: {word}"))
    }
  }
  if let selected = url {
    if !valid_url(selected)? {
      return Err(invalid("--url must be an HTTPS URL without whitespace"))
    }
  }
  if module_root == null and entries.len() > 0 {
    return Err(invalid("--entry requires --root"))
  }
  Ok(Options(output:, url:, root: module_root, entries:))
}

proc emit(destination: Path, built: Archive, url: Str?, nested: Bool) -> Result[Unit, Error] {
  let data = built.data
  var pin: Str? = null
  if nested {
    if url != null {
      pin = runtime_revision()?
    }
  }
  write_new(destination, data)?
  if let selected = url {
    print f"archive {selected} {data.len()} {hash.sha256(data).hex()}"
    if let revision = pin {
      print f"runtime {revision}"
    }
    for row in built.rows {
      print f"module {row.path} {row.digest}"
    }
  }
  Ok()
}

proc execute(arguments: List[Str]) -> Result[Unit, Error] {
  let options = parse_options(arguments)?
  guard let destination = options.output else {
    return fail("the following arguments are required: output")
  }
  if let module_root = options.root {
    if options.entries.len() == 0 {
      return fail("argument --root: expected at least one --entry")
    }
    return emit(Path(destination), nested_archive(module_root, options.entries)?, options.url, true)
  }
  emit(Path(destination), flat_archive()?, options.url, false)
}

match execute(args) {
  Ok(_) => {}
  Err(PackageError.Invalid {message}) => {
    eprint $usage()
    eprint f"package_xsh.xsh: error: {message}"
    exit 2
  }
  Err(failure) => {
    eprint f"package_xsh: {failure.message}"
    exit 1
  }
}

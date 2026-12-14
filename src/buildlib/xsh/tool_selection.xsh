##! Validate PATH selections and atomically publish Python-compatible receipts.
use lock_text
use tool_cache

## Selection validation failure.
export error SelectionError = Invalid | Shadowed
## One locked tool selection.
export type SelectionRecord = {tag: Str, version: Str, programs: Map[Str]}
proc read_receipt(receipt: Path) -> Result[Map[SelectionRecord], Error] {
  if !(receipt.exists() ?? false) { return Ok({}) }
  let text = receipt.read_text()?
  let value = match lock_text.decode_json(receipt, text) {
    Ok(document) => document
    Err(lock_text.LockDocumentError.Invalid {message}) => { return Err(SelectionError.Invalid(message)) }
    Err(failure) => { return Err(failure) }
  }
  # JSON decoding folds integral floats into integers; schema must be an integer token.
  let strings = regex.compile("\"(?:[^\"\\\\]|\\\\.)*\"")?
  if rx"[0-9][.eE]".matches(strings.replace(text, with: "")) {
    return Err(SelectionError.Invalid(f"{receipt}: not a schema 1 selection receipt"))
  }
  let invalid = SelectionError.Invalid(f"{receipt}: not a schema 1 selection receipt")
  let fields = match value.require(Map[Any]) {
    Ok(object) => object
    Err(_) => { return Err(invalid) }
  }
  if fields.keys() != ["schema", "tools"] or (fields.get("schema")?.require(Int) ?? 0) != 1 {
    return Err(invalid)
  }
  let records = match fields.get("tools")?.require(Map[Map[Any]]) {
    Ok(object) => object
    Err(_) => { return Err(invalid) }
  }
  for pair in records {
    if pair.value.keys() != ["programs", "tag", "version"] {
      return Err(invalid)
    }
  }
  match fields.get("tools")?.require(Map[SelectionRecord]) {
    Ok(selected) => Ok(selected)
    Err(_) => Err(invalid)
  }
}

proc executable(location: Path) -> Bool {
  match fs.stat(location, follow_symlinks: true) {
    Ok(stat) => stat.kind != "dir" and (fs.access(location, execute: true) ?? false)
    Err(_) => false
  }
}

proc which(name: Str, search: Str) -> Result[Path?, Error] {
  if "/" in name {
    let candidate = Path(name)
    return Ok(if executable(candidate) { candidate } else { null })
  }
  if search == "" { return Ok(null) }
  for directory in search.split(":") {
    let candidate = if directory == "" { Path(name) } else { fp"{directory}/{name}" }
    if executable(candidate) { return Ok(candidate) }
  }
  Ok(null)
}

# Python json.dumps defaults to ensure_ascii=True, including UTF-16 surrogate pairs.
proc hex4(value: Int) -> Str {
  let digits = "0123456789abcdef".split("")
  digits[value / 4096 % 16] + digits[value / 256 % 16] + digits[value / 16 % 16] + digits[value % 16]
}
proc ascii_json(text: Str) -> Result[Str, Error] {
  let data = bytes.from_text(text)
  var output = ""
  var i = 0
  while i < data.len() {
    let first = bytes.unpack_be(data.slice(i, 1), 1)?
    if first == 127 {
      output += "\\u007f"
      i += 1
    } else if first < 128 {
      output += data.slice(i, 1).utf8()?
      i += 1
    } else {
      let count = if first < 224 { 2 } else if first < 240 { 3 } else { 4 }
      var code = if count == 2 { first % 32 } else if count == 3 { first % 16 } else { first % 8 }
      var j = 1
      while j < count {
        code = code * 64 + bytes.unpack_be(data.slice(i + j, 1), 1)? % 64
        j += 1
      }
      if code <= 65535 { output += "\\u" + hex4(code) } else {
        let n = code - 65536
        output += "\\u" + hex4(55296 + n / 1024) + "\\u" + hex4(56320 + n % 1024)
      }
      i += count
    }
  }
  Ok(output)
}

## Resolve requested installed tools, revalidate all recorded programs against PATH,
## then atomically replace the schema-1 receipt. No installation is attempted.
export proc record_selection(lock_path: Path, names: List[Str], cache: Path, receipt: Path,
                             triple: Str, search_path: Str) -> Result[Map[SelectionRecord], Error] {
  if names.len() == 0 { return Err(SelectionError.Invalid("at least one tool is required")) }
  let inputs = tool_cache.cached_selections(lock_path, names, cache, triple)?
  var selected = read_receipt(receipt)?
  for index in range(0, names.len()) {
    let input = inputs[index]?
    let directory = input.directory
    var programs: Map[Str] = {}
    for program in input.programs {
      programs = programs.set(program, path.absolute(fp"{directory}/{program}")?.display())
    }
    selected = selected.set(names[index], SelectionRecord(tag: input.tag, version: input.version, programs: programs))
  }
  for item in selected {
    for program in item.value.programs {
      let found = which(program.key, search_path)?
      guard let location = found else {
        return Err(SelectionError.Shadowed(f"{item.key}: {program.key} is not on PATH; the locked program is {program.value}"))
      }
      if path.absolute(location)?.display() != program.value {
        return Err(SelectionError.Shadowed(f"{item.key}: PATH selects {location}, not the locked {program.value}"))
      }
    }
  }
  let text = ascii_json(json.encode({schema: 1, tools: selected}, pretty: true)?)? + "\n"
  let destination = path.absolute(receipt)?
  let parent = destination.parent()
  parent.mkdir(parents: true)?
  let root = fs.open_root(parent.resolve()?)?
  defer { root.close()? }
  root.write_atomic(destination.strip_prefix(parent)?, text, mode: 0o644, durability: .Full)?
  Ok(selected)
}

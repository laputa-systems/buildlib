##! Validate PATH selections and atomically publish Python-compatible receipts.
use tool_cache

## Selection validation failure.
export error SelectionError = Invalid | Shadowed
## One locked tool selection.
export type SelectionRecord = {tag: Str, version: Str, programs: Map[Str]}
type Entry = {tag: Str, version: Str}
type Lock = {tools: Map[Entry]}

# Kept local to this operation: cached_directory remains the authority for installation validation.
const PROGRAMS: Map[List[Str]] = {
  gluon: ["gluon-build", "meson", "ninja"], rg: ["rg"], fd: ["fd"], jaq: ["jaq"],
  "ast-grep": ["ast-grep"], bun: ["bun"], kache: ["kache", "kache-engine"],
  "kache-engine": ["kache-engine"], git: ["git"], ssh: ["ssh"], oxish: ["oxish"],
  cmake: ["cmake"], node: ["node"], cpython: ["python3"], llvm: ["clang"],
  "llvm-dev": ["llvm-config"], zig: ["zig"], "ffmpeg-runtime": ["ffmpeg", "ffprobe"],
  "ffmpeg-tools": ["ffmpeg", "ffprobe"], "ffmpeg-play-sdk": [],
  "ffmpeg-fixtures": ["ffmpeg", "ffprobe"], mold: ["mold"],
}

proc read_receipt(receipt: Path) -> Result[Map[SelectionRecord], Error] {
  if !(receipt.exists() ?? false) { return Ok({}) }
  let text = receipt.read_text()?
  # JSON decoding folds integral floats into integers; schema must be an integer token.
  let strings = regex.compile("\"(?:[^\"\\\\]|\\\\.)*\"")?
  if rx"[0-9][.eE]".matches(strings.replace(text, with: "")) {
    return Err(SelectionError.Invalid("receipt schema must be an integer"))
  }
  let value = json.decode(text)?
  let fields = value.require(Map[Any])?
  if fields.keys() != ["schema", "tools"] or fields.get("schema")?.require(Int)? != 1 {
    return Err(SelectionError.Invalid("not a schema 1 selection receipt"))
  }
  let records = fields.get("tools")?.require(Map[Map[Any]])?
  for pair in records {
    if pair.value.keys() != ["programs", "tag", "version"] {
      return Err(SelectionError.Invalid("not a schema 1 selection receipt"))
    }
  }
  fields.get("tools")?.require(Map[SelectionRecord])
}

proc executable(location: Path) -> Bool {
  (location.is_file() ?? false) and (fs.access(location, execute: true) ?? false)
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
  digits[(value / 4096) % 16] + digits[(value / 256) % 16] + digits[(value / 16) % 16] + digits[value % 16]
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
  var selected = read_receipt(receipt)?
  let lock = json.read(lock_path)?.require(Lock)?
  for name in names {
    let directory = tool_cache.cached_directory(lock_path, name, cache, triple)?
    let entry = lock.tools.get(name)?
    var programs: Map[Str] = {}
    for program in PROGRAMS.get(name)? {
      programs = programs.set(program, path.absolute(fp"{directory}/{program}")?.display())
    }
    selected = selected.set(name, SelectionRecord(tag: entry.tag, version: entry.version, programs: programs))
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
  receipt.parent().mkdir(parents: true)?
  receipt.write_atomic(text)?
  Ok(selected)
}

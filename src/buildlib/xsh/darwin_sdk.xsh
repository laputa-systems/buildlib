##! Link macOS arm64 programs without Xcode or the Command Line Tools.
##!
##! A linker needs to know which system library exports which symbol, not Apple's SDK. This
##! module writes that as text stubs from the table in `darwin_abi.xsh`, which holds only the
##! symbols owned programs import. Each stub lists its symbols, so a missing or misspelled one
##! fails at link time. `learn` extends the table from images the Apple linker already bound.

use darwin_abi
use macho_file

## The shipped table.
export const TABLE = darwin_abi.TABLE

## The table, a requested library or a stub tree is invalid.
export error DarwinSdkError = Invalid

## One system library: its identity, the stub files that stand for it, and its known symbols.
##
## The first file is the stub; the others are names the SDK keeps for the same library, as
## `libc` and `libm` are for `libSystem`, and become symlinks to it.
export type Library = {install_name: Str, current: Str, compatibility: Str, files: List[Str], symbols: List[Str]}

proc invalid(message: Str) -> Error {
  DarwinSdkError.Invalid(message)
}

## Read a table: a `library` line with the identity and stub files, then one symbol per line.
export proc parse(text: Str) -> Result[List[Library], Error] {
  var libraries: List[Library] = []
  var seen: Map[Bool] = {}
  for line in text.lines() {
    if line == "" { continue }
    let fields = line.fields()
    if fields[0] == "library" {
      if fields.len() < 5 { return Err(invalid(f"library line needs a name, two versions and a file: {line}")) }
      for file in fields[4..] {
        if file in seen { return Err(invalid(f"{file} stands for two libraries")) }
        if file.starts_with("/") or ".." in file or !file.ends_with(".tbd") { return Err(invalid(f"unsafe stub path {file}")) }
        seen[file] = true
      }
      libraries += [Library(install_name: fields[1], current: fields[2], compatibility: fields[3], files: fields[4..], symbols: [])]
    } else {
      if libraries.is_empty() or fields.len() != 1 or "'" in line { return Err(invalid(f"misplaced symbol line: {line}")) }
      let last = libraries[libraries.len() - 1]
      libraries[libraries.len() - 1] = {...last, symbols: last.symbols + [line]}
    }
  }
  Ok(libraries)
}

## Write a table that `parse` reads back unchanged.
export pure render(libraries: List[Library]) -> Str {
  var lines: List[Str] = []
  for library in libraries {
    lines += [(["library", library.install_name, library.current, library.compatibility] + library.files).join(separator: " ")]
    lines += library.symbols
  }
  lines.join(separator: "\n") + "\n"
}

## The stub file the SDK keeps for an install name.
export proc stub_path(install_name: Str) -> Result[Str, Error] {
  let name = Path(install_name).name
  if install_name.starts_with("/System/Library/Frameworks/") {
    Ok(f"System/Library/Frameworks/{name}.framework/{name}.tbd")
  } else if install_name.starts_with("/usr/lib/") {
    Ok(f"{Path(install_name).parent().relative_to(p"/").display()}/{name.split(".")[0]}.tbd")
  } else {
    Err(invalid(f"{install_name} is not a public system library"))
  }
}

## Add every system library and import of linked images to a table, sorted.
##
## A known library keeps its recorded versions and stub files.
export proc learn(known: List[Library], images: List[Path]) -> Result[List[Library], Error] {
  var libraries: Map[Library] = {}
  var symbols: Map[Map[Bool]] = {}
  for library in known {
    libraries[library.install_name] = library
    var names: Map[Bool] = {}
    for symbol in library.symbols { names[symbol] = true }
    symbols[library.install_name] = names
  }
  for image in images {
    for linked in macho_file.linked_libraries(image)? {
      if linked.install_name in libraries or linked.install_name.starts_with("@") { continue }
      libraries[linked.install_name] = Library(install_name: linked.install_name, current: linked.current,
                                               compatibility: linked.compatibility, files: [stub_path(linked.install_name)?], symbols: [])
      symbols[linked.install_name] = {}
    }
    for found in macho_file.imports(image)? {
      if found.install_name.starts_with("@") { continue }
      var names = symbols.get(found.install_name)?
      names[found.symbol] = true
      symbols[found.install_name] = names
    }
  }
  var result: List[Library] = []
  for {key, value} in libraries {
    result += [{...value, symbols: symbols.get(key)?.keys()}]
  }
  # Names come from the images: one with a space or newline would read back as something else.
  if parse(render(result))? != result { return Err(invalid("an image names a library or symbol the table cannot hold")) }
  Ok(result)
}

## The text-based stub of one library.
export pure stub(library: Library) -> Str {
  let quoted = [f"'{symbol}'" for symbol in library.symbols]
  let exports = if quoted.is_empty() { "" } else {
    f"exports:\n  - targets: [ arm64-macos ]\n    symbols: [ {quoted.join(separator: ",\n               ")} ]\n"
  }
  f"--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\ninstall-name: '{library.install_name}'\n"
    + f"current-version: {library.current}\ncompatibility-version: {library.compatibility}\n{exports}...\n"
}

# Each file of the table: a stub's text, or the relative target of an alias.
type Entry = {text: Str, target: Str?}

pure alias_target(file: Str, stub_file: Str) -> Str {
  let depth = file.split("/").len() - 1
  ([".." for _ in range(depth)] + [stub_file]).join(separator: "/")
}

proc expected(libraries: List[Library]) -> Result[Map[Entry], Error] {
  var files: Map[Entry] = {}
  for library in libraries {
    for file in library.files {
      files[file] = if file == library.files[0] {
        Entry(text: stub(library), target: null)
      } else {
        Entry(text: "", target: alias_target(file, library.files[0]))
      }
    }
  }
  Ok(files)
}

proc present(root: Path) -> Result[List[Str], Error] {
  if !root.exists()? { return Ok([]) }
  let base = path.absolute(root)?
  Ok([entry.path.relative_to(base).display() for entry in fs.walk(base, gitignore: false, hidden: true)? if entry.kind != "dir"])
}

proc current(path: Path, entry: Entry) -> Result[Bool, Error] {
  let linked = path.is_symlink()?
  if let target = entry.target {
    Ok(linked and path.readlink()?.display() == target)
  } else {
    Ok(!linked and path.read_text()? == entry.text)
  }
}

## Write the stubs of `libSystem`, the named libraries and those already in `root`.
##
## Name a library as the linker does: `AppKit` for a framework, `libobjc` for `-lobjc`.
export proc write(root: Path, names: List[Str], libraries: List[Library] = parse(darwin_abi.TABLE)?) -> Result[List[Str], Error] {
  let files = expected(libraries)?
  let existing = present(root)?
  var wanted = existing
  for library in libraries {
    if "usr/lib/libSystem.tbd" in library.files { wanted += library.files }
  }
  for name in names {
    let found = [file for file in files.keys() if Path(file).name == f"{name}.tbd"]
    if found.is_empty() { return Err(invalid(f"the table has no {name}; learn it from an image that links it")) }
    for library in libraries {
      if found[0] in library.files { wanted += [library.files[0]] }
    }
    wanted += found
  }
  let chosen = wanted |> sort |> unique-by . |> collect()
  for file in chosen {
    if !(file in files) { return Err(invalid(f"{root / file} is not a stub of the table")) }
  }
  for file in chosen {
    let target = root / file
    target.parent.mkdir(parents: true)?
    let entry = files.get(file)?
    if let source = entry.target {
      if file in existing { target.remove()? }
      fs.symlink(Path(source), target)?
    } else {
      target.write_atomic(entry.text)?
    }
  }
  Ok(chosen)
}

## Fail unless every file under `root` is the table's current stub.
export proc check(root: Path, libraries: List[Library] = parse(darwin_abi.TABLE)?) -> Result[Unit, Error] {
  let files = expected(libraries)?
  let found = present(root)?
  if !("usr/lib/libSystem.tbd" in found) { return Err(invalid(f"{root} has no libSystem stub")) }
  for file in found {
    if !(file in files) or !current(root / file, files.get(file)?)? {
      return Err(invalid(f"{root / file} differs from the table; run darwin_sdk.xsh write {root}"))
    }
  }
  Ok()
}

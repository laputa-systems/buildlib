use binaries
use darwin_sdk
use macho_file

type Bound = {symbol: Str, ordinal: Int}

proc dylib(name: Str, current: Int, compatibility: Int) -> Result[Bytes, Error] {
  let text = bytes.concat([bytes.from_text(name), bytes.zero(8 - name.byte_len() % 8)?])
  binaries.macho_command(macho_file.LC_LOAD_DYLIB, bytes.concat([
    binaries.le(24, 4)?, binaries.le(0, 4)?, binaries.le(current, 4)?, binaries.le(compatibility, 4)?, text,
  ]))
}

# One defined symbol precedes the undefined ones, so the dynamic symbol table's start index matters.
proc image(path: Path, libraries: List[Bytes], bound: List[Bound], extra_count: Int = 0) -> Result[Path, Error] {
  var strings = bytes.from_ints([0])?
  var entries = bytes.concat([binaries.le(0, 4)?, bytes.from_ints([15, 1, 0, 0])?, bytes.zero(8)?])
  for item in bound {
    entries = bytes.concat([entries, binaries.le(strings.len(), 4)?, bytes.from_ints([1, 0, 0, item.ordinal])?, bytes.zero(8)?])
    strings = bytes.concat([strings, bytes.from_text(item.symbol), bytes.from_ints([0])?])
  }
  let trailer = bytes.concat([entries, strings])
  let start = 32 + bytes.concat(libraries).len() + 24 + 80
  let symtab = binaries.macho_command(macho_file.LC_SYMTAB, bytes.concat([
    binaries.le(start, 4)?, binaries.le(bound.len() + 1, 4)?, binaries.le(start + entries.len(), 4)?, binaries.le(strings.len(), 4)?,
  ]))?
  let dynamic = binaries.macho_command(macho_file.LC_DYSYMTAB, bytes.concat([
    bytes.zero(16)?, binaries.le(1, 4)?, binaries.le(bound.len() + extra_count, 4)?, bytes.zero(48)?,
  ]))?
  path.write(binaries.macho_image(libraries + [symtab, dynamic], trailer: trailer)?)
  Ok(path)
}

proc lib_system() -> Result[Bytes, Error] { dylib("/usr/lib/libSystem.B.dylib", binaries.version(1359, 40, 3), binaries.version(1, 0)) }
proc appkit() -> Result[Bytes, Error] {
  dylib("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit", binaries.version(2775, 20), binaries.version(45, 0))
}

const SAMPLE = "library /usr/lib/libSystem.B.dylib 1359.40.3 1.0 usr/lib/libSystem.tbd usr/lib/libc.tbd\n_abort\n_realpath$DARWIN_EXTSN\nlibrary /usr/lib/libobjc.A.dylib 228.0 1.0 usr/lib/libobjc.tbd\n_objc_msgSend\n"

test test_imports_name_the_library_the_linker_bound { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let path = image(dir / "app", [appkit()?, lib_system()?], [Bound(symbol: "_abort", ordinal: 2), Bound(symbol: "_NSBeep", ordinal: 1)])?
  assert macho_file.imports(path)? == [
    macho_file.Import(symbol: "_abort", install_name: "/usr/lib/libSystem.B.dylib"),
    macho_file.Import(symbol: "_NSBeep", install_name: "/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"),
  ]
  assert macho_file.linked_libraries(path)?[1] == macho_file.LinkedLibrary(install_name: "/usr/lib/libSystem.B.dylib", current: "1359.40.3", compatibility: "1.0")
}

test test_imports_without_a_library_or_outside_the_file_are_refused { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  for ordinal in [0, 2, 254, 255] {
    let path = image(fp"{dir}/flat-{ordinal}", [lib_system()?], [Bound(symbol: "_lost", ordinal:)])?
    match macho_file.imports(path) {
      Err(failure) => assert "_lost names no library" in failure.message, failure.message
      Ok(_) => assert false, f"ordinal {ordinal} was accepted"
    }
  }
  let past = image(fp"{dir}/past", [lib_system()?], [Bound(symbol: "_abort", ordinal: 1)], extra_count: 1)?
  match macho_file.imports(past) {
    Err(failure) => assert "runs past the file" in failure.message, failure.message
    Ok(_) => assert false, "an overlong symbol table was accepted"
  }
}

test test_images_without_one_readable_symbol_table_are_refused { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let narrow = dir / "narrow"
  narrow.write(bytes.concat([binaries.le(4277009102, 4)?, binaries.le(7, 4)?, binaries.le(0, 4)?, binaries.le(2, 4)?, bytes.zero(12)?]))
  match macho_file.imports(narrow) {
    Err(failure) => assert "imports are read from 64-bit images only" in failure.message, failure.message
    Ok(_) => assert false, "a 32-bit image was accepted"
  }
  let stripped = dir / "stripped"
  stripped.write(binaries.macho_image([lib_system()?])?)
  match macho_file.imports(stripped) {
    Err(failure) => assert "expected one LC_SYMTAB, found 0" in failure.message, failure.message
    Ok(_) => assert false, "an image without a symbol table was accepted"
  }
  let path = image(dir / "app", [lib_system()?], [Bound(symbol: "_abort", ordinal: 1)])?
  let whole = path.read_bytes()?
  let entry = whole.len() - 8 - 16
  path.write(bytes.concat([whole.slice(0, entry), binaries.le(8, 4)?, whole.slice(entry + 4)]))
  match macho_file.imports(path) {
    Err(failure) => assert "symbol name offset 8 is outside the string table" in failure.message, failure.message
    Ok(_) => assert false, "a name outside the string table was accepted"
  }
}

test test_learning_merges_images_and_keeps_known_identities { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let path = image(dir / "app", [dylib("@rpath/libown.dylib", 65536, 65536)?, appkit()?, dylib("/usr/lib/libSystem.B.dylib", 65536, 65536)?],
                   [Bound(symbol: "_own", ordinal: 1), Bound(symbol: "_NSBeep", ordinal: 2), Bound(symbol: "_write", ordinal: 3), Bound(symbol: "_abort", ordinal: 3)])?
  let learned = darwin_sdk.learn(darwin_sdk.parse(SAMPLE)?, [path])?
  assert darwin_sdk.render(learned) == "library /System/Library/Frameworks/AppKit.framework/Versions/C/AppKit 2775.20 45.0 System/Library/Frameworks/AppKit.framework/AppKit.tbd\n_NSBeep\n"
    + SAMPLE.replace("_abort\n_realpath$DARWIN_EXTSN\n", with: "_abort\n_realpath$DARWIN_EXTSN\n_write\n")
  assert darwin_sdk.parse(darwin_sdk.render(learned))? == learned
}

test test_learning_refuses_names_the_table_cannot_hold { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let hostile = image(dir / "hostile", [lib_system()?], [Bound(symbol: "_a\nlibrary /usr/lib/libevil.dylib 1.0 1.0 usr/lib/libevil.tbd", ordinal: 1)])?
  assert darwin_sdk.learn([], [hostile]) is Err(_)
  let spaced = image(dir / "spaced", [dylib("/usr/lib/libfoo bar.dylib", 65536, 65536)?], [])?
  assert darwin_sdk.learn([], [spaced]) is Err(_)
  let twins = image(dir / "twins", [dylib("/usr/lib/libz.dylib", 65536, 65536)?, dylib("/usr/lib/libz.1.dylib", 65536, 65536)?], [])?
  assert darwin_sdk.learn([], [twins]) is Err(_)
}

test test_stub_paths_follow_the_sdk_layout {
  assert darwin_sdk.stub_path("/usr/lib/libobjc.A.dylib")? == "usr/lib/libobjc.tbd"
  assert darwin_sdk.stub_path("/usr/lib/swift/libswiftCore.dylib")? == "usr/lib/swift/libswiftCore.tbd"
  assert darwin_sdk.stub_path("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit")? == "System/Library/Frameworks/AppKit.framework/AppKit.tbd"
}

test test_a_private_library_is_not_learned { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let path = image(dir / "app", [dylib("/System/Library/PrivateFrameworks/X.framework/Versions/A/X", 65536, 65536)?], [])?
  assert darwin_sdk.learn([], [path]) is Err(_)
}

test test_stubs_list_every_symbol_and_repeat_aliased_libraries { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let libraries = darwin_sdk.parse(SAMPLE)?
  let root = dir / "sdk"
  assert darwin_sdk.write(root, ["libobjc"], libraries:)? == ["usr/lib/libSystem.tbd", "usr/lib/libc.tbd", "usr/lib/libobjc.tbd"]
  let system = (root / "usr/lib/libSystem.tbd").read_text()?
  assert system == """--- !tapi-tbd
tbd-version: 4
targets: [ arm64-macos ]
install-name: '/usr/lib/libSystem.B.dylib'
current-version: 1359.40.3
compatibility-version: 1.0
exports:
  - targets: [ arm64-macos ]
    symbols: [ '_abort',
               '_realpath$DARWIN_EXTSN' ]
...
"""
  assert (root / "usr/lib/libc.tbd").readlink()?.display() == "../../usr/lib/libSystem.tbd"
  assert (root / "usr/lib/libc.tbd").read_text()? == system
  darwin_sdk.check(root, libraries:)?
}

test test_drift_and_foreign_files_are_refused { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let libraries = darwin_sdk.parse(SAMPLE)?
  let root = dir / "sdk"
  assert darwin_sdk.check(root, libraries:) is Err(_)
  let _ = darwin_sdk.write(root, [], libraries:)?
  let stub = root / "usr/lib/libSystem.tbd"
  stub.write("stale")
  assert darwin_sdk.check(root, libraries:) is Err(_)
  let _ = darwin_sdk.write(root, [], libraries:)?
  darwin_sdk.check(root, libraries:)?
  let alias = root / "usr/lib/libc.tbd"
  alias.remove()?
  alias.write(stub.read_text()?)
  assert darwin_sdk.check(root, libraries:) is Err(_)
  let _ = darwin_sdk.write(root, [], libraries:)?
  darwin_sdk.check(root, libraries:)?
  (root / "usr/lib/libextra.tbd").write("foreign")
  assert darwin_sdk.check(root, libraries:) is Err(_)
  match darwin_sdk.write(root, [], libraries:) {
    Err(failure) => assert "libextra.tbd is not a stub of the table" in failure.message, failure.message
    Ok(_) => assert false, "a foreign file was accepted"
  }
  assert darwin_sdk.write(fp"{dir}/other", ["Missing"], libraries:) is Err(_)
}

test test_a_symlinked_directory_is_not_written_through { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk")?
  let libraries = darwin_sdk.parse(SAMPLE)?
  let root = dir / "sdk"
  (dir / "outside/lib").mkdir(parents: true)?
  root.mkdir()?
  fs.symlink(p"../outside", root / "usr")?
  assert darwin_sdk.write(root, [], libraries:) is Err(_)
  assert !(dir / "outside/lib/libSystem.tbd").exists()?
}

test test_malformed_tables_are_refused {
  for text in [
    "_early\n", "library /usr/lib/libz.1.dylib 1.0 1.0\n", "library /usr/lib/liba.dylib 1.0 1.0 ../a.tbd\n",
    "library /usr/lib/liba.dylib 1.0 1.0 /a.tbd\n", "library /usr/lib/liba.dylib 1.0 1.0 a.h\n",
    "library /a 1.0 1.0 a.tbd\nlibrary /b 1.0 1.0 a.tbd\n", "library /a 1.0 1.0 a.tbd\n_two words\n", "library /a 1.0 1.0 a.tbd\n_quo'te\n",
  ] {
    assert darwin_sdk.parse(text) is Err(_), text
  }
}

test test_the_shipped_table_is_canonical {
  let shipped = darwin_sdk.parse(darwin_sdk.TABLE)?
  assert darwin_sdk.learn(shipped, [])? == shipped
}

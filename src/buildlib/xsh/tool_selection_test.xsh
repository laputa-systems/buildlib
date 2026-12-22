use tool_cache
use tool_selection

const TRIPLE = "x86_64-unknown-linux-musl"
const DIGEST_RG = "1111111111111111111111111111111111111111111111111111111111111111"
const DIGEST_CPY = "2222222222222222222222222222222222222222222222222222222222222222"
const DIGEST_GLUON = "3333333333333333333333333333333333333333333333333333333333333333"
const DIGEST_KACHE = "4444444444444444444444444444444444444444444444444444444444444444"
const DIGEST_ENGINE = "5555555555555555555555555555555555555555555555555555555555555555"

type PinRec = {name: Str, size: Int, sha256: Str}
type EntryRec = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[PinRec]}
type LockTool = {tool: Str, repository: Str, product: Str, tag: Str, version: Str, triple: Str, asset: Str,
                 sha256: Str, size: Int}

proc tool_spec(tool: Str, repository: Str, tag: Str, version: Str, triple: Str, asset: Str, sha256: Str) -> LockTool {
  LockTool(tool:, repository:, product: tool, tag:, version:, triple:, asset:, sha256:, size: 1)
}

proc write_lock_file(ctx: TestContext, name: Str, tools: List[LockTool]) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  var entries: Map[EntryRec] = {}
  for item in tools {
    let assets: Map[PinRec] = {[item.triple]: PinRec(name: item.asset, size: item.size, sha256: item.sha256)}
    entries = entries.set(item.tool, EntryRec(repository: item.repository, product: item.product, tag: item.tag,
                                              version: item.version, assets:))
  }
  let path = fp"{directory}/tools.json"
  path.write(json.encode({schema: 1, tools: entries})?)
  Ok(path)
}

proc install_programs(root: Path, directory: Str, programs: List[Str]) -> Result[Path, Error] {
  let target = if directory == "" { root } else { fp"{root}/{directory}" }
  target.mkdir(parents: true)?
  for name in programs {
    let path = fp"{target}/{name}"
    path.write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  }
  Ok(target)
}

proc standard_lock(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let tools = [
    tool_spec("rg", "laputa-systems/rg", "release-rg", "", TRIPLE, f"rg-{TRIPLE}.tar.xz", DIGEST_RG),
    tool_spec("cpython", "laputa-systems/python-build", "release-cpython", "3.15.1", TRIPLE,
              f"cpython-3.15.1-{TRIPLE}.tar.xz", DIGEST_CPY),
    tool_spec("gluon", "laputa-systems/gluon", "release-gluon", "", TRIPLE, f"gluon-{TRIPLE}.tar.xz", DIGEST_GLUON),
  ]
  write_lock_file(ctx, name, tools)
}

proc kache_lock(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let tools = [
    tool_spec("kache", "joshuarli/kache", "release", "", TRIPLE, f"kache-{TRIPLE}-static.tar.xz", DIGEST_KACHE),
    tool_spec("kache-engine", "joshuarli/kache", "release", "", TRIPLE, f"kache-engine-{TRIPLE}-static.tar.xz", DIGEST_ENGINE),
  ]
  write_lock_file(ctx, name, tools)
}

proc selected_json(receipt: Path) -> Result[Map[Any], Error] {
  Ok(json.decode(receipt.read_text()?)?.require(Map[Any])?)
}

proc programs_of(records: Map[tool_selection.SelectionRecord], tool: Str) -> Result[Map[Str], Error] {
  Ok(records.get(tool)?.programs)
}

test test_selection_and_retained_with_paired_kache { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-kache")?
  let lock = kache_lock(ctx, "selection-kache-lock")?
  let cache = fp"{directory}/cache"
  let hash = tool_cache.cache_key(lock, ["kache"], TRIPLE)?
  let dir = fp"{cache}/kache/{hash}"
  dir.mkdir(parents: true)?
  let _ = install_programs(dir, "", ["kache", "kache-engine"])?
  let receipt = fp"{directory}/selected.json"
  let path = dir.display()
  let records = tool_selection.record_selection(lock, ["kache"], cache, receipt, TRIPLE, path)?
  let expected: Map[Str] = {kache: f"{path}/kache", "kache-engine": f"{path}/kache-engine"}
  assert programs_of(records, "kache")? == expected
  assert fp"{receipt}".read_text()?.ends_with("\n")
  assert json.encode(records.get("kache")?.tag)? == "\"release\""
  let first = selected_json(receipt)?
  assert first.get("schema")? == 1
}

test test_record_selection_writes_receipt_and_keeps_earlier_tools { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-retain")?
  let lock = standard_lock(ctx, "selection-standard-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let cpython = install_programs(fp"{cache}/cpython/{DIGEST_CPY}", "bin", ["python3"])?
  let gluon = install_programs(fp"{cache}/gluon/{DIGEST_GLUON}", "", ["gluon-build", "meson", "ninja"])?
  let receipt = fp"{directory}/runner temp/laputa-tools/selected.json"
  let search = f"{rg.display()}:{cpython.display()}"
  let first = tool_selection.record_selection(lock, ["rg", "cpython"], cache, receipt, TRIPLE, search)?
  let expected_rg: Map[Str] = {rg: f"{rg.display()}/rg"}
  let expected_python: Map[Str] = {python3: f"{cpython.display()}/python3"}
  assert programs_of(first, "rg")? == expected_rg
  assert programs_of(first, "cpython")? == expected_python
  let text = receipt.read_text()?
  assert text.starts_with("{\n  \"schema\": 1,\n  \"tools\": {\n"), text
  assert "\"tag\": \"release-rg\"" in text and "\"version\": \"3.15.1\"" in text
  assert text.ends_with("}\n")
  let second = tool_selection.record_selection(lock, ["gluon"], cache, receipt, TRIPLE,
    f"{gluon.display()}:{rg.display()}:{cpython.display()}")?
  assert second.len() == 3
  let expected_gluon: Map[Str] = {
    "gluon-build": f"{gluon.display()}/gluon-build", meson: f"{gluon.display()}/meson",
    ninja: f"{gluon.display()}/ninja",
  }
  assert programs_of(second, "gluon")? == expected_gluon
  assert json.encode(selected_json(receipt)?)? == json.encode(json.decode(receipt.read_text()?)?)?
}

test test_first_executable_and_unchanged_failures { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-path")?
  let lock = standard_lock(ctx, "selection-path-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let cpython = install_programs(fp"{cache}/cpython/{DIGEST_CPY}", "bin", ["python3"])?
  let receipt = fp"{directory}/selected.json"
  let shadow = fp"{directory}/shadow"
  shadow.mkdir()?
  fp"{shadow}/decoy".write("decoy")
  fs.symlink(p"decoy", fp"{shadow}/rg")?
  let search = f"{shadow.display()}:{rg.display()}:{cpython.display()}"
  let _ = tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, search)?
  let before = receipt.read_bytes()?
  fp"{shadow}/decoy".chmod(0o755)?
  match tool_selection.record_selection(lock, ["cpython"], cache, receipt, TRIPLE, search) {
    Err(tool_selection.SelectionError.Shadowed {message}) => assert message == f"rg: PATH selects {shadow.display()}/rg, not the locked {rg.display()}/rg", message
    else => fail "a shadowed PATH was accepted"
  }
  assert receipt.read_bytes()? == before
  receipt.remove()?
  match tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, search) {
    Err(tool_selection.SelectionError.Shadowed) => {}
    else => fail "a shadowed PATH was accepted"
  }
  assert ! receipt.exists()?
  match tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, cpython.display()) {
    Err(tool_selection.SelectionError.Shadowed {message}) => assert message == f"rg: rg is not on PATH; the locked program is {rg.display()}/rg", message
    else => fail "a missing program was accepted"
  }
  fp"{rg.display()}/rg".remove()?
  match tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, search) {
    Err(tool_cache.CacheError.Unavailable {message}) => assert "missing or not executable" in message, message
    else => fail "a removed program was accepted"
  }
}

test test_bad_receipt_is_unchanged { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-bad-receipt")?
  let lock = standard_lock(ctx, "selection-bad-receipt-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let receipt = fp"{directory}/selected.json"
  for document in [
    "{\"schema\": 1.0, \"tools\": {}}",
    "{\"schema\": true, \"tools\": {}}",
    "{\"schema\": 1, \"tools\": {}, \"extra\": 1}",
    "{\"schema\": 1, \"tools\": {\"rg\": {\"tag\": \"a\", \"version\": \"\", \"programs\": {\"rg\": 1}}}}",
    "{\"schema\": 1, \"tools\": {\"rg\": {\"tag\": \"a\", \"version\": \"\", \"programs\": {}, \"extra\": 1}}}",
    "{\"schema\": 2, \"tools\": {}}",
    "{\"schema\": 1}",
    "{\"schema\": 1, \"tools\": []}",
    "{\"schema\": 1, \"tools\": {\"rg\": {\"tag\": 1, \"version\": \"\", \"programs\": {}}}}",
    "{\"schema\": 1, \"tools\": {\"rg\": {\"tag\": \"t\", \"version\": null, \"programs\": {}}}}",
  ] {
    receipt.write(document)
    let before = receipt.read_bytes()?
    match tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, rg.display()) {
      Err(tool_selection.SelectionError.Invalid {message}) => assert message == f"{receipt}: not a schema 1 selection receipt", message
      else => fail f"{document} was accepted"
    }
    assert receipt.read_bytes()? == before
  }
  receipt.write("{\"schema\": 1, \"tools\": {}}")
  let selected = tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, rg.display())?
  assert selected.get("rg")?.tag == "release-rg"
}

test test_lexical_paths_are_recorded_absolute_and_retained_missing_fails { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-lexical")?
  let lock = standard_lock(ctx, "selection-lexical-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let cpython = install_programs(fp"{cache}/cpython/{DIGEST_CPY}", "bin", ["python3"])?
  let alias = fp"{directory}/alias"
  fs.symlink(cache, alias)?
  let alias_rg = fp"{alias}/rg/{DIGEST_RG}"
  let receipt = fp"{directory}/selected.json"
  let selected = tool_selection.record_selection(lock, ["rg"], alias, receipt, TRIPLE, alias_rg.display())?
  let expected_alias: Map[Str] = {rg: f"{alias_rg.display()}/rg"}
  assert programs_of(selected, "rg")? == expected_alias
  match tool_selection.record_selection(lock, ["rg"], alias, receipt, TRIPLE, rg.display()) {
    Err(tool_selection.SelectionError.Shadowed {message}) => assert message == f"rg: PATH selects {rg.display()}/rg, not the locked {alias_rg.display()}/rg", message
    else => fail "a real path satisfied the locked alias path"
  }
  match tool_selection.record_selection(lock, ["cpython"], cache, receipt, TRIPLE, cpython.display()) {
    Err(tool_selection.SelectionError.Shadowed {message}) => assert "rg is not on PATH" in message, message
    else => fail "a retained missing program was accepted"
  }
}

test test_unwritable_publication_leaves_existing_bytes { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-unwritable")?
  let lock = standard_lock(ctx, "selection-unwritable-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let locked = fp"{directory}/locked"
  locked.mkdir()
  let receipt = fp"{locked}/selected.json"
  let _ = tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, rg.display())?
  let before = receipt.read_bytes()?
  let mode = fs.stat(locked, follow_symlinks: false)?.mode.bit_and(0o7777)
  locked.chmod(0o555)
  if ! (fs.access(locked, write: true) ?? false) {
    let outcome = tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, rg.display())
    assert outcome is Err(_)
    assert receipt.read_bytes()? == before
  }
  locked.chmod(mode)
}

test test_missing_program_and_ordering_of_program_checks { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-order")?
  let lock = standard_lock(ctx, "selection-order-lock")?
  let cache = fp"{directory}/cache"
  let receipt = fp"{directory}/selected.json"
  receipt.write("{\"schema\": 1, \"tools\": {\"rg\": {\"tag\": \"t\", \"version\": \"\", \"programs\": {\"rg\": \"/locked/rg\"}}, \"cpython\": {\"tag\": \"t\", \"version\": \"3.15\", \"programs\": {\"python3.15\": \"/locked/python3.15\", \"python3\": \"/locked/python3\"}}}}")
  let original = receipt.read_bytes()?
  match tool_selection.record_selection(lock, [], cache, receipt, TRIPLE, "") {
    Err(tool_selection.SelectionError.Invalid {message}) => assert message == "at least one tool is required", message
    else => fail "an empty tool list was accepted"
  }
  assert receipt.read_bytes()? == original
  match tool_selection.record_selection(lock, ["rg"], cache, receipt, TRIPLE, "") {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message.starts_with(f"rg: locked tool is not installed at {cache}/rg/{DIGEST_RG}"), message
    else => fail "an uninstalled tool was accepted"
  }
  assert receipt.read_bytes()? == original
}

test test_program_names_table { |_|
  let expected: Map[List[Str]] = {
    gluon: ["gluon-build", "meson", "ninja"],
    rg: ["rg"],
    fd: ["fd"],
    jaq: ["jaq"],
    "ast-grep": ["ast-grep"],
    gh: ["gh"],
    shuck: ["shuck", "shellcheck"],
    bun: ["bun"],
    kache: ["kache", "kache-engine"],
    "kache-engine": ["kache-engine"],
    git: ["git"],
    ssh: ["ssh"],
    oxish: ["oxish"],
    cmake: ["cmake"],
    node: ["node"],
    cpython: ["python3"],
    llvm: ["clang"],
    "llvm-dev": ["llvm-config"],
    zig: ["zig"],
    forge: ["forge"],
    "ffmpeg-runtime": ["ffmpeg", "ffprobe"],
    "ffmpeg-tools": ["ffmpeg", "ffprobe"],
    "ffmpeg-play-sdk": [],
    "ffmpeg-fixtures": ["ffmpeg", "ffprobe"],
    mold: ["mold"],
  }
  assert tool_cache.program_names("rg")? == ["rg"]
  for entry in expected {
    assert tool_cache.program_names(entry.key)? == entry.value, entry.key
  }
}

test test_record_selection_writes_exact_receipt_bytes { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-exact")?
  let lock = standard_lock(ctx, "selection-exact-lock")?
  let cache = fp"{directory}/cache"
  let rg = install_programs(fp"{cache}/rg/{DIGEST_RG}", "", ["rg"])?
  let cpython = install_programs(fp"{cache}/cpython/{DIGEST_CPY}", "bin", ["python3"])?
  let receipt = fp"{directory}/selected.json"
  let _ = tool_selection.record_selection(lock, ["rg", "cpython"], cache, receipt, TRIPLE,
    f"{rg.display()}:{cpython.display()}")?
  let expected = "{\n  \"schema\": 1,\n  \"tools\": {\n    \"cpython\": {\n      \"programs\": {\n        \"python3\": \"" +
    f"{cpython.display()}/python3" + "\"\n      },\n      \"tag\": \"release-cpython\",\n      \"version\": \"3.15.1\"\n    },\n    \"rg\": {\n      \"programs\": {\n        \"rg\": \"" +
    f"{rg.display()}/rg" + "\"\n      },\n      \"tag\": \"release-rg\",\n      \"version\": \"\"\n    }\n  }\n}\n"
  assert receipt.read_text()? == expected, receipt.read_text()?
}

test test_record_selection_records_relative_installs_by_absolute_path { |ctx|
  let directory = test.temp_dir(ctx, name: "selection-relative")?
  let lock = standard_lock(ctx, "selection-relative-lock")?
  let root = fp"{directory}/cache"
  let _ = install_programs(fp"{root}/rg/{DIGEST_RG}", "", ["rg"])?
  let receipt = fp"{directory}/selected.json"
  let search = f"cache/rg/{DIGEST_RG}"
  let outcome = cd (directory) {
    tool_selection.record_selection(lock, ["rg"], Path("cache"), receipt, TRIPLE, search)
  }
  let selected = outcome?
  let programs = selected.get("rg")?.programs
  let expected_programs: Map[Str] = {rg: f"{root}/rg/{DIGEST_RG}/rg"}
  assert programs == expected_programs, json.encode(programs)?
}

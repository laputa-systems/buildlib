use tool_cache
use tool_lock
use targets

const DARWIN = "aarch64-apple-darwin"
const LINUX_AARCH64 = "aarch64-unknown-linux-musl"
const LINUX_X86 = "x86_64-unknown-linux-musl"
const DIGEST_A = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const DIGEST_B = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
const DIGEST_C = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"

proc fetch_from(url: Str) -> Result[Bytes, Error] {
  let directory = env.get_or("RELEASE_FIXTURE", "")?
  let documents = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in documents {
    return Err(NetError.Status(message: "missing", status: 404))
  }
  Ok(bytes.from_text(documents.get(url)?.require(Str)?))
}

proc sums_for(names: List[Str]) -> Result[Str, Error] {
  let digests = [DIGEST_A, DIGEST_B, DIGEST_C]
  var text = ""
  var index = 0
  for name in names {
    let digest = digests[index % digests.len()]
    text += f"{digest}  {name}\n"
    index += 1
  }
  Ok(text)
}

proc api_for(names: List[Str], sizes: List[Int] = [10, 20, 30]) -> Result[Str, Error] {
  var names_json: List[Str] = []
  var index = 0
  for name in names {
    let size = sizes[index % sizes.len()]
    names_json += ["{\"name\":" + json.encode(name)? + ",\"size\":" + f"{size}" + "}"]
    index += 1
  }
  Ok("{\"assets\":[" + names_json.join(separator: ",") + "]}")
}

proc configured(ctx: TestContext, name: Str, tool: Str, tag: Str, sums: Str?, api: Str?) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let repository = match tool_cache.release_rules(tool) {
    Ok(rules) => rules.repository
    Err(_) => "laputa-systems/unknown"
  }
  let checksum_name = if tool == "mold" { "checksums" } else { "SHA256SUMS" }
  let encoded = tag.replace(" ", with: "%20").replace("é", with: "%C3%A9")
  let sums_url = f"https://github.com/{repository}/releases/download/{encoded}/{checksum_name}"
  let tag_url = if tool == "mold" { tag } else { encoded }
  let api_url = f"https://api.github.com/repos/{repository}/releases/tags/{tag_url}"
  var documents: Map[Str] = {}
  if let body = sums { documents = documents.set(sums_url, body) }
  if let body = api { documents = documents.set(api_url, body) }
  fp"{directory}/urls.json".write(json.encode(documents)?)
  Ok(directory)
}

proc lock_in(directory: Path, tool: Str, tag: Str) -> Result[tool_lock.LockedEntry, Error] {
  let inner = env ({RELEASE_FIXTURE: directory.display()}) {
    tool_lock.lock_entry(tool, tag, fetch_from)
  }?
  inner
}

proc assets_of(entry: tool_lock.LockedEntry) -> Result[Map[Str], Error] {
  var result: Map[Str] = {}
  for item in entry.assets {
    result = result.set(item.key, f"{item.value.name}|{item.value.size}|{item.value.sha256}")
  }
  Ok(result)
}

test test_write_lock_writes_python_sorted_json_and_mode { |ctx|
  let directory = test.temp_dir(ctx, name: "lock-write")?
  let path = fp"{directory}/tools.lock.json"
  let rg = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "té", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-aarch64-apple-darwin.tar.xz", size: 1, sha256: DIGEST_A)})
  let fd = tool_lock.LockedEntry(repository: "laputa-systems/fd", product: "fd", tag: "t2", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "fd-aarch64-apple-darwin.tar.xz", size: 2, sha256: DIGEST_B)})
  tool_lock.write_lock(path, "rg", rg)?
  tool_lock.write_lock(path, "fd", fd)?
  let expected = "{\n  \"schema\": 1,\n  \"tools\": {\n    \"fd\": {\n      \"assets\": {\n        \"aarch64-apple-darwin\": {\n          \"name\": \"fd-aarch64-apple-darwin.tar.xz\",\n          \"sha256\": \"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\n          \"size\": 2\n        }\n      },\n      \"product\": \"fd\",\n      \"repository\": \"laputa-systems/fd\",\n      \"tag\": \"t2\",\n      \"version\": \"\"\n    },\n    \"rg\": {\n      \"assets\": {\n        \"aarch64-apple-darwin\": {\n          \"name\": \"rg-aarch64-apple-darwin.tar.xz\",\n          \"sha256\": \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\n          \"size\": 1\n        }\n      },\n      \"product\": \"rg\",\n      \"repository\": \"laputa-systems/rg\",\n      \"tag\": \"t\\u00e9\",\n      \"version\": \"\"\n    }\n  }\n}\n"
  assert path.read_text()? == expected, path.read_text()?
  assert fs.stat(path, follow_symlinks: false)?.mode.bit_and(0o777) == 420
  let changed = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "t3", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-aarch64-apple-darwin.tar.xz", size: 1, sha256: DIGEST_A)})
  tool_lock.write_lock(path, "rg", changed)?
  assert tool_cache.validated_entries(path)?.get("rg")?.require(tool_lock.LockedEntry)?.tag == "t3"
}

test test_write_lock_keeps_an_invalid_lock { |ctx|
  let directory = test.temp_dir(ctx, name: "lock-invalid-existing")?
  let path = fp"{directory}/tools.lock.json"
  path.write("{\"schema\": 2, \"tools\": {}}")
  let entry = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "t1", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-aarch64-apple-darwin.tar.xz", size: 1, sha256: DIGEST_A)})
  match tool_lock.write_lock(path, "rg", entry) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "schema must be 1, found 2" in message, message
    else => fail "an invalid lock was rewritten"
  }
  assert path.read_text()? == "{\"schema\": 2, \"tools\": {}}"
}

test test_lock_entry_from_sha256sums_and_release_api { |ctx|
  let names = ["gluon-aarch64-apple-darwin.tar.xz", "gluon-aarch64-unknown-linux-musl.tar.xz",
               "gluon-x86_64-unknown-linux-musl.tar.xz", "SHA256SUMS"]
  let sums = f"{DIGEST_A}  {names[0]}\n{DIGEST_B}  {names[1]}\n{DIGEST_C}  {names[2]}\n{DIGEST_A}  {names[3]}\n"
  let directory = configured(ctx, "lock-gluon", "gluon", "release-abc", sums, api_for(names, sizes: [111, 222, 333, 10])?)?
  let entry = lock_in(directory, "gluon", "release-abc")?
  assert entry.version == "" and entry.tag == "release-abc" and entry.product == "gluon"
  assert entry.repository == "laputa-systems/gluon"
  assert assets_of(entry)? == {
    [DARWIN]: f"gluon-{DARWIN}.tar.xz|111|{DIGEST_A}",
    [LINUX_AARCH64]: f"gluon-{LINUX_AARCH64}.tar.xz|222|{DIGEST_B}",
    [LINUX_X86]: f"gluon-{LINUX_X86}.tar.xz|333|{DIGEST_C}",
  }
}

test test_lock_entry_std_versioned_and_dev_product_isolation { |ctx|
  let llvm = ["llvm-23.1.5-aarch64-unknown-linux-musl.tar.xz", "llvm-23.1.5-x86_64-unknown-linux-musl.tar.xz"]
  let dev = ["llvm-dev-23.1.5-aarch64-unknown-linux-musl.tar.xz", "llvm-dev-23.1.5-x86_64-unknown-linux-musl.tar.xz"]
  let names = llvm + dev
  let sums = sums_for(names)?
  let directory = configured(ctx, "lock-llvm", "llvm", "release-llvm", sums, api_for(names)?)?
  let entry = lock_in(directory, "llvm", "release-llvm")?
  assert entry.version == "23.1.5"
  assert entry.assets.get(LINUX_AARCH64)?.name == "llvm-23.1.5-aarch64-unknown-linux-musl.tar.xz"
  let dev_dir = configured(ctx, "lock-llvm-dev", "llvm-dev", "release-llvm", sums, api_for(names)?)?
  let dev_entry = lock_in(dev_dir, "llvm-dev", "release-llvm")?
  assert dev_entry.version == "23.1.5"
  for pin in dev_entry.assets {
    assert pin.value.name.starts_with("llvm-dev-23.1.5-"), pin.value.name
  }
}

test test_lock_entry_refuses_a_release_that_leaves_out_a_target { |ctx|
  for item in [{tool: "gluon", version: "1.0"}, {tool: "kache", version: "1.0"}, {tool: "cmake", version: "4.4.5"}] {
    let rules = tool_cache.release_rules(item.tool)?
    let linux = [triple for triple in targets.TRIPLES if triple.ends_with("-linux-musl")]
    let names = [tool_cache.expected_asset(item.tool, item.version, triple)? for triple in linux]
    let sums = sums_for(names)?
    let directory = configured(ctx, f"lock-missing-{item.tool}", item.tool, "release-abc", sums, api_for(names)?)?
    match lock_in(directory, item.tool, "release-abc") {
      Err(tool_cache.CacheError.Unavailable {message}) => {
        assert message == f"{item.tool} release-abc: SHA256SUMS lacks assets for targets: ['aarch64-apple-darwin']", message
      }
      else => fail f"{item.tool} lacked macOS but locked"
    }
    let all_names = [tool_cache.expected_asset(item.tool, item.version, triple)? for triple in targets.TRIPLES]
    let complete_dir = configured(ctx, f"lock-complete-{item.tool}", item.tool, "release-abc",
                                  sums_for(all_names)?, api_for(all_names)?)?
    let complete = lock_in(complete_dir, item.tool, "release-abc")?
    assert complete.assets.len() == 3
    assert rules.triples.len() == 3
  }
}

test test_lock_entry_for_a_linux_only_tool_names_a_missing_linux_target { |ctx|
  for item in [{tool: "llvm", version: "23.1.5"}, {tool: "llvm-dev", version: "23.1.5"}, {tool: "mold", version: "3.0.0"}] {
    let both = [LINUX_AARCH64, LINUX_X86]
    let names = [tool_cache.expected_asset(item.tool, item.version, both[0])?]
    let sums = sums_for(names)?
    let checksum_name = if item.tool == "mold" { "checksums" } else { "SHA256SUMS" }
    let directory = configured(ctx, f"lock-linux-{item.tool}", item.tool, "release-abc", sums, api_for(names)?)?
    match lock_in(directory, item.tool, "release-abc") {
      Err(tool_cache.CacheError.Unavailable {message}) => {
        assert message == f"{item.tool} release-abc: {checksum_name} lacks assets for targets: ['x86_64-unknown-linux-musl']", message
      }
      else => fail f"{item.tool} lacked a Linux target but locked"
    }
  }
}

test test_lock_entry_mold_releases { |ctx|
  let tag = "mold-musl-3.0.0-cfb4aab"
  let names = ["mold-3.0.0-aarch64-linux-musl.tar.gz", "mold-3.0.0-x86_64-linux-musl.tar.gz"]
  let directory = configured(ctx, "lock-mold-gz", "mold", tag, sums_for(names)?, api_for(names, sizes: [10, 20])?)?
  let entry = lock_in(directory, "mold", tag)?
  assert entry.version == "3.0.0"
  assert entry.assets.keys() == [LINUX_AARCH64, LINUX_X86]
  assert entry.assets.get(LINUX_AARCH64)?.name == "mold-3.0.0-aarch64-linux-musl.tar.gz"
  let path = fp"{directory}/mold.lock.json"
  tool_lock.write_lock(path, "mold", entry)
  assert tool_cache.installation_asset(path, "mold", LINUX_AARCH64)?.name == names[0]
  assert tool_cache.installation_asset(path, "mold", LINUX_X86)?.name == names[1]
  let tag2 = "mold-musl-3.1.0-abcdef0"
  let names2 = ["mold-3.1.0-aarch64-linux-musl.tar.xz", "mold-3.1.0-x86_64-linux-musl.tar.xz"]
  let d2 = configured(ctx, "lock-mold-xz", "mold", tag2, sums_for(names2)?, api_for(names2, sizes: [10, 10])?)?
  let entry2 = lock_in(d2, "mold", tag2)?
  assert entry2.version == "3.1.0"
  assert entry2.assets.get(LINUX_AARCH64)?.name == "mold-3.1.0-aarch64-linux-musl.tar.xz"
  tool_lock.write_lock(path, "mold", entry2)
  assert tool_cache.installation_asset(path, "mold", LINUX_AARCH64)?.name == names2[0]
}

test test_lock_entry_ignores_extra_targets_and_encodes_urls { |ctx|
  let names = ["gh-aarch64-apple-darwin.tar.xz", "gh-aarch64-unknown-linux-musl.tar.xz", "gh-x86_64-unknown-linux-musl.tar.xz", "gh-x86_64-apple-darwin.tar.xz"]
  let directory = configured(ctx, "lock-gh", "gh", "release-gh", sums_for(names)?, api_for(names)?)?
  let entry = lock_in(directory, "gh", "release-gh")?
  assert entry.assets.keys() == [DARWIN, LINUX_AARCH64, LINUX_X86]
  let rg_names = [f"rg-{DARWIN}.tar.xz", f"rg-{LINUX_AARCH64}.tar.xz", f"rg-{LINUX_X86}.tar.xz"]
  let encoded_dir = configured(ctx, "lock-encoded", "rg", "té x", sums_for(rg_names)?, api_for(rg_names)?)?
  let locked = lock_in(encoded_dir, "rg", "té x")?
  assert locked.tag == "té x" and locked.assets.len() == 3
}

test test_lock_entry_rejects_bad_releases { |ctx|
  let cases = [
    {name: "malformed", sums: "not-a-sum\n", api: "{}", message: "malformed checksum", kind: "invalid"},
    {name: "empty", sums: "", api: "{}", message: "lists no assets", kind: "invalid"},
    {name: "unrelated", sums: f"{DIGEST_A}  unrelated.bin\n", api: "{}", message: "no assets match", kind: "unavailable"},
    {name: "duplicate", sums: f"{DIGEST_A}  rg-{DARWIN}.tar.xz\n{DIGEST_B}  rg-{DARWIN}.tar.xz\n", api: "{}", message: "duplicate asset", kind: "invalid"},
    {name: "no-size", sums: f"{DIGEST_A}  rg-{DARWIN}.tar.xz\n", api: "{\"assets\": []}", message: "release API has no size for asset", kind: "unavailable"},
    {name: "bad-api", sums: f"{DIGEST_A}  rg-{DARWIN}.tar.xz\n", api: "not-json", message: "cannot fetch release API", kind: "unavailable"},
  ]
  for item in cases {
    let directory = configured(ctx, f"lock-bad-{item.name}", "rg", "t1", item.sums, item.api)?
    let message = match lock_in(directory, "rg", "t1") {
      Err(tool_cache.CacheError.Invalid {message}) => {
        assert item.kind == "invalid", f"{item.name} returned invalid"
        message
      }
      Err(tool_cache.CacheError.Unavailable {message}) => {
        assert item.kind == "unavailable", f"{item.name} returned unavailable"
        message
      }
      Ok(_) => {
        assert false, f"{item.name} was locked"
        ""
      }
      Err(failure) => {
        assert false, failure.message
        ""
      }
    }
    assert item.message in message, f"{item.name}: {message}"
  }
  let unknown = configured(ctx, "lock-bad-tool", "nope", "t1", sums_for([f"rg-{DARWIN}.tar.xz"])?, "{}")?
  match lock_in(unknown, "nope", "t1") {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message.starts_with("unknown tool 'nope' (known: ["), message
    else => fail "an unknown tool was locked"
  }
  let empty_tag = configured(ctx, "lock-empty-tag", "rg", "", sums_for([f"rg-{DARWIN}.tar.xz"])?, "{}")?
  match lock_in(empty_tag, "rg", "") {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message == "rg: tag must be nonempty", message
    else => fail "an empty tag was locked"
  }
}

test test_lock_entry_reports_disagreeing_versions { |ctx|
  let names = [f"rg-1.0-{DARWIN}.tar.xz", f"rg-2.0-{LINUX_X86}.tar.xz", f"rg-2.0-{LINUX_AARCH64}.tar.xz"]
  let sums = sums_for(names)?
  let directory = configured(ctx, "lock-versions", "rg", "t1", sums, api_for(names)?)?
  match lock_in(directory, "rg", "t1") {
    Err(tool_cache.CacheError.Unavailable {message}) => {
      assert "disagree on version" in message or "no assets match" in message, message
    }
    else => fail "disagreeing versions were locked"
  }
}

test test_lock_entry_reports_cmake_disagreeing_versions { |ctx|
  let names = [f"cmake-2.0-{LINUX_X86}.tar.xz", f"cmake-1.0-{DARWIN}.tar.xz", f"cmake-1.0-{LINUX_AARCH64}.tar.xz"]
  let directory = configured(ctx, "lock-versions-cmake", "cmake", "t1", sums_for(names)?, api_for(names)?)?
  match lock_in(directory, "cmake", "t1") {
    Err(tool_cache.CacheError.Unavailable {message}) => {
      assert message == "cmake t1: assets disagree on version: ['1.0', '2.0']", message
    }
    else => fail "disagreeing versions were locked"
  }
}

test test_lock_entry_exact_sums_errors { |ctx|
  let repository = tool_cache.release_rules("rg")?.repository
  let zeros = ["0" for _ in range(64)].join(separator: "")
  let ones = ["1" for _ in range(64)].join(separator: "")
  for item in [
    {name: "malformed", body: f"{zeros}  ok.tar.xz\nbad\n", line: 2, detail: "malformed checksum line 'bad'"},
    {name: "duplicate", body: f"{zeros}  a.tar.xz\n{ones}  a.tar.xz\n", line: 2, detail: "duplicate asset 'a.tar.xz'"},
  ] {
    let directory = configured(ctx, f"lock-sums-{item.name}", "rg", "t1", item.body, null)?
    let url = f"https://github.com/{repository}/releases/download/t1/SHA256SUMS"
    match lock_in(directory, "rg", "t1") {
      Err(tool_cache.CacheError.Invalid {message}) => {
        assert message == f"{url}: line {item.line}: {item.detail}", message
      }
      else => fail f"{item.name} checksums were accepted"
    }
  }
  let empty_dir = configured(ctx, "lock-sums-empty", "rg", "t1", "", null)?
  let url = f"https://github.com/{repository}/releases/download/t1/SHA256SUMS"
  match lock_in(empty_dir, "rg", "t1") {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{url}: checksum file lists no assets", message
    else => fail "empty checksums were accepted"
  }
}

test test_lock_entry_exact_api_errors { |ctx|
  let repository = tool_cache.release_rules("rg")?.repository
  let name = f"rg-{DARWIN}.tar.xz"
  let zeros = ["0" for _ in range(64)].join(separator: "")
  let sums = f"{zeros}  {name}\n"
  let missing = configured(ctx, "lock-api-missing", "rg", "t1", sums, null)?
  match lock_in(missing, "rg", "t1") {
    Err(tool_cache.CacheError.Unavailable {message}) => {
      assert message == f"rg: cannot fetch release API for {repository}@t1: HTTP Error 404 Not Found", message
    }
    else => fail "a missing release API was accepted"
  }
  for item in [
    {label: "empty", body: "[]"},
    {label: "string-size", body: "{\"assets\":[{\"name\":\"" + name + "\",\"size\":\"big\"}]}"},
    {label: "bool-size", body: "{\"assets\":[{\"name\":\"" + name + "\",\"size\":true}]}"},
  ] {
    let directory = configured(ctx, f"lock-api-{item.label}", "rg", "t1", sums, item.body)?
    match lock_in(directory, "rg", "t1") {
      Err(tool_cache.CacheError.Unavailable {message}) => {
        assert message == f"rg: release API has no size for asset '{name}'", message
      }
      else => fail f"{item.label} release API was accepted"
    }
  }
}

test test_relock { |ctx|
  let directory = test.temp_dir(ctx, name: "lock-relock")?
  let path = fp"{directory}/tools.lock.json"
  let fd = tool_lock.LockedEntry(repository: "laputa-systems/fd", product: "fd", tag: "t2", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "fd-aarch64-apple-darwin.tar.xz", size: 2, sha256: DIGEST_B)})
  let obsolete = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "old", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-obsolete.tar.xz", size: 1, sha256: DIGEST_A)})
  let before = json.encode({schema: 1, tools: {fd, rg: obsolete}})?
  path.write(before)
  assert tool_lock.write_lock(path, "fd", fd) is Err(tool_cache.CacheError.Invalid)
  assert path.read_text()? == before
  let replacement = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "t3", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-aarch64-apple-darwin.tar.xz", size: 1, sha256: DIGEST_A)})
  tool_lock.write_lock(path, "rg", replacement)
  let entries = tool_cache.validated_entries(path)?
  assert entries.get("rg")?.require(tool_lock.LockedEntry)? == replacement
  assert entries.get("fd")?.require(tool_lock.LockedEntry)? == fd
}

test test_write_lock_refuses_invalid_entries_before_publication { |ctx|
  let path = fp"{ctx.temp_root}/tools.lock.json"
  let invalid = tool_lock.LockedEntry(repository: "laputa-systems/rg", product: "rg", tag: "bad", version: "",
    assets: {[DARWIN]: tool_lock.Pin(name: "rg-wrong.tar.xz", size: 1, sha256: DIGEST_A)})
  assert tool_lock.write_lock(path, "rg", invalid) is Err(tool_cache.CacheError.Invalid)
  assert !path.exists()?
  let before = "{\"schema\": 1, \"tools\": {}}\n"
  path.write(before)
  if let Err(tool_cache.CacheError.Invalid {message}) = tool_lock.write_lock(path, "rg", invalid) {
    assert message.starts_with(f"{path}: tools.rg.assets.{DARWIN}: name ")
  } else {
    fail "an invalid replacement was accepted"
  }
  assert path.read_text()? == before
}

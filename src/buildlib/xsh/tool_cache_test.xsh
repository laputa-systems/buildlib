use tool_cache

const DARWIN = "aarch64-apple-darwin"
const LINUX = "x86_64-unknown-linux-musl"

pure fixture_entry(tool: Str, repository: Str, darwin_digit: Str, linux_digit: Str, tag = "fixture", version = "") {
  let suffix = if tool in ["kache", "kache-engine", "shuck"] { "-static" } else { "" }
  let stem = if version == "" { tool } else { f"{tool}-{version}" }
  {
    product: tool,
    repository,
    tag,
    version,
    assets: {
      "aarch64-apple-darwin": {
        name: f"{stem}-{DARWIN}.tar.xz",
        sha256: [darwin_digit for _ in range(64)].join(""),
        size: 0,
      },
      "x86_64-unknown-linux-musl": {
        name: f"{stem}-{LINUX}{suffix}.tar.xz",
        sha256: [linux_digit for _ in range(64)].join(""),
        size: 1,
      },
    },
  }
}

test cache_key_matches_python_for_target_order_duplicates_and_kache_pair { |ctx|
  let lock_path = fp"{ctx.temp_root}/tools.lock.json"
  let tools = {
    rg: fixture_entry("rg", "laputa-systems/rg", "a", "b"),
    kache: fixture_entry("kache", "joshuarli/kache", "c", "d"),
    "kache-engine": fixture_entry("kache-engine", "joshuarli/kache", "e", "f"),
  }
  lock_path.write(json.encode({schema: 1, tools})?)
  # Digests from Python's cache_key using these same pins.
  assert tool_cache.cache_key(lock_path, ["rg", "kache", "rg"], DARWIN)? == "6292f04348c56904373113efcb52ad86c5361d5e6806486c6d668d56b79bdb2e"
  assert tool_cache.cache_key(lock_path, ["rg", "rg", "kache"], LINUX)? == "43a1bbc91db36997afc6b75e6bb7978878a68a3c2edf254d291bacaf2bbbcb2f"
  assert tool_cache.cache_key(lock_path, ["rg"], "aarch64-unknown-linux-musl") is Err(tool_cache.CacheError.Unavailable)
  assert tool_cache.cache_key(lock_path, ["missing"], LINUX) is Err(tool_cache.CacheError.Unavailable)
}

test cache_key_accepts_bare_tools_and_standard_release_versions { |ctx|
  let lock_path = fp"{ctx.temp_root}/tools.lock.json"
  let tools = {
    gh: fixture_entry("gh", "joshuarli/gh", "a", "b"),
    shuck: fixture_entry("shuck", "joshuarli/shck", "c", "d"),
    git: fixture_entry("git", "laputa-systems/git-build", "e", "f", version: "v2.40.3"),
  }
  lock_path.write(json.encode({schema: 1, tools})?)
  assert tool_cache.cache_key(lock_path, ["shuck", "gh", "git"], LINUX)? == "5f60ace51bb2a7ad2ef0b8240bff05d646605ee39b96cc0a18af0cbccfaefbfb"
  let asset = tool_cache.installation_asset(lock_path, "gh", LINUX)?
  assert asset.name == f"gh-{LINUX}.tar.xz"
  assert asset.sha256 == ["b" for _ in range(64)].join("")
}

test cache_key_requires_integer_tokens_in_the_entire_lock { |ctx|
  let lock_path = fp"{ctx.temp_root}/tools.lock.json"
  let tools = {
    rg: fixture_entry("rg", "laputa-systems/rg", "a", "b", tag: "escaped \"17.0\" and \\1e0"),
  }
  let text = json.encode({schema: 1, tools})?
  lock_path.write(text)
  assert tool_cache.cache_key(lock_path, ["rg"], LINUX)? == "e9d09da6cdddc5e5b8cfd5c90a02ec046ad7ddef617f98334a1a1e44a262aa67"
  for malformed in [
    text.replace("\"schema\":1", with: "\"schema\":1e0"),
    text.replace("\"size\":0", with: "\"size\":0.0"),
  ] {
    lock_path.write(malformed)
    let expected = f"{lock_path}: tool lock numbers must be JSON integers"
    let result = tool_cache.cache_key(lock_path, ["rg"], LINUX)
    match result {
      Err(tool_cache.CacheError.Invalid {message}) => { assert message == expected }
      else => { assert false }
    }
  }
}

test cache_key_refuses_an_inconsistent_kache_pair { |ctx|
  let lock_path = fp"{ctx.temp_root}/tools.lock.json"
  let tools = {
    kache: fixture_entry("kache", "joshuarli/kache", "c", "d"),
    "kache-engine": fixture_entry("kache-engine", "joshuarli/kache", "e", "f", tag: "different"),
  }
  lock_path.write(json.encode({schema: 1, tools})?)
  assert tool_cache.cache_key(lock_path, ["kache"], LINUX) is Err(tool_cache.CacheError.Unavailable {message: "kache and kache-engine must pin the same release tag"})
}

const BASE_LOCK = "{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"rg-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}}}}}"

proc invalid_entries(ctx: TestContext, label: Str, text: Str) -> Result[Str, Error] {
  let directory = test.temp_dir(ctx, name: "tool-cache-invalid")?
  let path = fp"{directory}/{label}.json"
  path.write(text)
  match tool_cache.validated_entries(path) {
    Err(tool_cache.CacheError.Invalid {message}) => Ok(message)
    Ok(_) => Err(error.failure(f"{label} was accepted"))
    Err(failure) => Err(failure)
  }
}

proc write_doc(ctx: TestContext, name: Str, text: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let path = fp"{directory}/tools.lock.json"
  path.write(text)
  Ok(path)
}

test test_lock_validation_reports_exact_errors { |ctx|
  let cases = [
    {text: BASE_LOCK.replace("\"schema\":1", with: "\"schema\":2"), message: "schema must be 1, found 2"},
    {text: BASE_LOCK.replace("\"schema\":1", with: "\"schema\":\"1\""), message: "schema must be 1, found '1'"},
    {text: BASE_LOCK.replace("\"schema\":1,", with: ""), message: "lock: missing ['schema']"},
    {text: BASE_LOCK.replace("{\"schema\":1", with: "{\"extra\":1,\"schema\":1"), message: "lock: unexpected ['extra']"},
    {text: "{\"schema\":1,\"tools\":[]}", message: "tools must be an object"},
    {text: BASE_LOCK.replace("\"tag\":\"t1\",", with: ""), message: "tools.rg: missing ['tag']"},
    {text: BASE_LOCK.replace("\"tag\":\"t1\",", with: "\"tag\":\"t1\",\"extra\":1,"), message: "tools.rg: unexpected ['extra']"},
    {text: BASE_LOCK.replace("laputa-systems/rg", with: "evil/repo"), message: "tools.rg: repository 'evil/repo' != 'laputa-systems/rg'"},
    {text: BASE_LOCK.replace("\"product\":\"rg\"", with: "\"product\":\"other\""), message: "tools.rg: product 'other' != 'rg'"},
    {text: BASE_LOCK.replace("\"tag\":\"t1\"", with: "\"tag\":\"\""), message: "tools.rg: tag must be a nonempty string"},
    {text: BASE_LOCK.replace("\"tag\":\"t1\"", with: "\"tag\":5"), message: "tools.rg: tag must be a nonempty string"},
    {text: BASE_LOCK.replace("\"version\":\"\"", with: "\"version\":5"), message: "tools.rg: version must be a string"},
    {text: BASE_LOCK.replace("\"version\":\"\"", with: "\"version\":\"1.0\""), message: "tools.rg: rg is unversioned; version must be empty"},
    {text: BASE_LOCK.replace("\"version\":\"\"", with: "\"version\":null"), message: "tools.rg: version must be a string"},
    {text: BASE_LOCK.replace("\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"rg-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}}", with: "\"assets\":[]"), message: "tools.rg: assets must be a nonempty object"},
    {text: "{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":5}}}}", message: "tools.rg.assets.aarch64-apple-darwin: expected an object"},
    {text: BASE_LOCK.replace("\"aarch64-apple-darwin\":{", with: "\"riscv64-linux\":{\"name\":\"x\",\"size\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"},\"aarch64-apple-darwin\":{"), message: "tools.rg.assets.riscv64-linux: unsupported target 'riscv64-linux'"},
    {text: BASE_LOCK.replace(",\"size\":1", with: ""), message: "tools.rg.assets.aarch64-apple-darwin: missing ['size']"},
    {text: BASE_LOCK.replace(",\"size\":1", with: ",\"size\":1,\"extra\":1"), message: "tools.rg.assets.aarch64-apple-darwin: unexpected ['extra']"},
    {text: BASE_LOCK.replace("\"name\":\"rg-aarch64-apple-darwin.tar.xz\"", with: "\"name\":\"x\""), message: "tools.rg.assets.aarch64-apple-darwin: name 'x' != 'rg-aarch64-apple-darwin.tar.xz'"},
    {text: BASE_LOCK.replace("\"size\":1", with: "\"size\":-1"), message: "tools.rg.assets.aarch64-apple-darwin: size must be a nonnegative integer"},
    {text: BASE_LOCK.replace("0000000000000000000000000000000000000000000000000000000000000000", with: "ZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZZ"), message: "tools.rg.assets.aarch64-apple-darwin: sha256 must be 64 lowercase hex digits"},
  ]
  for item in cases {
    if item.message == "" { continue }
    let directory = test.temp_dir(ctx, name: "tool-cache-invalid")?
    let path = fp"{directory}/tools.lock.json"
    path.write(item.text)
    match tool_cache.validated_entries(path) {
      Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{path}: {item.message}", message
      else => fail f"{item.text} was accepted"
    }
  }
  let missing_tag_and_extra = BASE_LOCK.replace("\"tag\":\"t1\",", with: "\"extra\":1,")
  let directory = test.temp_dir(ctx, name: "tool-cache-invalid-both")?
  let path = fp"{directory}/tools.lock.json"
  path.write(missing_tag_and_extra)
  match tool_cache.validated_entries(path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{path}: tools.rg: missing ['tag']; unexpected ['extra']", message
    else => fail "a lock with a missing and unexpected field was accepted"
  }
  let bogus = BASE_LOCK.replace("\"rg\":{", with: "\"bogus\":{")
  let bogus_path = write_doc(ctx, "tool-cache-bogus", bogus)?
  match tool_cache.validated_entries(bogus_path) {
    Err(tool_cache.CacheError.Invalid {message}) => {
      assert message.starts_with(f"{bogus_path}: tools.bogus: unknown tool (known: ['ast-grep'"), message
    }
    else => fail "an unknown tool was accepted"
  }
}

test test_lock_validation_reports_numbers_syntax_and_files { |ctx|
  let float_text = BASE_LOCK.replace("\"size\":1", with: "\"size\":1.0")
  let directory = test.temp_dir(ctx, name: "tool-cache-float")?
  let path = fp"{directory}/tools.lock.json"
  path.write(float_text)
  match tool_cache.validated_entries(path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{path}: tool lock numbers must be JSON integers", message
    else => fail "a float token was accepted"
  }
  let empty_version = "{\"schema\":1,\"tools\":{\"cmake\":{\"repository\":\"laputa-systems/cmake-build\",\"tag\":\"t\",\"product\":\"cmake\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"cmake--aarch64-apple-darwin.tar.xz\",\"size\":0,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\"}}}}}"
  let cmake_path = write_doc(ctx, "tool-cache-cmake", empty_version)?
  match tool_cache.validated_entries(cmake_path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{cmake_path}: tools.cmake: version must be nonempty for cmake", message
    else => fail "an empty cmake version was accepted"
  }
  let bad_version = write_doc(ctx, "tool-cache-bad-version",
    empty_version.replace("\"version\":\"\"", with: "\"version\":\"1/2\""))?
  match tool_cache.validated_entries(bad_version) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{bad_version}: invalid version for an asset name: '1/2'", message
    else => fail "an unsafe version was accepted"
  }
  let list_path = write_doc(ctx, "tool-cache-list", "[]")?
  match tool_cache.validated_entries(list_path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{list_path}: expected a JSON object", message
    else => fail "an array was accepted as a lock"
  }
  let bad_path = write_doc(ctx, "tool-cache-syntax", "{")?
  match tool_cache.validated_entries(bad_path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message.starts_with(f"{bad_path}: invalid JSON:"), message
    else => fail "malformed JSON was accepted"
  }
  let missing = fp"{directory}/absent.json"
  match tool_cache.validated_entries(missing) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message.starts_with(f"{missing}: cannot read: "), message
    else => fail "a missing lock was accepted"
  }
}

test test_lock_validation_reports_first_failure_by_name { |ctx|
  let text = "{\"schema\":1,\"tools\":{\"rg\":null,\"cpython\":{\"repository\":\"laputa-systems/python-build\",\"tag\":\"release\",\"product\":\"cpython\",\"version\":\"3.15\",\"assets\":{\"x86_64-unknown-linux-musl\":null,\"aarch64-apple-darwin\":null}}}}"
  let path = write_doc(ctx, "tool-cache-first", text)?
  match tool_cache.validated_entries(path) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{path}: tools.cpython.assets.aarch64-apple-darwin: expected an object", message
    else => fail "invalid entries were accepted"
  }
}

test test_release_rules_and_expected_assets { |_|
  let rg = tool_cache.release_rules("rg")?
  assert rg.repository == "laputa-systems/rg" and rg.layout == .Bare and rg.triples == ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]
  let llvm = tool_cache.release_rules("llvm")?
  assert llvm.layout == .Std and llvm.triples == ["aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]
  assert tool_cache.release_rules("mold")?.layout == .Mold
  assert tool_cache.release_rules("shuck")?.layout == .BareStatic
  assert tool_cache.release_rules("cpython")?.layout == .Std
  match tool_cache.release_rules("nope") {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message.starts_with("unknown tool 'nope' (known: ["), message
    else => fail "an unknown tool had release rules"
  }
  assert tool_cache.expected_asset("rg", "", "aarch64-apple-darwin")? == "rg-aarch64-apple-darwin.tar.xz"
  assert tool_cache.expected_asset("shuck", "", "x86_64-unknown-linux-musl")? == "shuck-x86_64-unknown-linux-musl-static.tar.xz"
  assert tool_cache.expected_asset("shuck", "", "aarch64-apple-darwin")? == "shuck-aarch64-apple-darwin.tar.xz"
  assert tool_cache.expected_asset("mold", "3.1.0", "x86_64-unknown-linux-musl")? == "mold-3.1.0-x86_64-linux-musl.tar.xz"
  assert tool_cache.expected_asset("mold", "3.1.0", DARWIN)? == "mold-3.1.0-arm64-macos.tar.xz"
  assert tool_cache.expected_asset("cmake", "4.4.5", "aarch64-apple-darwin")? == "cmake-4.4.5-aarch64-apple-darwin.tar.xz"
}

test test_cache_key_errors_and_installation_assets { |ctx|
  let path = write_doc(ctx, "tool-cache-key", BASE_LOCK)?
  match tool_cache.cache_key(path, ["rg"], "riscv64-linux") {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "target not supported: riscv64-linux", message
    else => fail "an unsupported target produced a cache key"
  }
  match tool_cache.cache_key(path, ["gh"], DARWIN) {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message == f"{path}: no entry for tool 'gh'", message
    else => fail "a missing tool produced a cache key"
  }
  let asset = tool_cache.installation_asset(path, "rg", DARWIN)?
  assert asset.url == f"https://github.com/laputa-systems/rg/releases/download/t1/rg-{DARWIN}.tar.xz"
  assert asset.name == f"rg-{DARWIN}.tar.xz" and asset.size == 1 and asset.sha256 == ["0" for _ in range(64)].join(separator: "")
  assert asset.layout == .Bare and asset.prefix == .Flat and asset.bin == "" and asset.programs == ["rg"]
  let encoded = BASE_LOCK.replace("\"tag\":\"t1\"", with: "\"tag\":\"a b?c#d\"")
  let encoded_path = write_doc(ctx, "tool-cache-url", encoded)?
  assert tool_cache.installation_asset(encoded_path, "rg", DARWIN)?.url == "https://github.com/laputa-systems/rg/releases/download/a%20b%3Fc%23d/rg-aarch64-apple-darwin.tar.xz"
}

test test_installation_plans_and_kache_pairs { |ctx|
  let kache = "{\"schema\":1,\"tools\":{\"kache\":{\"repository\":\"joshuarli/kache\",\"tag\":\"r\",\"product\":\"kache\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"kache-x86_64-unknown-linux-musl-static.tar.xz\",\"size\":10,\"sha256\":\"1111111111111111111111111111111111111111111111111111111111111111\"}}},\"kache-engine\":{\"repository\":\"joshuarli/kache\",\"tag\":\"r\",\"product\":\"kache-engine\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"kache-engine-x86_64-unknown-linux-musl-static.tar.xz\",\"size\":20,\"sha256\":\"2222222222222222222222222222222222222222222222222222222222222222\"}}}}}"
  let path = write_doc(ctx, "tool-cache-kache", kache)?
  match tool_cache.installation_asset(path, "kache", LINUX) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "kache: installation requires both release assets", message
    else => fail "kache had a single installation asset"
  }
  let plans = tool_cache.installation_plans(path, ["kache", "missing", "kache-engine"], LINUX)?
  let plan = plans[0]?
  assert plan.tool == "kache" and plan.primary.name == "kache-x86_64-unknown-linux-musl-static.tar.xz"
  assert plan.engine != null
  assert plan.key == tool_cache.cache_key(path, ["kache"], LINUX)?
  assert plans[1] is Err(_)
  assert plans[2]?.engine is null and plans[2]?.primary.name == "kache-engine-x86_64-unknown-linux-musl-static.tar.xz"
}

test test_default_cache_directory_and_search_path { |ctx|
  let directory = test.temp_dir(ctx, name: "tool-cache-defaults")?
  let xdg = fp"{directory}/xdg"
  env ({XDG_CACHE_HOME: xdg.display(), HOME: f"{directory}/home"}) {
    assert tool_cache.default_cache_directory()? == fp"{xdg}/laputa-tools"
  }?
  env ({XDG_CACHE_HOME: "", HOME: f"{directory}/home"}) {
    assert tool_cache.default_cache_directory()? == fp"{directory}/home/.cache/laputa-tools"
  }?
  let lock = write_doc(ctx, "tool-cache-search", BASE_LOCK)?
  let cache_root = fp"{xdg}/laputa-tools"
  let rg_dir = fp"{cache_root}/rg/{["0" for _ in range(64)].join(separator: "")}"
  rg_dir.mkdir(parents: true)?
  fp"{rg_dir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  env ({XDG_CACHE_HOME: xdg.display(), PATH: "/usr/bin:/bin"}) {
    assert tool_cache.search_path(["rg"], lock, DARWIN)? == f"{rg_dir.display()}:/usr/bin:/bin"
  }?
}

proc installed_tool(root: Path, directory: Str, programs: List[Str], mode: Int = 0o755) -> Result[Path, Error] {
  let target = if directory == "" { root } else { fp"{root}/{directory}" }
  target.mkdir(parents: true)?
  for name in programs {
    fp"{target}/{name}".write("#!/bin/sh\nexit 0\n", mode: mode)?
  }
  Ok(target)
}

test test_cached_directory_reports_unusable_program_diagnostics { |ctx|
  let triple = DARWIN
  let document = "{\"schema\":1,\"tools\":{\"oxish\":{\"repository\":\"laputa-systems/ssh-build\",\"tag\":\"t1\",\"product\":\"oxish\",\"version\":\"3.15.1\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"oxish-3.15.1-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"3333333333333333333333333333333333333333333333333333333333333333\"}}}}}"
  let lock = write_doc(ctx, "tool-cache-oxish", document)?
  let outside = fp"{test.temp_dir(ctx, name: "tool-cache-outside")?}/outside"
  for state in ["missing bin", "linked root", "escaped bin", "directory", "not executable"] {
    let cache = fp"{test.temp_dir(ctx, name: "tool-cache-cached")?}/cache dir"
    let root = fp"{cache}/oxish/{"3333333333333333333333333333333333333333333333333333333333333333"}"
    let bindir = fp"{root}/bin"
    let program = fp"{bindir}/oxish"
    if state == "linked root" {
      root.parent().mkdir(parents: true)?
      fp"{outside}/bin".mkdir(parents: true)?
      fs.symlink(fp"{outside}/bin", root)?
      if fp"{outside}/bin/oxish".exists()? { fp"{outside}/bin/oxish".remove()? }
      fp"{outside}/bin/oxish".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
    } else if state == "escaped bin" {
      root.mkdir(parents: true)?
      outside.mkdir(parents: true)?
      fs.symlink(outside, bindir)?
    } else if state == "missing bin" {
      root.mkdir(parents: true)?
    } else {
      bindir.mkdir(parents: true)?
      if state == "directory" {
        program.mkdir()?
        program.chmod(0o755)?
      } else {
        program.write("#!/bin/sh\nexit 0\n", mode: 0o644)?
      }
    }
    let outcome = tool_cache.cached_directory(lock, "oxish", cache, triple)
    let message = match outcome {
      Err(tool_cache.CacheError.Unavailable {message}) => message
      Ok(_) => {
        assert false, f"{state} was accepted"
        ""
      }
      Err(failure) => {
        assert false, failure.message
        ""
      }
    }
    let problem = if state == "missing bin" {
      f"locked program directory {bindir} is missing from {root}"
    } else if state == "linked root" {
      f"locked tool is not installed at {root}"
    } else if state == "escaped bin" {
      f"locked program directory {bindir} escapes {root}"
    } else {
      f"locked executable {program} is missing or not executable in {root}"
    }
    let action = if state == "linked root" { f"remove '{root}' and run" } else { "replace this entry with" }
    assert message == f"oxish: {problem}; {action} buildlib tools install oxish --lock {lock} --cache '{cache}' --target {triple}", f"{state}: {message}"
  }
}

test test_cached_resolves_program_directories_for_layouts { |ctx|
  let r = "4444444444444444444444444444444444444444444444444444444444444444"
  let cmake_doc = "{\"schema\":1,\"tools\":{\"cmake\":{\"repository\":\"laputa-systems/cmake-build\",\"tag\":\"t1\",\"product\":\"cmake\",\"version\":\"4.4.5\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"cmake-4.4.5-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"" + r + "\"}}}}}"
  let lock = write_doc(ctx, "tool-cache-layouts", cmake_doc)?
  let cache = fp"{test.temp_dir(ctx, name: "tool-cache-layout-cache")?}/cache"
  let bindir = fp"{cache}/cmake/{r}/bin"
  let _ = installed_tool(fp"{cache}/cmake/{r}", "bin", ["cmake"])?
  assert tool_cache.cached_directory(lock, "cmake", cache, DARWIN)? == bindir
  let git_doc = "{\"schema\":1,\"tools\":{\"git\":{\"repository\":\"laputa-systems/git-build\",\"tag\":\"t1\",\"product\":\"git\",\"version\":\"2.50.0\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"git-2.50.0-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"" + r + "\"}}}}}"
  let git_lock = write_doc(ctx, "tool-cache-git", git_doc)?
  let flat_root = fp"{cache}/git/{r}"
  let _ = installed_tool(flat_root, "", ["git"])?
  assert tool_cache.cached_directory(git_lock, "git", cache, DARWIN)? == flat_root
  let _ = installed_tool(flat_root, "bin", [])?
  fp"{flat_root}/git".remove()?
  fp"{flat_root}/bin/git".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  assert tool_cache.cached_directory(git_lock, "git", cache, DARWIN)? == fp"{flat_root}/bin"
}

test test_load_lock_reads_fixture { |ctx|
  let root = ctx.core_dir.parent().parent().parent()
  let entries = tool_cache.validated_entries(fp"{root}/tests/fixtures/tools.lock.json")?
  let gluon = entries.get("gluon")?.require(Map[Any])?
  assert gluon.get("repository")? == "laputa-systems/gluon"
  assert gluon.get("product")? == "gluon" and gluon.get("version")? == ""
  let assets = gluon.get("assets")?.require(Map[Any])?
  assert assets.keys() == ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]
  let darwin = assets.get("aarch64-apple-darwin")?.require(Map[Any])?
  assert darwin.get("name")? == "gluon-aarch64-apple-darwin.tar.xz" and darwin.get("size")? == 860740
}

test test_load_lock_exact_additional_errors { |ctx|
  let cases = [
    {text: BASE_LOCK.replace("\"version\":\"\",", with: ""), message: "tools.rg: missing ['version']"},
    {text: "{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\"}}}", message: "tools.rg: missing ['assets']"},
    {text: BASE_LOCK.replace("\"repository\":\"laputa-systems/rg\"", with: "\"repository\":5"), message: "tools.rg: repository must be a nonempty string"},
    {text: BASE_LOCK.replace("\"product\":\"rg\"", with: "\"product\":5"), message: "tools.rg: product must be a nonempty string"},
    {text: BASE_LOCK.replace("\"name\":\"rg-aarch64-apple-darwin.tar.xz\"", with: "\"name\":5"), message: "tools.rg.assets.aarch64-apple-darwin: name must be a nonempty string"},
    {text: BASE_LOCK.replace("\"name\":\"rg-aarch64-apple-darwin.tar.xz\"", with: "\"name\":\"\""), message: "tools.rg.assets.aarch64-apple-darwin: name must be a nonempty string"},
    {text: BASE_LOCK.replace("\"rg\":{", with: "\"bogus\":{"), message: "tools.bogus: unknown tool (known: ['ast-grep', 'bun', 'cmake', 'cpython', 'fd', 'ffmpeg-fixtures', 'ffmpeg-play-sdk', 'ffmpeg-runtime', 'ffmpeg-tools', 'forge', 'gh', 'git', 'gluon', 'jaq', 'kache', 'kache-engine', 'llvm', 'llvm-dev', 'mold', 'node', 'oxish', 'rg', 'shuck', 'ssh', 'zig'])"},
  ]
  var index = 0
  for item in cases {
    let directory = test.temp_dir(ctx, name: f"tool-cache-extra-error-{index}")?
    let path = fp"{directory}/tools.lock.json"
    path.write(item.text)
    match tool_cache.validated_entries(path) {
      Err(tool_cache.CacheError.Invalid {message}) => assert message == f"{path}: {item.message}", message
      else => fail f"case {index} was accepted"
    }
    index += 1
  }
}

test test_cached_resolves_the_pair_for_an_explicit_target { |ctx|
  let document = "{\"schema\":1,\"tools\":{\"kache\":{\"repository\":\"joshuarli/kache\",\"tag\":\"t1\",\"product\":\"kache\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"kache-x86_64-unknown-linux-musl-static.tar.xz\",\"size\":10,\"sha256\":\"1111111111111111111111111111111111111111111111111111111111111111\"}}},\"kache-engine\":{\"repository\":\"joshuarli/kache\",\"tag\":\"t1\",\"product\":\"kache-engine\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"kache-engine-x86_64-unknown-linux-musl-static.tar.xz\",\"size\":20,\"sha256\":\"2222222222222222222222222222222222222222222222222222222222222222\"}}}}}"
  let lock = write_doc(ctx, "tool-cache-kache-pair", document)?
  let cache = fp"{test.temp_dir(ctx, name: "tool-cache-kache-pair-cache")?}/cache"
  let key = tool_cache.cache_key(lock, ["kache"], LINUX)?
  let root = fp"{cache}/kache/{key}"
  let _ = installed_tool(root, "", ["kache", "kache-engine"])?
  assert tool_cache.cached_directory(lock, "kache", cache, LINUX)? == root
}

test test_flat_fallback_is_limited_to_git { |ctx|
  let bare = ["gluon", "rg", "fd", "jaq", "ast-grep", "gh", "shuck", "kache", "kache-engine"]
  let names = ["gluon", "rg", "fd", "jaq", "ast-grep", "gh", "shuck", "bun", "kache", "kache-engine",
               "git", "ssh", "oxish", "cmake", "node", "cpython", "llvm", "llvm-dev", "zig", "forge",
               "ffmpeg-runtime", "ffmpeg-tools", "ffmpeg-play-sdk", "ffmpeg-fixtures", "mold"]
  let zeros = ["0" for _ in range(64)].join(separator: "")
  var index = 0
  for tool in names {
    let repository = tool_cache.release_rules(tool)?.repository
    let version = if tool in bare { "" } else { "1.0" }
    let name = tool_cache.expected_asset(tool, version, LINUX)?
    var tools_json = "\"" + tool + "\":{\"repository\":\"" + repository + "\",\"tag\":\"t\",\"product\":\"" + tool + "\",\"version\":\"" + version + "\",\"assets\":{\"" + LINUX + "\":{\"name\":\"" + name + "\",\"size\":1,\"sha256\":\"" + zeros + "\"}}}"
    if tool == "kache" or tool == "kache-engine" {
      let other = if tool == "kache" { "kache-engine" } else { "kache" }
      let other_name = tool_cache.expected_asset(other, "", LINUX)?
      tools_json += ",\"" + other + "\":{\"repository\":\"" + tool_cache.release_rules(other)?.repository + "\",\"tag\":\"t\",\"product\":\"" + other + "\",\"version\":\"\",\"assets\":{\"" + LINUX + "\":{\"name\":\"" + other_name + "\",\"size\":1,\"sha256\":\"" + zeros + "\"}}}"
    }
    let document = "{\"schema\":1,\"tools\":{" + tools_json + "}}"
    let lock = write_doc(ctx, f"tool-cache-flat-{index}", document)?
    if tool == "kache" {
      let plans = tool_cache.installation_plans(lock, ["kache"], LINUX)?
      let primary = plans[0]?.primary
      assert primary.flat_fallback == false and primary.name == name, tool
    } else {
      let asset = tool_cache.installation_asset(lock, tool, LINUX)?
      assert asset.flat_fallback == (tool == "git"), tool
      assert asset.name == name, tool
    }
    index += 1
  }
}

test test_mold_lock { |ctx|
  let name = "mold-3.tar.xz-x86_64-linux-musl.tar.gz"
  let pin = {name, sha256: ["a" for _ in range(64)].join(""), size: 10}
  let entry = {product: "mold", repository: "joshuarli/mold", tag: "v3", version: "3.tar.xz", assets: {[LINUX]: pin}}
  let text = json.encode({schema: 1, tools: {mold: entry}})?
  let path = write_doc(ctx, "mold", text)?
  assert tool_cache.installation_asset(path, "mold", LINUX)?.name == name
  assert tool_cache.installation_asset(path, "mold", DARWIN) is Err(tool_cache.CacheError.Unavailable)
  for wrong in ["mold-3.tar.gz-x86_64-linux-musl.tar.gz", "mold-3.tar.xz-aarch64-linux-musl.tar.gz",
                "mold-3.tar.xz-x86_64-linux-musl.tar.gz.bak"] {
    path.write(text.replace(name, with: wrong))
    assert tool_cache.validated_entries(path) is Err(tool_cache.CacheError.Invalid)
  }
  path.write(BASE_LOCK.replace(".tar.xz", with: ".tar.gz"))
  assert tool_cache.validated_entries(path) is Err(tool_cache.CacheError.Invalid)
}

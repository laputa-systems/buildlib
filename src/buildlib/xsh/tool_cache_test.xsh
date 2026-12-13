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

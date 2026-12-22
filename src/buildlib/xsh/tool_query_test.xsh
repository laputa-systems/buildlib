use tool_cache
use tool_query

const TRIPLE = "aarch64-apple-darwin"
const SHA = "1111111111111111111111111111111111111111111111111111111111111111"
const LOCK_TEXT = "{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"rg-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"1111111111111111111111111111111111111111111111111111111111111111\"},\"x86_64-unknown-linux-musl\":{\"name\":\"rg-x86_64-unknown-linux-musl.tar.xz\",\"size\":2,\"sha256\":\"2222222222222222222222222222222222222222222222222222222222222222\"}}}}}"

proc lock_file(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  let path = fp"{directory}/tools.lock.json"
  path.write(LOCK_TEXT)
  Ok(path)
}

test test_cache_key_options_parse_operands {
  let options = tool_query.cache_key_options(["--lock", "tools.lock.json", "--target", TRIPLE, "rg", "fd"])?
  assert options.lock == Path("tools.lock.json")
  assert options.target == TRIPLE
  assert options.tools == ["rg", "fd"]
  let cached = tool_query.cached_options(["--lock", "tools.lock.json", "--cache", "cache dir", "rg"])?
  assert cached.lock == Path("tools.lock.json")
  assert cached.cache == Path("cache dir")
  assert cached.target is null
  assert cached.tool == "rg"
}

test test_cache_key_prints_the_digest { |ctx|
  let lock = lock_file(ctx, "tool-query-key")?
  let script = "use tool_query\nlet options = tool_query.cache_key_options(args)?\nmatch tool_query.cache_key(options) {\n  Ok(_) => {}\n  Err(failure) => { eprint $failure.message; exit 1 }\n}\n"
  let darwin = test.run_xsh(ctx, source: script, script_args: ["--lock", lock.display(), "--target", TRIPLE, "rg"])?
  assert darwin.status == 0, darwin.stderr
  assert darwin.stdout == "28f0c3ddfd02f3ad9627fc7f9971c4891bcfac606fd3b511ac92c0f9c0b71d9a\n"
  let linux = test.run_xsh(ctx, source: script, script_args: ["--lock", lock.display(), "--target", "x86_64-unknown-linux-musl", "rg"])?
  assert linux.status == 0, linux.stderr
  assert linux.stdout == "bf9dee48493ea730d99e19efaadc9030e3c3853efe683d9e29349194873d3889\n"
  let missing = test.run_xsh(ctx, source: script, script_args: ["--lock", lock.display(), "--target", TRIPLE, "gh"])?
  assert missing.status == 1
  assert missing.stderr == f"{lock}: no entry for tool 'gh'\n", missing.stderr
}

test test_cached_prints_directory_and_reports_recovery { |ctx|
  let lock = lock_file(ctx, "tool-query-cached")?
  let cache = fp"{test.temp_dir(ctx, name: "tool-query-cache")?}/cache"
  let bindir = fp"{cache}/rg/{SHA}"
  bindir.mkdir(parents: true)?
  fp"{bindir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let script = "use tool_query\nlet options = tool_query.cached_options(args)?\nmatch tool_query.cached(options) {\n  Ok(_) => {}\n  Err(failure) => { eprint $failure.message; exit 1 }\n}\n"
  let found = test.run_xsh(ctx, source: script,
    script_args: ["--lock", lock.display(), "--cache", cache.display(), "--target", TRIPLE, "rg"])?
  assert found.status == 0, found.stderr
  assert found.stdout == f"{bindir}\n"
  let empty = fp"{test.temp_dir(ctx, name: "tool-query-empty")?}/cache"
  let missing = test.run_xsh(ctx, source: script,
    script_args: ["--lock", lock.display(), "--cache", empty.display(), "--target", TRIPLE, "rg"])?
  assert missing.status == 1
  assert missing.stdout == ""
  assert missing.stderr == f"rg: locked tool is not installed at {empty}/rg/{SHA}; replace this entry with buildlib tools install rg --lock {lock} --cache {empty} --target {TRIPLE}\n", missing.stderr
}

test test_usage_errors_exit_two { |ctx|
  let script = "use tool_query\nlet _ = tool_query.cache_key_options(args)?\n"
  let result = test.run_xsh(ctx, source: script, script_args: [])?
  assert result.status == 2
  assert result.stdout == ""
  assert "usage:" in result.stderr
}

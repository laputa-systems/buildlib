const TRIPLE = "aarch64-apple-darwin"
const SHA = "1111111111111111111111111111111111111111111111111111111111111111"
const EXPECTED = "28f0c3ddfd02f3ad9627fc7f9971c4891bcfac606fd3b511ac92c0f9c0b71d9a"

proc run_entry(ctx: TestContext, directory: Path, arguments: List[Str]) -> Result[Map[Str], Error] {
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  let result = env ({XSH_MODULE_PATH: ctx.core_dir.display()}) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{ctx.core_dir}/tools_cache_key.xsh".display(), "--", "--", @arguments],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    let report: Map[Str] = {code: f"{code}", stdout: stdout, stderr: stderr}
    report
  }?
  Ok(result)
}

test test_narrow_cache_key_entry_prints_the_digest { |ctx|
  let directory = test.temp_dir(ctx, name: "tools-cache-key")?
  let lock = fp"{directory}/tools.lock.json"
  lock.write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"rg-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"" + SHA + "\"},\"x86_64-unknown-linux-musl\":{\"name\":\"rg-x86_64-unknown-linux-musl.tar.xz\",\"size\":2,\"sha256\":\"" + ["2" for _ in range(64)].join(separator: "") + "\"}}}}}")
  let ran = run_entry(ctx, directory, ["tools", "cache-key", "rg", "--lock", lock.display(), "--target", TRIPLE])?
  assert ran.get("code")? == "0" and ran.get("stderr")? == ""
  assert ran.get("stdout")? == f"{EXPECTED}\n"
  let missing = run_entry(ctx, directory, ["tools", "cache-key", "gh", "--lock", lock.display(), "--target", TRIPLE])?
  assert missing.get("code")? == "1" and missing.get("stdout")? == ""
  assert missing.get("stderr")? == f"buildlib: {lock}: no entry for tool 'gh'\n"
  let usage = run_entry(ctx, directory, ["tools", "cache-key", "rg"])?
  assert usage.get("code")? == "2" and usage.get("stdout")? == ""
}

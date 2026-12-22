const TRIPLE = "aarch64-apple-darwin"
const SHA = "1111111111111111111111111111111111111111111111111111111111111111"

proc run_entry(ctx: TestContext, directory: Path, arguments: List[Str]) -> Result[Map[Str], Error] {
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  let result = env ({XSH_MODULE_PATH: ctx.core_dir.display()}) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{ctx.core_dir}/tools_install.xsh".display(), "--", "--", @arguments],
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

test test_narrow_install_entry_reuses_warm_cache_and_reports_errors { |ctx|
  let directory = test.temp_dir(ctx, name: "tools-install")?
  let lock = fp"{directory}/tools.lock.json"
  lock.write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"aarch64-apple-darwin\":{\"name\":\"rg-aarch64-apple-darwin.tar.xz\",\"size\":1,\"sha256\":\"" + SHA + "\"}}}}}")
  let cache = fp"{directory}/cache"
  let bindir = fp"{cache}/rg/{SHA}"
  bindir.mkdir(parents: true)?
  fp"{bindir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let warm = run_entry(ctx, directory, ["tools", "install", "rg", "--lock", lock.display(), "--cache", cache.display(), "--target", TRIPLE])?
  assert warm.get("code")? == "0" and warm.get("stderr")? == ""
  assert warm.get("stdout")? == f"{bindir}\n"
  let missing = run_entry(ctx, directory, ["tools", "install", "rg", "--lock", fp"{directory}/missing.json".display()])?
  assert missing.get("code")? == "1" and missing.get("stdout")? == ""
  assert missing.get("stderr")?.starts_with("buildlib: ")
  let usage = run_entry(ctx, directory, ["tools", "install", "rg"])?
  assert usage.get("code")? == "2" and usage.get("stdout")? == ""
}

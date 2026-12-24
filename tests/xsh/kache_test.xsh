use tool_cache

type Run = {code: Int, stdout: Str, stderr: Str}

proc run_buildlib(ctx: TestContext, root: Path, work: Path, arguments: List[Str], extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{work}/out")?
  let err = fs.temp_sibling(fp"{work}/err")?
  var environment: Map[Str] = {XSH_MODULE_PATH: fp"{root}/src/buildlib/xsh".display()}
  for item in extras { environment = environment.set(item.key, item.value) }
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{root}/src/buildlib/xsh/buildlib.xsh".display(), "--", @arguments],
      cwd: work, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    Run(code:, stdout:, stderr:)
  }?
  Ok(result)
}

test test_broken_gluon_cache_blocks_check_and_exec { |ctx|
  let root = fs.gitroot()?
  let triple = tool_cache.native_target()?
  if triple == null { test.skip("this host has no tool target")? }
  let selected = triple ?? ""
  let fixture = json.decode(fp"{root}/tests/fixtures/tools.lock.json".read_text()?)?.require(Map[Any])?
  let gluon = fixture.get("tools")?.require(Map[Any])?.get("gluon")?.require(Map[Any])?
  let digest = gluon.get("assets")?.require(Map[Any])?.get(selected)?.require(Map[Any])?.get("sha256")?.require(Str)?
  for mode in ["missing", "nonexecutable"] {
    let work = test.temp_dir(ctx, name: f"kache-broken-{mode}")?
    fp"{work}/tools.lock.json".write(fp"{root}/tests/fixtures/tools.lock.json".read_text()?)
    let tool_dir = fp"{work}/cache/laputa-tools/gluon/{digest}"
    tool_dir.mkdir(parents: true)?
    fp"{tool_dir}/gluon-build".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
    fp"{tool_dir}/meson".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
    if mode == "nonexecutable" {
      fp"{tool_dir}/ninja".write("#!/bin/sh\nexit 0\n", mode: 0o644)?
    }
    let host = fp"{work}/host"
    host.mkdir()?
    fp"{host}/ninja".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
    fp"{work}/buildlib.toml".write("[project]\ntools = [\"gluon\"]\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"ninja\"]\n")
    let extras: Map[Str] = {XDG_CACHE_HOME: fp"{work}/cache".display(), RUNNER_TEMP: "", PATH: f"{host.display()}:{env.get_or("PATH", "/usr/bin:/bin")?}"}
    for arguments in [["check", "test", "--json"], ["exec", "--require", "test", "--", "ninja"]] {
      let ran = run_buildlib(ctx, root, work, arguments, extras)?
      assert ran.code == 1, f"{mode} {arguments.join(separator: " ")}: {ran.code}"
      let output = ran.stdout + ran.stderr
      assert "ninja" in output and tool_dir.display() in output and "install" in output, output
    }
  }
}

proc write_lock(ctx: TestContext, name: Str, tool: Str, repository: Str, version: Str, triple: Str, sha: Str, programs: List[Str]) -> Result[Path, Error> {
  let work = test.temp_dir(ctx, name: name)?
  let asset = tool_cache.expected_asset(tool, version, triple)?
  let path = fp"{work}/tools.lock.json"
  path.write("{\"schema\":1,\"tools\":{\"" + tool + "\":{\"repository\":\"" + repository + "\",\"tag\":\"t1\",\"product\":\"" + tool + "\",\"version\":\"" + version + "\",\"assets\":{\"" + triple + "\":{\"name\":\"" + asset + "\",\"size\":1,\"sha256\":\"" + sha + "\"}}}}}")
  Ok(path)
}

test test_cached_rejects_symlinks_outside_and_accepts_internal { |ctx|
  let triple = "aarch64-apple-darwin"
  let sha = ["4" for _ in range(64)].join(separator: "")
  let lock = write_lock(ctx, "kache-symlinks", "oxish", "laputa-systems/ssh-build", "3.15.1", triple, sha, ["oxish"])?
  let work = lock.parent()
  let cache = fp"{work}/cache"
  let host = fp"{work}/host"
  host.mkdir()?
  fp"{host}/oxish".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let root = fp"{cache}/oxish/{sha}"
  fp"{root}/bin".mkdir(parents: true)?
  fs.symlink(fp"{host}/oxish", fp"{root}/bin/oxish")?
  assert tool_cache.cached_directory(lock, "oxish", cache, triple) is Err(_)
  let root2 = fp"{cache}/oxish/other"
  root2.mkdir(parents: true)?
  fs.symlink(host, fp"{root2}/bin")?
  let lock2 = write_lock(ctx, "kache-symlinks-dir", "oxish", "laputa-systems/ssh-build", "3.15.1", triple, ["5" for _ in range(64)].join(separator: ""), ["oxish"])?
  let cache2 = fp"{lock2.parent()}/cache"
  let root3 = fp"{cache2}/oxish/{["5" for _ in range(64)].join(separator: "")}"
  root3.mkdir(parents: true)?
  fs.symlink(host, fp"{root3}/bin")?
  assert tool_cache.cached_directory(lock2, "oxish", cache2, triple) is Err(_)
  let root_fixture = fs.gitroot()?
  let fixture = json.decode(fp"{root_fixture}/tests/fixtures/tools.lock.json".read_text()?)?.require(Map[Any])?
  let digest = fixture.get("tools")?.require(Map[Any])?.get("gluon")?.require(Map[Any])?.get("assets")?.require(Map[Any])?.get(triple)?.require(Map[Any])?.get("sha256")?.require(Str)?
  let gluon_lock = fp"{lock.parent()}/gluon.lock.json"
  gluon_lock.write(fp"{root_fixture}/tests/fixtures/tools.lock.json".read_text()?)
  let gluon_root = fp"{cache}/gluon/{digest}"
  gluon_root.mkdir(parents: true)?
  let program = fp"{gluon_root}/gluon-build"
  program.write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  fs.symlink(p"gluon-build", fp"{gluon_root}/meson")?
  fs.symlink(p"gluon-build", fp"{gluon_root}/ninja")?
  assert tool_cache.cached_directory(gluon_lock, "gluon", cache, triple)? == gluon_root
}

test test_cached_resolves_producer_product_layouts { |ctx|
  let triple = "aarch64-apple-darwin"
  for item in [
    {tool: "ssh", repository: "laputa-systems/ssh-build", version: "1.0", directory: "", program: "ssh"},
    {tool: "llvm-dev", repository: "laputa-systems/llvm-prebuilt-musl", version: "23.1.5", directory: "bin", program: "llvm-config"},
  ] {
    let sha = ["6" for _ in range(64)].join(separator: "")
    let lock = write_lock(ctx, f"kache-{item.tool}", item.tool, item.repository, item.version, triple, sha, [item.program])?
    let cache = fp"{lock.parent()}/cache"
    let root = fp"{cache}/{item.tool}/{sha}"
    let bindir = if item.directory == "" { root } else { fp"{root}/{item.directory}" }
    bindir.mkdir(parents: true)?
    fp"{bindir}/{item.program}".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
    assert tool_cache.cached_directory(lock, item.tool, cache, triple)? == bindir
  }
}

test test_kache_action_yaml_contract { |ctx|
  let root = fs.gitroot()?
  let save = fp"{root}/kache-save/action.yml".read_text()?
  assert r"""KACHE_CONTAINER: ${{ inputs.container }}""" in save
  assert "sudo chown -R \"$(id -u):$(id -g)\" \"$KACHE_STORE\"" in save
  assert "KACHE_CACHE_DIR=\"$KACHE_STORE\" kache daemon stop" in save
  assert "echo \"::error::container must be true or false\"; exit 1" in save
  assert "file=\"$(find \"$KACHE_STORE/store\" -type f -size +0c -print -quit)\"" in save
  assert "echo \"path=$KACHE_STORE\" >> \"$GITHUB_OUTPUT\"" in save
  assert "actions/cache/save@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0" in save
  assert "if: inputs.cache-hit != 'true' && !steps.existing.outputs.cache-matched-key" in save
  assert "if: inputs.cache-hit != 'true' && github.event_name == 'pull_request'" in save
  assert "lookup-only: true" in save
  assert r"""restore-keys: ${{ env.BUILDLIB_KACHE_SCOPE }}""" in save
  let restore = fp"{root}/kache-restore/action.yml".read_text()?
  assert "RUSTC_WRAPPER=kache" in restore
  assert "BUILDLIB_KACHE_SCOPE=%s\\n' \"$store\" \"$scope\" >> \"$GITHUB_ENV\"" in restore
  assert "prefix=" in restore
  assert r"""kache-${GITHUB_JOB}-${RUNNER_OS}-${RUNNER_ARCH}-${KACHE_TARGET}-""" in restore
  assert "actions/cache/restore@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0" in restore
}

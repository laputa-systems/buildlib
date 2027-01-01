use archives
use tool_cache

const TRIPLE = "x86_64-unknown-linux-musl"
const SHA_A = "1111111111111111111111111111111111111111111111111111111111111111"
const SHA_B = "2222222222222222222222222222222222222222222222222222222222222222"

type Run = {code: Int, stdout: Str, stderr: Str}

proc run_entry(ctx: TestContext, script: Path, argv: List[Str], directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/entry-out")?
  let err = fs.temp_sibling(fp"{directory}/entry-err")?
  var environment: Map[Str] = extras
  environment = environment.set("XSH_MODULE_PATH", ctx.core_dir.display())
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script.display(), "--", @argv],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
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

proc lock_document(rg_sha: Str = SHA_A, fd_sha: Str = SHA_B) -> Str {
  "{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"t1\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"rg-x86_64-unknown-linux-musl.tar.xz\",\"size\":1,\"sha256\":\"" + rg_sha + "\"}}},\"fd\":{\"repository\":\"laputa-systems/fd\",\"tag\":\"t1\",\"product\":\"fd\",\"version\":\"\",\"assets\":{\"x86_64-unknown-linux-musl\":{\"name\":\"fd-x86_64-unknown-linux-musl.tar.xz\",\"size\":1,\"sha256\":\"" + fd_sha + "\"}}}}}"
}

proc setup(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  fp"{directory}/tools.lock.json".write(lock_document())
  Ok(directory)
}

proc install_cache(directory: Path, tool: Str, sha: Str, programs: List[Str], binary: Str, manifest: Bool = true) -> Result[Path, Error] {
  let root = fp"{directory}/cache/{tool}/{sha}"
  root.mkdir(parents: true)?
  for program in programs {
    fp"{root}/{program}".write(binary, mode: 0o755)?
  }
  if manifest {
    var rows = ""
    let digest = hash.sha256(bytes.from_text(binary)).hex()
    let size = bytes.from_text(binary).len()
    for program in programs {
      rows += f"f 0755 {size} {digest} {program}\n"
    }
    fp"{root}/.buildlib-manifest".write("buildlib-manifest 1\n" + rows + f"end {programs.len()}\n", mode: 0o644)?
  }
  Ok(root)
}

test test_help_prints_usage_on_stdout { |ctx|
  for item in [
    {script: "install.xsh", arguments: []},
    {script: "install.xsh", arguments: ["--help"]},
    {script: "install.xsh", arguments: ["tools"]},
    {script: "install.xsh", arguments: ["tools", "--help"]},
    {script: "install.xsh", arguments: ["tools", "lock", "--help"]},
    {script: "install.xsh", arguments: ["tools", "install", "--help"]},
    {script: "install.xsh", arguments: ["tools", "cached", "--help"]},
    {script: "install.xsh", arguments: ["tools", "receipt", "--help"]},
    {script: "install.xsh", arguments: ["tools", "cache-key", "--help"]},
    {script: "install.xsh", arguments: ["tools", "verify", "--help"]},
    {script: "install.xsh", arguments: ["tools", "repair", "--help"]},
  ] {
    let directory = test.temp_dir(ctx, name: "install-help")?
    let ran = run_entry(ctx, fp"{ctx.core_dir}/{item.script}", item.arguments, directory)?
    assert ran.code == 0, f"{item.arguments.join(separator: " ")}: {ran.stderr}"
    assert ran.stderr == "", f"{item.arguments.join(separator: " ")}: {ran.stderr}"
    assert ran.stdout.starts_with("usage: "), f"{item.arguments.join(separator: " ")}: {ran.stdout}"
  }
}

test test_cli_errors_match_python_messages { |ctx|
  let directory = setup(ctx, "install-errors")?
  let empty = fp"{directory}/empty.lock.json"
  empty.write("{\"schema\": 1, \"tools\": {}}")
  let missing = fp"{directory}/absent.json"
  let cases = [
    {arguments: ["--bogus"], code: 2, message: "usage:"},
    {arguments: ["tools", "bogus"], code: 2, message: "usage:"},
    {arguments: ["tools", "install"], code: 2, message: "usage:"},
    {arguments: ["tools", "install", "rg"], code: 2, message: "usage:"},
    {arguments: ["tools", "lock", "rg"], code: 2, message: "usage:"},
    {arguments: ["tools", "cache-key", "rg"], code: 2, message: "usage:"},
    {arguments: ["tools", "receipt", "rg", "--lock", "tools.lock.json"], code: 2, message: "usage:"},
    {arguments: ["tools", "install", "rg", "--lock", missing.display()], code: 1, message: f"buildlib: {missing}: cannot read: [Errno 2] No such file or directory: '{missing}'\n"},
    {arguments: ["tools", "install", "rg", "--lock", empty.display()], code: 1, message: "buildlib: " + empty.display() + ": no entry for tool 'rg'\n"},
    {arguments: ["tools", "cache-key", "rg", "--lock", empty.display()], code: 1, message: "buildlib: " + empty.display() + ": no entry for tool 'rg'\n"},
    {arguments: ["tools", "lock", "bogus", "--tag", "t", "--lock", fp"{directory}/l.json".display()], code: 1, message: "buildlib: unknown tool 'bogus' (known: ['ast-grep'"},
  ]
  for item in cases {
    let ran = run_entry(ctx, fp"{ctx.core_dir}/install.xsh", item.arguments, directory)?
    assert ran.code == item.code, f"{item.arguments.join(separator: " ")}: {ran.code} {ran.stderr}"
    assert ran.stdout == "", f"{item.arguments.join(separator: " ")}: {ran.stdout}"
    if item.code == 2 {
      assert item.message in ran.stderr, ran.stderr
    } else if item.message.ends_with("\n") {
      assert ran.stderr == item.message, ran.stderr
    } else {
      assert ran.stderr.starts_with(item.message), ran.stderr
    }
  }
  assert ! fp"{directory}/l.json".exists()?
}

enum Entry: Str { CacheKey = "cache-key", Cached = "cached", Install = "install" }

test test_narrow_entries_answer_as_install_xsh { |ctx|
  let directory = setup(ctx, "install-narrow")?
  let lock = fp"{directory}/tools.lock.json"
  let empty_cache = fp"{directory}/empty"
  empty_cache.mkdir()?
  let base = ["--lock", lock.display(), "--target", TRIPLE]
  let env_extras: Map[Str] = {PATH: "/usr/bin:/bin", HOME: directory.display(), XDG_CACHE_HOME: fp"{directory}/xdg".display(),
    https_proxy: "http://127.0.0.1:0", HTTPS_PROXY: "http://127.0.0.1:0", no_proxy: "", NO_PROXY: ""}
  var unavailable = 0
  let commands: List[Entry] = [.CacheKey, .Cached, .Install]
  for entry in commands {
    let command = f"{entry}"
    let cases: List[List[Str]] = [[], ["-h"], ["--help"], ["--bogus"], ["--lock"], ["rg", "--lock", fp"{directory}/missing".display()],
      ["--", "rg", @base], ["nope", @base], ["rg", "--lock", lock.display(), "--target", "bogus"]]
    let valid: List[List[Str]] = match entry {
      CacheKey => [["rg", @base]]
      Cached => [["rg", @base, "--cache", empty_cache.display()]]
      Install => [["rg", "--lock", lock.display(), "--cache", empty_cache.display(), "--target", TRIPLE], ["rg", @base]]
    }
    for case in [@cases, @valid] {
      let full: List[Str] = ["tools", command, @case]
      let narrow = run_entry(ctx, fp"{ctx.core_dir}/tools_{command.replace("-", with: "_")}.xsh", ["--", @full], directory, env_extras)?
      let wide = run_entry(ctx, fp"{ctx.core_dir}/install.xsh", full, directory, env_extras)?
      assert narrow.code == wide.code and narrow.stdout == wide.stdout and narrow.stderr == wide.stderr, f"{full.join(separator: " ")}: {narrow.code}/{narrow.stdout}/{narrow.stderr} != {wide.code}/{wide.stdout}/{wide.stderr}"
      if entry == .Install and case in valid {
        unavailable += 1
        assert narrow.code == 1 and narrow.stdout == "", narrow.stderr
        assert "no URL served the pinned bytes" in narrow.stderr, narrow.stderr
        assert "proxy 127.0.0.1:0:" in narrow.stderr, narrow.stderr
      }
    }
  }
  assert unavailable == 2
}

test test_cache_key_and_cached_output { |ctx|
  let directory = setup(ctx, "install-query")?
  let lock = fp"{directory}/tools.lock.json"
  let key = tool_cache.cache_key(lock, ["rg", "fd"], TRIPLE)?
  let extra: Map[Str] = {HOME: directory.display(), XDG_CACHE_HOME: fp"{directory}/xdg".display()}
  let key_ran = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "cache-key", "rg", "fd", "--lock", lock.display(), "--target", TRIPLE], directory, extra)?
  assert key_ran.code == 0 and key_ran.stderr == "" and key_ran.stdout == f"{key}\n"
  let bindir = install_cache(directory, "rg", SHA_A, ["rg"], "#!/bin/sh\nexit 0\n")?
  let cached = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "cached", "rg", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--target", TRIPLE], directory, extra)?
  assert cached.code == 0 and cached.stderr == "" and cached.stdout == f"{bindir}\n"
  let absent = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "cached", "rg", "--lock", lock.display(), "--cache", fp"{directory}/empty".display(), "--target", TRIPLE], directory, extra)?
  assert absent.code == 1 and absent.stdout == ""
  assert absent.stderr == f"buildlib: rg: locked tool is not installed at {directory}/empty/rg/{SHA_A}; replace this entry with buildlib tools install rg --lock {lock} --cache {directory}/empty --target {TRIPLE}\n", absent.stderr
}

test test_install_warm_cache_and_default_xdg { |ctx|
  let directory = setup(ctx, "install-warm")?
  let lock = fp"{directory}/tools.lock.json"
  let bindir = install_cache(directory, "rg", SHA_A, ["rg"], "#!/bin/sh\nexit 0\n")?
  let ran = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "install", "rg", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--target", TRIPLE], directory)?
  assert ran.code == 0 and ran.stderr == "" and ran.stdout == f"{bindir}\n"
  let xdg = fp"{directory}/xdg"
  let xdg_root = fp"{xdg}/laputa-tools"
  let xdg_bindir = fp"{xdg_root}/rg/{SHA_A}"
  xdg_bindir.mkdir(parents: true)?
  fp"{xdg_bindir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let native = tool_cache.native_target()?
  if native != null and (native ?? "") != TRIPLE {
    fp"{directory}/tools.lock.json".write(lock_document())
  }
  let defaulted = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "install", "rg", "--lock", lock.display(), "--target", TRIPLE], directory,
    {HOME: fp"{directory}/home".display(), XDG_CACHE_HOME: xdg.display()})?
  assert defaulted.code == 0, defaulted.stderr
  assert defaulted.stdout == f"{xdg_bindir}\n"
}

test test_receipt_and_verify_outputs { |ctx|
  let directory = setup(ctx, "install-receipt")?
  let lock = fp"{directory}/tools.lock.json"
  let rg = install_cache(directory, "rg", SHA_A, ["rg"], "#!/bin/sh\nexit 0\n")?
  let fd = install_cache(directory, "fd", SHA_B, ["fd"], "#!/bin/sh\nexit 0\n")?
  let receipt = fp"{directory}/selected.json"
  let path_env = f"{rg.display()}:{fd.display()}:/usr/bin:/bin"
  let extra: Map[Str] = {PATH: path_env}
  let recorded = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "receipt", "rg", "fd", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--receipt", receipt.display(), "--target", TRIPLE],
    directory, extra)?
  assert recorded.code == 0, recorded.stderr
  assert recorded.stderr == ""
  assert recorded.stdout == f"fd fd {fd.display()}/fd\nrg rg {rg.display()}/rg\n", recorded.stdout
  assert json.decode(receipt.read_text()?)? == json.decode(receipt.read_text()?)?
  let shadow = fp"{directory}/shadow"
  shadow.mkdir()?
  fp"{shadow}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let before = receipt.read_bytes()?
  let shadowed = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "receipt", "rg", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--receipt", receipt.display(), "--target", TRIPLE],
    directory, {PATH: f"{shadow.display()}:{path_env}"})?
  assert shadowed.code == 1 and shadowed.stdout == ""
  assert shadowed.stderr == f"buildlib: fd: PATH selects {fd.display()}/fd, not the locked {fd.display()}/fd\n" or "PATH selects" in shadowed.stderr
  assert receipt.read_bytes()? == before
  let verified = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "verify", "rg", "fd", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--target", TRIPLE], directory)?
  assert verified.code == 0, verified.stderr
  assert verified.stdout == f"rg verified {rg}\nfd verified {fd}\n", verified.stdout
  let repaired_verified = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "repair", "rg", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--target", TRIPLE], directory)?
  assert repaired_verified.code == 0, repaired_verified.stderr
  assert repaired_verified.stdout == f"rg verified {rg}\n", repaired_verified.stdout
  fp"{rg}/rg".write("#!/bin/sh\nexit 1\n", mode: 0o755)?
  let corrupted = run_entry(ctx, fp"{ctx.core_dir}/install.xsh",
    ["tools", "verify", "rg", "--lock", lock.display(), "--cache", fp"{directory}/cache".display(), "--target", TRIPLE], directory)?
  assert corrupted.code == 1
  assert corrupted.stdout == f"rg failed {rg}: rg: sha256 mismatch\n", corrupted.stdout
}

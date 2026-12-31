use ci_filter as changes
use hashing

type LoadedModule = {path: Str}
type ModuleGraph = {modules: List[LoadedModule]}
type Run = {code: Int, stdout: Str, stderr: Str}

proc run_shell(program: Path, argv: List[Str], directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/shell-out")?
  let err = fs.temp_sibling(fp"{directory}/shell-err")?
  let result = env (extras) {
    let handle = spawn process.command_argv(program, [program.display(), @argv], cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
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

proc fixture(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  fp"{base}/setup".mkdir(parents: true)?
  fp"{base}/bootstrap".mkdir(parents: true)?
  fp"{base}/setup/run".write(fp"{root}/setup/run".read_bytes()?, mode: 0o755)?
  fp"{base}/bootstrap/buildlib-xsh".write(fp"{root}/bootstrap/buildlib-xsh".read_bytes()?, mode: 0o755)?
  fp"{base}/bootstrap/buildlib-tasks".write(fp"{root}/bootstrap/buildlib-tasks".read_bytes()?)
  let runtime = bytes.from_text("#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
  let digest = hash.sha256(runtime).hex()
  var rows: List[Str] = []
  for target in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"] {
    rows += [f"{target} https://example.invalid/xsh {runtime.len()} {digest} {["0" for _ in range(40)].join(separator: "")}"]
  }
  fp"{base}/bootstrap/xsh-runtime.lock".write(rows.join(separator: "\n") + "\n")
  let cached = fp"{base}/cache/buildlib-xsh"
  cached.mkdir(parents: true)?
  cached.chmod(0o700)?
  fp"{cached}/{digest}".write(runtime, mode: 0o700)?
  Ok(base)
}

proc environment(base: Path) -> Result[Map[Str], Error> {
  Ok({
    PATH: env.get_or("PATH", "/usr/bin:/bin")?,
    XDG_CACHE_HOME: fp"{base}/cache".display(),
    RUNNER_TEMP: "",
    TMPDIR: fp"{base}/tmp".display(),
  })
}

test test_setup_run_accepts_xsh_and_refuses_python { |ctx|
  for executor in ["", "xsh"] {
    let base = fixture(ctx, "setup-xsh")?
    var extras = environment(base)?
    if executor != "" { extras = extras.set("BUILDLIB_EXECUTOR", executor) }
    let ran = run_shell(fp"{base}/setup/run", ["tools", "cache-key", "rg"], base, extras)?
    assert ran.code == 0, ran.stderr
    let lines = ran.stdout.lines()
    assert lines[0] == fp"{base}/src/buildlib/xsh/tools_cache_key.xsh".display(), ran.stdout
    assert lines[1] == "--" and lines[2] == "--" and lines[3] == "tools" and lines[4] == "cache-key" and lines[5] == "rg"
  }
  let base = fixture(ctx, "setup-python")?
  let refused = run_shell(fp"{base}/setup/run", ["tools", "cache-key", "rg"], base,
    (environment(base)?).set("BUILDLIB_EXECUTOR", "python"))?
  assert refused.code == 2
  assert refused.stdout == ""
  assert refused.stderr == "buildlib setup: executor python was removed; the last release with it is v0.16.1; use executor: xsh\n", refused.stderr
  let unknown = run_shell(fp"{base}/setup/run", ["tools", "cache-key", "rg"], base,
    (environment(base)?).set("BUILDLIB_EXECUTOR", "bogus"))?
  assert unknown.code == 2
  assert unknown.stdout == ""
  assert unknown.stderr == "buildlib setup: unknown executor bogus (expected xsh)\n", unknown.stderr
}

# A pull request runs setup.yml only for the paths it names, so a module the setup action loads and the
# workflow does not name would change unproved.
test test_setup_workflow_runs_for_every_module_it_loads { |ctx|
  let root = fs.gitroot()?
  let modules = fp"{root}/src/buildlib/xsh"
  let table = fp"{root}/.github/setup-changed-paths.txt".read_text()?
  let rules = changes.parse_table(table)?
  let workflow = fp"{root}/.github/workflows/setup.yml".read_text()?.lines()
  let xsht = fp"{ctx.xsh_bin.parent()}/xsht"
  let graph = run.capture --text $xsht module-graph --root $modules --entry install.xsh --entry tools_cache_key.xsh --entry tools_cached.xsh --entry tools_install.xsh --entry ci_filter.xsh --entry task_runner.xsh --format json
  assert graph.status.ok, graph.stderr
  let loaded = json.decode(graph.stdout)?.require(ModuleGraph)?.modules
  assert loaded.len() > 10
  for item in loaded {
    let path = f"src/buildlib/xsh/{item.path}"
    assert changes.report(rules, changes.touched(rules, [path]))[0] == "macos=true", path
  }
  for line in table.lines() {
    let words = line.words()
    if words.len() == 2 and words[1] == "macos" and words[0] != "@groups" {
      assert f"      - '{words[0]}'" in workflow, words[0]
    }
  }
}

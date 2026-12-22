type Run = {code: Int, stdout: Str, stderr: Str}

proc run_shell(program: Path, argv: List[Str], directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/entry-out")?
  let err = fs.temp_sibling(fp"{directory}/entry-err")?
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

test test_release_gate_run_wrapper_launches_the_xsh_module { |ctx|
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: "release-gate-entry")?
  fp"{base}/release-gate".mkdir(parents: true)?
  fp"{base}/bootstrap".mkdir(parents: true)?
  fp"{base}/release-gate/run".write(fp"{root}/release-gate/run".read_bytes()?, mode: 0o755)?
  fp"{base}/bootstrap/buildlib-tasks".write(fp"{root}/bootstrap/buildlib-tasks".read_bytes()?)
  let runtime = bytes.from_text("#!/bin/sh\nprintf '%s\\n' \"$@\"\n")
  let digest = hash.sha256(runtime).hex()
  let host = system.uname()?
  let target = if host.sysname == "Darwin" { "aarch64-apple-darwin" } else if host.machine == "x86_64" { "x86_64-unknown-linux-musl" } else { "aarch64-unknown-linux-musl" }
  var rows: List[Str] = []
  for name in ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin"] {
    rows += [f"{name} https://example.invalid/xsh {runtime.len()} {digest} {["0" for _ in range(40)].join(separator: "")}"]
  }
  fp"{base}/bootstrap/xsh-runtime.lock".write(rows.join(separator: "\n") + "\n")
  let cache = fp"{base}/cache/buildlib-xsh"
  cache.mkdir(parents: true)?
  cache.chmod(0o700)?
  fp"{cache}/{digest}".write(runtime, mode: 0o700)?
  let arguments = ["owner/repo", ["0" for _ in range(40)].join(separator: ""), "main", "workflow_run", "release", ".github/workflows/ci.yml"]
  let ran = run_shell(fp"{base}/release-gate/run", arguments, base, {XDG_CACHE_HOME: fp"{base}/cache".display(), RUNNER_TEMP: ""})?
  assert ran.code == 0, ran.stderr
  assert ran.stdout.lines() == [fp"{base}/src/buildlib/xsh/release_gate_run.xsh".display(), "--", @arguments]
}

test test_release_gate_action_passes_inputs_to_its_entry { |ctx|
  let root = fs.gitroot()?
  let action = fp"{root}/release-gate/action.yml".read_text()?
  assert r"""GH_TOKEN: ${{ inputs.token }}""" in action
  assert r"""GATE_REPOSITORY: ${{ github.repository }}""" in action
  assert r"""GATE_SHA: ${{ inputs.sha }}""" in action
  assert r"""GATE_BRANCH: ${{ inputs.default-branch }}""" in action
  assert r"""GATE_EVENT: ${{ inputs.event-name }}""" in action
  assert r"""GATE_WORKFLOW: ${{ inputs.workflow }}""" in action
  assert r"""GATE_REQUIRED: ${{ inputs.workflows }}""" in action
  assert "\"$GITHUB_ACTION_PATH/run\" \"$GATE_REPOSITORY\" \"$GATE_SHA\" \"$GATE_BRANCH\" \"$GATE_EVENT\" \"$GATE_WORKFLOW\" \"$GATE_REQUIRED\" >> \"$GITHUB_OUTPUT\"" in action
  assert fs.access(fp"{root}/release-gate/run", execute: true) ?? false
}

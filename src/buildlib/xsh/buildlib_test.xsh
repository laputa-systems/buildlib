use tool_cache

const ENTRY = "buildlib.xsh"

type Run = {code: Int, stdout: Str, stderr: Str}

proc script_path(ctx: TestContext) -> Path {
  fp"{ctx.core_dir}/{ENTRY}"
}

proc project(ctx: TestContext, name: Str, checks: Str, selected: Str = "\"first\"", project_extra: Str = "") -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n" + project_extra +
    "[profiles.test]\nchecks = [" + selected + "]\n" + checks)
  Ok(directory)
}

proc run_entry(ctx: TestContext, directory: Path, arguments: List[Str], extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  var environment: Map[Str] = extras
  environment = environment.set("XSH_MODULE_PATH", ctx.core_dir.display())
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script_path(ctx).display(), "--", @arguments],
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

test test_help_exits_zero_on_stdout { |ctx|
  for arguments in [[], ["--help"]] {
    let directory = test.temp_dir(ctx, name: "buildlib-help")?
    let ran = run_entry(ctx, directory, arguments)?
    assert ran.code == 0
    assert ran.stderr == ""
    assert ran.stdout.starts_with("usage: ")
    assert "Maintained by Joshua Li: https://github.com/laputa-systems/buildlib\n" in ran.stdout
    assert ran.stdout.ends_with("instructions/owned-tools.md\n")
  }
}

test test_exec_runs_in_the_same_directory_and_environment { |ctx|
  let directory = project(ctx, "buildlib-exec",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"test \\\"$RUSTUP_AUTO_INSTALL\\\" = 0\"]\ntimeout = 3\n",
    project_extra: "[project.env]\nRUSTUP_AUTO_INSTALL = \"0\"\n")?
  let extras: Map[Str] = {RUSTUP_AUTO_INSTALL: "1", EXPECTED: directory.display()}
  let ran = run_entry(ctx, directory, ["exec", "--require", "test", "--", "/bin/sh", "-c",
    "printf '%s\\n' \"$RUSTUP_AUTO_INSTALL\"; printf '%s\\n' \"$PWD\""], extras)?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == f"0\n{directory.display()}\n"
  assert ran.stderr == ""
}

test test_invalid_project_environment_blocks_checks_and_command { |ctx|
  for entry in ["env = \"secret-value\"", "[project.env]\nPATH = \"secret-value\"",
                "[project.env]\n\"BAD=KEY\" = \"secret-value\"", "[project.env]\nEMPTY = 1",
                "[project.env]\nEMPTY = \"\\u0000\"", "[project.env.nested]\nKEY = \"secret-value\""] {
    let directory = test.temp_dir(ctx, name: "buildlib-env-invalid")?
    let source = if entry.starts_with("[project.env") {
      "[project]\n" + entry + "\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"touch checked\"]\n"
    } else {
      "[project]\n" + entry + "\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"touch checked\"]\n"
    }
    fp"{directory}/buildlib.toml".write(source)
    let executed = run_entry(ctx, directory, ["exec", "--require", "test", "--", "/bin/sh", "-c", "touch executed"])?
    assert executed.code == 1
    assert "secret-value" not in executed.stdout + executed.stderr
    assert ! fp"{directory}/checked".exists()?
    assert ! fp"{directory}/executed".exists()?
    let checked = run_entry(ctx, directory, ["check", "test", "--json"])?
    assert checked.code == 1
    let report = json.decode(checked.stdout)?.require(Map[Any])?
    assert report.get("error")?.require(Map[Any])?.get("cause")? == "invalid configuration"
    assert "secret-value" not in checked.stdout + checked.stderr
  }
}

test test_failure_blocks_dependents_and_redacts_output { |ctx|
  let checks = "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"echo sensitive-value; exit 1\"]\ntimeout = 3\nhint = \"fix first\"\n[checks.second]\ncommand = [\"/bin/sh\", \"-c\", \"exit 0\"]\nneeds = [\"first\"]\ntimeout = 3\n"
  let directory = project(ctx, "buildlib-failure", checks, "\"second\"")?
  let ran = run_entry(ctx, directory, ["check", "test", "--json"])?
  assert ran.code == 1
  assert "sensitive-value" not in ran.stdout + ran.stderr
  let report = json.decode(ran.stdout)?.require(Map[Any])?
  assert report.get("ready")? == false
  let results = report.get("results")?.require(List[Any])?
  let names = [row.require(Map[Any])?.get("name")?.require(Str)? for row in results]
  let states = [row.require(Map[Any])?.get("state")?.require(Str)? for row in results]
  assert names == ["first", "second"]
  assert states == ["failed", "blocked"]
  assert results[0].require(Map[Any])?.get("hint")? == "fix first"
}

test test_empty_profile_fails_closed { |ctx|
  let directory = project(ctx, "buildlib-empty-profile", "[checks.first]\ncommand = [\"/bin/true\"]\n", "\"\"")?
  let ran = run_entry(ctx, directory, ["check", "test", "--json"])?
  assert ran.code != 0
}

test test_timeout_and_failed_check_prevent_execution { |ctx|
  let directory = project(ctx, "buildlib-timeout",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 30\"]\ntimeout = 0.1\n")?
  let timed = run_entry(ctx, directory, ["check", "test", "--json"])?
  assert timed.code == 1
  assert json.decode(timed.stdout)?.require(Map[Any])?.get("results")?.require(List[Any])?[0].require(Map[Any])?.get("evidence")? == "timed out"
  let failed = project(ctx, "buildlib-failed-exec",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"exit 1\"]\n")?
  let skipped = run_entry(ctx, failed, ["exec", "--require", "test", "--", "/bin/sh", "-c", "touch executed"])?
  assert skipped.code == 1
  assert ! fp"{failed}/executed".exists()?
}

test test_invalid_configuration_returns_json { |ctx|
  let empty = test.temp_dir(ctx, name: "buildlib-invalid-config")?
  let missing = run_entry(ctx, empty, ["check", "missing", "--json"])?
  assert missing.code == 1
  assert json.decode(missing.stdout)?.require(Map[Any])?.get("error")?.require(Map[Any])?.get("hint")? != ""
  let directory = project(ctx, "buildlib-bad-need", "[checks.first]\ncommand = [\"/bin/true\"]\nneed = [\"missing\"]\n")?
  let bad = run_entry(ctx, directory, ["check", "test", "--json"])?
  assert bad.code == 1
  assert json.decode(bad.stdout)?.require(Map[Any])?.get("error")?.require(Map[Any])?.get("cause")? == "invalid configuration"
}

test test_exec_refusals_and_missing_locked_tool { |ctx|
  let directory = project(ctx, "buildlib-exec-refusals", "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \":\"]\n")?
  for item in [
    {arguments: ["exec", "--require", "test"], message: "exec requires -- followed by a command", exact: true},
    {arguments: ["exec", "--require", "test", "--"], message: "exec requires -- followed by a command", exact: true},
    {arguments: ["exec", "--require=test", "--", "missing-program-for-buildlib"], message: "missing-program-for-buildlib", exact: false},
  ] {
    let ran = run_entry(ctx, directory, item.arguments)?
    assert ran.code == 1, item.message
    assert ran.stderr.starts_with("buildlib: "), ran.stderr
    assert item.message in ran.stderr, ran.stderr
    if item.exact { assert ran.stderr == f"buildlib: {item.message}\n", ran.stderr }
    assert ran.stdout == ""
  }
  let tools_dir = test.temp_dir(ctx, name: "buildlib-missing-tool")?
  let triple = tool_cache.native_target()?
  let selected = triple ?? ""
  if selected != "" {
    let sha = ["d" for _ in range(64)].join(separator: "")
    fp"{tools_dir}/tools.lock.json".write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"probe\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"" + selected + "\":{\"name\":\"rg-" + selected + ".tar.xz\",\"size\":1,\"sha256\":\"" + sha + "\"}}}}}")
    fp"{tools_dir}/buildlib.toml".write("[project]\ntools = [\"rg\"]\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/true\"]\n")
    let ran = run_entry(ctx, tools_dir, ["check", "test", "--json"], {XDG_CACHE_HOME: fp"{tools_dir}/cache".display()})?
    assert ran.code == 1
    let report = json.decode(ran.stdout)?.require(Map[Any])?
    assert report.get("error")?.require(Map[Any])?.get("cause")? == "tool unavailable"
    assert report.get("target")?.require(Map[Any])?.get("tool_target")? == selected
    assert ! fp"{tools_dir}/cache/laputa-tools".exists()?
  }
}

test test_native_check_publishes_target_and_leaves_no_capture { |ctx|
  let directory = project(ctx, "buildlib-native",
    "[checks.first]\ncommand = [\"/bin/cat\", \"native.json\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")?
  fp"{directory}/native.json".write("{\"operation\":\"read\",\"target\":{\"registry\":\"cargo\",\"bucket\":null},\"checks\":[{\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}],\"evidence\":{\"public_read\":\"pass\"},\"ready\":true,\"observed_at\":1.5}")
  let scratch = fp"{directory}/scratch"
  scratch.mkdir()?
  let ran = run_entry(ctx, directory, ["check", "test", "--json"], {TMPDIR: scratch.display()})?
  assert ran.code == 0, ran.stdout + ran.stderr
  let report = json.decode(ran.stdout)?.require(Map[Any])?
  let row = report.get("results")?.require(List[Any])?[0].require(Map[Any])?
  assert row.get("evidence")? == "public_read passed"
  assert json.encode(row.get("native")?)? == "{\"checks\":[{\"hint\":\"\",\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\"}],\"target\":{\"bucket\":null,\"registry\":\"cargo\"}}"
  assert (fs.children(scratch)? |> collect()).len() == 0
}

test test_exec_command_receives_sigterm { |ctx|
  let directory = project(ctx, "buildlib-exec-term", "[checks.first]\ncommand = [\"/bin/true\"]\n")?
  let handle = spawn process.command_argv(ctx.xsh_bin,
    [ctx.xsh_bin.display(), script_path(ctx).display(), "--", "exec", "--require", "test", "--",
     "/bin/sh", "-c", "echo $$ > launched.pid; exec sleep 30"],
    cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display()}, stdout: p"/dev/null", stderr: p"/dev/null", stdin: p"/dev/null")?
  let pid = fp"{directory}/launched.pid"
  var waited = 0
  while !pid.exists()? {
    waited += 1
    assert waited < 2000, "the command did not start"
    time.sleep(5ms)?
  }
  process.kill(handle.pid, signal: "TERM")?
  let maybe = process.wait_timeout([handle], time.millis(5000))?
  guard let finished = maybe else { return test.fail("the exec command did not finish after SIGTERM") }
  assert finished.status.signaled() and finished.status.signal_number()? == 15, f"{finished.status.shell_code()?}"
}

test test_interrupt_stops_running_check_and_preserves_signal { |ctx|
  let checks = "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 20 & echo $! > first.pid; wait\"]\ntimeout = 10\n" +
    "[checks.second]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 20 & echo $! > second.pid; wait\"]\ntimeout = 10\n" +
    "[checks.dependent]\ncommand = [\"/bin/sh\", \"-c\", \"touch dependent.ran\"]\nneeds = [\"first\", \"second\"]\ntimeout = 10\n"
  let directory = project(ctx, "buildlib-interrupt", checks, "\"first\", \"second\", \"dependent\"")?
  let out = fs.temp_sibling(fp"{directory}/out")?
  let err = fs.temp_sibling(fp"{directory}/err")?
  let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), script_path(ctx).display(), "--", "check", "test", "--json"],
      cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display()}, stdout: out, stderr: err, stdin: p"/dev/null")?
  var waited = 0
  while ! fp"{directory}/first.pid".exists()? or ! fp"{directory}/second.pid".exists()? {
    waited += 1
    assert waited < 2000, "the two running checks did not start"
    time.sleep(5ms)?
  }
  process.kill(handle.pid, signal: "TERM")?
  let maybe = process.wait_timeout([handle], time.millis(5000))?
  guard let finished = maybe else { return test.fail("the check did not finish after SIGTERM") }
  let status = finished.status
  assert err.read_text()? == "buildlib: interrupted; stopping checks\n", err.read_text()?
  assert out.read_text()? == ""
  assert ! fp"{directory}/dependent.ran".exists()?, "a dependent check started after the interrupt"
  let pids = [fp"{directory}/first.pid".read_text()?.trim().parse_int()?,
              fp"{directory}/second.pid".read_text()?.trim().parse_int()?]
  var gone = false
  for _ in range(50) {
    let alive = pids |> any { |pid|
      match process.kill(pid, signal: "0") {
        Err(failure) => failure.errno != 3
        Ok(_) => true
      }
    }
    if !alive {
      gone = true
      break
    }
    time.sleep(100ms)?
  }
  let shown = [f"{pid}" for pid in pids].join(separator: " ")
  assert gone, f"a running check is still alive: {shown}"
  assert status.shell_code()? == 143, f"{status.shell_code()?}"
}

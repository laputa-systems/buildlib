type Run = {code: Int, stdout: Str, stderr: Str}

const FAKE_UV = r"""#!/bin/sh
printf '%s|%s|%s\n' "$*" "$PWD" "${INHERITED-}" >> "$CALLS"
echo "out $3"
echo "err $3" >&2
name=$(printf '%s' "$3" | tr 'a-z' 'A-Z')
eval "code=\${EXIT_$name-0}"
exit "${code:-0}"
"""

proc repository(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let checkout = fp"{base}/repo"
  fp"{checkout}/scripts".mkdir(parents: true)?
  fp"{checkout}/src/buildlib/xsh".mkdir(parents: true)?
  for module in ["task_runner.xsh", "check_graph.xsh"] {
    fp"{checkout}/src/buildlib/xsh/{module}".write(fp"{root}/src/buildlib/xsh/{module}".read_bytes()?)
  }
  fp"{checkout}/scripts/tasks.xsh".write(fp"{root}/scripts/tasks.xsh".read_bytes()?)
  fp"{checkout}/scripts/xsht-config.ini".write("module_path = ../src/buildlib/xsh\n")
  fp"{base}/bin".mkdir()?
  let uv = fp"{base}/bin/uv"
  uv.write(FAKE_UV, mode: 0o755)
  Ok(checkout)
}

proc run_tasks(ctx: TestContext, root: Path, arguments: List[Str], extras: Map[Str] = {}, workdir: Path? = null) -> Result[Run, Error] {
  let base = root.parent()
  let out = fs.temp_sibling(fp"{base}/out")?
  let err = fs.temp_sibling(fp"{base}/err")?
  var environment: Map[Str] = {
    XSH_MODULE_PATH: fp"{root}/src/buildlib/xsh".display(),
    PATH: f"{base}/bin:{env.get_or("PATH", "/usr/bin:/bin")?}",
    CALLS: fp"{base}/calls".display(),
    TMPDIR: base.display(),
    INHERITED: "as given",
  }
  for extra in extras { environment = environment.set(extra.key, extra.value) }
  let cwd = workdir ?? root
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{root}/scripts/tasks.xsh".display(), "--", @arguments],
      cwd:, stdout: out, stderr: err, stdin: p"/dev/null")?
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

proc calls(root: Path) -> Result[List[Str], Error> {
  let path = fp"{root.parent()}/calls"
  if !path.exists()? { return Ok([]) }
  Ok(path.read_lines()?)
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  if !directory.exists()? { return Ok([]) }
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

test test_tasks_lists_each_task_with_its_arguments_effects_and_resources { |ctx|
  let root = repository(ctx, "tasks-list")?
  let ran = run_tasks(ctx, root, ["tasks", "--json"])?
  assert ran.code == 0 and ran.stderr == ""
  let data = json.decode(ran.stdout)?.require(Map[Any])?
  let tasks = data.get("tasks")?.require(List[Any])?
  assert tasks.len() == 2
  let lint = tasks[0].require(Map[Any])?
  assert lint.get("name")? == "lint" and lint.get("summary")? == "ruff check, then ty check"
  let arguments = lint.get("arguments")?.require(List[Any])?
  assert json.encode(arguments[0])? == "{\"default\":1,\"maximum\":64,\"minimum\":1,\"name\":\"jobs\",\"type\":\"int\"}"
  assert json.encode(lint.get("effects")?)? == "[\"write\",\"network\"]"
  assert json.encode(lint.get("resources")?)? == "[\"uv-environment\"]"
  let clean = tasks[1].require(Map[Any])?
  assert clean.get("name")? == "clean" and json.encode(clean.get("effects")?)? == "[\"delete\"]"
  assert json.encode(clean.get("resources")?)? == "[\"build-outputs\"]"
}

test test_plan_prints_ordered_steps_and_runs_nothing { |ctx|
  let root = repository(ctx, "tasks-plan")?
  for name in ["build", "dist", ".pytest_cache", ".ruff_cache"] {
    fp"{root}/{name}/deep".mkdir(parents: true)?
    fp"{root}/{name}/deep/file".write(name)
  }
  let lint = run_tasks(ctx, root, ["plan", "lint", "--json", "--jobs", "4"])?
  let clean = run_tasks(ctx, root, ["plan", "--json", "clean"])?
  assert lint.code == 0 and lint.stderr == "" and clean.code == 0 and clean.stderr == ""
  let lint_plan = json.decode(lint.stdout)?.require(Map[Any])?
  assert lint_plan.get("task")? == "lint"
  assert json.encode(lint_plan.get("arguments")?)? == "{\"jobs\":4}"
  let steps = lint_plan.get("steps")?.require(List[Any])?
  assert steps.len() == 2
  assert json.encode(steps[0])? == "{\"argv\":[\"uv\",\"run\",\"--locked\",\"ruff\",\"check\"],\"effects\":[\"write\",\"network\"],\"name\":\"ruff\",\"needs\":[],\"removes\":[],\"resources\":[\"uv-environment\"]}"
  assert json.encode(steps[1])? == "{\"argv\":[\"uv\",\"run\",\"--locked\",\"ty\",\"check\"],\"effects\":[\"write\",\"network\"],\"name\":\"ty\",\"needs\":[\"ruff\"],\"removes\":[],\"resources\":[\"uv-environment\"]}"
  let clean_plan = json.decode(clean.stdout)?.require(Map[Any])?
  assert clean_plan.get("task")? == "clean"
  let clean_steps = clean_plan.get("steps")?.require(List[Any])?
  assert json.encode(clean_steps[0])? == "{\"argv\":[\"rm\",\"-rf\",\"--\",\"./build\",\"./dist\",\"./.pytest_cache\",\"./.ruff_cache\"],\"effects\":[\"delete\"],\"name\":\"build-outputs\",\"needs\":[],\"removes\":[\"./build\",\"./dist\",\"./.pytest_cache\",\"./.ruff_cache\"],\"resources\":[\"build-outputs\"]}"
  assert calls(root)? == []
  for name in ["build", "dist", ".pytest_cache", ".ruff_cache"] {
    assert fp"{root}/{name}/deep/file".exists()?
  }
}

test test_lint_runs_commands_in_order_with_callers_environment { |ctx|
  for jobs in ["1", "4"] {
    let root = repository(ctx, f"tasks-lint-{jobs}")?
    let ran = run_tasks(ctx, root, ["run", "lint", "--jobs", jobs], {}, fp"{root}/scripts")?
    assert ran.code == 0, ran.stderr
    assert calls(root)? == [
      f"run --locked ruff check|{root.display()}|as given",
      f"run --locked ty check|{root.display()}|as given",
    ]
    assert ran.stdout == "uv run --locked ruff check\nout ruff\nuv run --locked ty check\nout ty\n", ran.stdout
    assert ran.stderr == "err ruff\nerr ty\n", ran.stderr
  }
}

test test_failing_lint_stops_next_and_sets_status { |ctx|
  let root = repository(ctx, "tasks-fail")?
  let first = run_tasks(ctx, root, ["run", "lint", "--jobs", "4"], {EXIT_RUFF: "3"})?
  assert first.code == 3 and first.stderr == "err ruff\n", f"{first.code} {first.stderr}"
  assert calls(root)?.len() == 1
  fp"{root.parent()}/calls".remove(missing_ok: true)?
  let second = run_tasks(ctx, root, ["run", "lint"], {EXIT_TY: "4"})?
  assert second.code == 4
  assert calls(root)?.len() == 2
}

test test_program_that_cannot_start_is_status_127 { |ctx|
  let root = repository(ctx, "tasks-missing")?
  fp"{root.parent()}/bin/uv".remove()?
  let ran = run_tasks(ctx, root, ["run", "lint"], {PATH: fp"{root.parent()}/bin".display()})?
  assert ran.code == 127
  assert ran.stderr == "buildlib: cannot run uv\n", ran.stderr
}

test test_clean_removes_only_build_outputs_and_keeps_others { |ctx|
  let root = repository(ctx, "tasks-clean")?
  for name in ["build", "dist", ".pytest_cache", ".ruff_cache"] {
    fp"{root}/{name}/deep".mkdir(parents: true)?
    fp"{root}/{name}/deep/file".write(name)
  }
  fp"{root}/kept".write("kept")
  let ran = run_tasks(ctx, root, ["run", "clean"], {}, root.parent())?
  assert ran.code == 0 and ran.stderr == ""
  assert ran.stdout == "rm -rf -- ./build ./dist ./.pytest_cache ./.ruff_cache\n", ran.stdout
  for name in ["build", "dist", ".pytest_cache", ".ruff_cache"] {
    assert ! fp"{root}/{name}".exists()?
  }
  assert fp"{root}/kept".read_text()? == "kept"
  assert run_tasks(ctx, root, ["run", "clean"])?.code == 0
  let outside = fp"{root.parent()}/outside"
  outside.mkdir()?
  fp"{outside}/precious".write("precious")
  fp"{root}/build".mkdir()?
  fs.symlink(outside, fp"{root}/build/to-directory")?
  fs.symlink(fp"{outside}/precious", fp"{root}/build/to-file")?
  assert run_tasks(ctx, root, ["run", "clean"])?.code == 0
  assert ! fp"{root}/build".exists()?
  assert fp"{outside}/precious".read_text()? == "precious"
}

test test_clean_refuses_a_nonlocal_output_and_deletes_nothing { |ctx|
  for kind in ["outside", "inside", "dangling", "file"] {
    let root = repository(ctx, f"tasks-clean-{kind}")?
    for name in ["build", "dist", ".pytest_cache", ".ruff_cache"] {
      fp"{root}/{name}/deep".mkdir(parents: true)?
      fp"{root}/{name}/deep/file".write(name)
    }
    let outside = fp"{root.parent()}/outside"
    outside.mkdir()?
    fp"{outside}/precious".write("precious")
    fp"{root}/dist/deep/file".remove()?
    fp"{root}/dist/deep".remove()?
    fp"{root}/dist".remove()?
    if kind == "file" {
      fp"{root}/dist".write("a file")
    } else if kind == "outside" {
      fs.symlink(outside, fp"{root}/dist")?
    } else if kind == "inside" {
      fs.symlink(fp"{root}/scripts", fp"{root}/dist")?
    } else {
      fs.symlink(fp"{root.parent()}/gone", fp"{root}/dist")?
    }
    let ran = run_tasks(ctx, root, ["run", "clean"])?
    assert ran.code == 1 and ran.stdout == "", f"{kind}: {ran.code}"
    assert ran.stderr == "buildlib: ./dist must be a local build directory\n", f"{kind}: {ran.stderr}"
    for name in ["build", ".pytest_cache", ".ruff_cache"] {
      assert fp"{root}/{name}/deep/file".exists()?, kind
    }
    assert (fp"{root}/dist".is_symlink() ?? false) or fp"{root}/dist".read_text()? == "a file"
    assert fp"{outside}/precious".read_text()? == "precious"
    assert fp"{root}/scripts/tasks.xsh".exists()?
  }
}

proc child_gone(pid: Int) -> Bool {
  for _ in range(50) {
    match process.kill(pid, signal: "0") {
      Err(failure) if failure.errno == 3 => { return true }
      else => {}
    }
    time.sleep(100ms)?
  }
  false
}

test test_an_interrupt_stops_the_running_step_starts_no_other_and_is_reported { |ctx|
  for item in [{name: "HUP", number: 1}, {name: "INT", number: 2},
               {name: "QUIT", number: 3}, {name: "TERM", number: 15}] {
    let root = repository(ctx, f"tasks-interrupt-{item.name}")?
    let base = root.parent()
    let started = fp"{base}/pid"
    fp"{base}/bin/uv".write(f"""#!/bin/sh
echo \"$3\" >> \"$CALLS\"
sleep 30 &
echo $! > \"{started}\"
wait
""", mode: 0o755)?
    let out = fs.temp_sibling(fp"{base}/interrupt-out")?
    let err = fs.temp_sibling(fp"{base}/interrupt-err")?
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{root}/scripts/tasks.xsh".display(), "--", "run", "lint"],
      cwd: root, stdout: out, stderr: err, stdin: p"/dev/null",
      env: {
        XSH_MODULE_PATH: fp"{root}/src/buildlib/xsh".display(),
        PATH: f"{base}/bin:{env.get_or("PATH", "/usr/bin:/bin")?}",
        CALLS: fp"{base}/calls".display(),
        TMPDIR: base.display(),
        INHERITED: "as given",
      })?
    var waited = 0
    while !(started.exists()? and (started.read_text()?.ends_with("\n") ?? false)) {
      waited += 1
      assert waited < 4000, "the step did not start"
      time.sleep(5ms)?
    }
    process.kill(handle.pid, signal: item.name)?
    let maybe = process.wait_timeout([handle], time.millis(5000))?
    guard let finished = maybe else { return test.fail("the runner did not finish after SIG" + item.name) }
    assert finished.status.signaled(), f"{finished.status.shell_code()?}"
    assert finished.status.signal_number()? == item.number, f"{finished.status.signal_number()?}"
    assert err.read_text()? == f"buildlib: interrupted by SIG{item.name}\n", err.read_text()?
    assert out.read_text()? == "uv run --locked ruff check\n", out.read_text()?
    assert calls(root)? == ["ruff"], calls(root)?.join(separator: " ")
    assert child_gone(started.read_text()?.trim().parse_int()?)
    let leftovers = fs.children(base)? |> where { |entry| entry.name.starts_with(".buildlib-tasks.") } |> collect()
    assert leftovers.len() == 0
  }
}

test test_bad_arguments_and_declarations_are_refused { |ctx|
  let root = repository(ctx, "tasks-args")?
  for item in [
    {arguments: ["plan", "nope", "--json"], code: 2, message: "unknown task 'nope'"},
    {arguments: ["run", "lint", "--jobs", "0"], code: 2, message: "jobs must be between 1 and 64"},
    {arguments: ["run", "lint", "--jobs", "65"], code: 2, message: "jobs must be between 1 and 64"},
    {arguments: ["run", "lint", "--jobs", "many"], code: 2, message: "expects Int"},
    {arguments: ["run", "lint", "extra"], code: 2, message: "unexpected positional argument"},
    {arguments: ["run", "lint", "--json"], code: 2, message: "usage:"},
    {arguments: ["plan", "lint"], code: 2, message: "usage:"},
  ] {
    let ran = run_tasks(ctx, root, item.arguments)?
    assert ran.code == item.code, f"{item.arguments.join(separator: " ")}: {ran.code}"
    assert item.message in ran.stderr, f"{item.arguments.join(separator: " ")}: {ran.stderr}"
  }
}

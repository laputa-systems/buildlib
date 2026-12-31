##! Typed task scheduling, argv, stamp reuse, failed-peer cleanup, and the recording that ties the build epoch to generated commands and outputs.
use c_build as make
use c_build_recording

type TaskOutput = {arguments: List[Str], environment: Str}

pure task(
  name: Str,
  root: Path,
  command: List[Any],
  outputs: List[Path],
  inputs: List[Path] = [],
  deps: List[Str] = [],
) -> make.MakeTask {
  {
    name,
    outputs,
    inputs,
    deps,
    argv: command,
    cwd: root,
    env: {TASK_LABEL: "literal environment value"},
    depfile: p"",
    stamp: fp"{root}/{name}.cmd",
  }
}

test make_plan_preserves_graph_inventory_without_effects [fs, error] { |ctx|
  let root = test.temp_dir(ctx, name: "make plan")?
  let output = fp"{root}/output"
  let base = task("base", root, ["touch", output], [output])
  let left = task("left", root, ["touch", output], [fp"{root}/left"], deps: ["base"])
  let right = task("right", root, ["touch", output], [fp"{root}/right"], deps: ["base"])
  let top = task("top", root, ["touch", output], [fp"{root}/top"], deps: ["right", "left"])
  let detached = task("detached", root, ["touch", output], [])
  let inventory = make.plan_tasks([top, detached, right, base, left])?
  assert [item.name for item in inventory] == ["top", "detached", "right", "base", "left"]
  assert inventory[0].deps == ["right", "left"]
  assert inventory[2].deps == ["base"]
  assert inventory[3].outputs == [output]
  assert make.plan_tasks([])?.is_empty()
  assert ! output.exists()?
  assert ! top.stamp.exists()?
}

test make_plan_rejects_invalid_graphs [error] {
  let a = task("a", p".", ["true"], [p"a"])
  let b = task("b", p".", ["true"], [p"b"], deps: ["a"])
  assert make.plan_tasks([a, {...a, outputs: [p"other"]}]) is Err(make.MakeError.DuplicateTask {..})
  match make.plan_tasks([a, a]) {
    Ok(_) => test.fail("duplicate names accepted")
    Err(problem) => assert problem.message.starts_with("duplicate make")
  }
  match make.plan_tasks([a, {...b, outputs: [p"a"]}]) {
    Ok(_) => test.fail("duplicate outputs accepted")
    Err(problem) => assert problem.message.starts_with("duplicate make")
  }
  match make.plan_tasks([b]) {
    Ok(_) => test.fail("missing dependency accepted")
    Err(problem) => assert problem.message.starts_with("make task")
  }
  match make.plan_tasks([{...a, name: ""}]) {
    Ok(_) => test.fail("empty name accepted")
    Err(problem) => assert problem is InvalidData
  }
  match make.plan_tasks([{...a, argv: []}]) {
    Ok(_) => test.fail("empty argv accepted")
    Err(problem) => assert problem is InvalidData
  }
  match make.plan_tasks([{...a, outputs: [p""]}]) {
    Ok(_) => test.fail("empty output accepted")
    Err(problem) => assert problem is InvalidData
  }
  match make.plan_tasks([{...a, deps: ["a"]}]) {
    Ok(_) => test.fail("self cycle accepted")
    Err(problem) => assert problem.message == "cycle in make task graph"
  }
  match make.plan_tasks([{...a, deps: ["b"]}, b]) {
    Ok(_) => test.fail("cycle accepted")
    Err(problem) => assert problem.message == "cycle in make task graph"
  }
}

test make_scheduler_contract_invalid_jobs_precede_invalid_graph [fs, process, env, error] {
  let invalid = task("", p".", [], [])
  match make.run_tasks([invalid], 0) {
    Ok(_) => test.fail("invalid jobs accepted")
    Err(problem) => assert problem.message == "job count must be positive"
  }
}

test make_scheduler_contract_ready_task_runs_before_disconnected_cycle [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "make cycle timing")?
  let script = fp"{root}/write.xsh"
  let output = fp"{root}/output"
  script.write(r"""fp"{args[0]}".write("completed")?
""")
  let ready = task("ready", root, [ctx.xsh_bin, script, "--", output], [output])
  let a = task("a", root, ["unused"], [], deps: ["b"])
  let b = task("b", root, ["unused"], [], deps: ["a"])
  match make.run_tasks([a, ready, b], 1) {
    Ok(_) => test.fail("cycle accepted")
    Err(problem) => assert problem.message == "cycle in make task graph"
  }
  assert output.read_text()? == "completed"
  assert ready.stamp.exists()?
}

pure logging_task(root: Path, tool: Path, name: Str, deps: List[Str] = []) -> make.MakeTask {
  task(name, root, [tool, fp"{root}/log.xsh", "--", fp"{root}/log", name], [], deps:)
}

test make_tasks_start_the_longest_chain_of_dependents_first [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "make order")?
  let tool = ctx.xsh_bin
  let script = fp"{root}/log.xsh"
  let log = fp"{root}/log"
  script.write(r"""let log = fp"{args[0]}"
log.write((log.read_text() ?? "") + args[1] + " ")?
""")
  make.run_tasks([
    logging_task(root, tool, "alone-1"),
    logging_task(root, tool, "alone-2"),
    logging_task(root, tool, "pair-1"),
    logging_task(root, tool, "pair-2", ["pair-1"]),
    logging_task(root, tool, "three-3", ["three-2"]),
    logging_task(root, tool, "three-2", ["three-1"]),
    logging_task(root, tool, "three-1"),
  ], 1)
  assert log.read_text()? == "three-1 pair-1 three-2 alone-1 alone-2 pair-2 three-3 ", log.read_text()?

  log.write("")
  match make.run_tasks([
    logging_task(root, tool, "b", ["a", "c"]),
    logging_task(root, tool, "a"),
    logging_task(root, tool, "c", ["b"]),
  ], 1) {
    Ok(_) => test.fail("cycle accepted")
    Err(problem) => assert problem.message == "cycle in make task graph"
  }
  assert log.read_text()? == "a "
}

test make_tasks_preserve_typed_argv_dependencies_and_stamp_reuse [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "make task argv")?
  let script = fp"{root}/task runner.xsh"
  script.write(r"""let output = fp"{args[0]}"
let counter = fp"{args[2]}"
if args.len() > 3 { let _ = fp"{args[3]}".read_text()? }
counter.write((counter.read_text() ?? "") + "x")?
json.write(output, {arguments: args, environment: env.get("TASK_LABEL") ?? ""})?
""")
  let runner = ctx.xsh_bin
  let first_output = fp"{root}/first output.json"
  let second_output = fp"{root}/second output.json"
  let first_counter = fp"{root}/first count"
  let second_counter = fp"{root}/second count"
  let payload = "spaces 'quotes' $literal"
  let first = task(
    "first",
    root,
    [runner, script, "--", first_output, payload, first_counter],
    [first_output],
    [script],
  )
  let second = task(
    "second",
    root,
    [runner, script, "--", second_output, payload, second_counter, first_output],
    [second_output],
    [script, first_output],
    ["first"],
  )
  make.run_tasks([second, first], 2)
  let observed = json.read(second_output)?.require(TaskOutput)?
  assert observed.arguments == [second_output.display(), payload, second_counter.display(), first_output.display()]
  assert observed.environment == "literal environment value"
  assert first_counter.read_text()? == "x"
  assert second_counter.read_text()? == "x"
  make.run_tasks([second, first], 2)
  assert first_counter.read_text()? == "x"
  assert second_counter.read_text()? == "x"
}

test make_tasks_tell_another_process_what_is_finished_while_the_rest_runs { |ctx|
  let root = test.temp_dir(ctx, name: "make finished tasks")?
  let finished = fp"{root}/finished"
  finished.write("")?
  let first = task("first", root, ["/bin/sh", "-c", "printf x > first"], [fp"{root}/first"])
  # It ends only after it has seen the first one in the file.
  let watching = "i=0; while ! [ \"$(cat finished)\" = first ]; do i=$((i + 1)); [ $i -lt 1000 ] || exit 1; sleep 0.01; done; printf x > second"
  let second = task("second", root, ["/bin/sh", "-c", watching], [fp"{root}/second"], [], ["first"])
  assert make.out_of_date([first, second])?
  make.run_tasks([first, second], 2, finished:)?
  test.eq(finished.read_text()?, "first\nsecond\n")?

  # Tasks that need not run are finished too.
  assert ! make.out_of_date([first, second])?
  finished.write("")?
  make.run_tasks([first, second], 2, finished:)?
  test.eq(finished.read_text()?, "first\nsecond\n")?
  fp"{root}/second".remove()?
  assert make.out_of_date([first, second])?
}

test make_tasks_run_again_without_a_whole_depfile_or_stamp { |ctx|
  let root = test.temp_dir(ctx, name: "make torn records")?
  let output = fp"{root}/output"
  let count = fp"{root}/count"
  let depfile = fp"{root}/depfile"
  let compile = {
    ...task("compile", root, ["/bin/sh", "-c", "printf x >> count; printf 'output: input\\n' > depfile; cp input output"], [output], []),
    depfile: depfile,
  }
  fp"{root}/input".write("text")
  make.run_tasks([compile], 1)
  make.run_tasks([compile], 1)
  test.eq(count.read_text()?, "x")?
  # What a power cut can leave of a file that was not synchronized.
  depfile.write("")
  make.run_tasks([compile], 1)
  test.eq(count.read_text()?, "xx")?
  depfile.remove()
  make.run_tasks([compile], 1)
  test.eq(count.read_text()?, "xxx")?
  compile.stamp.write("")
  make.run_tasks([compile], 1)
  test.eq(count.read_text()?, "xxxx")?
  compile.stamp.write(b"{\"argv\":[\"\xc3")
  make.run_tasks([compile], 1)
  make.run_tasks([compile], 1)
  assert count.read_text()? == "xxxxx"
}

test make_tasks_rebuild_for_subsecond_input_changes [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "make subsecond input")?
  let input = fp"{root}/input"
  let output = fp"{root}/output"
  input.write("old")
  let copy = task("copy", root, ["/bin/cp", input, output], [output], [input])
  make.run_tasks([copy], 1)
  input.write("new")
  fs.set_times(output, mtime_sec: 1700000000, mtime_nsec: 100)
  fs.set_times(input, mtime_sec: 1700000000, mtime_nsec: 200)
  make.run_tasks([copy], 1)
  assert output.read_text()? == "new"
}

test make_tasks_cancel_running_peers_and_do_not_publish_failed_stamps [fs, process, env, time, error] { |ctx|
  let root = test.temp_dir(ctx, name: "failed make tasks")?
  let peer_script = fp"{root}/peer.xsh"
  let failure_script = fp"{root}/failure.xsh"
  let started = fp"{root}/started"
  let late_output = fp"{root}/late output"
  peer_script.write(r"""fp"{args[0]}".write("started")?
run sh -c "sleep 1" ?
fp"{args[1]}".write("should have been cancelled")?
""")
  failure_script.write(r"""while ! fp"{args[0]}".exists()? { time.sleep(10ms)? }
error.fail("task fixture failed")?
""")
  let runner = ctx.xsh_bin
  let peer = task("peer", root, [runner, peer_script, "--", started, late_output], [late_output])
  let failure = task("failure", root, [runner, failure_script, "--", started], [fp"{root}/failure output"])
  match make.run_tasks([peer, failure], 2) {
    Ok(_) => test.fail("failed command unexpectedly completed its task graph")
    Err(problem) => {
      assert problem is ProcessFailure
      assert problem.message == "make task 'failure' failed"
    }
  }

  assert started.exists()?
  time.sleep(1100ms)
  assert ! late_output.exists()?
  assert ! peer.stamp.exists()?
  assert ! failure.stamp.exists()?
}

test make_tasks_rerun_after_a_rerun_that_failed_or_was_killed_with_partial_output [fs, process, env, time, error] { |ctx|
  for {ending, last_command} in [{ending: "failed", last_command: "exit 3"}, {ending: "killed", last_command: "kill -9 $PPID; sleep 5"}] {
    let root = test.temp_dir(ctx, name: f"{ending} rerun")?
    let input = fp"{root}/input"
    let output = fp"{root}/output"
    let interrupted = fp"{root}/interrupted"
    let build = fp"{root}/build.xsh"
    input.write("first\n")
    build.write(f"""use c_build as make
let root = fp"{{args[0]}}"
let command: make.MakeTask = {{
  name: "output",
  outputs: [fp"{{root}}/output"],
  inputs: [fp"{{root}}/input"],
  deps: [],
  argv: ["/bin/sh", "-c", "if test -e interrupted; then printf partial > output; {last_command}; fi; cat input > output"],
  cwd: root,
  env: {{PATH: "/usr/bin:/bin"}},
  depfile: p"",
  stamp: fp"{{root}}/output.cmd",
}}
make.run_tasks([command], 1)?
""")
    let command = process.command_argv(
      ctx.xsh_bin,
      [ctx.xsh_bin, build, "--", root],
      path.absolute(p".")?,
      {XSH_MODULE_PATH: path.absolute(p".")?.display()},
      timeout: 30s,
    )
    assert process.run(command)?.ok
    assert output.read_text()? == "first\n"

    time.sleep(20ms)
    input.write("second\n")
    interrupted.write("")
    assert ! process.run(command)?.ok
    assert output.read_text()? == "partial"

    interrupted.remove()
    assert process.run(command)?.ok
    assert output.read_text()? == "second\n", f"partial output of a {ending} rerun passed as current"
  }
}

test make_tasks_killed_after_one_step_keep_it_and_run_the_steps_that_depend_on_it [fs, process, env, time, error] { |ctx|
  for {second_stamp, first_runs} in [{second_stamp: "second.cmd", first_runs: "xx"}, {second_stamp: "", first_runs: "xxx"}] {
    let root = test.temp_dir(ctx, name: "killed graph")?
    let input = fp"{root}/input"
    let second = fp"{root}/second"
    let other = fp"{root}/other"
    let interrupted = fp"{root}/interrupted"
    let build = fp"{root}/build.xsh"
    input.write("old\n")
    build.write(f"""use c_build as make
let root = fp"{{args[0]}}"
proc step(name: Str, inputs: List[Path], deps: List[Str], script: Str, stamp: Path) -> make.MakeTask {{
  let made: make.MakeTask = {{
    name: name, outputs: [root / name], inputs: inputs, deps: deps, argv: ["/bin/sh", "-c", script], cwd: root,
    env: {{PATH: "/usr/bin:/bin"}}, depfile: p"", stamp: stamp,
  }}
  made
}}
let first = step("first", [root / "input"], [], "printf x >> first-runs; cat input > first", root / "first.cmd")
let other = step(
  "other", [root / "input"], [],
  "if test -e interrupted; then printf partial > other; kill -9 $PPID; sleep 5; fi; cat input > other", root / "other.cmd",
)
let second = step(
  "second", [], ["first"], "cat first > second",
  {if second_stamp == "" { "p\"\"" } else { f"root / \"{second_stamp}\"" }},
)
make.run_tasks([first, other, second], 1)?
""")
    let command = process.command_argv(
      ctx.xsh_bin,
      [ctx.xsh_bin, build, "--", root],
      path.absolute(p".")?,
      {XSH_MODULE_PATH: path.absolute(p".")?.display()},
      timeout: 30s,
    )
    assert process.run(command)?.ok
    assert second.read_text()? == "old\n"

    time.sleep(20ms)
    input.write("new\n")
    interrupted.write("")
    assert ! process.run(command)?.ok
    assert other.read_text()? == "partial"
    assert ! fp"{root}/other.cmd".exists()?, "an incomplete output has a stamp"
    assert fp"{root}/first".read_text()? == "new\n"
    assert second.read_text()? == "old\n"

    interrupted.remove()
    assert process.run(command)?.ok
    assert second.read_text()? == "new\n", "the step after the finished one kept an old output"
    assert other.read_text()? == "new\n"
    assert fp"{root}/first-runs".read_text()? == first_runs
  }
}

# The caller's descriptors keep the pool, and the tokens in it, alive.
proc open_pool(file: Path, tokens: Int) [fs, process, net, error] -> Result[Unit, Error] {
  fs.mkfifo(file, 0o600)?
  let _ = unix.open_fd(file, nonblock: true)?
  let _ = unix.open_fd(file, write: true, nonblock: true)?
  file.write("+".repeat(tokens)?)?
}

# The extra byte keeps the read from blocking on an empty pool. The tokens go back afterwards.
proc count_tokens(file: Path) -> Result[Int, Error] {
  file.write("+")?
  let count = (run.bytes dd if=$file bs=64 count=1 2> /dev/null).len() - 1
  file.write("+".repeat(count)?) when count > 0
  count
}

pure shell_task(name: Str, root: Path, script: Str, deps: List[Str] = []) -> make.MakeTask {
  let made = task(name, root, ["/bin/sh", "-c", script], [fp"{root}/{name}"], deps: deps)
  {...made, env: {PATH: "/usr/bin:/bin"}}
}

test make_tasks_hand_a_token_to_the_next_task_before_a_waiting_tool_gets_it [fs, process, net, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "token handover")?
  let pool = fp"{root}/pool"
  open_pool(pool, 1)?
  let first = shell_task("first", root, "touch started; sleep 0.5; echo first >> order; touch first")
  let second = shell_task("second", root, "echo second >> order; touch second", ["first"])
  let third = shell_task("third", root, "echo third >> order; touch third", ["second"])
  let tool = spawn process.command_argv(
    "/bin/sh",
    ["sh", "-c", "while ! test -e started; do sleep 0.02; done; dd if=pool of=token bs=1 count=1 2>/dev/null; echo tool >> order; cat token > pool"],
    cwd: root,
  )?
  make.run_tasks([third, second, first], 1, pool: pool)?
  assert process.wait_ready([tool])?[0].status.ok
  assert fp"{root}/order".read_text()? == "first\nsecond\nthird\ntool\n"
  assert count_tokens(pool)? == 1
}

test make_tasks_start_no_more_tasks_than_the_pool_has_tokens_left [fs, process, net, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "token limit")?
  let pool = fp"{root}/pool"
  open_pool(pool, 2)?
  let script = "mkdir running.$$; ls -d running.* | wc -l >> seen; sleep 0.1; rmdir running.$$; touch"
  let tasks = [shell_task(f"task{index}", root, f"{script} task{index}") for index in range(5)]
  make.run_tasks(tasks, 4, pool: pool)?
  for count in fp"{root}/seen".read_text()?.lines() {
    assert count.trim().parse_int()? <= 2
  }
  assert count_tokens(pool)? == 2
  make.run_tasks(tasks, 4, pool: pool)?
  assert fp"{root}/seen".read_text()?.lines().len() == 5
  assert count_tokens(pool)? == 2
}

test make_tasks_return_every_token_when_a_task_fails_or_cannot_start [fs, process, net, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "tokens after failure")?
  let pool = fp"{root}/pool"
  open_pool(pool, 2)?
  let peer = shell_task("peer", root, "touch started; sleep 5; touch peer")
  let failure = shell_task("failure", root, "while ! test -e started; do sleep 0.02; done; printf + > pool; sleep 0.1; exit 3")
  let waiting = shell_task("waiting", root, "touch waiting")
  # This `dd` still runs when the failure is seen, with the token it took.
  let slow_dd = fp"{root}/bin/dd"
  slow_dd.parent.mkdir()
  slow_dd.write("#!/bin/sh\n/bin/dd \"$@\"\nexec sleep 0.3\n")
  slow_dd.chmod(0o755)
  env ({PATH: f"{slow_dd.parent}:/usr/bin:/bin"}) {
    match make.run_tasks([peer, failure, waiting], 3, pool: pool) {
      Ok(_) => test.fail("a failed command completed its task graph")
      Err(problem) => assert problem.message == "make task 'failure' failed"
    }
  }
  assert ! fp"{root}/waiting".exists()?
  assert count_tokens(pool)? == 3, "a waiting request kept the token that the failed task's tool gave back"

  let missing = task("missing", root, [fp"{root}/no such program"], [fp"{root}/missing"])
  match make.run_tasks([missing], 1, pool: pool) {
    Ok(_) => test.fail("a missing program ran")
    Err(_) => {}
  }
  assert count_tokens(pool)? == 3
}

const EARLY_PRODUCER = r"""echo early >> order
if test -e silent; then sleep 0.1; else echo > producer.cmd.early; while ! test -e user; do sleep 0.02; done; sleep 0.1; fi
if test -e user.cmd; then echo 'stamp before the producer ended' >> order; fi
if test -e broken; then exit 3; fi
echo whole >> order
touch producer
"""

# `program` depends on `user` only, but needs all of what `user` depends on.
pure early_tasks(root: Path) -> List[make.MakeTask] {
  [
    shell_task("program", root, "echo program >> order; touch program", ["user"]),
    shell_task("user", root, "echo user >> order; touch user", ["producer"]),
    shell_task("producer", root, EARLY_PRODUCER),
  ]
}

test make_tasks_start_on_an_early_output_and_finish_with_its_producer [fs, process, env, error] { |ctx|
  for {name, first} in [
    {name: "signals", first: "early\nuser\nwhole\nprogram\n"}, {name: "silent", first: "early\nwhole\nuser\nprogram\n"},
  ] {
    let root = test.temp_dir(ctx, name:)?
    let order = fp"{root}/order"
    fp"{root}/{name}".write("")
    let tasks = early_tasks(root)
    make.run_tasks(tasks, 2, early: {user: ["producer"]})
    assert order.read_text()? == first, name
    make.run_tasks(tasks, 2, early: {user: ["producer"]})
    assert order.read_text()? == first, f"{name}: nothing changed"
  }
}

test make_tasks_with_an_early_output_still_wait_for_their_other_dependencies [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "early and whole")?
  let order = fp"{root}/order"
  let user = shell_task("user", root, "echo user >> order; touch user", ["quick", "slow"])
  let tasks = [
    {...user, stamp: p""},
    shell_task("quick", root, "echo > quick.cmd.early; sleep 0.1; echo quick >> order; touch quick"),
    shell_task("slow", root, "sleep 0.4; echo slow >> order; touch slow"),
  ]
  make.run_tasks(tasks, 3, early: {user: ["quick"]})
  assert order.read_text()? == "quick\nslow\nuser\n"

  fp"{root}/quick.cmd".remove()
  make.run_tasks(tasks, 3, early: {user: ["quick"]})
  assert order.read_text()?.count_lines() == 5, "a dependent without a stamp did not run again"
}

test make_tasks_that_started_early_run_again_after_their_producer_failed [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "early failure")?
  let order = fp"{root}/order"
  let broken = fp"{root}/broken"
  let tasks = early_tasks(root)
  broken.write("")
  match make.run_tasks(tasks, 2, early: {user: ["producer"]}) {
    Ok(_) => test.fail("a failed producer completed its graph")
    Err(problem) => assert problem.message == "make task 'producer' failed"
  }
  assert order.read_text()? == "early\nuser\n"
  assert ! fp"{root}/user.cmd".exists()?
  broken.remove()
  order.remove()
  make.run_tasks(tasks, 2, early: {user: ["producer"]})
  assert order.read_text()? == "early\nuser\nwhole\nprogram\n"
}

test make_tasks_refuse_an_early_dependency_that_the_graph_does_not_have [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "early names")?
  let tasks = early_tasks(root)
  let unstamped = [tasks[0], tasks[1], {...tasks[2], stamp: p""}]
  let no_stamp = "make task 'producer' has an early output but no stamp"
  for {graph, name, message} in [
    {graph: tasks, name: "missing", message: "no make task 'missing' to start early"},
    {graph: tasks, name: "program", message: "make task 'program' does not depend on 'producer'"},
    {graph: unstamped, name: "user", message: no_stamp},
  ] {
    match make.run_tasks(graph, 2, early: {[name]: ["producer"]}) {
      Ok(_) => test.fail(f"accepted: {message}")
      Err(problem) => assert problem.message == message
    }
  }
}

type Workspace = {root: Path, declared: Path, outside: Path, out: Path}

proc confined_workspace(ctx: TestContext, name: Str) [fs, error] -> Result[Workspace] {
  let root = test.temp_dir(ctx, name:)?
  let w = {root, declared: root / "declared", outside: root / "outside", out: root / "out"}
  for dir in [w.declared, w.outside] {
    dir.mkdir()
    (dir / "input").write("text")
  }
  w
}

proc system_paths(ctx: TestContext) [fs, error] -> Result[List[Path], Error] {
  [ctx.xsh_bin, @[dir for dir in [p"/bin", p"/usr", p"/lib", p"/lib64"] if dir.exists()?]]
}

proc confine(ctx: TestContext, tasks: Map[make.TaskAccess]) [fs, error] -> Result[make.Confinement, Error] {
  make.Confinement(xsh: ctx.xsh_bin, runner: path.absolute(ctx.file)?.parent() / "confined_task.xsh", tasks:)
}

proc run_step(ctx: TestContext, w: Workspace, script: Str, confined: Bool) [fs, process, net, env, error] -> Result[Unit, Error] {
  let source = w.declared / "step.xsh"
  source.write(script)
  let step = {
    ...task("step", w.root, [ctx.xsh_bin, source, "--", w.out / "result"], [w.out / "result"], inputs: [w.declared]),
    env: {XSH_MODULE_PATH: ""},
  }
  let confinement = confine(ctx, {step: make.TaskAccess(read: system_paths(ctx)?, write: [])})?
  make.run_tasks([step], 1, confinement: if confined { confinement } else { null })
}

proc landlock_missing() [process, env, error] -> Result[Bool, Error] {
  if system.uname()?.sysname != "Linux" {
    test.skip("confinement is Linux-only")
    return true
  }
  match linux.run_confined(process.command_argv("true", ["true"]), read: [p"/"]) {
    Ok(_) => false
    Err(problem) => {
      return Err(problem) unless problem.message.starts_with("confinement requires Landlock")
      test.skip("confinement requires Landlock ABI 6")
      true
    }
  }
}

test make_tasks_confined_to_declared_paths_fail_for_any_other_access { |ctx|
  return when landlock_missing()?
  let w = confined_workspace(ctx, "confined")?
  let server = linux.socket(linux.net_constants().AF_INET, linux.net_constants().SOCK_STREAM)?
  defer unix.close_fd(server)
  linux.bind(server, {family: "inet", address: "127.0.0.1", port: 0})
  linux.listen(server, 4)
  let port = linux.getsockname(server)?.port
  let connect = f"""let c = linux.net_constants()
linux.connect(linux.socket(c.AF_INET, c.SOCK_STREAM)?, {{family: "inet", address: "127.0.0.1", port: {port}}})?
"""
  let write = "Path(args[0]).write(\"done\")?\n"
  for {label, access} in [
    {label: "an undeclared read", access: f"let _ = p\"{w.outside}/input\".read_text()?\n"},
    {label: "a write beside the outputs", access: f"p\"{w.outside}/new\".write(\"\")?\n"},
    {label: "a write to an input", access: f"p\"{w.declared}/input\".write(\"\")?\n"},
    {label: "a TCP connection", access: connect},
  ] {
    run_step(ctx, w, access + write, false)?
    match run_step(ctx, w, access + write, true) {
      Ok(_) => test.fail(f"{label} was allowed")
      Err(problem) => {
        assert problem is make.MakeError.CommandFailed, label
        assert problem.message == "make task 'step' failed", label
      }
    }
    assert ! (w.root / "step.cmd").exists()?, label
  }
  run_step(ctx, w, f"let _ = p\"{w.declared}/input\".read_text()?\n" + write, true)?
  assert (w.out / "result").read_text()? == "done"
}

type StampStep = {label: Str, confinement: make.Confinement?, reruns: Bool}

test make_task_stamps_record_confinement { |ctx|
  return when landlock_missing()?
  let root = test.temp_dir(ctx, name: "confined stamp")?
  let log = root / "log"
  log.write("")
  let step = shell_task("step", root, f"echo run >> '{log}'; touch step")
  let wider = root / "wider"
  wider.mkdir()
  let system = system_paths(ctx)?
  let narrow = confine(ctx, {step: make.TaskAccess(read: system, write: [])})?
  let changed = confine(ctx, {step: make.TaskAccess(read: [@system, wider], write: [])})?
  var runs = 0
  let steps: List[StampStep] = [
    {label: "first run", confinement: null, reruns: true},
    {label: "still unconfined", confinement: null, reruns: false},
    {label: "newly confined", confinement: narrow, reruns: true},
    {label: "same access", confinement: narrow, reruns: false},
    {label: "changed access", confinement: changed, reruns: true},
    {label: "no longer confined", confinement: null, reruns: true},
  ]
  for {label, confinement, reruns} in steps {
    make.run_tasks([step], 1, confinement:)?
    runs += 1 when reruns
    assert log.read_text()?.count_lines() == runs, label
  }
}

test make_confined_tasks_reach_the_pool_and_their_early_signal_and_nothing_beside_them { |ctx|
  return when landlock_missing()?
  let root = test.temp_dir(ctx, name: "confined fifos")?
  for dir in ["fifos", "stamps", "work", "out", "users"] {
    (root / dir).mkdir()
  }
  let pool = root / "fifos/pool"
  open_pool(pool, 2)?
  (root / "fifos/beside").write("+")
  (root / "input").write("text")
  let system = system_paths(ctx)?
  let script = r"""cat ../input > ../out/producer.input
if cat ../fifos/beside 2> ../out/refused; then exit 3; fi
if echo > ../stamps/beside 2>> ../out/refused; then exit 4; fi
dd if=../fifos/pool of=../out/token bs=1 count=1 2>> ../out/refused || exit 5
cat ../out/token > ../fifos/pool || exit 6
echo > ../stamps/producer.cmd.early || exit 7
while ! test -e ../users/user; do sleep 0.02; done
touch ../out/producer
"""
  let producer = {
    ...shell_task("producer", root, script),
    outputs: [p"out/producer"],
    inputs: [p"input"],
    cwd: p"work",
    stamp: p"stamps/producer.cmd",
  }
  let user = {...shell_task("user", root, "touch users/user", ["producer"]), outputs: [p"users/user"]}
  let confinement = confine(ctx, {producer: make.TaskAccess(read: [@system, p"users"], write: [])})?
  cd (root) {
    make.run_tasks([producer, user], 2, pool:, early: {user: ["producer"]}, confinement:)?
  }?
  assert (root / "out/producer.input").read_text()? == "text"
  assert ! (root / "stamps/beside").exists()?
  assert count_tokens(pool)? == 2
}

test make_confined_tasks_end_with_a_failed_peer { |ctx|
  return when landlock_missing()?
  let root = test.temp_dir(ctx, name: "confined peer")?
  let peer = shell_task("peer", root, "echo $$ > pid; exec sleep 30")
  let failure = shell_task("failure", root, "while ! test -s pid; do sleep 0.02; done; exit 3")
  let confinement = confine(ctx, {peer: make.TaskAccess(read: system_paths(ctx)?, write: [])})?
  match make.run_tasks([peer, failure], 2, confinement:) {
    Ok(_) => test.fail("a failed command completed its task graph")
    Err(problem) => assert problem.message == "make task 'failure' failed"
  }
  let pid = (root / "pid").read_text()?.trim()
  assert ! fp"/proc/{pid}".exists()?, "the confined command outlived its build"
}

test make_confinement_of_a_missing_task_is_refused { |ctx|
  let root = test.temp_dir(ctx, name: "confined name")?
  let confinement = make.Confinement(xsh: p"unused", runner: p"unused", tasks: {other: make.TaskAccess(read: [], write: [])})
  match make.run_tasks([task("step", root, ["touch", root / "out"], [root / "out"])], 1, confinement:) {
    Ok(_) => test.fail("a missing task was accepted")
    Err(problem) => assert problem.message == "confinement names the missing task 'other'"
  }
  assert ! (root / "out").exists()?
}

test make_task_argv_accepts_only_text_and_path_words [error] {
  assert make.argv_text(["cc", p"src/main.c", "-o", p"out dir/main"])? == ["cc", "src/main.c", "-o", "out dir/main"]
  match make.argv_text(["cc", 2]) {
    Ok(_) => test.fail("an Int argv word unexpectedly became process text")
    Err(problem) => assert problem is InvalidData
  }
}

test make_pkg_config_flags_preserve_checked_compiler_and_linker_lists [fs, process, env, error] { |ctx|
  let root = test.temp_dir(ctx, name: "pkg config flags")?
  let runner = ctx.xsh_bin
  let tool = fp"{root}/pkg-config"
  tool.write(
    f"""#!{runner}
let settings: Map[Str] = {{
  PKG_CONFIG: "{tool}",
  PKG_CONFIG_PATH: "/root/usr/lib/pkgconfig:/usr/lib/pkgconfig",
  PKG_CONFIG_LIBDIR: "/root/usr/lib/pkgconfig",
  PKG_CONFIG_SYSROOT_DIR: "/root",
  LD_LIBRARY_PATH: "/root/usr/lib",
}}
for {{key: name, value: expected}} in settings {{
  if env.get(name)? != expected {{ error.fail(f"wrong {{name}}")? }}
}}
if args == ["--cflags", "libone", "libtwo"] {{
  print "-I/usr/include/example -DEXAMPLE=1"
}} else if args == ["--libs", "libone", "libtwo"] {{
  print "-L/usr/lib/example -lexample"
}} else {{
  error.fail("unexpected pkg-config arguments")?
}}
""",
    mode: 0o755,
  )
  let settings = {
    pkg_config: tool,
    pkg_config_path: "/root/usr/lib/pkgconfig:/usr/lib/pkgconfig",
    pkg_config_libdir: "/root/usr/lib/pkgconfig",
    pkg_config_sysroot: "/root",
    ld_library_path: "/root/usr/lib",
  }
  let flags = make.pkg_config_flags(settings, ["libone", "libtwo"])?
  assert flags.cflags == ["-I/usr/include/example", "-DEXAMPLE=1"]
  assert flags.libs == ["-L/usr/lib/example", "-lexample"]
}

test make_jobs_reads_makeflags_and_refuses_counts_that_are_not_positive [env, error] {
  let counts: Map[Int] = {"-j3": 3, "-s -j 4": 4, "--jobs 5": 5, "--jobs=6": 6, "": cpu.count(), "-s": cpu.count()}
  for {key: flags, value: expected} in counts {
    let count = env ({MAKEFLAGS: flags}) { make.jobs()? }?
    assert count == expected, f"MAKEFLAGS '{flags}' gave {count}"
  }
  for flags in ["-j0", "-j -1", "--jobs=0", "-j", "--jobs"] {
    let refused = env ({MAKEFLAGS: flags}) { make.jobs() }?
    assert refused is Err(make.MakeError.InvalidJobs {..}), f"MAKEFLAGS '{flags}' was accepted"
  }
}

pure program(groups: List[make.CSourceGroup], target_groups: List[Str]) -> make.CMultiProgram {
  {
    cc: p"cc", triple: "x86_64-linux-musl", cflags: [], defs: [], includes: [], root: p".", out_dir: p"out", groups,
    targets: [{name: "app", groups: target_groups, sources: [], libs: [], ldflags: [], out: p"out/app", deps: []}],
  }
}

test make_multi_program_refuses_duplicate_and_missing_source_groups [error] {
  let group: make.CSourceGroup = {name: "core", cflags: [], defs: [], includes: [], root: p"", sources: [p"a.c"], out_dir: p"", deps: []}
  assert make.c_multi_program(program([group], ["core"]))?.outputs.get("app")? == p"out/app"
  assert make.c_multi_program(program([group, group], ["core"])) is Err(make.MakeError.DuplicateTask {..})
  assert make.c_multi_program(program([group], ["absent"])) is Err(make.MakeError.MissingDependency {..})
}

proc first_difference(expected: Str, actual: Str) -> Str {
  let want = expected.lines()
  let have = actual.lines()
  for index, line in want {
    if index >= have.len() { return f"line {index + 1} is missing: {line}" }
    if have[index] != line { return f"line {index + 1}\n  recorded: {line}\n  now:      {have[index]}" }
  }
  f"{have.len() - want.len()} lines were added after line {want.len()}"
}

test make_commands_and_outputs_match_the_recording_of_the_build_epoch [fs, process, env, error] { |ctx|
  let recordings = fp"{ctx.file.parent}/fixtures/c_build".glob("epoch-*.txt")? |> collect()
  assert [recording.name for recording in recordings] == [f"epoch-{make.BUILD_EPOCH}.txt"], f"fixtures/c_build must hold one recording, epoch-{make.BUILD_EPOCH}.txt; after a new BUILD_EPOCH, replace the old one with the output of fixtures/c_build/record.xsh"
  let root = test.temp_dir(ctx, name: "epoch")?
  let actual = c_build_recording.recording(root, ctx.xsh_bin)?
  let expected = recordings[0].read_text()?
  if actual != expected {
    test.fail(f"the fixture build differs from epoch {make.BUILD_EPOCH} at {first_difference(expected, actual)}\nConsumers would reuse artifacts built the old way: raise BUILD_EPOCH in c_build.xsh and record the new epoch, or undo the change")
  }
}

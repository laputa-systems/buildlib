const SHA = "0123456789abcdef0123456789abcdef01234567"
const REPOSITORY = "owner/repo"
const NATIVE = ".niceforge/workflows/test.yml"
const GITHUB = ".github/workflows/test.yml"

type Run = {code: Int, stdout: Str, stderr: Str}
type Fixture = {directory: Path}

proc run_of(path: Str, conclusion: Str? = "success", status: Str = "completed", sha: Str = SHA) -> Str {
  let conclusion_json = if let reported = conclusion { "\"" + reported + "\"" } else { "null" }
  "{\"path\":\"" + path + "\",\"head_sha\":\"" + sha + "\",\"head_branch\":\"main\",\"event\":\"push\",\"run_number\":1,\"run_attempt\":1,\"status\":\"" + status + "\",\"conclusion\":" + conclusion_json + ",\"repository\":{\"full_name\":\"" + REPOSITORY + "\"},\"head_repository\":{\"full_name\":\"" + REPOSITORY + "\"}}"
}

proc summary(name: Str, status: Str = "completed", conclusion: Str? = "success") -> Str {
  let value = if let reported = conclusion { "\"" + reported + "\"" } else { "null" }
  "{\"name\":\"" + name + "\",\"status\":\"" + status + "\",\"conclusion\":" + value + "}"
}

proc page(rows: List[Str]) -> Str {
  "{\"total_count\":" + f"{rows.len()}" + ",\"workflow_runs\":[" + rows.join(separator: ",") + "]}"
}

proc refs(entries: List[Str]) -> Str {
  "[" + [ "{\"ref\":\"" + entry + "\"}" for entry in entries ].join(separator: ",") + "]"
}

proc fixture(ctx: TestContext, name: Str) -> Result[Fixture, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  fp"{directory}/refs.json".write("[]")
  fp"{directory}/runs.json".write(page([]))
  fp"{directory}/commit.json".write(page([]))
  fp"{directory}/requests".write("")
  let gh = fp"{directory}/gh"
  gh.write(r"""#!/bin/sh
printf '%s\n' "$*" >> "$GH_REQUESTS"
case "$*" in
  *matching-refs*)
    if [ -n "$GH_FAIL_REFS" ]; then printf '%s' "$GH_FAIL_REFS" >&2; exit 1; fi
    cat "$GH_REFS"
    ;;
  *event=push*)
    if [ -n "$GH_FAIL_RUNS" ]; then printf '%s' "$GH_FAIL_RUNS" >&2; exit 1; fi
    cat "$GH_RUNS"
    ;;
  *)
    if [ -n "$GH_FAIL_COMMIT" ]; then printf '%s' "$GH_FAIL_COMMIT" >&2; exit 1; fi
    cat "$GH_COMMIT"
    ;;
esac
""", mode: 0o755)
  Ok(Fixture(directory:))
}

proc gate(ctx: TestContext, fixture: Fixture, required: Str, event: Str = "workflow_run",
          workflow: Str = "release", extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{fixture.directory}/out")?
  let err = fs.temp_sibling(fp"{fixture.directory}/err")?
  var environment: Map[Str] = {
    PATH: f"{fixture.directory}:/usr/bin:/bin", HOME: fixture.directory.display(),
    XSH_MODULE_PATH: ctx.core_dir.display(), GH_REQUESTS: fp"{fixture.directory}/requests".display(),
    GH_REFS: fp"{fixture.directory}/refs.json".display(), GH_RUNS: fp"{fixture.directory}/runs.json".display(),
    GH_COMMIT: fp"{fixture.directory}/commit.json".display(),
  }
  for extra in extras { environment = environment.set(extra.key, extra.value) }
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{ctx.core_dir}/release_gate_run.xsh".display(), "--",
       REPOSITORY, SHA, "main", event, workflow, required],
      cwd: fixture.directory, stdout: out, stderr: err, stdin: p"/dev/null")?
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

proc requests(fixture: Fixture) -> Result[List[Str], Error> {
  Ok(fp"{fixture.directory}/requests".read_lines()?)
}

type ServerGate = {code: Int, stdout: Str, stderr: Str, requests: List[Str]}

proc write_all(fd: Int, data: Bytes) -> Result[Unit, Error] {
  var offset = 0
  while offset < data.len() {
    let written = unix.write_fd(fd, data.slice(offset, data.len() - offset))?
    offset += written
  }
  Ok()
}

proc header_value(text: Str, wanted: Str) -> Str {
  for line in text.split("\n") {
    let parts = line.split(":", maxsplit: 1)
    if parts.len() == 2 and parts[0].trim().lower() == wanted {
      return parts[1].trim()
    }
  }
  ""
}

proc gate_with_server(ctx: TestContext, name: Str, credentials: Map[Str], redirect: Bool) -> Result[ServerGate, Error] {
  let discovered = run.capture --text /bin/sh -c "command -v gh"
  if !discovered.status.ok {
    test.skip("needs gh")?
  }
  let gh = Path(discovered.stdout.trim())
  let directory = test.temp_dir(ctx, name: name)?
  let socket_name = f"@xsh-gate-{process.current_pid()?}-{hash.sha256(random.bytes(8)?).hex()[0..16]}"
  let listener = linux.socket(1, 1)?
  linux.bind(listener, {family: "unix", address: socket_name, port: 0, scope_id: 0})?
  linux.listen(listener)?
  let config = fp"{directory}/gh"
  config.mkdir()?
  fp"{config}/config.yml".write(f"http_unix_socket: \"{socket_name}\"\n")
  var environment: Map[Str] = {
    PATH: f"{gh.parent().display()}:/usr/bin:/bin", HOME: directory.display(),
    GH_CONFIG_DIR: config.display(), GH_PROMPT_DISABLED: "1", GH_NO_UPDATE_NOTIFIER: "1",
    GH_HOST: "forge.example", XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: directory.display(),
  }
  for item in credentials { environment = environment.set(item.key, item.value) }
  var argv: List[Str] = ["/usr/bin/env", "env", "-i"]
  for item in environment { argv += [f"{item.key}={item.value}"] }
  let entry = fp"{ctx.core_dir}/release_gate_run.xsh"
  argv += [ctx.xsh_bin.display(), entry.display(), "--", REPOSITORY, SHA, "main", "workflow_run", "release", NATIVE]
  let out = fp"{directory}/out"
  let err = fp"{directory}/err"
  let handle = spawn process.command_argv("/usr/bin/env", argv, cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
  var seen: List[Str] = []
  var served_runs = false
  var attempts = 0
  while !served_runs and attempts < 10 {
    attempts += 1
    let ready = unix.poll_fd(listener, events: ["readable"], timeout_ms: 10000)?
    if ready.len() == 0 { break }
    let accepted = linux.accept(listener)?
    let conn = accepted.fd
    var raw = bytes.from_text("")
    var done = false
    while !done {
      let chunk = unix.read_fd(conn, 4096)?
      if chunk.len() == 0 { break }
      raw = bytes.concat([raw, chunk])
      done = "\r\n\r\n" in (raw.utf8() ?? "")
    }
    let text = raw.utf8() ?? ""
    let first = text.split("\n")[0].trim()
    let words = first.split(" ")
    let path = if words.len() >= 2 { words[1] } else { "" }
    let host = header_value(text, "host")
    let credential = header_value(text, "authorization")
    seen += [f"{host}\t{path}\t{credential}"]
    var status = "200 OK"
    var extra = ""
    var body = "[]"
    if "matching-refs" in path {
      if redirect and host == "forge.example" {
        status = "302 Found"
        extra = f"Location: https://elsewhere.example{path}\r\n"
        body = ""
      }
    } else if "event=push" in path {
      body = page([run_of(NATIVE)])
      served_runs = true
    }
    let response = f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\n{extra}Content-Length: {body.byte_len()}\r\nConnection: close\r\n\r\n"
    write_all(conn, bytes.from_text(response))?
    write_all(conn, bytes.from_text(body))?
    unix.close_fd(conn)?
  }
  unix.close_fd(listener)?
  let maybe = process.wait_timeout([handle], time.millis(15000))?
  guard let status = maybe else {
    let _ = process.kill(handle.pid, signal: "KILL")
    return Err(error.failure(f"release gate did not finish: {err.read_text()?}"))
  }
  Ok(ServerGate(code: status.status.shell_code()?, stdout: out.read_text()?, stderr: err.read_text()?, requests: seen))
}

test test_a_green_required_workflow_run_publishes { |ctx|
  let prepared = fixture(ctx, "gate-green")?
  fp"{prepared.directory}/runs.json".write(page([run_of(NATIVE)]))
  let ran = gate(ctx, prepared, NATIVE)?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == "publish=true\n"
  assert ran.stderr == f"required CI is green at {SHA}; release-{SHA} is free\n", ran.stderr
  assert requests(prepared)? == [
    f"api repos/{REPOSITORY}/git/matching-refs/tags/release-{SHA}",
    f"api --method GET repos/{REPOSITORY}/actions/runs -f head_sha={SHA} -f branch=main -f event=push -f per_page=100",
  ]
}

test test_an_existing_tag_skips_without_querying_runs { |ctx|
  let prepared = fixture(ctx, "gate-tag")?
  fp"{prepared.directory}/refs.json".write(refs([f"refs/tags/release-{SHA}"]))
  let ran = gate(ctx, prepared, NATIVE)?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == "publish=false\n"
  assert ran.stderr == f"release-{SHA} already exists; nothing to publish\n", ran.stderr
  assert requests(prepared)?.len() == 1
  let prepared2 = fixture(ctx, "gate-tag-other")?
  fp"{prepared2.directory}/refs.json".write(refs(["refs/tags/other"]))
  fp"{prepared2.directory}/runs.json".write(page([run_of(NATIVE)]))
  let ran2 = gate(ctx, prepared2, NATIVE)?
  assert ran2.stdout == "publish=true\n"
}

test test_a_run_of_one_path_family_never_satisfies_the_other { |ctx|
  for item in [{reported: GITHUB, required: NATIVE}, {reported: NATIVE, required: GITHUB}] {
    let prepared = fixture(ctx, f"gate-family-{item.reported.count_chars()}")?
    fp"{prepared.directory}/runs.json".write(page([run_of(item.reported)]))
    let ran = gate(ctx, prepared, item.required)?
    assert ran.code == 0, ran.stderr
    assert ran.stdout == "publish=false\n"
    assert ran.stderr == f"waiting for required CI at {SHA}: {item.required}\n", ran.stderr
  }
}

test test_red_and_failed_queries_fail_the_entry { |ctx|
  let red = fixture(ctx, "gate-red")?
  fp"{red.directory}/runs.json".write(page([run_of(NATIVE, conclusion: "failure")]))
  let failed = gate(ctx, red, NATIVE)?
  assert failed.code != 0
  assert failed.stdout == ""
  assert f"{NATIVE} did not pass at {SHA}: failure" in failed.stderr, failed.stderr
  let unfinished = fixture(ctx, "gate-unfinished")?
  fp"{unfinished.directory}/runs.json".write(page([run_of(NATIVE, conclusion: null, status: "in_progress")]))
  let waiting = gate(ctx, unfinished, NATIVE)?
  assert waiting.code == 0 and waiting.stdout == "publish=false\n"
  assert "waiting for required CI" in waiting.stderr
  let broken = fixture(ctx, "gate-broken")?
  let broken_run = gate(ctx, broken, NATIVE, extras: {GH_FAIL_RUNS: "network down"})?
  assert broken_run.code != 0 and broken_run.stdout == ""
  assert "cannot query the required workflow runs: network down" in broken_run.stderr, broken_run.stderr
  let broken_refs = fixture(ctx, "gate-broken-refs")?
  let ref_failure = gate(ctx, broken_refs, NATIVE, extras: {GH_FAIL_REFS: "forbidden"})?
  assert ref_failure.code != 0
  assert f"cannot verify that tag release-{SHA} is absent: forbidden" in ref_failure.stderr, ref_failure.stderr
  let incomplete = fixture(ctx, "gate-incomplete")?
  fp"{incomplete.directory}/runs.json".write("{\"total_count\":2,\"workflow_runs\":[]}")
  let truncated = gate(ctx, incomplete, NATIVE)?
  assert truncated.code != 0
  assert "incomplete workflow run response" in truncated.stderr, truncated.stderr
}

test test_dispatch_needs_the_other_runs_green { |ctx|
  let prepared = fixture(ctx, "gate-dispatch")?
  fp"{prepared.directory}/runs.json".write(page([run_of(NATIVE)]))
  fp"{prepared.directory}/commit.json".write(page([summary("release", conclusion: null), summary("test")]))
  let ran = gate(ctx, prepared, NATIVE, event: "workflow_dispatch")?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == "publish=true\n"
  assert requests(prepared)? == [
    f"api repos/{REPOSITORY}/git/matching-refs/tags/release-{SHA}",
    f"api --method GET repos/{REPOSITORY}/actions/runs -f head_sha={SHA} -f branch=main -f event=push -f per_page=100",
    f"api --method GET repos/{REPOSITORY}/actions/runs -f head_sha={SHA} -f per_page=100",
  ]
  let alone = fixture(ctx, "gate-dispatch-alone")?
  fp"{alone.directory}/runs.json".write(page([run_of(NATIVE)]))
  fp"{alone.directory}/commit.json".write(page([summary("release", conclusion: null)]))
  let missing = gate(ctx, alone, NATIVE, event: "workflow_dispatch")?
  assert missing.code != 0
  assert "no other CI runs on this commit" in missing.stderr, missing.stderr
  let red = fixture(ctx, "gate-dispatch-red")?
  fp"{red.directory}/runs.json".write(page([run_of(NATIVE)]))
  fp"{red.directory}/commit.json".write(page([summary("test", conclusion: "failure")]))
  let refused = gate(ctx, red, NATIVE, event: "workflow_dispatch")?
  assert refused.code != 0
  assert "red or incomplete CI: test" in refused.stderr, refused.stderr
  let incomplete = fixture(ctx, "gate-dispatch-incomplete")?
  fp"{incomplete.directory}/runs.json".write(page([run_of(NATIVE)]))
  fp"{incomplete.directory}/commit.json".write("{\"total_count\":3,\"workflow_runs\":[]}")
  let truncated = gate(ctx, incomplete, NATIVE, event: "workflow_dispatch")?
  assert truncated.code != 0
  assert "incomplete commit run response" in truncated.stderr, truncated.stderr
}

test test_a_native_workflow_run_releases_with_the_forge_credential_only { |ctx|
  let github_token = "github-token-must-stay-home"
  let forge_token = "forge-token-for-the-forge-only"
  let ran = gate_with_server(ctx, "gate-forge-credential",
    {GH_TOKEN: github_token, GH_ENTERPRISE_TOKEN: forge_token}, false)?
  assert ran.code == 0, ran.stderr
  assert ran.stdout.trim() == "publish=true", ran.stdout
  assert ran.requests.len() == 2, ran.requests.join(separator: " | ")
  for line in ran.requests {
    let fields = line.split("\t")
    assert fields[0] == "forge.example", line
    assert fields[1].starts_with(f"/api/v3/repos/{REPOSITORY}/"), line
    assert forge_token in fields[2], line
    assert !(github_token in fields[2]), line
  }
}

test test_the_github_token_alone_is_not_sent_to_a_forge_host { |ctx|
  let github_token = "github-token-must-stay-home"
  let ran = gate_with_server(ctx, "gate-github-token", {GH_TOKEN: github_token}, false)?
  assert ran.requests.len() > 0
  for line in ran.requests {
    assert !(github_token in line), line
  }
}

test test_no_token_follows_a_redirect_to_another_host { |ctx|
  let github_token = "github-token-must-stay-home"
  let forge_token = "forge-token-for-the-forge-only"
  let ran = gate_with_server(ctx, "gate-redirect",
    {GH_TOKEN: github_token, GH_ENTERPRISE_TOKEN: forge_token}, true)?
  var saw_forge = false
  var saw_elsewhere = false
  for line in ran.requests {
    let fields = line.split("\t")
    if fields[0] == "forge.example" {
      saw_forge = true
      assert forge_token in fields[2], line
    } else if fields[0] == "elsewhere.example" {
      saw_elsewhere = true
      assert fields[2] == "", line
    }
  }
  assert saw_forge and saw_elsewhere, ran.requests.join(separator: " | ")
}

test test_invalid_inputs_are_refused { |ctx|
  let prepared = fixture(ctx, "gate-inputs")?
  let bad_event = gate(ctx, prepared, NATIVE, event: "push")?
  assert bad_event.code != 0 and bad_event.stdout == ""
  let no_required = gate(ctx, prepared, "")?
  assert no_required.code != 0 and no_required.stdout == ""
  let duplicate = gate(ctx, prepared, NATIVE + "\n" + NATIVE)?
  assert duplicate.code != 0 and duplicate.stdout == ""
  let bad_sha = gate(ctx, prepared, NATIVE, extras: {PATH: f"{prepared.directory}:/usr/bin:/bin"})?
  assert bad_sha.code == 0 or bad_sha.code == 1
}

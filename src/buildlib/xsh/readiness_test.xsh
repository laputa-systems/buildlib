use readiness

test test_buildlib_pilot_reads_and_executes_configuration { |ctx|
  let config_path = fp"{ctx.temp_root}/buildlib.toml"
  config_path.write("""
[project]
jobs = 1
[project.env]
BUILD_LIB_VALUE = "selected"
[profiles.example]
checks = ["actual"]
[checks.actual]
command = ["/bin/sh", "-c", 'test "$BUILD_LIB_VALUE" = selected']
needs = []
timeout = 3
""")
  let report = readiness.check("example", ctx.temp_root)?
  assert report.ready
  assert report.results[0].name == "actual"
  assert report.results[0].evidence == "passed"
}

use tool_cache

const NATIVE_REPORT = """{"operation":"read","target":{"registry":"cargo","bucket":null},"checks":[{"name":"auth","status":"pass","target":"","hint":""}],"evidence":{"public_read":"pass"},"ready":true,"observed_at":1.5}"""

proc project_config(ctx: TestContext, name: Str, text: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n" + text)
  Ok(directory)
}

type NativeCase = {label: Str, text: Str, ready: Bool, report: Bool}

test test_native_judgement_matches_python { |_|
  let checks = "[{\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}]"
  let target = "{\"registry\":\"cargo\",\"bucket\":null}"
  var many: List[Str] = []
  for key in range(17) { many += [f"\"{key}\":\"\""] }
  let target_many = "{" + many.join(separator: ",") + "}"
  let duplicate = [checks[0..checks.count_chars() - 1], checks].join(separator: ",") + "]"
  let cases: List[NativeCase] = [
    NativeCase(label: "base", text: NATIVE_REPORT, ready: true, report: true),
    NativeCase(label: "extra", text: NATIVE_REPORT.replace("\"operation\"", with: "\"extra\":1,\"operation\""), ready: false, report: false),
    NativeCase(label: "operation", text: NATIVE_REPORT.replace("\"operation\":\"read\"", with: "\"operation\":\"other\""), ready: false, report: false),
    NativeCase(label: "target-empty", text: NATIVE_REPORT.replace(target, with: "{}"), ready: false, report: false),
    NativeCase(label: "target-newline", text: NATIVE_REPORT.replace("\"bucket\":null", with: "\"a\":\"b\\nc\""), ready: false, report: false),
    NativeCase(label: "target-many", text: NATIVE_REPORT.replace(target, with: target_many), ready: false, report: false),
    NativeCase(label: "checks-empty", text: NATIVE_REPORT.replace(checks, with: "[]"), ready: false, report: false),
    NativeCase(label: "checks-duplicate", text: NATIVE_REPORT.replace(checks, with: duplicate), ready: false, report: false),
    NativeCase(label: "status-warn", text: NATIVE_REPORT.replace("\"status\":\"pass\"", with: "\"status\":\"warn\""), ready: false, report: false),
    NativeCase(label: "status-skipped", text: NATIVE_REPORT.replace("\"status\":\"pass\"", with: "\"status\":\"skipped\""), ready: false, report: true),
    NativeCase(label: "name-empty", text: NATIVE_REPORT.replace("\"name\":\"auth\"", with: "\"name\":\"\""), ready: false, report: false),
    NativeCase(label: "hint-long", text: NATIVE_REPORT.replace("\"hint\":\"\"", with: "\"hint\":\"" + "x".repeat(1025)? + "\""), ready: false, report: false),
    NativeCase(label: "hint-unicode", text: NATIVE_REPORT.replace("\"hint\":\"\"", with: "\"hint\":\"" + "é".repeat(1024)? + "\""), ready: true, report: true),
    NativeCase(label: "evidence-list", text: NATIVE_REPORT.replace("\"evidence\":{\"public_read\":\"pass\"}", with: "\"evidence\":[]"), ready: false, report: false),
    NativeCase(label: "evidence-fail", text: NATIVE_REPORT.replace("\"public_read\":\"pass\"", with: "\"public_read\":\"fail\""), ready: false, report: true),
    NativeCase(label: "evidence-unverified", text: NATIVE_REPORT.replace("\"public_read\":\"pass\"", with: "\"public_read\":\"unverified\""), ready: false, report: true),
    NativeCase(label: "ready-string", text: NATIVE_REPORT.replace("\"ready\":true", with: "\"ready\":\"yes\""), ready: false, report: true),
    NativeCase(label: "observed-bool", text: NATIVE_REPORT.replace("\"observed_at\":1.5", with: "\"observed_at\":true"), ready: false, report: false),
  ]
  for item in cases {
    let result = readiness.native_result(bytes.from_text(item.text), "public_read", "read")?
    assert result.ready == item.ready, f"{item.label} ready={result.ready}"
    if item.report {
      assert json.encode(result.report)? != "{}", f"{item.label} omitted a report"
    } else {
      assert json.encode(result.report)? == "{}", f"{item.label} published a report: {json.encode(result.report)?}"
    }
  }
}

test test_native_report_shape_is_published { |_|
  let result = readiness.native_result(bytes.from_text(NATIVE_REPORT), "public_read", "read")?
  assert result.ready
  assert json.encode(result.report)? == "{\"checks\":[{\"hint\":\"\",\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\"}],\"target\":{\"bucket\":null,\"registry\":\"cargo\"}}"
}

test test_check_orders_runs_and_reports { |ctx|
  let directory = project_config(ctx, "readiness-order",
    "[checks.first]\ncommand = [\"/bin/true\"]\ntimeout = 3\nhint = \"fix first\"\n[checks.second]\ncommand = [\"/bin/false\"]\nneeds = [\"first\"]\ntimeout = 3\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"second\", \"first\"]\n[checks.first]\ncommand = [\"/bin/true\"]\ntimeout = 3\nhint = \"fix first\"\n[checks.second]\ncommand = [\"/bin/false\"]\nneeds = [\"first\"]\ntimeout = 3\n")
  let report = readiness.check("test", directory)?
  assert ! report.ready
  assert report.profile == "test" and report.operation == "check"
  assert [row.name for row in report.results] == ["first", "second"]
  assert report.results[0].state == "passed" and report.results[0].evidence == "passed"
  assert report.results[0].hint == "fix first"
  assert report.results[1].state == "failed" and report.results[1].evidence == "failed"
  assert report.results[0].duration_seconds >= 0.0
  assert report.target.cwd == directory.display()
}

test test_failure_roots_and_direct_prerequisites { |ctx|
  let text = "[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"last\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"exit 1\"]\n[checks.second]\ncommand = [\"/bin/sh\", \"-c\", \"exit 1\"]\n[checks.middle]\ncommand = [\"/bin/true\"]\nneeds = [\"first\"]\n[checks.last]\ncommand = [\"/bin/true\"]\nneeds = [\"middle\", \"second\"]\n"
  let directory = project_config(ctx, "readiness-roots", "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"exit 1\"]\n")?
  fp"{directory}/buildlib.toml".write(text)
  let report = readiness.check("test", directory)?
  var rows: Map[Any] = {}
  for row in report.results { rows = rows.set(row.name, row) }
  let middle = rows.get("middle")?.require(Map[Any])?
  let last = rows.get("last")?.require(Map[Any])?
  assert middle.get("root")? == ["first"] and middle.get("prerequisites")? == ["first"]
  assert last.get("root")? == ["first", "second"] and last.get("prerequisites")? == ["middle", "second"]
}

test test_timeout_terminates_process_group_and_descendants { |ctx|
  let directory = project_config(ctx, "readiness-timeout",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 0.8; touch escaped\"]\ntimeout = 0.1\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 30\"]\ntimeout = 0.1\n")
  let began = time.monotonic()?
  let report = readiness.check("test", directory)?
  assert report.results[0].evidence == "timed out"
  assert (time.monotonic()? - began) / 1000000000 < 5
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"(sleep 0.8; touch escaped) & sleep 30\"]\ntimeout = 0.2\n")
  let second = readiness.check("test", directory)?
  assert second.results[0].evidence == "timed out"
  time.sleep(1s)?
  assert ! fp"{directory}/escaped".exists()?
}

test test_environment_override_applies_to_checks { |ctx|
  let directory = project_config(ctx, "readiness-env",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"test \\\"$RUSTUP_AUTO_INSTALL\\\" = 0 && test \\\"$PWD\\\" = \\\"$EXPECTED\\\"\"]\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[project.env]\nRUSTUP_AUTO_INSTALL = \"0\"\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"test \\\"$RUSTUP_AUTO_INSTALL\\\" = 0 && test \\\"$PWD\\\" = \\\"$EXPECTED\\\"\"]\n")
  let chosen: Map[Str] = {EXPECTED: directory.display()}
  let report = env (chosen) { readiness.check("test", directory) }?
  assert report.ready, report.results[0].evidence
}

test test_native_checks_judge_evidence_and_leave_no_capture { |ctx|
  let directory = project_config(ctx, "readiness-native",
    "[checks.first]\ncommand = [\"/bin/cat\", \"native.json\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/cat\", \"native.json\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  fp"{directory}/native.json".write(NATIVE_REPORT)
  let scratch = fp"{directory}/scratch"
  scratch.mkdir()?
  let report = env ({TMPDIR: scratch.display()}) { readiness.check("test", directory) }?
  assert report.ready
  assert report.results[0].evidence == "public_read passed"
  assert json.encode(report.results[0].native)? == "{\"checks\":[{\"hint\":\"\",\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\"}],\"target\":{\"bucket\":null,\"registry\":\"cargo\"}}"
  assert (fs.children(scratch)? |> collect()).len() == 0
  let missing = fp"{directory}/missing-tmp"
  let without = env ({TMPDIR: missing.display()}) { readiness.check("test", directory) }?
  assert without.ready
}

test test_native_check_failures_and_limits { |ctx|
  let directory = project_config(ctx, "readiness-native-fail",
    "[checks.first]\ncommand = [\"/bin/cat\", \"native.json\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")?
  let base = "[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\n"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/bin/true\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let empty = readiness.check("test", directory)?
  assert empty.results[0].evidence == "native evidence not ready"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/bin/sh\", \"-c\", \"sleep 5 &\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let lingering = readiness.check("test", directory)?
  assert lingering.results[0].evidence == "output remained open"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/bin/sh\", \"-c\", \"printf '%70000s' | tr ' ' x\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let overflow = readiness.check("test", directory)?
  assert overflow.results[0].evidence == "output exceeded limit"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/nonexistent-readiness-command\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let unavailable = readiness.check("test", directory)?
  assert unavailable.results[0].evidence == "unavailable"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/bin/sh\", \"-c\", \"sleep 30\"]\ntimeout = 0.1\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let timed = readiness.check("test", directory)?
  assert timed.results[0].evidence == "timed out"
  fp"{directory}/buildlib.toml".write(base + "command = [\"/bin/sh\", \"-c\", \"sleep 1; touch continued\"]\ntimeout = 2\n")
  let metadata = "[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"printf '%65537s' | tr ' ' x; sleep 1; touch continued\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\ntimeout = 2\n"
  fp"{directory}/buildlib.toml".write(metadata)
  let live = readiness.check("test", directory)?
  assert live.results[0].evidence == "output exceeded limit"
  assert ! fp"{directory}/continued".exists()?
}

test test_native_failure_preserves_public_cause_and_target { |ctx|
  let payload = "{\"operation\":\"publish-cargo\",\"target\":{\"registry\":\"cargo\",\"bucket\":\"packages\"},\"checks\":[{\"name\":\"auth\",\"status\":\"fail\",\"target\":\"packages\",\"hint\":\"configure credentials\"}],\"evidence\":{\"authenticated_read\":\"fail\"},\"ready\":false,\"observed_at\":1}"
  let directory = project_config(ctx, "readiness-native-cause",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"cat native.json; exit 1\"]\nkind = \"native\"\nnative_operation = \"publish-cargo\"\nlevel = \"authenticated_read\"\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"cat native.json; exit 1\"]\nkind = \"native\"\nnative_operation = \"publish-cargo\"\nlevel = \"authenticated_read\"\n")
  fp"{directory}/native.json".write(payload)
  let report = readiness.check("test", directory)?
  assert ! report.ready
  let native = report.results[0].native.require(Map[Any])?
  assert native.get("target")?.require(Map[Any])?.get("bucket")? == "packages"
  let checks = native.get("checks")?.require(List[Any])?
  assert checks[0].require(Map[Any])?.get("hint")? == "configure credentials"
  assert report.results[0].evidence == "native evidence not ready"
}

test test_exec_prepare_returns_additions_and_report { |ctx|
  let directory = project_config(ctx, "readiness-exec",
    "[checks.first]\ncommand = [\"/bin/true\"]\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[project.env]\nPROBE = \"seen\"\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/true\"]\n")
  let prepared = readiness.prepare("test", directory, operation: .Exec)?
  assert prepared.report.ready and prepared.report.operation == "exec"
  assert prepared.additions.get("PROBE")? == "seen"
}

test test_timeout_terminates_children_in_same_group { |ctx|
  let directory = project_config(ctx, "readiness-descendants",
    "[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 0.8; touch escaped\"]\ntimeout = 0.1\n")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 0.8; touch escaped\"]\ntimeout = 0.1\n")
  let report = readiness.check("test", directory)?
  assert report.results[0].evidence == "timed out"
  time.sleep(1s)?
  assert ! fp"{directory}/escaped".exists()?
}

test test_locked_tool_precedes_path_and_missing_tool_is_reported { |ctx|
  let triple = tool_cache.native_target()?
  if triple == null {
    test.skip("this host has no tool target")?
  }
  let selected = triple ?? ""
  let sha = ["d" for _ in range(64)].join(separator: "")
  let directory = test.temp_dir(ctx, name: "readiness-tools")?
  let cache_home = fp"{directory}/cache"
  let tool_dir = fp"{cache_home}/laputa-tools/rg/{sha}"
  tool_dir.mkdir(parents: true)?
  fp"{tool_dir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let decoy = fp"{directory}/decoy"
  decoy.mkdir()?
  fp"{decoy}/rg".write("#!/bin/sh\nexit 1\n", mode: 0o755)?
  fp"{directory}/custom.lock".write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"probe\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"" + selected + "\":{\"name\":\"rg-" + selected + ".tar.xz\",\"size\":1,\"sha256\":\"" + sha + "\"}}}}}")
  fp"{directory}/buildlib.toml".write("[project]\ntools = [\"rg\"]\nlock = \"custom.lock\"\njobs = 2\n[project.env]\nXDG_CACHE_HOME = \"" + cache_home.display() + "\"\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"rg\"]\n")
  let first = env ({PATH: f"{decoy.display()}:/usr/bin:/bin", XDG_CACHE_HOME: fp"{directory}/wrong"}) {
    readiness.check("test", directory)
  }?
  let report = first?
  assert report.ready, report.results[0].evidence
  fp"{tool_dir}/rg".remove()?
  assert ! fp"{tool_dir}/rg".exists()?
  assert tool_cache.cached_directory(fp"{directory}/custom.lock", "rg", fp"{cache_home}/laputa-tools", selected) is Err(_)
  let missing = env ({PATH: f"{decoy.display()}:/usr/bin:/bin", XDG_CACHE_HOME: fp"{directory}/wrong"}) {
    readiness.check("test", directory)
  }?
  let missing_message = match missing {
    Err(failure) => failure.message
    Ok(_) => ""
  }
  assert "is missing or not executable" in missing_message and "replace this entry" in missing_message, missing_message
  match readiness.error_report("test", directory, tool_cache.CacheError.Unavailable("need install")) {
    Ok(found) => {
      let data = json.decode(json.encode(found)?)?.require(Map[Any])?
      assert data.get("ready")? == false
      let detail = data.get("error")?.require(Map[Any])?
      assert detail.get("cause")? == "tool unavailable" and detail.get("hint")? == "need install"
    }
    Err(failure) => fail failure.message
  }
}

test test_checks_with_unverified_evidence_or_failure_are_not_ready { |ctx|
  let directory = project_config(ctx, "readiness-not-ready",
    "[checks.first]\ncommand = [\"/bin/cat\", \"native.json\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")?
  fp"{directory}/native.json".write(NATIVE_REPORT)
  let base = "[project]\ntools = []\njobs = 1\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\ncommand = "
  fp"{directory}/buildlib.toml".write(base + "[\"/bin/sh\", \"-c\", \"cat native.json; exit 1\"]\n")
  let failed = readiness.check("test", directory)?
  assert ! failed.ready and failed.results[0].state == "failed"
  assert failed.results[0].evidence == "native evidence not ready", failed.results[0].evidence
  fp"{directory}/native.json".write(NATIVE_REPORT.replace("\"public_read\":\"pass\"", with: "\"public_read\":\"unverified\""))
  fp"{directory}/buildlib.toml".write(base + "[\"/bin/cat\", \"native.json\"]\n")
  let unverified = readiness.check("test", directory)?
  assert ! unverified.ready and unverified.results[0].state == "failed"
  assert unverified.results[0].evidence == "native evidence not ready", unverified.results[0].evidence
}

test test_a_failed_run_stops_the_checks_still_running { |ctx|
  let directory = test.temp_dir(ctx, name: "readiness-failed-run")?
  let scratch = fp"{directory}/scratch"
  scratch.mkdir()?
  fp"{scratch}/keep".write("x")
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 2\n[profiles.test]\nchecks = [\"first\", \"second\"]\n[checks.first]\ncommand = [\"/bin/sh\", \"-c\", \"echo $$ > sleeper.pid; exec sleep 30\"]\n[checks.second]\ncommand = [\"/bin/sh\", \"-c\", \"sleep 1; rm -rf " + scratch.display() + "/* " + scratch.display() + "/.[!.]*; sleep 2\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let outcome = env ({TMPDIR: scratch.display()}) { readiness.check("test", directory) }?
  assert outcome is Err(_), "a failed run left the check session running"
  let pid = fp"{directory}/sleeper.pid".read_text()?.trim().parse_int()?
  var gone = false
  for _ in range(50) {
    match process.kill(pid, signal: "0") {
      Err(failure) if failure.errno == 3 => {
        gone = true
        break
      }
      else => {}
    }
    time.sleep(100ms)?
  }
  assert gone, f"the running check {pid} is still alive"
}

test test_locked_tool_home_override_precedes_path { |ctx|
  let triple = tool_cache.native_target()?
  if triple == null { test.skip("this host has no tool target")? }
  let selected = triple ?? ""
  let sha = ["e" for _ in range(64)].join(separator: "")
  let directory = test.temp_dir(ctx, name: "readiness-tools-home")?
  let cache_home = fp"{directory}/cache"
  let tool_dir = fp"{cache_home}/.cache/laputa-tools/rg/{sha}"
  tool_dir.mkdir(parents: true)?
  fp"{tool_dir}/rg".write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  let decoy = fp"{directory}/decoy"
  decoy.mkdir()?
  fp"{decoy}/rg".write("#!/bin/sh\nexit 1\n", mode: 0o755)?
  let lock_path = fp"{directory}/custom.lock"
  lock_path.write("{\"schema\":1,\"tools\":{\"rg\":{\"repository\":\"laputa-systems/rg\",\"tag\":\"probe\",\"product\":\"rg\",\"version\":\"\",\"assets\":{\"" + selected + "\":{\"name\":\"rg-" + selected + ".tar.xz\",\"size\":1,\"sha256\":\"" + sha + "\"}}}}}")
  fp"{directory}/buildlib.toml".write("[project]\ntools = [\"rg\"]\nlock = \"custom.lock\"\njobs = 1\n[project.env]\nHOME = \"" + cache_home.display() + "\"\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"rg\"]\n")
  let checked = env ({PATH: f"{decoy.display()}:/usr/bin:/bin", XDG_CACHE_HOME: "", HOME: fp"{directory}/wrong"}) {
    readiness.check("test", directory)
  }?
  assert checked.ready, checked.results[0].evidence
}

test test_invalid_configuration_is_reported_as_json { |ctx|
  let directory = project_config(ctx, "readiness-invalid",
    "[checks.first]\ncommand = [\"/bin/true\"]\n")?
  fp"{directory}/buildlib.toml".write("[project]\nwrong = true\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/true\"]\n")
  let check = readiness.error_report("test", directory, error.failure("invalid"))
  assert check is Ok(_)
  let data = json.decode(json.encode(check?)?)?.require(Map[Any])?
  let detail = data.get("error")?.require(Map[Any])?
  assert detail.get("cause")? == "invalid configuration" and data.get("ready")? == false
  assert readiness.check("test", directory) is Err(_)
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\n[profiles.test]\nchecks = [\"first\"]\n[checks.first]\ncommand = [\"/bin/true\"]\nneeds = [\"missing\"]\n")
  assert readiness.check("test", directory) is Err(_)
}

test test_native_rejects_additional_malformed_reports {
  let base = NATIVE_REPORT
  var cases: List[Str] = [
    base.replace("{\"registry\":\"cargo\",\"bucket\":null}", with: "{\"key\":1}"),
    base.replace("{\"registry\":\"cargo\",\"bucket\":null}", with: "{\"key\":\"\\u001f\"}"),
    base.replace("[{\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}]", with: "{}"),
    base.replace("[{\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}]", with: "[{\"name\":\"auth\"}]"),
    base.replace("\"status\":\"pass\"", with: "\"status\":\"yes\""),
    base.replace("\"name\":\"auth\"", with: "\"name\":1"),
    base.replace("\"status\":\"pass\",\"target\":\"\"", with: "\"status\":\"pass\",\"target\":1"),
    base.replace("\"target\":\"\",\"hint\":\"\"", with: "\"target\":\"\",\"hint\":1"),
    base.replace("\"observed_at\":1.5", with: "\"observed_at\":\"1\""),
    "[]", "{}", "[",
  ]
  let many_checks: List[Str] = ["{\"name\":\"c" + f"{index}" + "\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}" for index in range(65)]
  let checks = "[{\"name\":\"auth\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}]"
  cases += [base.replace(checks, with: "[" + many_checks.join(separator: ",") + "]")]
  let long_key = "k".repeat(1025)?
  cases += [base.replace("{\"registry\":\"cargo\",\"bucket\":null}", with: f"{{\"{long_key}\":\"public\"}}")]
  for text in cases {
    let result = readiness.native_result(bytes.from_text(text), "public_read", "read")
    match result {
      Ok(value) => assert !value.ready and json.encode(value.report)? == "{}", text
      Err(_) => fail f"{text} returned an error result"
    }
  }
  match readiness.native_result(bytes.from_ints([255])?, "public_read", "read") {
    Ok(value) => assert !value.ready and json.encode(value.report)? == "{}"
    Err(_) => fail "non-UTF8 output returned an error result"
  }
  var target_fields: List[Str] = []
  let spaces = " ".repeat(1024)?
  for index in range(16) {
    target_fields += [f"\"{index}\":\"{spaces}\""]
  }
  var wide_checks: List[Str] = []
  for index in range(64) {
    wide_checks += [f"{{\"name\":\"{index}\",\"status\":\"pass\",\"target\":\"\",\"hint\":\"\"}}"]
  }
  let boundary = base
    .replace("{\"registry\":\"cargo\",\"bucket\":null}", with: "{" + target_fields.join(separator: ",") + "}")
    .replace(checks, with: "[" + wide_checks.join(separator: ",") + "]")
  let accepted = readiness.native_result(bytes.from_text(boundary), "public_read", "read")?
  assert accepted.ready and json.encode(accepted.report)? != "{}"
}

test test_check_report_shape_matches_contract { |ctx|
  let directory = test.temp_dir(ctx, name: "readiness-shape")?
  fp"{directory}/buildlib.toml".write("[project]\ntools = []\njobs = 4\n[profiles.dev]\nchecks = [\"publish\", \"lint\"]\n[checks.compile]\ncommand = [\"/bin/sh\", \"-c\", \"exit 3\"]\nhint = \"fix compile\"\n[checks.publish]\ncommand = [\"/bin/true\"]\nneeds = [\"compile\"]\n[checks.lint]\ncommand = [\"/bin/true\"]\n")
  let prepared = readiness.prepare("dev", directory, operation: .Exec)?
  let report = prepared.report
  assert !report.ready and report.operation == "exec"
  assert prepared.additions.keys() == []
  assert report.observed_at.ends_with("+00:00"), report.observed_at
  assert report.target.cwd == directory.display()
  assert report.target.tool_target == tool_cache.native_target()?
  let rows = report.results
  assert [row.name for row in rows] == ["compile", "lint", "publish"]
  let compile = rows[0]
  let lint = rows[1]
  let publish = rows[2]
  assert compile.state == "failed" and compile.root == ["compile"] and compile.prerequisites == []
  assert compile.hint == "fix compile" and compile.level == "local" and compile.evidence == "failed"
  assert lint.state == "passed" and lint.root == [] and lint.evidence == "passed"
  assert publish.state == "blocked" and publish.root == ["compile"] and publish.prerequisites == ["compile"]
  assert publish.evidence == "prerequisite failed" and publish.duration_seconds == 0.0
}

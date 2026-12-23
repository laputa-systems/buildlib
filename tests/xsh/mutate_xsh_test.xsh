const MODULE = """##! Sample module.

## Why it failed.
export error SampleError = Invalid(message: Str)

## Check a bounded value.
export proc check(value: Int) -> Result[Int, Error] {
  if value < 0 {
    return Err(SampleError.Invalid(message: "negative"))
  }
  if value > 100 {
    return Err(SampleError.Invalid(message: "large"))
  }
  Ok(value)
}
"""

const NEGATIVE_MODULE = """##! Sample module.

## Why it failed.
export error SampleError = Invalid(message: Str)

## Check a bounded value.
export proc check(value: Int) -> Result[Int, Error] {
  if value < 0 {
    return Err(SampleError.Invalid(message: "negative"))
  }
  Ok(value)
}
"""

const GUARD_MODULE = """##! Sample module.

## Check a bounded value.
export proc check(value: Int) -> Result[Int, Error] {
  guard value >= 0 else { fail "negative" }
  guard value <= 100 else {
    fail "large"
  }
  if value == 50 { fail "fifty" }
  Ok(value)
}
"""

const GUARD_TEST = """use sample

test test_check_negative {
  match sample.check(-1) {
    Err(failure) => assert failure.message == "negative"
    else => fail "negative was accepted"
  }
}
"""

const PASSING_TEST = """use sample

test test_check_negative {
  match sample.check(-1) {
    Err(sample.SampleError.Invalid {message}) => assert message == "negative"
    else => fail "negative was accepted"
  }
}
"""

const FAILING_TEST = """use sample

test test_baseline_fails {
  assert false, "the baseline fails"
}
"""

const NULLABLE_GUARD_MODULE = """##! Sample module.

## The value after VALUE.
export proc after(value: Int?) -> Result[Int, Error] {
  guard value != null else { fail "missing" }
  Ok(value + 1)
}
"""

const NULLABLE_GUARD_TEST = """use sample

test test_after_missing {
  match sample.after(null) {
    Err(failure) => assert failure.message == "missing"
    else => fail "a missing value was accepted"
  }
}
"""

type Run = {code: Int, stdout: Str, stderr: Str}
type Fixture = {base: Path, repo: Path}

proc repository(ctx: TestContext, name: Str, module_text: Str, test_text: Str, accepted: Str) -> Result[Fixture, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let repo = fp"{base}/repo"
  fp"{repo}/scripts".mkdir(parents: true)?
  fp"{repo}/src/buildlib/xsh".mkdir(parents: true)?
  fp"{base}/tmp".mkdir(parents: true)?
  fp"{repo}/scripts/mutate_xsh.xsh".write(fp"{root}/scripts/mutate_xsh.xsh".read_bytes()?)
  fp"{repo}/scripts/mutate-xsh-accepted.txt".write(accepted)
  fp"{repo}/src/buildlib/xsh/xsht-config.ini".write("test_roots = .\nmodule_path = .\n")
  fp"{repo}/src/buildlib/xsh/sample.xsh".write(module_text)
  fp"{repo}/src/buildlib/xsh/sample_test.xsh".write(test_text)
  Ok(Fixture(base:, repo:))
}

proc run_mutation(ctx: TestContext, fixture: Fixture, arguments: List[Str]) -> Result[Run, Error] {
  let xsht = fp"{ctx.xsh_bin.parent()}/xsht"
  assert xsht.exists()?, f"missing xsht beside {ctx.xsh_bin}"
  let out = fs.temp_sibling(fp"{fixture.base}/out")?
  let err = fs.temp_sibling(fp"{fixture.base}/err")?
  let environment: Map[Str] = {
    TMPDIR: fp"{fixture.base}/tmp".display(),
    XSH: ctx.xsh_bin.display(),
    XSHT: xsht.display(),
  }
  let result = env (environment) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), fp"{fixture.repo}/scripts/mutate_xsh.xsh".display(), "--", @arguments],
      cwd: fixture.repo, stdout: out, stderr: err, stdin: p"/dev/null")?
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

proc line_of(text: Str, needle: Str) -> Int {
  var line = 0
  for index, raw in text.split("\n") {
    if needle in raw {
      line = index + 1
    }
  }
  line
}

test test_killed_mutant_exits_zero { |ctx|
  let module = NEGATIVE_MODULE
  let fixture = repository(ctx, "mutate-killed", module, PASSING_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 0, ran.stderr
  assert ran.stdout == "", ran.stdout
  assert "1 mutants, 1 killed, 0 survived" in ran.stderr, ran.stderr
  assert fp"{fixture.repo}/src/buildlib/xsh/sample.xsh".read_text()? == module
}

test test_survivor_is_unlisted_and_exits_one { |ctx|
  let fixture = repository(ctx, "mutate-survivor", MODULE, PASSING_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 1, f"{ran.code}\n{ran.stderr}"
  let expected = f"sample.xsh:{line_of(MODULE, "if value > 100 {")} value > 100"
  assert ran.stdout.lines() == [expected], ran.stdout
  assert "unlisted survivor" in ran.stderr, ran.stderr
  assert fp"{fixture.repo}/src/buildlib/xsh/sample.xsh".read_text()? == MODULE
}

test test_guards_and_fail_are_refusals { |ctx|
  let fixture = repository(ctx, "mutate-guard", GUARD_MODULE, GUARD_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 1, f"{ran.code}\n{ran.stderr}"
  assert ran.stdout.lines() == ["sample.xsh:6 value <= 100", "sample.xsh:9 value == 50"], ran.stdout
  assert "3 mutants, 1 killed, 2 survived" in ran.stderr, ran.stderr
}

test test_guard_that_narrows_its_value_compiles_without_the_refusal { |ctx|
  let fixture = repository(ctx, "mutate-nullable-guard", NULLABLE_GUARD_MODULE, NULLABLE_GUARD_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "1"])?
  assert ran.code == 0, f"{ran.code}\n{ran.stderr}"
  assert "1 mutants, 1 killed, 0 survived" in ran.stderr, ran.stderr
}

test test_accepted_survivor_exits_zero { |ctx|
  let accepted = "sample.xsh\tvalue > 100\tthe public range check refuses larger values before this branch\n"
  let fixture = repository(ctx, "mutate-accepted", MODULE, PASSING_TEST, accepted)?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 0, f"{ran.code}\n{ran.stderr}"
  let expected = f"sample.xsh:{line_of(MODULE, "if value > 100 {")} value > 100"
  assert ran.stdout.lines() == [expected], ran.stdout
  assert "1 accepted" in ran.stderr, ran.stderr
  assert fp"{fixture.repo}/src/buildlib/xsh/sample.xsh".read_text()? == MODULE
}

test test_stale_accepted_entry_exits_one { |ctx|
  let module = NEGATIVE_MODULE
  let accepted = "sample.xsh\tvalue < 0\tthe negative branch is now covered by the test\n"
  let fixture = repository(ctx, "mutate-stale", module, PASSING_TEST, accepted)?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 1, f"{ran.code}\n{ran.stderr}"
  assert ran.stdout == "", ran.stdout
  assert "stale accepted entry" in ran.stderr, ran.stderr
}

test test_failing_baseline_is_a_setup_error { |ctx|
  let fixture = repository(ctx, "mutate-baseline", MODULE, FAILING_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "2"])?
  assert ran.code == 2, f"{ran.code}\n{ran.stderr}"
  assert ran.stdout == "", ran.stdout
  assert "baseline failed" in ran.stderr, ran.stderr
  assert fp"{fixture.repo}/src/buildlib/xsh/sample.xsh".read_text()? == MODULE
}

test test_usage_error_exits_two { |ctx|
  let fixture = repository(ctx, "mutate-usage", MODULE, PASSING_TEST, "")?
  let ran = run_mutation(ctx, fixture, ["--jobs", "zero"])?
  assert ran.code == 2, f"{ran.code}\n{ran.stderr}"
  assert "usage: mutate_xsh.xsh" in ran.stderr, ran.stderr
}

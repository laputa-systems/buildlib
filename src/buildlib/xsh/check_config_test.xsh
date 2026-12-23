use check_config

proc config(ctx: TestContext, name: Str, text: Str) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: name)?
  fp"{directory}/buildlib.toml".write(text)
  Ok(directory)
}

proc base(project_extra: Str = "", profile: Str = "checks = [\"b\", \"a\"]",
          checks: Str = "[checks.a]\ncommand = [\"/bin/true\"]\n[checks.b]\ncommand = [\"/bin/true\"]\nneeds = [\"a\"]\n") -> Str {
  "[project]\n" + project_extra + "[profiles.test]\n" + profile + "\n" + checks
}

test test_load_reads_project_settings_and_jobs { |ctx|
  let text = base(project_extra: "tools = [\"rg\"]\nlock = \"custom.lock\"\njobs = 2\n[project.env]\nFOO = \"bar\"\n",
    checks: "[checks.a]\ncommand = [\"/bin/true\"]\nresources = [\"one\"]\ntimeout = 4\nhint = \"fix\"\nlevel = \"public\"\n[checks.b]\ncommand = [\"/bin/false\"]\nneeds = [\"a\"]\nkind = \"native\"\nnative_operation = \"read\"\nlevel = \"public_read\"\n")
  let directory = config(ctx, "config-valid", text)?
  let loaded = check_config.load("test", directory)?
  assert loaded.jobs == 2
  assert loaded.tools == ["rg"]
  assert loaded.lock == "custom.lock"
  assert loaded.overrides.get("FOO")? == "bar" and loaded.overrides.len() == 1
  let a = loaded.checks.get("a")?
  assert a.command == ["/bin/true"] and a.resources == ["one"]
  assert a.timeout == 4.0 and a.hint == "fix" and a.level == "public" and a.operation is null
  let b = loaded.checks.get("b")?
  assert b.command == ["/bin/false"] and b.level == "public_read" and b.operation == "read"
  assert loaded.graph.order == ["a", "b"]
}

test test_load_defaults_and_ignored_lock_without_tools { |ctx|
  let directory = config(ctx, "config-defaults", base())?
  let loaded = check_config.load("test", directory)?
  assert loaded.jobs == 4
  assert loaded.tools == [] and loaded.lock == "tools.lock.json"
  assert loaded.overrides.keys() == []
  let directory2 = config(ctx, "config-lock-no-tools", base(project_extra: "lock = \"custom.lock\"\n"))?
  assert check_config.load("test", directory2)?.lock == "tools.lock.json"
  let directory3 = config(ctx, "config-tools-no-lock", base(project_extra: "tools = [\"rg\"]\n"))?
  assert check_config.load("test", directory3)?.lock == "tools.lock.json"
}

test test_load_rejects_invalid_documents { |ctx|
  let cases = [
    {text: "[project]\n[profiles.test]\nchecks = [\"a\"]\n", message: "expected project, profiles and checks tables"},
    {text: base(project_extra: "unknown = true\n"), message: "unknown configuration key unknown"},
    {text: base(project_extra: "[project.env]\nPATH = \"/bin\"\n"), message: "invalid environment override"},
    {text: base(project_extra: "[project.env]\n\"BAD=KEY\" = \"v\"\n"), message: "invalid environment override"},
    {text: base(project_extra: "[project.env]\nBAD = \"\\u0000\"\n"), message: "invalid environment override"},
    {text: base(project_extra: "jobs = 0\n"), message: "invalid jobs limit"},
    {text: base(project_extra: "jobs = 65\n"), message: "invalid jobs limit"},
    {text: base(project_extra: "jobs = \"x\"\n"), message: ""},
    {text: base(project_extra: "[project.env]\nEMPTY = 1\n"), message: ""},
    {text: base(profile: "checks = [\"a\"]\nextra = []"), message: "profile must contain only checks"},
    {text: base(profile: "checks = []"), message: "empty selection or command"},
    {text: base(profile: ""), message: ""},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nneed = [\"b\"]\n"), message: "unknown configuration key need"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nneeds = [\"missing\"]\n"), message: "missing task prerequisites"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nneeds = [\"b\"]\n[checks.b]\ncommand = [\"/bin/true\"]\nneeds = [\"a\"]\n"), message: "task dependency cycle"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = 0\n"), message: "invalid check level or timeout"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = 3601\n"), message: "invalid check level or timeout"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = \"x\"\n"), message: ""},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nlevel = \"\"\n"), message: "invalid check level or timeout"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nkind = \"bogus\"\n"), message: "invalid check kind"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nkind = \"native\"\n"), message: ""},
    {text: base(checks: "[checks.a]\ncommand = []\n"), message: "empty selection or command"},
    {text: base(checks: "[checks.a]\ncommand = [\"\"]\n"), message: "empty list entry"},
    {text: base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nneeds = [\"\"]\n"), message: "empty list entry"},
    {text: base(project_extra: "tools = [\"rg\"]\nlock = \"\"\n"), message: "invalid tool lock"},
    {text: base() + "[malformed\n", message: ""},
  ]
  var index = 0
  for item in cases {
    let directory = config(ctx, f"config-invalid-{index}", item.text)?
    match check_config.load("test", directory) {
      Err(failure) => {
        if item.message != "" {
          assert item.message in failure.message, f"{index}: {failure.message}"
        }
      }
      Ok(_) => {
        assert false, f"config {index} was accepted"
      }
    }
    index += 1
  }
}

test test_load_rejects_unknown_profile { |ctx|
  let directory = config(ctx, "config-profile", base())?
  assert check_config.load("missing", directory) is Err(_)
}

test test_load_rejects_a_native_check_without_an_operation { |ctx|
  let directory = config(ctx, "config-native-operation",
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nkind = \"native\"\nnative_operation = \"\"\n"))?
  match check_config.load("test", directory) {
    Err(check_config.InvalidConfig.Invalid {message}) => assert message == "native check needs native_operation", message
    else => fail "an empty native operation was accepted"
  }
}

test test_load_uses_declared_check_order_for_graph { |ctx|
  let checks = "[checks.zeta]\ncommand = [\"/bin/true\"]\n[checks.alpha]\ncommand = [\"/bin/true\"]\nneeds = [\"zeta\"]\n"
  let directory = config(ctx, "config-order", base(profile: "checks = [\"alpha\"]", checks: checks))?
  let loaded = check_config.load("test", directory)?
  assert loaded.graph.order == ["zeta", "alpha"]
  assert loaded.graph.needs.get("alpha")? == ["zeta"]
}

test test_load_rejects_additional_invalid_fields { |ctx|
  let texts = [
    base(project_extra: "jobs = true\n"),
    base(project_extra: "jobs = 1.5\n"),
    base(project_extra: "env = \"x\"\n"),
    base(project_extra: "env = []\n"),
    base(project_extra: "tools = [\"\"]\n"),
    base(project_extra: "tools = [\"rg\"]\nlock = 1\n"),
    base(project_extra: "[project.env]\nEMPTY = 1\n"),
    base(project_extra: "[project.env.nested]\nKEY = \"v\"\n"),
    base(profile: "checks = \"compile\""),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nresources = \"one\"\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nneeds = [false]\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nhint = 1\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nlevel = 1\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nkind = \"native\"\nnative_operation = 1\n"),
    base(checks: "[checks.a]\ncommand = [\"\"]\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = -0.01\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = 3600.01\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = true\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\ntimeout = \"10\"\n"),
    base(checks: "[checks.a]\ncommand = [\"/bin/true\"]\nkind = \"native\"\n"),
  ]
  var index = 0
  for text in texts {
    let directory = config(ctx, f"config-extra-invalid-{index}", text)?
    match check_config.load("test", directory) {
      Err(_) => {}
      Ok(_) => fail f"invalid configuration {index} was accepted"
    }
    index += 1
  }
}

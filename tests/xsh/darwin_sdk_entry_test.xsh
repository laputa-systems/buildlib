type Run = {code: Int, stdout: Str, stderr: Str}

proc run_entry(ctx: TestContext, directory: Path, arguments: List[Str]) -> Result[Run, Error] {
  let root = fs.gitroot()?
  let out = directory / "stdout"
  let err = directory / "stderr"
  let status = env ({XSH_MODULE_PATH: (root / "src/buildlib/xsh").display()}) {
    let handle = spawn process.command_argv(ctx.xsh_bin,
      [ctx.xsh_bin.display(), (root / "scripts/darwin_sdk.xsh").display(), "--", @arguments],
      cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    wait handle?
  }
  Ok(Run(code: status.shell_code()?, stdout: out.read_text()?, stderr: err.read_text()?))
}

test test_a_relative_stub_directory_is_written_and_checked { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk-entry")?
  let written = run_entry(ctx, dir, ["write", "sdk", "libobjc"])?
  assert written.code == 0, written.stderr
  assert "usr/lib/libobjc.tbd" in written.stdout.lines(), written.stdout
  let checked = run_entry(ctx, dir, ["check", "sdk"])?
  assert checked.code == 0, checked.stderr
  (dir / "sdk/usr/lib/libobjc.tbd").write("stale")
  let stale = run_entry(ctx, dir, ["check", "sdk"])?
  assert stale.code != 0 and "libobjc.tbd differs from the table" in stale.stderr, stale.stderr
  let refreshed = run_entry(ctx, dir, ["write", "sdk"])?
  assert refreshed.code == 0, refreshed.stderr
  assert run_entry(ctx, dir, ["check", "sdk"])?.code == 0
}

test test_learning_nothing_rewrites_the_shipped_table_unchanged { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk-entry")?
  let learned = run_entry(ctx, dir, ["learn", "table.xsh"])?
  assert learned.code == 0, learned.stderr
  assert (dir / "table.xsh").read_text()? == (fs.gitroot()? / "src/buildlib/xsh/darwin_abi.xsh").read_text()?
}

test test_unusable_requests_are_refused { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-sdk-entry")?
  for arguments in [["link", "sdk"], ["check", "sdk", "AppKit"], ["write", "sdk", "NoSuchKit"]] {
    assert run_entry(ctx, dir, arguments)?.code != 0, arguments.join(separator: " ")
  }
}

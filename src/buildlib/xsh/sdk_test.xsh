use sdk
use targets

proc run_sdk_case(ctx: TestContext, name: Str, body: Str, target_source: Str) -> Result[Status, Error] {
  let dir = test.temp_dir(ctx, name:)?
  let module = (ctx.core_dir / "sdk.xsh").read_text()?
  (dir / "case.xsh").write(module + "\n" + body)?
  (dir / "targets.xsh").write(target_source)?
  let command = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), (dir / "case.xsh").display()],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let result = process.capture(command)?
  assert result.status.ok, result.stderr.utf8()?
  Ok(result.status)
}

test captures_musl_command_with_explicit_environment { |ctx|
  let host = targets.native_target()?
  if host.triple != "x86_64-unknown-linux-musl" { return }
  let dir = test.temp_dir(ctx, name: "sdk-musl")?
  let loader = r"""#!/bin/sh
printf '%s|%s|%s|%s|%s|%s' "$PATH" "$FORGE_NO_LLVM_FALLBACK" "$1" "$2" "$4" "${HOME-unset}"
exit 7
"""
  (dir / "loader").write(loader, mode: 0o755)?
  let pinned = "cd97123d7ef859a60f4587042965d6f11008769809f174d359081593c661328a"
  let module = (ctx.core_dir / "sdk.xsh").read_text()?
  assert module.split(pinned).len() == 2
  let fixture = module.replace(pinned, with: hash.sha256(bytes.from_text(loader)).hex())
  let body = r"""
let environment: Map[Str] = {FORGE_NO_LLVM_FALLBACK: "1"}
let captured = capture_musl(p"loader", p"program", [p"."], ["argument"], environment)?
assert captured.status.shell_code()? == 7
assert captured.stdout.utf8()? == f"|1|--library-path|{path.absolute(p".")?}|argument|unset"
p"bad-loader".write("wrong loader")?
assert capture_musl(p"bad-loader", p"program", [p"."], [], environment) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [], [], environment) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [p"."], [], {PATH: "host"}) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [p"."], [], {LD_LIBRARY_PATH: "host"}) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [p"."], [], {LD_PRELOAD: "host"}) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [p"bad:dir"], [], environment) is Err(SdkError.Invalid {message: _})
assert capture_musl(p"loader", p"program", [p"missing"], [], environment) is Err(_)
assert capture_musl(p"loader", p"program", [p"."], [], environment.set("OTHER", "value")) is Ok(_)
"""
  (dir / "case.xsh").write(fixture + "\n" + body)?
  let command = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), (dir / "case.xsh").display()],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display()})
  let result = process.capture(command)?
  assert result.status.ok, result.stderr.utf8()?
}

test refuses_failed_compiler_process { |ctx|
  let source = (ctx.core_dir / "targets.xsh").read_text()?
  let body = r"""
let script = p"compiler-failure"
script.write("echo compiler-failed >&2\nexit 7\n")?
match invoke(p"/bin/sh", script, []) {
  Err(SdkError.Invalid {message}) => assert "compiler-failed" in message
  else => assert false, "compiler failure was accepted"
}
"""
  let _ = run_sdk_case(ctx, "sdk-compiler-failure", body, source)?
}

test refuses_unsupported_host_before_reading_archives { |ctx|
  let source = (ctx.core_dir / "targets.xsh").read_text()?
  let native = "  let host = system.uname()?\n  target_for_host(host.sysname, host.machine)"
  assert source.split(native).len() == 2
  let arm = source.replace(native, with: "  target_for_host(\"Linux\", \"aarch64\")")
  let body = r"""
let missing = p"missing"
let closure = Closure(sdk: missing, loader: missing, llvm: missing)
match compile_static(closure, missing, missing, []) {
  Err(SdkError.Invalid {message}) => assert message == "x86-64 SDK cannot execute on aarch64-unknown-linux-musl"
  else => assert false, "unsupported host was not refused"
}
match capture_musl(missing, missing, [p"."], [], {}) {
  Err(SdkError.Invalid {message}) => assert message == "x86-64 loader cannot execute on aarch64-unknown-linux-musl"
  else => assert false, "unsupported loader host was not refused"
}
"""
  let _ = run_sdk_case(ctx, "sdk-unsupported-host", body, arm)?
}

test refuses_corrupt_sdk_before_execution { |ctx|
  let host = targets.native_target()?
  if host.triple == "x86_64-unknown-linux-musl" {
    let dir = test.temp_dir(ctx, name: "sdk-corrupt")?
    let archive = fp"{dir}/corrupt"
    archive.write("not the SDK")?
    let closure = sdk.Closure(sdk: archive, loader: archive, llvm: archive)
    let output = fp"{dir}/program"
    assert sdk.compile_static(closure, p"missing.c", output, []) is Err(sdk.SdkError.Invalid {message: _})
    assert !output.exists()?
  }
}

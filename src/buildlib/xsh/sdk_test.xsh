use locks
use sdk
use sdk_sources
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
  if targets.linux_details(host) == null { return }
  let dir = test.temp_dir(ctx, name: "sdk-musl")?
  let loader = r"""#!/bin/sh
printf '%s|%s|%s|%s|%s|%s' "$PATH" "$FORGE_NO_LLVM_FALLBACK" "$1" "$2" "$4" "${HOME-unset}"
exit 7
"""
  (dir / "loader").write(loader, mode: 0o755)?
  let lock = locks.decode_sources(p"sdk_sources.xsh", sdk_sources.LOCK)?
  let loaders = [item for item in lock.inputs if item.role == "loader" and item.target == host.triple]
  let pinned = loaders[0].extra.get("loader_sha256")?.require(Str)?
  let fixture = (ctx.core_dir / "sdk.xsh").read_text()?
  let pins = (ctx.core_dir / "sdk_sources.xsh").read_text()?
  assert pins.split(pinned).len() == 2
  (dir / "sdk_sources.xsh").write(pins.replace(pinned, with: hash.sha256(bytes.from_text(loader)).hex()))?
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
  let mac = source.replace(native, with: "  target_for_host(\"Darwin\", \"arm64\")")
  let body = r"""
let missing = p"missing"
assert acquire(missing) is Err(SdkError.Invalid {message: _})
assert !missing.exists()?
let closure = Closure(sdk: missing, loader: missing, llvm: missing)
match compile_static(closure, missing, missing, []) {
  Err(SdkError.Invalid {message}) => assert message == "no Linux SDK for aarch64-apple-darwin"
  else => assert false, "unsupported host was not refused"
}
match capture_musl(missing, missing, [p"."], [], {}) {
  Err(SdkError.Invalid {message}) => assert message == "no Linux SDK for aarch64-apple-darwin"
  else => assert false, "unsupported loader host was not refused"
}
"""
  let _ = run_sdk_case(ctx, "sdk-unsupported-host", body, mac)?
}

test selects_only_complete_matching_sdk_inputs { |ctx|
  let source = (ctx.core_dir / "targets.xsh").read_text()?
  let body = r"""
let host = targets.target_for_host("Linux", "x86_64")?
let selected = pins(host, sdk_sources.LOCK)?
assert selected.sdk.name == "laputa-sdk-x86_64-linux-musl.tar.gz"
assert selected.loader.target == host.triple and selected.llvm.target == host.triple
let arm = pins(targets.target_for_host("Linux", "aarch64")?, sdk_sources.LOCK)?
assert arm.sdk.name == "laputa-sdk-aarch64-linux-musl.tar.gz"
assert arm.sdk.sha256 != selected.sdk.sha256 and arm.loader_sha256 != selected.loader_sha256
assert arm.llvm.name == "clang+llvm-23.1.5-aarch64-linux-musl.tar.xz"
let other = sdk_sources.LOCK.replace("x86_64-unknown-linux-musl", with: "aarch64-unknown-linux-musl")
assert pins(host, other) is Err(SdkError.Invalid {message: _})
let mismatch = sdk_sources.LOCK.replace("\"role\": \"loader\"", with: "\"role\": \"sdk\"")
assert pins(host, mismatch) is Err(SdkError.Invalid {message: _})
assert pins(host, sdk_sources.LOCK.replace("laputa-loader-x86_64-linux-musl.tar.gz", with: "../loader")) is Err(_)
assert pins(host, sdk_sources.LOCK.replace("loader_sha256", with: "unverified")) is Err(_)
assert pins(host, sdk_sources.LOCK.replace(selected.loader_sha256, with: "invalid")) is Err(SdkError.Invalid {message: _})
let renamed = sdk_sources.LOCK.replace("\"role\": \"llvm\"", with: "\"role\": \"loader\"")
assert pins(host, renamed) is Err(SdkError.Invalid {message: _})
"""
  let _ = run_sdk_case(ctx, "sdk-target", body, source)?
}

test refuses_corrupt_sdk_before_execution { |ctx|
  let host = targets.native_target()?
  if targets.linux_details(host) != null {
    let dir = test.temp_dir(ctx, name: "sdk-corrupt")?
    let archive = fp"{dir}/corrupt"
    archive.write("not the SDK")?
    let closure = sdk.Closure(sdk: archive, loader: archive, llvm: archive)
    let output = fp"{dir}/program"
    assert sdk.compile_static(closure, p"missing.c", output, []) is Err(sdk.SdkError.Invalid {message: _})
    assert !output.exists()?
  }
}

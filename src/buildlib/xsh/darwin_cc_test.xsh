use darwin_cc

const DIGEST = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

proc fixture(dir: Path) -> Result[Path, Error] {
  dir.mkdir(parents: true)?
  let assets = {
    "aarch64-apple-darwin": {name: "zig-0.17.1-aarch64-apple-darwin.tar.xz", size: 1, sha256: DIGEST},
    "aarch64-unknown-linux-musl": {name: "zig-0.17.1-aarch64-unknown-linux-musl.tar.xz", size: 1, sha256: DIGEST},
    "x86_64-unknown-linux-musl": {name: "zig-0.17.1-x86_64-unknown-linux-musl.tar.xz", size: 1, sha256: DIGEST},
  }
  let lock = dir / "tools.lock.json"
  json.write(lock, {schema: 1, tools: {zig: {repository: "laputa-systems/zig-build", product: "zig", tag: "fixture", version: "0.17.1", assets}}})?
  let zig = dir / f"cache/zig/{DIGEST}/bin/zig"
  zig.parent().mkdir(parents: true)?
  zig.write("#!/bin/sh\nexit 0\n")?
  zig.chmod(0o755)?
  Ok(lock)
}

proc stub(dir: Path) -> Result[Path, Error] {
  let sdk = dir / "sdk's stubs"
  (sdk / "usr/lib").mkdir(parents: true)?
  (sdk / "usr/lib/libSystem.tbd").write("stub")?
  Ok(sdk)
}

test prints_complete_settings_and_shell_quotes_values { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-cc")?
  let lock = fixture(dir)?
  let sdk = stub(dir)?
  let settings = darwin_cc.environment(lock, dir / "cache", sdk)?
  let zig = (dir / f"cache/zig/{DIGEST}/bin/zig").resolve()?.display()
  assert settings.get("CC_aarch64_apple_darwin")? == f"{zig} cc"
  assert settings.get("CXX_aarch64_apple_darwin")? == f"{zig} c++"
  assert settings.get("CFLAGS_aarch64_apple_darwin")? == "-target aarch64-macos.11.0 -mmacosx-version-min=11.0 -fno-sanitize=undefined"
  assert settings.get("CXXFLAGS_aarch64_apple_darwin")? == settings.get("CFLAGS_aarch64_apple_darwin")?
  assert settings.get("AR_aarch64_apple_darwin")? == f"{zig} ar"
  assert settings.get("RANLIB_aarch64_apple_darwin")? == f"{zig} ranlib"
  assert settings.get("SDKROOT")? == sdk.resolve()?.display()
  assert settings.get("MACOSX_DEPLOYMENT_TARGET")? == "11.0"
  assert darwin_cc.shell_quote("a'b c") == "'a'\\''b c'"
  let repo = fs.gitroot()?
  let output = dir / "exports"
  let errors = dir / "errors"
  let status = env ({XSH_MODULE_PATH: (repo / "src/buildlib/xsh").display()}) {
    let handle = spawn process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), (repo / "scripts/darwin_cc.xsh").display(), "--", lock.display(), (dir / "cache").display(), sdk.display()], stdout: output, stderr: errors, stdin: p"/dev/null")?
    wait handle?
  }?
  assert status.success, errors.read_text()?
  let lines = output.read_text()?.lines()
  assert lines.len() == 8
  assert f"export SDKROOT={darwin_cc.shell_quote(sdk.resolve()?.display())}" in lines
  assert "export MACOSX_DEPLOYMENT_TARGET='11.0'" in lines
}

test refuses_missing_or_misleading_inputs { |ctx|
  let dir = test.temp_dir(ctx, name: "darwin-cc-errors")?
  let lock = fixture(dir)?
  let sdk = stub(dir)?
  assert darwin_cc.environment(lock, dir / "missing", sdk) is Err(_)
  assert darwin_cc.environment(lock, dir / "cache", dir) is Err(_)
  let wrong = dir / "iPhoneOS.platform"
  let _ = stub(wrong)?
  assert darwin_cc.environment(lock, dir / "cache", wrong / "sdk's stubs") is Err(_)
  let spaced = dir / "space in cache"
  let _ = fixture(spaced)?
  assert darwin_cc.environment(spaced / "tools.lock.json", spaced / "cache", sdk) is Err(_)
}

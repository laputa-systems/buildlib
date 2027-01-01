use locks
use sdk
use sdk_sources
use targets

proc run_sdk_case_in(ctx: TestContext, dir: Path, body: Str, target_source: Str) -> Result[Status, Error] {
  let module = (ctx.core_dir / "sdk.xsh").read_text()?
  (dir / "case.xsh").write(module + "\n" + body)?
  (dir / "targets.xsh").write(target_source)?
  let command = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), (dir / "case.xsh").display()],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let result = process.capture(command)?
  assert result.status.ok, result.stderr.utf8()?
  Ok(result.status)
}

proc run_sdk_case(ctx: TestContext, name: Str, body: Str, target_source: Str) -> Result[Status, Error] {
  run_sdk_case_in(ctx, test.temp_dir(ctx, name:)?, body, target_source)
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
match materialize(closure, p"installed") {
  Err(SdkError.Invalid {message}) => assert message == "no Linux SDK for aarch64-apple-darwin"
  else => assert false, "unsupported materialization host was not refused"
}
assert !p"installed".exists()?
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

test materializes_verified_closure_and_preserves_compile_contract { |ctx|
  let host = targets.native_target()?
  if targets.linux_details(host) == null { return }
  let dir = test.temp_dir(ctx, name: "sdk-materialize")?
  let inputs = locks.decode_sources(p"sdk_sources.xsh", sdk_sources.LOCK)?
  let selected = [item for item in inputs.inputs if item.target == host.triple]
  assert selected.len() == 3
  let sdk_tree = dir / "sdk-tree"
  (sdk_tree / "usr/include").mkdir(parents: true)?
  (sdk_tree / "usr/include/fixture.h").write("sdk input")?
  let loader_tree = dir / "loader-tree"
  loader_tree.mkdir()?
  let loader_text = "#!/bin/sh\nexec \"$@\"\n"
  let loader_file = loader_tree / f"ld-musl-{host.machine}.so.1"
  loader_file.write(loader_text, mode: 0o755)?
  let llvm_input = [item for item in selected if item.role == "llvm"][0]
  let llvm_tree = dir / "llvm-tree"
  let llvm_name = llvm_input.name.replace(".tar.xz", with: "")
  let bin = llvm_tree / llvm_name / "bin"
  bin.mkdir(parents: true)?
  let tool = "if [ \"$1\" = \"--fail\" ]; then exit 7; fi\nwhile [ \"$1\" != \"-o\" ]; do shift; done\nprintf output > \"$2\"\n"
  (bin / "clang-23").write("#!/bin/sh\nprintf '%s\\n' \"$@\" > compiler.args\n" + tool, mode: 0o755)?
  (bin / "ld.lld").write("#!/bin/sh\nprintf '%s\\n' \"$@\" > linker.args\n" + tool, mode: 0o755)?
  let archives = [dir / "sdk.tar.gz", dir / "loader.tar.gz", dir / "llvm.tar.xz"]
  archive.create(dest: archives[0], root: sdk_tree, entries: [p"."], format: .Tar, compression: .Gzip)?
  archive.create(dest: archives[1], root: loader_tree, entries: [p"."], format: .Tar, compression: .Gzip)?
  archive.create(dest: archives[2], root: llvm_tree, entries: [p"."], format: .Tar, compression: .Xz)?
  var lock_text = sdk_sources.LOCK
  for i in range(3) {
    let item = [item for item in selected if item.role == ["sdk", "loader", "llvm"][i]][0]
    assert item.size != null
    lock_text = lock_text.replace(item.sha256, with: hash.sha256(archives[i])?.hex())
    lock_text = lock_text.replace(f"\"size\": {item.size}", with: f"\"size\": {archives[i].metadata()?.size}")
  }
  let loader_input = [item for item in selected if item.role == "loader"][0]
  let loader_pin = loader_input.extra.get("loader_sha256")?.require(Str)?
  lock_text = lock_text.replace(loader_pin, with: hash.sha256(bytes.from_text(loader_text)).hex())
  (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Test-only closure.\nexport const LOCK = " + json.encode(lock_text)? + "\n")?
  let body = r"""
let spec = Closure(sdk: p"sdk.tar.gz", loader: p"loader.tar.gz", llvm: p"llvm.tar.xz")
let copies = p"copies"
copies.mkdir()?
let selected = native_pins()?
let saved = snapshot(spec.sdk, selected.sdk, copies)?
let original_archive = spec.sdk.read_bytes()?
spec.sdk.write("cache entry replaced")?
assert saved.read_bytes()? == original_archive
safe_extract.extract(saved, p"snapshot-root")?
assert p"snapshot-root/usr/include/fixture.h".read_text()? == "sdk input"
spec.sdk.write(original_archive)?
let installed = materialize(spec, p"installed")?
assert installed.sdk == path.absolute(p"installed/sdk")?
assert installed.loader == path.absolute(fp"installed/loader/ld-musl-{targets.native_target()?.machine}.so.1")?
assert (installed.sdk / "usr/include/fixture.h").read_text()? == "sdk input"
assert installed.llvm.is_dir()?
assert (installed.llvm / "bin/clang-23").is_file()?
p"sdk-link".symlink(to: p"sdk.tar.gz")?
let linked = materialize(Closure(sdk: p"sdk-link", loader: spec.loader, llvm: spec.llvm), p"linked")?
assert (linked.sdk / "usr/include/fixture.h").read_text()? == "sdk input"
assert materialize(spec, p"installed") is Err(SdkError.Invalid {message: _})
assert (installed.sdk / "usr/include/fixture.h").read_text()? == "sdk input"
p"empty".mkdir()?
assert materialize(spec, p"empty") is Err(_)
let contents = fs.children(p"empty")? |> collect()
assert contents.is_empty()
p"link".symlink(to: p"missing")?
assert materialize(spec, p"link") is Err(_)
assert p"link".is_symlink()?
p"source.c".write("ignored")?
compile_static(spec, p"source.c", p"output", [])?
assert p"output".read_text()? == "output"
let compiler_args = p"compiler.args".read_text()?
assert f"--target={targets.native_target()?.machine}-linux-musl\n" in compiler_args
assert "-nostdinc\n" in compiler_args and "-fPIE\n" in compiler_args and "-c\n" in compiler_args
let linker_args = p"linker.args".read_text()?
assert "-static\n-pie\n--no-dynamic-linker\n-z\nrelro\n-z\nnow\n" in linker_args
assert "rcrt1.o\n" in linker_args and "libc.a\n" in linker_args and "crtn.o\n" in linker_args
assert compile_static(spec, p"source.c", p"output", ["--fail"]) is Err(_)
assert p"output".read_text()? == "output"
p"bad-archive".write("corrupt")?
let refused = p"wrong-size"
refused.mkdir()?
assert snapshot(p"bad-archive", selected.sdk, refused) is Err(SdkError.Invalid {message: _})
assert (fs.children(refused)? |> collect()).is_empty()
for broken in [Closure(sdk: p"bad-archive", loader: spec.loader, llvm: spec.llvm), Closure(sdk: spec.sdk, loader: p"bad-archive", llvm: spec.llvm), Closure(sdk: spec.sdk, loader: spec.loader, llvm: p"bad-archive")] {
  assert materialize(broken, p"rejected") is Err(_)
  assert !p"rejected".exists()?
  assert compile_static(broken, p"source.c", p"output", []) is Err(_)
  assert p"output".read_text()? == "output"
}
let sources = [spec.sdk, spec.loader, spec.llvm]
for i in range(sources.len()) {
  let original = sources[i].read_bytes()?
  p"wrong-hash".write(bytes.concat([b"x", original[1..]]))?
  let broken = if i == 0 { Closure(sdk: p"wrong-hash", loader: spec.loader, llvm: spec.llvm) } else if i == 1 {
    Closure(sdk: spec.sdk, loader: p"wrong-hash", llvm: spec.llvm)
  } else { Closure(sdk: spec.sdk, loader: spec.loader, llvm: p"wrong-hash") }
  assert materialize(broken, p"rejected") is Err(SdkError.Invalid {message: _})
  assert !p"rejected".exists()?
}
"""
  let target_source = (ctx.core_dir / "targets.xsh").read_text()?
  let _ = run_sdk_case_in(ctx, dir, body, target_source)?
  let real_loader_digest = hash.sha256(bytes.from_text(loader_text)).hex()
  let wrong_loader_digest = hash.sha256(bytes.from_text("wrong loader")).hex()
  let wrong_lock = lock_text.replace(real_loader_digest, with: wrong_loader_digest)
  (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Test-only closure.\nexport const LOCK = " + json.encode(wrong_lock)? + "\n")?
  let mismatch = r"""
let spec = Closure(sdk: p"sdk.tar.gz", loader: p"loader.tar.gz", llvm: p"llvm.tar.xz")
assert materialize(spec, p"bad-loader-output") is Err(SdkError.Invalid {message: _})
assert !p"bad-loader-output".exists()?
assert compile_static(spec, p"source.c", p"output", []) is Err(SdkError.Invalid {message: _})
assert p"output".read_text()? == "output"
"""
  let _ = run_sdk_case_in(ctx, dir, mismatch, target_source)?
  let linked_tree = dir / "linked-loader-tree"
  linked_tree.mkdir()?
  (linked_tree / "real-loader").write(loader_text, mode: 0o755)?
  (linked_tree / f"ld-musl-{host.machine}.so.1").symlink(to: p"real-loader")?
  let linked_archive = dir / "linked-loader.tar.gz"
  archive.create(dest: linked_archive, root: linked_tree, entries: [p"."], format: .Tar, compression: .Gzip)?
  var linked_lock = lock_text.replace(hash.sha256(archives[1])?.hex(), with: hash.sha256(linked_archive)?.hex())
  linked_lock = linked_lock.replace(f"\"size\": {archives[1].metadata()?.size}", with: f"\"size\": {linked_archive.metadata()?.size}")
  (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Test-only closure.\nexport const LOCK = " + json.encode(linked_lock)? + "\n")?
  let linked_loader = r"""
let spec = Closure(sdk: p"sdk.tar.gz", loader: p"linked-loader.tar.gz", llvm: p"llvm.tar.xz")
assert materialize(spec, p"linked-loader-output") is Err(SdkError.Invalid {message: _})
assert !p"linked-loader-output".exists()?
"""
  let _ = run_sdk_case_in(ctx, dir, linked_loader, target_source)?
  let other_tree = dir / "wrong-llvm-tree"
  other_tree.mkdir()?
  (other_tree / "not-the-compiler").write("missing compiler root")?
  let wrong_archive = dir / "wrong-llvm.tar.xz"
  archive.create(dest: wrong_archive, root: other_tree, entries: [p"."], format: .Tar, compression: .Xz)?
  var wrong_llvm_lock = lock_text.replace(hash.sha256(archives[2])?.hex(), with: hash.sha256(wrong_archive)?.hex())
  wrong_llvm_lock = wrong_llvm_lock.replace(f"\"size\": {archives[2].metadata()?.size}", with: f"\"size\": {wrong_archive.metadata()?.size}")
  (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Test-only closure.\nexport const LOCK = " + json.encode(wrong_llvm_lock)? + "\n")?
  let missing_llvm = r"""
let spec = Closure(sdk: p"sdk.tar.gz", loader: p"loader.tar.gz", llvm: p"wrong-llvm.tar.xz")
assert materialize(spec, p"wrong-llvm-output") is Err(_)
assert !p"wrong-llvm-output".exists()?
"""
  let _ = run_sdk_case_in(ctx, dir, missing_llvm, target_source)?
}

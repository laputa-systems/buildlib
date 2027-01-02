use binaries
use crabc
use locks
use targets

const X86 = "x86_64-unknown-linux-musl"
const ARM = "aarch64-unknown-linux-musl"

proc fixture(dir: Path, triple: Str, linkage: crabc.Linkage, changed = "") -> Result[locks.SourcesLock, Error] {
  let stem = f"crabc-{linkage}-{triple}"
  let tree = dir / "tree"
  let root = if linkage == crabc.Static { tree / stem / "sysroot" } else { tree }
  let arch = if triple == ARM { "aarch64" } else { "x86-64" }
  let format = f"crabc-{arch}-owned-{linkage}-sysroot-v1"
  let names = if linkage == crabc.Static { ["usr/lib/libc.a", "usr/lib/rcrt1.o"] } else {
    ["usr/lib/libc.so", "usr/lib/Scrt1.o", "usr/lib/crabc-dynamic-attach.o", f"lib/ld-crabc-{triple.split("-")[0]}.so.1"]
  }
  var files: Map[Str] = {}
  for name in [@names, "usr/lib/crti.o", "usr/lib/crtn.o", "usr/lib/libcrabc-builtins.a"] {
    let path = root / name
    path.parent().mkdir(parents: true)?
    path.write(if name == "lib/ld-crabc-aarch64.so.1" and changed != "split" { "usr/lib/libc.so" } else { name })?
    files[name] = hash.sha256(path)?.hex()
    if changed == name { path.write("different")? }
    if changed == "alias" and name == "lib/ld-crabc-aarch64.so.1" {
      path.unlink()?
      path.symlink(to: p"../usr/lib/libc.so")?
    }
  }
  let manifest = root / "share/crabc/manifest.json"
  manifest.parent().mkdir(parents: true)?
  let target = if changed == "target" { ARM } else { triple }
  if linkage == crabc.Static {
    json.write(manifest, {format, target, installed: {files}})?
  } else {
    json.write(manifest, {format, target, files})?
  }
  let name = f"{stem}.tar.xz"
  let file = dir / name
  archive.create(dest: file, root: tree, entries: [p"."], format: .Tar, compression: .Xz)?
  let item = locks.Input(name:, version: "test", sha256: hash.sha256(file)?.hex(), urls: [], size: file.metadata()?.size,
                         target: triple, role: null, license: null, purpose: null, extra: {})
  Ok(locks.SourcesLock(path: dir / "sources.lock.json", inputs: [item]))
}

const STATIC: crabc.LinkInputs = {sysroot: p"/crabc/sysroot", unwinder: p"/crabc/unwind/libcrabc-unwind.a", interpreter: null}

const XLD_REVISION = "0123456789abcdef0123456789abcdef01234567"

# A stand-in xld source entry: copies the prepared image to `-o` and traces every input that follows it.
const FAKE_XLD = """let image = env.get("IMAGE")?
var output = ""
var index = 0
while index < args.len() {
  if args[index] == "-o" and index + 1 < args.len() {
    output = args[index + 1]
    index += 2
    break
  }
  index += 1
}
if output == "" { error.fail("xld fixture: missing -o")? }
let _ = fs.copy_file(Path(image), Path(output))?
while index < args.len() {
  let input = args[index]
  if input.ends_with("libc.a") { print f"trace: {input}(io.o)" } else { print f"trace: {input}" }
  index += 1
}
"""

proc xld_archive(dir: Path, layout: Bool = true) -> Result[locks.Input, Error] {
  let tree = dir / "xld-tree"
  let entry = if layout { tree / "src/main.xsh" } else { tree / "src/other.xsh" }
  entry.parent().mkdir(parents: true)?
  entry.write(FAKE_XLD)?
  let name = "xld-src.tar.xz"
  let file = dir / name
  archive.create(dest: file, root: tree, entries: [p"."], format: .Tar, compression: .Xz)?
  Ok(locks.Input(name:, version: XLD_REVISION, sha256: hash.sha256(file)?.hex(), urls: [], size: file.metadata()?.size,
                 target: null, role: null, license: null, purpose: null, extra: {}))
}

proc xld_lock(dir: Path, item: locks.Input) -> Result[locks.SourcesLock, Error] {
  Ok(locks.SourcesLock(path: dir / "sources.lock.json", inputs: [item]))
}

pure linked(arguments: List[Str]) -> Result[crabc.Link, Error] {
  crabc.plan_link(STATIC, ["-static-pie", "-o", "/build/app", @arguments])
}

test links_crabc_in_place_of_the_host_runtime {
  let link = linked([
    "-m64", "-B/toolchain/gcc-ld", "-fuse-ld=mold", "/build/main.o", "/build/libdep.rlib", "/rust/libcompiler_builtins-0a1b.rlib",
    "-Wl,-Bstatic", "-lgcc_eh", "-lgcc", "-lc", "-L", "/build/native", "-lsqlite3", "-Wl,--gc-sections",
    "-Wl,--strip-all", "-mfix-cortex-a53-843419", "-nodefaultlibs",
  ])?
  assert link.output == p"/build/app"
  let lib = "/crabc/sysroot/usr/lib"
  let output = [index for index in range(link.arguments.len()) if link.arguments[index] == "-o"][0]
  assert link.arguments[output..] == [
    "-o", "/build/app", "--strip-all", "--fix-cortex-a53-843419", f"{lib}/rcrt1.o", f"{lib}/crti.o",
    "/build/main.o", "/build/libdep.rlib", "-L/build/native", "-lsqlite3", "/crabc/unwind/libcrabc-unwind.a",
    f"{lib}/libc.a", f"{lib}/libcrabc-builtins.a", f"{lib}/crtn.o",
  ]
  assert "/crabc/unwind/libcrabc-unwind.a" not in linked(["/build/main.o"])?.arguments
}

test refuses_links_crabc_does_not_qualify {
  for arguments in [["-shared"], ["@/build/response"], ["-Wl,-T,script.ld"], ["/build/notes.txt"], ["-L"], ["-o"]] {
    assert linked(arguments) is Err(_)
  }
  let shared: crabc.LinkInputs = {...STATIC, interpreter: "/lib/ld-crabc-x86_64.so.1"}
  let rest = ["-o", "/build/app", "/build/main.o"]
  assert crabc.plan_link(STATIC, ["-static-pie", "/build/main.o"]) is Err(_)
  assert crabc.plan_link(STATIC, rest) is Err(_) and crabc.plan_link(shared, rest) is Err(_)
  assert crabc.plan_link(STATIC, ["-pie", @rest]) is Err(_) and crabc.plan_link(shared, ["-static-pie", @rest]) is Err(_)
}

test shares_libc_through_the_crabc_loader {
  let target = targets.target_for_triple(X86)?
  let static: crabc.Provider = {root: p"/static/sysroot", target, linkage: crabc.Static, libc_sha256: ""}
  let runtime: crabc.Provider = {root: p"/shared", target, linkage: crabc.Dynamic, libc_sha256: ""}
  let inputs = crabc.link_inputs(static, runtime)?
  let link = crabc.plan_link(inputs, ["-pie", "-o", "/build/app", "/build/main.o", "-lgcc_s", "-lc"])?
  let lib = "/shared/usr/lib"
  assert link.arguments[..5] == ["-pie", "--dynamic-linker", "/lib/ld-crabc-x86_64.so.1", "-z", "dynamic-undefined-weak"]
  let output = [index for index in range(link.arguments.len()) if link.arguments[index] == "-o"][0]
  assert link.arguments[output..] == [
    "-o", "/build/app", f"{lib}/Scrt1.o", f"{lib}/crabc-dynamic-attach.o", f"{lib}/crti.o", "/build/main.o",
    "/static/unwind/libcrabc-unwind.a", f"{lib}/libcrabc-builtins.a", f"{lib}/libc.so", f"{lib}/crtn.o",
  ]
  let arm = targets.target_for_triple(ARM)?
  let arm_inputs = crabc.link_inputs({...static, target: arm}, {...runtime, target: arm})?
  let arm_link = crabc.plan_link(arm_inputs, ["-pie", "-o", "/build/app", "/build/main.o"])?
  assert "/lib/ld-crabc-aarch64.so.1" in arm_link.arguments and f"{lib}/Scrt1.o" in arm_link.arguments
  assert f"{lib}/crabc-dynamic-attach.o" not in arm_link.arguments
  assert crabc.link_inputs(static, {...runtime, target: arm}) is Err(_)
  assert crabc.link_inputs(runtime) is Err(_) and crabc.link_inputs(static, static) is Err(_)
}

test keeps_host_programs_off_the_crabc_linker { |ctx|
  let provider: crabc.Provider = {root: p"/crabc/sysroot", target: targets.target_for_triple(ARM)?, linkage: crabc.Static, libc_sha256: ""}
  let settings = crabc.cargo_environment(provider, p"/crabc/linker", "clang", "-C target-cpu=native")?
  assert settings.get("CARGO_HOST_LINKER")? == "clang" and settings.get("CARGO_TARGET_APPLIES_TO_HOST")? == "false"
  assert settings.get("CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER")? == "/crabc/linker"
  let flags = settings.get("CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS")?
  assert flags.starts_with("-C target-cpu=native ") and flags.ends_with(" -C link-arg=-static-pie")
  let intel = crabc.cargo_environment({...provider, target: targets.target_for_triple(X86)?}, p"/crabc/linker", "cc", "")?
  assert "-static-pie" not in intel.get("CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS")?
  assert "target-feature=+crt-static" in flags
  let c = crabc.c_environment(provider, "clang", "-DX")
  assert c.get("CC_aarch64_unknown_linux_musl")? == "clang"
  assert c.get("CFLAGS_aarch64_unknown_linux_musl")? == "--sysroot=/crabc/sysroot -DX"
  let shared = crabc.cargo_environment({...provider, linkage: crabc.Dynamic}, p"/crabc/linker", "cc", "")?
  assert shared.get("CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS")?.ends_with("target-feature=-crt-static -C link-self-contained=no")
}

test verifies_released_layouts_and_refuses_reuse { |ctx|
  let dir = test.temp_dir(ctx, name: "static")?
  let lock = fixture(dir, X86, crabc.Static)?
  let dest = dir / "product"
  let provider = crabc.acquire(lock, X86, crabc.Static, dir, dest)?
  assert provider.root == dest / f"crabc-static-{X86}/sysroot"
  assert provider.target == targets.target_for_triple(X86)?
  assert provider.libc_sha256 == b"usr/lib/libc.a".sha256().hex()
  assert crabc.acquire(lock, X86, crabc.Static, dir, dest) is Err(_)
  let dynamic = test.temp_dir(ctx, name: "dynamic")?
  let shared = fixture(dynamic, ARM, crabc.Dynamic)?
  let runtime = crabc.acquire(shared, ARM, crabc.Dynamic, dynamic, dynamic / "runtime")?
  assert runtime.root == dynamic / "runtime" and runtime.libc_sha256 == b"usr/lib/libc.so".sha256().hex()
  let libc = fs.stat(runtime.root / "usr/lib/libc.so", follow_symlinks: false)?
  let loader = fs.stat(runtime.root / "lib/ld-crabc-aarch64.so.1", follow_symlinks: false)?
  assert loader.kind == "file" and libc.dev == loader.dev and libc.ino == loader.ino
}

test rejects_split_arm_loader_before_publication { |ctx|
  for changed in ["split", "alias", "lib/ld-crabc-aarch64.so.1"] {
    let dir = test.temp_dir(ctx, name: Path(changed).name())?
    let lock = fixture(dir, ARM, crabc.Dynamic, changed)?
    assert crabc.acquire(lock, ARM, crabc.Dynamic, dir, dir / "product") is Err(_)
    assert !(dir / "product").exists()?
  }
}

test acquires_pinned_xld_source_and_refuses_unpinned_inputs { |ctx|
  let dir = test.temp_dir(ctx, name: "xld")?
  let item = xld_archive(dir)?
  let lock = xld_lock(dir, item)?
  let dest = dir / "product"
  let provider = crabc.acquire_xld(lock, item.name, dir, dest)?
  assert provider.root == dest and provider.revision == XLD_REVISION and provider.source_sha256 == item.sha256
  assert fs.stat(dest / "src/main.xsh", follow_symlinks: false)?.kind == "file"
  assert crabc.acquire_xld(lock, item.name, dir, dest) is Err(_)
  for invalid in [{...item, version: "main"}, {...item, size: null}, {...item, target: X86},
                  {...item, sha256: "0".repeat(64)?}] {
    let refused = dir / "refused"
    let invalid_lock = xld_lock(dir, invalid)?
    assert crabc.acquire_xld(invalid_lock, item.name, dir, refused) is Err(_)
    assert !refused.exists()?
  }
  let missing = locks.SourcesLock(path: dir / "sources.lock.json", inputs: [])
  assert crabc.acquire_xld(missing, item.name, dir, dir / "missing") is Err(_)
  let absent = test.temp_dir(ctx, name: "xld absent")?
  let absent_lock = xld_lock(absent, item)?
  assert crabc.acquire_xld(absent_lock, item.name, absent, absent / "product") is Err(_)
  assert !(absent / "product").exists()?
  let layout_dir = test.temp_dir(ctx, name: "xld layout")?
  let layout = xld_archive(layout_dir, layout: false)?
  let layout_lock = xld_lock(layout_dir, layout)?
  assert crabc.acquire_xld(layout_lock, layout.name, layout_dir, layout_dir / "product") is Err(_)
  assert !(layout_dir / "product").exists()?
}

test refuses_mixed_inputs_before_extraction { |ctx|
  let dir = test.temp_dir(ctx, name: "lock")?
  let lock = fixture(dir, X86, crabc.Static)?
  let dest = dir / "product"
  let wrong = {...lock.inputs[0], target: ARM}
  assert crabc.acquire({...lock, inputs: [wrong]}, X86, crabc.Static, dir, dest) is Err(_)
  assert crabc.acquire(lock, X86, crabc.Dynamic, dir, dest) is Err(_)
  assert crabc.acquire(lock, "aarch64-apple-darwin", crabc.Static, dir, dest) is Err(targets.TargetError.Unsupported)
  assert !dest.exists()?
}

test rejects_provider_mismatch_inside_valid_archives { |ctx|
  for changed in ["target", "usr/lib/rcrt1.o", "usr/lib/libc.a"] {
    let dir = test.temp_dir(ctx, name: Path(changed).name())?
    let lock = fixture(dir, X86, crabc.Static, changed)?
    assert crabc.acquire(lock, X86, crabc.Static, dir, dir / "product") is Err(_)
    assert !(dir / "product").exists()?
  }
}

test static_link_requires_matching_output_and_owned_inputs { |ctx|
  let dir = test.temp_dir(ctx, name: "cargo")?
  let lock = fixture(dir, X86, crabc.Static)?
  let provider = crabc.acquire(lock, X86, crabc.Static, dir, dir / "provider")?
  let lib = provider.root / "usr/lib"
  let build = dir / "target"
  build.mkdir()
  let exe = build / "app"
  let trace = build / "app.crabc-link-trace"
  let shipped = dir / "shipped"
  let data = binaries.elf_image(interp: null, flags_1: 134217728)?
  exe.write(data)
  shipped.write(data)
  let start = f"trace: {lib}/rcrt1.o\ntrace: {lib}/crti.o\ntrace: {build}/app.o\n"
  let member = f"trace: {lib}/libc.a(io.o)\n"
  let end = f"trace: {lib}/crtn.o\n"
  let good = start + member + end
  for bad in [start + end, member + end, good + "trace: /usr/lib/libc.a(io.o)\n",
              good + f"wrong: {build}/app.o\n",
              good + f"trace: {build}/../other.o\n", good + f"trace: {build}/libc.a(io.o)\n",
              good + f"trace: {crabc.products(build)}/other/usr/lib/Scrt1.o\n"] {
    trace.write(bad)
    assert crabc.static_link(provider, build, shipped) is Err(_)
  }
  trace.write(good)
  let verified = crabc.static_link(provider, build, shipped)?
  assert verified.libc_members == 1 and verified.libc_sha256 == provider.libc_sha256
  assert verified.binary_sha256 == data.sha256().hex() and verified.trace_sha256 == bytes.from_text(good).sha256().hex()
  assert crabc.static_link({...provider, linkage: crabc.Dynamic}, build, shipped) is Err(_)
  for invalid in [binaries.elf_image()?, binaries.elf_image(interp: null, flags_1: 134217728, relro: false)?,
                  binaries.elf_image(interp: null, flags_1: 134217728, needed: ["libc.so"])?,
                  binaries.elf_image(interp: null, flags_1: 134217728, comment: "mold 3.1.0\u{0}GCC: (Alpine 15.2.0) 15.2.0")?] {
    exe.write(invalid)
    shipped.write(invalid)
    assert crabc.static_link(provider, build, shipped) is Err(_)
  }
  shipped.write(data)
  exe.write("changed")
  assert crabc.static_link(provider, build, shipped) is Err(_)
  exe.write(data)
  (build / "second").write(data)
  (build / "second.crabc-link-trace").write(good)
  assert crabc.static_link(provider, build, shipped) is Err(_)
  (build / "second").unlink()
  (lib / "libc.a").write("other")
  assert crabc.static_link(provider, build, shipped) is Err(_)
}

test static_link_records_the_opt_in_linker_identity { |ctx|
  let dir = test.temp_dir(ctx, name: "linker trace")?
  let provider = crabc.acquire(fixture(dir, X86, crabc.Static)?, X86, crabc.Static, dir, dir / "provider")?
  let lib = provider.root / "usr/lib"
  let build = dir / "target"
  build.mkdir()
  let exe = build / "app"
  let trace = build / "app.crabc-link-trace"
  exe.write(binaries.elf_image(interp: null, flags_1: 134217728)?)
  let identity = crabc.LinkerIdentity(name: "xld", revision: XLD_REVISION, sha256: "a".repeat(64)?, xsh_sha256: "b".repeat(64)?)
  let header = crabc.linker_header(identity)
  assert header == f"linker: xld {XLD_REVISION} sha256={"a".repeat(64)?} xsh={"b".repeat(64)?}"
  let body = f"trace: {lib}/rcrt1.o\ntrace: {lib}/crti.o\ntrace: {build}/app.o\ntrace: {lib}/libc.a(io.o)\ntrace: {lib}/crtn.o\n"
  trace.write(header + "\n" + body)
  let verified = crabc.static_link(provider, build, exe)?
  assert verified.linker?.name == "xld" and verified.linker?.revision == XLD_REVISION
  assert verified.linker?.sha256 == identity.sha256 and verified.linker?.xsh_sha256 == identity.xsh_sha256
  assert verified.trace_sha256 == hash.sha256(trace)?.hex()
  for bad in [f"linker: mold {XLD_REVISION} sha256={"a".repeat(64)?} xsh={"b".repeat(64)?}",
              f"linker: xld main sha256={"a".repeat(64)?} xsh={"b".repeat(64)?}",
              f"linker: xld {XLD_REVISION} sha256=nothex xsh={"b".repeat(64)?}",
              f"linker: xld {XLD_REVISION} sha256={"a".repeat(64)?} xsh=b"] {
    trace.write(bad + "\n" + body)
    assert crabc.static_link(provider, build, exe) is Err(_), bad
  }
  trace.write(body)
  assert crabc.static_link(provider, build, exe)?.linker == null
}

test shared_link_requires_the_crabc_loader_and_owned_inputs { |ctx|
  let dir = test.temp_dir(ctx, name: "shared")?
  let static = crabc.acquire(fixture(dir, ARM, crabc.Static)?, ARM, crabc.Static, dir, dir / "static")?
  let other = test.temp_dir(ctx, name: "runtime")?
  let runtime = crabc.acquire(fixture(other, ARM, crabc.Dynamic)?, ARM, crabc.Dynamic, other, other / "product")?
  let build = dir / "target"
  build.mkdir()
  let exe = build / "app"
  let trace = build / "app.crabc-link-trace"
  let loader = "/lib/ld-crabc-aarch64.so.1"
  let data = binaries.elf_image(machine: 183, interp: loader, needed: ["libc.so"], flags_1: 134217728)?
  exe.write(data)
  let lib = runtime.root / "usr/lib"
  let start = f"{lib}/Scrt1.o\n{lib}/crti.o\n{build}/app.o\n"
  let end = f"{static.root.parent()}/unwind/libcrabc-unwind.a(unwind.o)\n{lib}/libcrabc-builtins.a(udiv.o)\n{lib}/libc.so\n{lib}/crtn.o\n"
  for bad in [end, start, start.replace(f"{lib}/Scrt1.o\n", with: "") + end, start.replace(f"{lib}/crti.o", with: f"{lib}/crabc-dynamic-attach.o\n{lib}/crti.o") + end, start + "/usr/lib/libz.so\n" + end,
              start + f"{crabc.products(build)}/other/usr/lib/rcrt1.o\n" + end, start + "/rust/lib/libstd-1.rlib(std.o)\n" + end] {
    trace.write(bad)
    assert crabc.shared_link(static, runtime, build, exe) is Err(_), bad
  }
  assert crabc.shared_link(static, runtime, build, exe, p"/rust/lib")?.interpreter == loader
  trace.write(start + end)
  let verified = crabc.shared_link(static, runtime, build, exe)?
  assert verified.triple == ARM and verified.libc_sha256 == runtime.libc_sha256
  assert verified.binary_sha256 == data.sha256().hex()
  for image in [binaries.elf_image(machine: 183, interp: "/lib/ld-musl-aarch64.so.1", needed: ["libc.so"], flags_1: 134217728)?,
                binaries.elf_image(machine: 183, interp: loader, needed: ["libc.so", "libz.so.1"], flags_1: 134217728)?,
                binaries.elf_image(machine: 62, interp: loader, needed: ["libc.so"], flags_1: 134217728)?] {
    exe.write(image)
    assert crabc.shared_link(static, runtime, build, exe) is Err(_)
  }
  exe.write(data)
  (lib / "libc.so").write("other")
  assert crabc.shared_link(static, runtime, build, exe) is Err(_)
}

# Stand-ins for the programs the entry runs: Cargo links one object, and either linker copies a prepared image
# and reports the inputs that its arguments name.
const FAKE_CARGO = """#!/bin/sh
[ "$1" = build ] || exit 7
echo "$CC_x86_64_unknown_linux_musl $CFLAGS_x86_64_unknown_linux_musl" > c
case $CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS in
  *=+crt-static*) pie=-static-pie ;;
  *) pie=-pie ;;
esac
"$CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER" "$pie" -o "$CARGO_TARGET_DIR/app" "$CARGO_TARGET_DIR/app.o"
"""
const FAKE_MOLD = """#!/bin/sh
while [ "$1" != -o ]; do shift; done
cp "$IMAGE" "$2"
shift 2
for input; do
  case $input in
    */libc.a) echo "trace: $input(io.o)" ;;
    *) echo "trace: $input" ;;
  esac
done
"""

const FAKE_LLD = """#!/bin/sh
while [ "$1" != -o ]; do shift; done
cp "$IMAGE" "$2"
shift 2
printf '%s\n' "$@"
"""

proc cargo_entry(ctx: TestContext, dir: Path, command: Str, additions: Map[Str] = {}, options: List[Str] = []) -> Result[Status, Error] {
  env ({PATH: f"{dir}:/usr/bin:/bin", IMAGE: (dir / "image").display()}) {
    env (additions) {
      process.run(process.command_argv(ctx.xsh_bin, [
        ctx.xsh_bin.display(), (ctx.core_dir / "crabc_cargo.xsh").display(), "--", "--",
        "--lock", "lock.json", "--target", X86, "--cache", ".", "--binary", "target/app", @options, "--", command,
      ], cwd: dir, stderr: dir / "err"))?
    }?
  }
}

test cargo_entry_links_and_records_a_binary { |ctx|
  let dir = test.temp_dir(ctx, name: "it's")?
  let other = test.temp_dir(ctx, name: "runtime")?
  let runtime = fixture(other, X86, crabc.Dynamic)?.inputs[0]
  json.write(dir / "lock.json", {schema_version: 1, inputs: [{
    name: item.name, version: item.version, sha256: item.sha256, size: item.size, target: X86,
    urls: [f"https://example.invalid/{item.name}"],
  } for item in [@fixture(dir, X86, crabc.Static)?.inputs, runtime]]})?
  (other / runtime.name).copy(to: dir / runtime.name)?
  (dir / "cargo").write(FAKE_CARGO, mode: 0o755)?
  (dir / "mold").write(FAKE_MOLD, mode: 0o755)?
  (dir / "image").write(binaries.elf_image(interp: null, flags_1: 134217728)?)?
  let build = dir / "target"
  let receipt = build / "app.crabc-link.json"
  assert !cargo_entry(ctx, dir, "build", {RUSTFLAGS: "-C opt-level=1"})?.ok and !receipt.exists()?
  assert "RUSTFLAGS" in (dir / "err").read_text()?
  # The second build replaces the first one's sysroot.
  for _ in range(2) {
    assert cargo_entry(ctx, dir, "build")?.ok, (dir / "err").read_text()?
    let recorded = json.read(receipt)?.require(crabc.StaticLink)?
    assert recorded.libc_members == 1 and recorded.libc_sha256 == b"usr/lib/libc.a".sha256().hex()
    assert recorded.binary_sha256 == hash.sha256(build / "app")?.hex()
  }
  assert (dir / "c").read_text()?.starts_with("clang --sysroot=")
  assert cargo_entry(ctx, dir, "build", {CC_x86_64_unknown_linux_musl: "gcc", CFLAGS_x86_64_unknown_linux_musl: "-Os"})?.ok
  let kept = (dir / "c").read_text()?
  assert kept.starts_with("gcc --sysroot=") and kept.ends_with("/sysroot -Os\n")
  assert cargo_entry(ctx, dir, "refused")?.shell_code()? == 7 and !receipt.exists()?
  (dir / "ld.lld").write(FAKE_LLD, mode: 0o755)?
  (dir / "image").write(binaries.elf_image(interp: "/lib/ld-crabc-x86_64.so.1", needed: ["libc.so"], flags_1: 134217728)?)?
  assert cargo_entry(ctx, dir, "build", {}, ["--linkage", "dynamic", "--linker", "ld.lld"])?.ok, (dir / "err").read_text()?
  assert json.read(receipt)?.require(crabc.SharedLink)?.libc_sha256 == b"usr/lib/libc.so".sha256().hex()
  assert !cargo_entry(ctx, dir, "build", {}, ["--linkage", "both"])?.ok
}

test cargo_entry_links_with_the_opt_in_xld_provider { |ctx|
  let dir = test.temp_dir(ctx, name: "xld cargo")?
  let static_lock = fixture(dir, X86, crabc.Static)?
  let item = static_lock.inputs[0]
  let xld = xld_archive(dir)?
  json.write(dir / "lock.json", {schema_version: 1, inputs: [
    {name: item.name, version: item.version, sha256: item.sha256, size: item.size, target: X86,
     urls: [f"https://example.invalid/{item.name}"]},
    {name: xld.name, version: xld.version, sha256: xld.sha256, size: xld.size, urls: [f"https://example.invalid/{xld.name}"]},
  ]})?
  (dir / "cargo").write(FAKE_CARGO, mode: 0o755)?
  (dir / "mold").write(FAKE_MOLD, mode: 0o755)?
  (dir / "image").write(binaries.elf_image(interp: null, flags_1: 134217728)?)?
  let build = dir / "target"
  let receipt = build / "app.crabc-link.json"
  assert cargo_entry(ctx, dir, "build", {}, ["--xld", xld.name])?.ok, (dir / "err").read_text()?
  let recorded = json.read(receipt)?.require(crabc.StaticLink)?
  assert recorded.linker?.name == "xld" and recorded.linker?.revision == XLD_REVISION
  assert recorded.linker?.sha256 == xld.sha256
  assert recorded.linker?.xsh_sha256 == hash.sha256(ctx.xsh_bin)?.hex()
  let trace = build / "app.crabc-link-trace"
  assert trace.read_text()?.starts_with(f"linker: xld {XLD_REVISION} sha256={xld.sha256} xsh={recorded.linker?.xsh_sha256 ?? ""}\n")
  assert recorded.trace_sha256 == hash.sha256(trace)?.hex()
  let root = crabc.products(build) / f"xld-{xld.sha256}"
  assert root.starts_with(build) and fs.stat(root / "src/main.xsh", follow_symlinks: false)?.kind == "file"
  let wrappers = [entry.path for entry in fs.walk(build)? if entry.kind == "file" and entry.name.ends_with("-linker")]
  assert wrappers.len() == 1
  let wrapper = wrappers[0].read_text()?
  assert "CRABC_XLD_ROOT=" in wrapper and "CRABC_LINKER=" not in wrapper and "PATH=" not in wrapper
  assert !cargo_entry(ctx, dir, "build", {}, ["--linker", "xld"])?.ok
  assert "--linker xld requires --xld" in (dir / "err").read_text()?
  assert !cargo_entry(ctx, dir, "build", {}, ["--xld", xld.name, "--linker", "ld.lld"])?.ok
  assert "--xld cannot be combined with --linker" in (dir / "err").read_text()?
  assert !cargo_entry(ctx, dir, "build", {}, ["--xld", "missing.tar.xz"])?.ok
  assert "no input named" in (dir / "err").read_text()?
  assert cargo_entry(ctx, dir, "build")?.ok, (dir / "err").read_text()?
  assert json.read(receipt)?.require(crabc.StaticLink)?.linker == null
  assert !trace.read_text()?.starts_with("linker:")
  let mold = crabc.products(build) / item.sha256 / f"crabc-static-{X86}" / "static-linker"
  assert "CRABC_LINKER='mold'" in mold.read_text()?
  assert cargo_entry(ctx, dir, "build", {}, ["--linker", "xld", "--xld", xld.name])?.ok, (dir / "err").read_text()?
  let again = json.read(receipt)?.require(crabc.StaticLink)?
  assert again.linker?.name == "xld"
}

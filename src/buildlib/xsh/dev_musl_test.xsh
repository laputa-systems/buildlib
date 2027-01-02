##! Offline compiler-root packaging and refusal tests with a locally pinned fixture.

use locks
use sdk_sources
use targets

enum LlvmVariant: Str {
  Missing = "missing", Directory = "directory", Symlink = "symlink", Escape = "escape", Empty = "empty",
  NotExecutable = "not-executable", ConfigMissing = "config-missing", ConfigDirectory = "config-directory",
  ConfigSymlink = "config-symlink", ConfigDangling = "config-dangling", BinSymlink = "bin-symlink", NoUnwinder = "no-unwinder"
}

# Stands in for the musl loader and for the tools that the producer runs through it. The output is
# the tool's name, and the linker refuses an input that is not there.
const LOADER = r"""#!/bin/sh
tool=${3##*/}
shift 3
output=
next=
for argument; do
  if [ -n "$next" ]; then output=$argument; next=; continue; fi
  case $argument in
    -o) next=1 ;;
    *.a|*.o) [ "$tool" != ld.lld ] || [ -s "$argument" ] || { echo "missing $argument" >&2; exit 1; } ;;
  esac
done
printf '%s\n' "$tool" > "${output:-$argument}"
"""

proc add_runtime_inputs(llvm: Path, machine: Str) -> Result[Unit, Error] {
  let builtins = llvm / "lib/clang/23/lib/linux" / f"libclang_rt.builtins-{machine}.a"
  builtins.parent().mkdir()?
  builtins.write("builtins fixture")?
  (llvm / "lib/musl").mkdir()?
  (llvm / "lib/musl/runtime.a").write("runtime fixture")?
  (llvm / "lib/libunwind.a").write("unwinder fixture")?
  (llvm / "bin/llvm-objcopy").write("objcopy", mode: 0o755)?
}

test exports_a_deterministic_verified_compiler_root { |ctx|
  let host = targets.native_target()?
  if targets.linux_details(host) == null { return }
  let dir = test.temp_dir(ctx, name: "dev-musl")?
  let cache = dir / "cache"
  cache.mkdir()?
  let selected = [item for item in locks.decode_sources(p"sdk_sources.xsh", sdk_sources.LOCK)?.inputs if item.target == host.triple]
  assert selected.len() == 3
  let sdk_input = [item for item in selected if item.role == "sdk"][0]
  let loader_input = [item for item in selected if item.role == "loader"][0]
  let llvm_input = [item for item in selected if item.role == "llvm"][0]
  let sdk_tree = dir / "sdk-tree"
  (sdk_tree / "usr/include").mkdir()?
  (sdk_tree / "usr/include/example.h").write("fixture\n")?
  (sdk_tree / "usr/include/stdio.h").write("/* SDK header fixture */\n")?
  (sdk_tree / "usr/lib").mkdir()?
  for name in ["crt1.o", "crti.o", "crtn.o", "libc.a"] { (sdk_tree / "usr/lib" / name).write("SDK fixture")? }
  let loader_tree = dir / "loader-tree"
  loader_tree.mkdir()?
  (loader_tree / f"ld-musl-{host.machine}.so.1").write(LOADER, mode: 0o755)?
  let llvm_tree = dir / "llvm-tree"
  let llvm_name = llvm_input.name.replace(".tar.xz", with: "")
  let bin = llvm_tree / llvm_name / "bin"
  bin.mkdir()?
  (bin / "clang-23").write("compiler", mode: 0o755)?
  (bin / "clang").symlink(to: p"clang-23")?
  (bin / "clang.cfg").write("-B<CFGDIR>/../lib/musl\n")?
  (bin / "ld.lld").write("linker", mode: 0o755)?
  add_runtime_inputs(llvm_tree / llvm_name, host.machine)?
  let archives = [cache / sdk_input.name, cache / loader_input.name, cache / llvm_input.name]
  archive.create(dest: archives[0], root: sdk_tree, entries: [p"."], format: .Tar, compression: .Gzip)?
  archive.create(dest: archives[1], root: loader_tree, entries: [p"."], format: .Tar, compression: .Gzip)?
  archive.create(dest: archives[2], root: llvm_tree, entries: [p"."], format: .Tar, compression: .Xz)?
  var pins = sdk_sources.LOCK
  for i in range(3) {
    let item = [sdk_input, loader_input, llvm_input][i]
    assert item.size != null
    pins = pins.replace(item.sha256, with: hash.sha256(archives[i])?.hex())
    pins = pins.replace(f"\"size\": {item.size}", with: f"\"size\": {archives[i].metadata()?.size}")
  }
  let loader_pin = loader_input.extra.get("loader_sha256")?.require(Str)?
  pins = pins.replace(loader_pin, with: hash.sha256(bytes.from_text(LOADER)).hex())
  (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Fixture pins.\nexport const LOCK = " + json.encode(pins)? + "\n")?
  (dir / "sdk.xsh").write((ctx.core_dir / "sdk.xsh").read_text()?)?
  let tools = dir / "tool-cache"
  tools.mkdir()?
  let rev = "086ec50a9bb82feea909bd6fce8f08732afc6029"
  let names = [f"xsh-release-{rev}-{host.triple}.tar.xz", f"core-release-{rev}.tar.xz", f"epsh-{host.triple}-static.tar.xz", f"git-2.98.0-{host.triple}.tar.xz", f"jaq-{host.triple}.tar.xz", "cacert-2026-10-20.pem"]
  let tool_tree = dir / "tool-tree"
  (tool_tree / "xsh").mkdir()?
  (tool_tree / "xsh/xsh").write("xsh fixture", mode: 0o755)?
  (tool_tree / "core/core/lib").mkdir()?
  (tool_tree / "core/core/lib/helper.xsh").write("helper")?
  for name in ["cat", "head", "id", "mkdir", "mkfifo", "mktemp", "mv", "rm", "sleep", "su", "tee", "touch", "wc"] {
    (tool_tree / "core/core" / name).write(f"applet {name}", mode: 0o755)?
  }
  (tool_tree / "epsh").mkdir()?
  (tool_tree / "epsh" / f"epsh-{host.triple}-static").write("epsh fixture", mode: 0o755)?
  for name in ["LICENSE", "THIRD-PARTY-NOTICES.txt", f"epsh-{host.triple}-static.spdx.json"] {
    (tool_tree / "epsh" / name).write("notice")?
  }
  (tool_tree / "core/core/extra-applet").write("extra", mode: 0o755)?
  (tool_tree / "git/bin").mkdir()?
  (tool_tree / "git/bin/git").write("git fixture", mode: 0o755)?
  (tool_tree / "git/libexec/git-core").mkdir()?
  (tool_tree / "git/libexec/git-core/git").symlink(to: p"../../bin/git")?
  (tool_tree / "git/share").mkdir()?
  (tool_tree / "jaq").mkdir()?
  (tool_tree / "jaq" / f"jaq-{host.triple}").write("jaq fixture", mode: 0o755)?
  for i in range(5) {
    archive.create(dest: tools / names[i], root: tool_tree / ["xsh", "core", "epsh", "git", "jaq"][i], entries: [p"."], format: .Tar, compression: .Xz)?
  }
  (tools / names[5]).write("certificate fixture")?
  var source = (ctx.core_dir / "dev_musl.xsh").read_text()?
  let xsh_pin = if host.machine == "x86_64" { "48b8ee26fcab0f6f5afb293bedd25045fc2d0b111cecea7442b853936e3cc409" } else { "9663099075baf6f714357b7a0291f3ccda734de3589f32223ed29fd02a8c10b1" }
  let epsh_pin = if host.machine == "x86_64" { "12fc56af2c64b5f06e803bc15e2fb3904be211bb40b3d39c2df0f07bdff9d097" } else { "5de6faf648129bacd3518ac8eae52da99d8d0399cfe9df58e9672f8d66e46dda" }
  let git_pin = if host.machine == "x86_64" { "116bded40bb65d8cec8ea7fd8480b44a2529155824e1b5205c7a306996359458" } else { "872d0065d241937cf7c0e27fe8111620d1d95f902d8a1d33d268dfb007ab9a93" }
  let jaq_pin = if host.machine == "x86_64" { "47ab25725dd0dc99643bd3151b88fed7105a1ff45da247619f6debde17bd6765" } else { "27e723b7c95775511070d9e9c88206ed1b3fbec8ef1bc35d7b083d357b1a28ed" }
  let old_pins = [xsh_pin, "a9e9d369749a470a51a743e4c4ea77e61af58e293940a9af56df7059ad0983cf", epsh_pin, git_pin, jaq_pin, "796f1389bfea13c0ed78f663b765baaff54a508e5483786bd6ece73c5e3e3cbe"]
  for i in range(6) { source = source.replace(old_pins[i], with: hash.sha256(tools / names[i])?.hex()) }
  (dir / "dev_musl.xsh").write(source)?
  for i in [3, 4] {
    let linked = tool_tree / f"linked-{i}"
    let _ = fs.copy_tree(tool_tree / ["git", "jaq"][i - 3], linked)?
    let program = linked / (if i == 3 { "bin/git" } else { f"jaq-{host.triple}" })
    program.remove()?
    program.symlink(to: p"elsewhere")?
    let linked_archive = dir / f"linked-{i}.tar.xz"
    archive.create(dest: linked_archive, root: linked, entries: [p"."], format: .Tar, compression: .Xz)?
    let linked_source = source.replace(hash.sha256(tools / names[i])?.hex(), with: hash.sha256(linked_archive)?.hex())
    (dir / f"dev_musl_linked_{i}.xsh").write(linked_source)?
  }
  let body = r"""
use dev_musl
use dev_musl_linked_3
use dev_musl_linked_4
use targets
let first = dev_musl.build(p"cache", p"first")?
p"setgid".mkdir()?
p"setgid".chmod(0o2755)?
let second = dev_musl.build(p"cache", p"setgid/second")?
assert first == second
assert (p"first/root.tar").read_bytes()? == (p"setgid/second/root.tar").read_bytes()?
assert (p"first/manifest.json").read_text()? == (p"setgid/second/manifest.json").read_text()?
assert first.archive.size == fs.stat(p"first/root.tar")?.size
assert first.archive.sha256 == hash.sha256(p"first/root.tar")?.hex()
archive.extract(p"first/root.tar", p"extracted", .Tar, compression: .Plain)?
let host = targets.native_target()?
let base = p"extracted/opt/laputa"
assert (base / "sdk/usr/include/example.h").read_text()? == "fixture\n"
assert (base / "llvm/bin/clang-23").read_text()? == "compiler"
assert fs.stat(base / "llvm/bin/clang-23")?.mode.bit_and(0o777) == 0o755
assert fs.stat(base / "sdk/usr/include")?.mode.bit_and(0o7777) == 0o755
assert (base / "llvm/bin/clang").readlink()? == p"clang-23"
assert (base / "llvm/bin/clang.cfg").read_text()? == "-B<CFGDIR>/../lib/musl\n"
let loader_name = f"ld-musl-{host.machine}.so.1"
assert (p"extracted/lib" / loader_name).readlink()? == fp"../opt/laputa/loader/{loader_name}"
assert (base / "loader" / loader_name).read_text()?.starts_with("#!/bin/sh\n")
assert !p"extracted/usr".exists()?
assert dev_musl.build(p"cache", p"first") is Err(_)
assert dev_musl.build(p"missing-cache", p"first") is Err(dev_musl.ExportError.DestinationExists {message: _})
assert (p"first/manifest.json").read_text()? == (p"setgid/second/manifest.json").read_text()?
p"existing".mkdir()?
assert dev_musl.build(p"cache", p"existing") is Err(_)
assert (fs.children(p"existing")? |> collect()).is_empty()
p"output-link".symlink(to: p"missing")?
assert dev_musl.build(p"cache", p"output-link") is Err(_)
assert p"output-link".is_symlink()?
assert !p"missing".exists()?
for item in first.inputs {
  let file = p"cache" / item.name
  let original = file.read_bytes()?
  file.write(bytes.concat([b"x", original[1..]]))?
  assert dev_musl.build(p"cache", p"rejected") is Err(_)
  assert !p"rejected".exists()?
  file.write(original)?
  file.remove()?
  assert dev_musl.build(p"cache", p"rejected") is Err(_)
  assert !p"rejected".exists()?
  file.write(original)?
}
p"cache/extra.tar.xz".write("unexpected")?
assert dev_musl.build(p"cache", p"extra-sdk") is Err(_)
assert !p"extra-sdk".exists()?
p"cache/extra.tar.xz".remove()?
let boxes = dev_musl.build(p"cache", p"boxes", boxes: p"tool-cache")?
let boxes_again = dev_musl.build(p"cache", p"setgid/boxes", boxes: p"tool-cache")?
assert boxes == boxes_again
assert boxes.inputs.len() == 9
assert (p"boxes/root.tar").read_bytes()? == (p"setgid/boxes/root.tar").read_bytes()?
assert (p"boxes/root.tar.xz").read_bytes()? == (p"setgid/boxes/root.tar.xz").read_bytes()?
assert (p"boxes/oci.tar").read_bytes()? == (p"setgid/boxes/oci.tar").read_bytes()?
assert boxes.oci != null
let image = boxes.oci
assert image.layout.sha256 == hash.sha256(p"boxes/oci.tar")?.hex()
assert image.manifest.sha256.byte_len() == 64
archive.extract(p"boxes/root.tar.xz", p"boxes-compressed-extracted", .Tar, compression: .Xz)?
assert (p"boxes-compressed-extracted/usr/bin/git").read_text()? == "git fixture"
archive.extract(p"boxes/root.tar", p"boxes-extracted", .Tar, compression: .Plain)?
assert (p"boxes-extracted/bin").readlink()? == p"usr/bin"
assert (p"boxes-extracted/usr/bin/sh").readlink()? == p"epsh"
let cc = p"boxes-extracted/usr/bin/cc"
assert cc.readlink()? == p"../../opt/laputa/llvm/bin/clang-23"
assert cc.read_text()? == "compiler"
let config = p"boxes-extracted/opt/laputa/llvm/bin/clang.cfg"
assert fs.stat(config, follow_symlinks: false)?.kind == "file"
assert fs.stat(config)?.mode.bit_and(0o777) == 0o644
assert config.read_text()? == "--sysroot=/opt/laputa/sdk\n-fuse-ld=lld\n--rtlib=compiler-rt\n--unwindlib=none\n-L/opt/laputa/sdk/usr/lib\n-L/opt/laputa/llvm/lib/musl\n-static\n"
let gcc_runtime = p"boxes-extracted/usr/lib/libgcc_s.so.1"
assert gcc_runtime.readlink()? == p"../../opt/laputa/llvm/lib/musl/libgcc_s.so.1"
assert gcc_runtime.read_text()? == "ld.lld\n"
assert fs.stat(gcc_runtime, follow_symlinks: true)?.mode.bit_and(0o777) == 0o755
assert (p"boxes-extracted/opt/laputa/llvm/lib/musl/libgcc_s.so").readlink()? == p"libgcc_s.so.1"
assert (p"boxes-extracted/usr/bin/git").read_text()? == "git fixture"
assert (p"boxes-extracted/usr/bin/jaq").read_text()? == "jaq fixture"
assert (p"boxes-extracted/etc/ssl/certs/ca-certificates.crt").read_text()? == "certificate fixture"
assert (p"boxes-extracted/usr/bin/extra-applet").readlink()? == p"../lib/xsh/core/extra-applet"
assert (p"boxes-extracted/usr/share/licenses/git/LICENSE").read_text()?.byte_len() > 0
assert (p"boxes-extracted/usr/share/licenses/jaq/LICENSE").read_text()?.byte_len() > 0
assert (p"boxes-extracted/usr/bin/xsh").read_text()? == "xsh fixture"
assert (p"boxes-extracted/usr/bin/epsh").read_text()? == "epsh fixture"
assert (p"boxes-extracted/usr/bin/mkfifo").readlink()? == p"../lib/xsh/core/mkfifo"
for name in ["id", "touch"] {
  assert (p"boxes-extracted/usr/bin" / name).readlink()? == fp"../lib/xsh/core/{name}"
  assert (p"boxes-extracted/usr/bin" / name).read_text()? == f"applet {name}"
  assert (p"boxes-extracted/bin" / name).read_text()? == f"applet {name}"
}
assert (p"boxes-extracted/usr/lib/xsh/core/lib/helper.xsh").read_text()? == "helper"
assert (p"boxes-extracted/usr/share/licenses/epsh/LICENSE").read_text()? == "notice"
assert (p"boxes-extracted/etc/passwd").read_text()? == ""
assert (p"boxes-extracted/etc/group").read_text()? == ""
let entries = archive.list(p"boxes/root.tar", .Tar, compression: .Plain)? |> collect()
let tmp_modes = [entry.mode ?? 0 for entry in entries if entry.path.display() == "tmp"]
assert tmp_modes.len() == 1 and f"{tmp_modes[0]}" == "1023"
for item in boxes.inputs[3..] {
  let file = p"tool-cache" / item.name
  let original = file.read_bytes()?
  file.write(bytes.concat([b"x", original[1..]]))?
  assert dev_musl.build(p"cache", p"rejected-boxes", boxes: p"tool-cache") is Err(_)
  assert !p"rejected-boxes".exists()?
  file.remove()?
  assert dev_musl.build(p"cache", p"rejected-boxes", boxes: p"tool-cache") is Err(_)
  assert !p"rejected-boxes".exists()?
  file.write(original)?
}
(p"tool-cache/extra.tar.xz").write("unexpected")?
assert dev_musl.build(p"cache", p"extra", boxes: p"tool-cache") is Err(_)
assert !p"extra".exists()?
p"tool-cache/extra.tar.xz".remove()?
let xsh_file = p"tool-cache" / boxes.inputs[3].name
let original_xsh = xsh_file.read_bytes()?
p"wrong-arch".mkdir()?
(p"wrong-arch/xsh").write("other target executable", mode: 0o755)?
archive.create(dest: p"wrong-arch.tar.xz", root: p"wrong-arch", entries: [p"."], format: .Tar, compression: .Xz)?
xsh_file.write(p"wrong-arch.tar.xz".read_bytes()?)?
assert dev_musl.build(p"cache", p"wrong-target", boxes: p"tool-cache") is Err(_)
assert !p"wrong-target".exists()?
xsh_file.write(original_xsh)?
let linked_git = p"tool-cache" / boxes.inputs[6].name
let original_git = linked_git.read_bytes()?
linked_git.write(p"linked-3.tar.xz".read_bytes()?)?
match dev_musl_linked_3.build(p"cache", p"linked-git", boxes: p"tool-cache") {
  Ok(_) => assert false, "a linked git was accepted"
  Err(problem) => assert "must be regular files" in problem.message, problem.message
}
linked_git.write(original_git)?
let linked_jaq = p"tool-cache" / boxes.inputs[7].name
let original_jaq = linked_jaq.read_bytes()?
linked_jaq.write(p"linked-4.tar.xz".read_bytes()?)?
match dev_musl_linked_4.build(p"cache", p"linked-jaq", boxes: p"tool-cache") {
  Ok(_) => assert false, "a linked jaq was accepted"
  Err(problem) => assert "must be regular files" in problem.message, problem.message
}
linked_jaq.write(original_jaq)?
"""
  (dir / "case.xsh").write(body)?
  let command = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), (dir / "case.xsh").display()],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let result = process.capture(command)?
  assert result.status.ok, result.stderr.utf8()?
  let entry = dir / "dev_musl_entry.xsh"
  entry.write((ctx.core_dir.parent().parent().parent() / "scripts/dev_musl.xsh").read_text()?)?
  let acquire = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), entry.display(), "--", "cache", "tool-cache", "--acquire"],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let cached = process.capture(acquire)?
  assert cached.status.ok, cached.stderr.utf8()?
  let cli = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), entry.display(), "--", "cache", "cli"],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let ran = process.capture(cli)?
  assert ran.status.ok, ran.stderr.utf8()?
  assert ran.stdout.utf8()? == (dir / "first/manifest.json").read_text()?
  assert (dir / "cli/root.tar").read_bytes()? == (dir / "first/root.tar").read_bytes()?
  let repeated = process.capture(cli)?
  assert !repeated.status.ok
  assert (dir / "cli/root.tar").read_bytes()? == (dir / "first/root.tar").read_bytes()?
  let boxes_cli = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), entry.display(), "--", "cache", "boxes-cli", "--boxes-dir", "tool-cache"],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let ran_boxes = process.capture(boxes_cli)?
  assert ran_boxes.status.ok, ran_boxes.stderr.utf8()?
  assert ran_boxes.stdout.utf8()? == (dir / "boxes/manifest.json").read_text()?
  assert (dir / "boxes-cli/root.tar").read_bytes()? == (dir / "boxes/root.tar").read_bytes()?
  for options in [["--boxes-dir", ""], ["--boxes-dir", "tool-cache", "--boxes-dir", "tool-cache"]] {
    let invalid = process.capture(process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), entry.display(), "--", "cache", "refused"] + options,
      cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()}))?
    assert !invalid.status.ok
    assert !(dir / "refused").exists()?
  }
  let refused = process.command_argv(ctx.xsh_bin, [ctx.xsh_bin.display(), entry.display(), "--", "cache", "refused", "--boxes-dir", "tool-cache"],
    cwd: dir, env: {XSH_MODULE_PATH: ctx.core_dir.display(), TMPDIR: dir.display()})
  let runtime = tools / names[0]
  let good = runtime.read_bytes()?
  runtime.write(b"")?
  let empty = process.capture(refused)?
  assert !empty.status.ok and "invalid tool archive" in empty.stderr.utf8()?
  assert !(dir / "refused").exists()?
  runtime.write(good)?
  # A matching digest isolates the missing command from archive integrity checks.
  for name in ["id", "touch"] {
    let member = tool_tree / "core/core" / name
    let archive_path = tools / names[1]
    let original = archive_path.read_bytes()?
    member.remove()?
    archive_path.remove()?
    archive.create(dest: archive_path, root: tool_tree / "core", entries: [p"."], format: .Tar, compression: .Xz)?
    let repinned = source.replace(hash.sha256(original).hex(), with: hash.sha256(archive_path)?.hex())
    (dir / "dev_musl.xsh").write(repinned)?
    let invalid = process.capture(refused)?
    assert !invalid.status.ok and name in invalid.stderr.utf8()?, invalid.stderr.utf8()?
    assert !(dir / "refused").exists()?
    archive_path.write(original)?
    member.write(f"applet {name}", mode: 0o755)?
  }
  for i in range(3) {
    let member = [tool_tree / "xsh/xsh", tool_tree / "core/core/tee", tool_tree / "epsh" / f"epsh-{host.triple}-static"][i]
    let archive_path = tools / names[i]
    let original = archive_path.read_bytes()?
    member.remove()?
    member.mkdir()?
    archive_path.remove()?
    archive.create(dest: archive_path, root: tool_tree / ["xsh", "core", "epsh"][i], entries: [p"."], format: .Tar, compression: .Xz)?
    let repinned = source.replace(hash.sha256(original).hex(), with: hash.sha256(archive_path)?.hex())
    (dir / "dev_musl.xsh").write(repinned)?
    let invalid = process.capture(refused)?
    let reason = if i == 1 { "missing core command tee" } else { "tool executables must be regular files" }
    assert !invalid.status.ok and reason in invalid.stderr.utf8()?, invalid.stderr.utf8()?
    assert !(dir / "refused").exists()?
    archive_path.write(original)?
  }
  # Matching digests isolate layout failures during extraction and assembly.
  (dir / "dev_musl.xsh").write(source)?
  let variants: List[LlvmVariant] = [.Missing, .Directory, .Symlink, .Escape, .Empty, .NotExecutable, .ConfigMissing, .ConfigDirectory, .ConfigSymlink, .ConfigDangling, .BinSymlink, .NoUnwinder]
  let configs: List[LlvmVariant] = [.ConfigMissing, .ConfigDirectory, .ConfigSymlink, .ConfigDangling]
  for variant in variants {
    let tree = dir / f"llvm-{variant}"
    let prefix = tree / llvm_name
    let case_bin = prefix / (if variant == .BinSymlink { "realbin" } else { "bin" })
    case_bin.mkdir()?
    (case_bin / "ld.lld").write("linker", mode: 0o755)?
    let clang = case_bin / "clang-23"
    match variant {
      Directory => { clang.mkdir()? }
      Symlink => { clang.symlink(to: p"ld.lld")? }
      Escape => { clang.symlink(to: p"../../../../outside")? }
      Empty => { clang.write("", mode: 0o755)? }
      NotExecutable => { clang.write("compiler", mode: 0o644)? }
      Missing => {}
      else => { clang.write("compiler", mode: 0o755)? }
    }
    let config = case_bin / "clang.cfg"
    match variant {
      ConfigDirectory => { config.mkdir()? }
      ConfigSymlink => { config.symlink(to: p"clang-23")? }
      ConfigDangling => { config.symlink(to: p"missing")? }
      ConfigMissing => {}
      else => { config.write("-B<CFGDIR>/../lib/musl\n")? }
    }
    if variant == .BinSymlink { (prefix / "bin").symlink(to: p"realbin")? }
    if variant == .NoUnwinder {
      add_runtime_inputs(prefix, host.machine)?
      (prefix / "lib/libunwind.a").remove()?
    }
    let altered = dir / f"llvm-{variant}.tar.xz"
    archive.create(dest: altered, root: tree, entries: [p"."], format: .Tar, compression: .Xz)?
    let original = archives[2].read_bytes()?
    archives[2].write(altered.read_bytes()?)?
    let altered_pins = pins.replace(hash.sha256(original).hex(), with: hash.sha256(archives[2])?.hex())
      .replace(f"\"size\": {original.len()}", with: f"\"size\": {fs.stat(archives[2])?.size}")
    (dir / "sdk_sources.xsh").write("##! Test-only lock.\n## Fixture pins.\nexport const LOCK = " + json.encode(altered_pins)? + "\n")?
    let invalid = process.capture(refused)?
    let reason = if variant == .BinSymlink { "LLVM bin must be a directory" } else if variant == .Escape { "archive link escapes the root" } else if variant == .NoUnwinder { "ld.lld failed on the GCC runtime: missing" } else if variant in configs { "clang.cfg" } else { "clang-23" }
    assert !invalid.status.ok and reason in invalid.stderr.utf8()?, invalid.stderr.utf8()?
    assert !(dir / "refused").exists()?
    archives[2].write(original)?
  }
}

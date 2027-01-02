##! Assemble a deterministic compiler root from the pinned, locally cached SDK closure.

use hashing
use locks
use safe_extract
use sdk
use targets

## The requested output directory was already occupied before staging.
export error ExportError = DestinationExists

## Input roles in the pinned compiler and optional Boxes closures.
export enum Role: Str { Sdk = "sdk", Loader = "loader", Llvm = "llvm", Xsh = "xsh", Core = "core", Epsh = "epsh" }
## A selected input's immutable identity, independent of its host location.
export type Input = {role: Role, name: Str, version: Str, size: Int, sha256: Str}
## The archive identity and selected inputs of a compiler root.
export type Manifest = {schema: Int, target: Str, inputs: List[Input], archive: Archive}
## The exported tar's content identity.
export type Archive = {name: Str, size: Int, sha256: Str}

proc identity(item: locks.Input, role: Role) -> Result[Input, Error] {
  guard let size = item.size else { fail f"missing size for {role}" }
  Ok(Input(role:, name: item.name, version: item.version, size:, sha256: item.sha256))
}

# safe_extract materializes directory modes under the host umask and parent setgid.
# The exported root uses accessible, stable directory modes regardless of either.
proc normalize_directories(root: Path) -> Result[Unit, Error] {
  root.chmod(0o755)?
  for entry in fs.walk(root, gitignore: false, hidden: true)? {
    if entry.kind == "dir" { entry.path.chmod(0o755)? }
  }
  Ok()
}

const XSH_REV = "086ec50a9bb82feea909bd6fce8f08732afc6029"
const EPSH_REV = "9f6765f838be9fa63bd9e9ea03f1179a51badc70"
const CORE_SHA = "a9e9d369749a470a51a743e4c4ea77e61af58e293940a9af56df7059ad0983cf"

type ToolPin = {role: Role, name: Str, version: Str, sha256: Str, url: Str}

proc tool_pins(host: targets.Target) -> Result[List[ToolPin], Error] {
  let xsh_sha = if host.machine == "x86_64" {
    "48b8ee26fcab0f6f5afb293bedd25045fc2d0b111cecea7442b853936e3cc409"
  } else if host.machine == "aarch64" {
    "9663099075baf6f714357b7a0291f3ccda734de3589f32223ed29fd02a8c10b1"
  } else { fail f"no Boxes tools for {host.triple}" }
  let epsh_sha = if host.machine == "x86_64" {
    "12fc56af2c64b5f06e803bc15e2fb3904be211bb40b3d39c2df0f07bdff9d097"
  } else { "5de6faf648129bacd3518ac8eae52da99d8d0399cfe9df58e9672f8d66e46dda" }
  Ok([
    ToolPin(role: .Xsh, name: f"xsh-release-{XSH_REV}-{host.triple}.tar.xz", version: XSH_REV, sha256: xsh_sha,
      url: f"https://github.com/laputa-systems/xsh/releases/download/release-{XSH_REV}/xsh-release-{XSH_REV}-{host.triple}.tar.xz"),
    ToolPin(role: .Core, name: f"core-release-{XSH_REV}.tar.xz", version: XSH_REV, sha256: CORE_SHA,
      url: f"https://github.com/laputa-systems/xsh/releases/download/release-{XSH_REV}/core-release-{XSH_REV}.tar.xz"),
    ToolPin(role: .Epsh, name: f"epsh-{host.triple}-static.tar.xz", version: EPSH_REV, sha256: epsh_sha,
      url: f"https://github.com/joshuarli/ish/releases/download/release-{EPSH_REV}/epsh-{host.triple}-static.tar.xz"),
  ])
}

## Populate the SDK and Boxes caches with their verified native inputs.
export proc acquire(cache: Path, boxes: Path) -> Result[Unit, Error] {
  let _ = sdk.acquire(cache)?
  for pin in tool_pins(targets.native_target()?)? {
    let item = locks.Input(name: pin.name, version: pin.version, sha256: pin.sha256, urls: [pin.url],
      size: null, role: null, target: null, license: null, purpose: null, extra: {})
    let _ = locks.fetch_input_with(item, boxes / pin.name, locks.download, unsized: 100000000)?
  }
  Ok()
}

# Copy first and authenticate the exact bytes that extraction will consume.
proc tool_snapshot(source: Path, pin: ToolPin, staging: Path) -> Result[Input, Error] {
  let info = fs.stat(source)?
  guard info.kind == "file" and info.size > 0 and info.size <= 100000000 else { fail f"invalid tool archive {source}" }
  let copy = staging / pin.name
  let _ = fs.copy_file(source, copy, overwrite: false)?
  let copied = fs.stat(copy, follow_symlinks: false)?
  guard copied.kind == "file" and copied.size == info.size and hashing.sha256_file(copy)? == pin.sha256 else {
    fail f"tool archive mismatch: {source}"
  }
  Ok(Input(role: pin.role, name: pin.name, version: pin.version, size: copied.size, sha256: pin.sha256))
}

proc add_boxes(root: Path, scratch: Path, tools: Path, host: targets.Target) -> Result[List[Input], Error] {
  let pins = tool_pins(host)?
  let snapshots = scratch / "tool-archives"
  snapshots.mkdir()?
  var inputs: List[Input] = []
  for pin in pins { inputs += [tool_snapshot(tools / pin.name, pin, snapshots)?] }
  let extracted = scratch / "tools"
  extracted.mkdir()?
  for pin in pins { safe_extract.extract(snapshots / pin.name, extracted / f"{pin.role}")? }
  let bin = root / "usr/bin"
  bin.mkdir()?
  let llvm_bin = root / "opt/laputa/llvm/bin"
  guard fs.stat(llvm_bin, follow_symlinks: false)?.kind == "dir" else { fail "LLVM bin must be a directory" }
  let compiler = fs.stat(llvm_bin / "clang-23", follow_symlinks: false)?
  guard compiler.kind == "file" and compiler.size > 0 and compiler.mode.bit_and(0o111) != 0 else {
    fail "LLVM clang-23 must be a nonempty executable regular file"
  }
  let destination = llvm_bin / "clang.cfg"
  guard fs.stat(destination, follow_symlinks: false)?.kind == "file" else { fail "LLVM clang.cfg must be a regular file" }
  let config = scratch / "clang.cfg"
  let flags = ["--sysroot=/opt/laputa/sdk", "-fuse-ld=lld", "--rtlib=compiler-rt", "--unwindlib=none",
    "-L/opt/laputa/sdk/usr/lib", "-L/opt/laputa/llvm/lib/musl", "-static"]
  config.write(flags.join(separator: "\n") + "\n", mode: 0o644)?
  config.rename(to: destination, overwrite: true)?
  (bin / "cc").symlink(to: p"../../opt/laputa/llvm/bin/clang-23")?
  let lib = root / "usr/lib/xsh"
  lib.mkdir()?
  fs.rename_noreplace(extracted / "core/core", lib / "core")?
  let xsh = extracted / "xsh/xsh"
  let epsh = extracted / "epsh" / f"epsh-{host.triple}-static"
  guard fs.stat(xsh, follow_symlinks: false)?.kind == "file" and fs.stat(epsh, follow_symlinks: false)?.kind == "file" else {
    fail "tool executables must be regular files"
  }
  fs.rename_noreplace(xsh, bin / "xsh")?
  fs.rename_noreplace(epsh, bin / "epsh")?
  (bin / "xsh").chmod(0o755)?
  (bin / "epsh").chmod(0o755)?
  (bin / "sh").symlink(to: p"epsh")?
  for name in ["cat", "head", "id", "mkdir", "mkfifo", "mktemp", "mv", "rm", "sleep", "su", "tee", "touch", "wc"] {
    guard fs.stat(lib / "core" / name, follow_symlinks: false)?.kind == "file" else { fail f"missing core command {name}" }
    (bin / name).symlink(to: fp"../lib/xsh/core/{name}")?
  }
  let notices = root / "usr/share/licenses/epsh"
  notices.mkdir()?
  for name in ["LICENSE", "THIRD-PARTY-NOTICES.txt", f"epsh-{host.triple}-static.spdx.json"] {
    fs.rename_noreplace(extracted / "epsh" / name, notices / name)?
  }
  (root / "bin").symlink(to: p"usr/bin")?
  for name in ["tmp", "dev", "proc", "etc"] { (root / name).mkdir()? }
  # Boxes bind-mounts its generated account files over these mount points.
  for name in ["passwd", "group"] {
    let mountpoint = root / "etc" / name
    mountpoint.write("")?
    mountpoint.chmod(0o644)?
  }
  Ok(inputs)
}

## Export the native compiler root to an absent directory, without downloading inputs.
export proc build(cache: Path, output: Path, boxes: Path? = null) -> Result[Manifest, Error] {
  let host = targets.native_target()?
  let inputs = sdk.native_pins()?
  let spec = sdk.Closure(sdk: cache / inputs.sdk.name, loader: cache / inputs.loader.name, llvm: cache / inputs.llvm.name)
  let destination = path.absolute(output)?
  if destination.exists(follow_symlinks: false)? { return Err(ExportError.DestinationExists(f"output already exists: {destination}")) }
  let parent = destination.parent()
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let scratch = stage.host_path()?
  let installed = sdk.materialize(spec, scratch / "closure")?
  let root = scratch / "root"
  let laputa = root / "opt/laputa"
  laputa.mkdir()?
  (root / "lib").mkdir()?
  fs.rename_noreplace(installed.sdk, laputa / "sdk")?
  fs.rename_noreplace(installed.llvm, laputa / "llvm")?
  let loader_dir = laputa / "loader"
  loader_dir.mkdir()?
  let loader_name = f"ld-musl-{host.machine}.so.1"
  fs.rename_noreplace(installed.loader, loader_dir / loader_name)?
  (root / "lib" / loader_name).symlink(to: fp"../opt/laputa/loader/{loader_name}")?
  let tool_inputs = if let tools = boxes { add_boxes(root, scratch, tools, host)? } else { [] }
  normalize_directories(root)?
  if boxes != null { (root / "tmp").chmod(0o1777)? }
  let product = scratch / "product"
  product.mkdir()?
  product.chmod(0o755)?
  let tar = product / "root.tar"
  let entries = if boxes == null { [p"lib", p"opt"] } else { [p"bin", p"dev", p"etc", p"lib", p"opt", p"proc", p"tmp", p"usr"] }
  archive.create(dest: tar, root:, entries:, format: .Tar, compression: .Plain)?
  tar.chmod(0o644)?
  let manifest = Manifest(schema: 1, target: host.triple,
    inputs: [identity(inputs.sdk, .Sdk)?, identity(inputs.loader, .Loader)?, identity(inputs.llvm, .Llvm)?] + tool_inputs,
    archive: Archive(name: "root.tar", size: fs.stat(tar)?.size, sha256: hashing.sha256_file(tar)?))
  let manifest_file = product / "manifest.json"
  manifest_file.write(json.encode(manifest)? + "\n")?
  manifest_file.chmod(0o644)?
  fs.rename_noreplace(product, destination)?
  Ok(manifest)
}

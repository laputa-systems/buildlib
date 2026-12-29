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
    ["usr/lib/libc.so", "usr/lib/Scrt1.o", "usr/lib/crabc-dynamic-attach.o", "lib/ld-crabc-aarch64.so.1"]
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

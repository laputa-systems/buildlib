use archives
use locks
use native_kit
use native_kit_install

type Fixture = {
  pin: native_kit.Pin, expected: native_kit.Identity, archive: Path,
  archive_cache: Path, installed_cache: Path,
}
type Member = {name: Str, size: Int, sha256: Str, mode: Int}

const REVISION = "0123456789abcdef0123456789abcdef01234567"
const TRANSLATOR = "native-lex fixture"
const TARGET = "x86_64-unknown-linux-musl"
const EXECUTABLES = ["bin/native-lex", "bin/xsh", "source/dev/crabc-linker.sh"]
const DATA = [
  "source/experiments/native-lex/program.rs", "source/src/entrypoints/xsh.rs",
  "source/src/entrypoints/owned-help.txt", "source/Cargo.lock", "source/rust-toolchain.toml",
  "source/dev/crabc.lock", "source/.github/tools.lock.json", "artifacts/dependency.rlib",
]

proc fixture(root: Path, fault: Str = "") -> Result[Fixture, Error] {
  let translator = hash.sha256(bytes.from_text(if fault == "translator" { "other translator" } else { TRANSLATOR })).hex()
  let envelope = hash.sha256(bytes.from_text("envelope")).hex()
  let expected = native_kit.Identity(runtime_revision: REVISION, target: TARGET, profile: "verification",
                                     toolchain_envelope: envelope, translator_sha256: translator)
  var files: List[archives.Member] = []
  var rows: List[Member] = []
  for name in [@EXECUTABLES, @DATA] {
    continue when fault == "required" and name == "bin/xsh"
    let content = bytes.from_text(if name == "bin/native-lex" { TRANSLATOR } else { name })
    let mode = if name in EXECUTABLES and !(fault == "not-executable" and name == "bin/xsh") { 0o755 } else { 0o644 }
    let row = Member(name:, size: content.len(), sha256: hash.sha256(content).hex(), mode:)
    rows += [if fault == "invalid-row" and name == "artifacts/dependency.rlib" { {...row, sha256: "bad"} } else { row }]
    if fault == "duplicate-row" and name == "artifacts/dependency.rlib" { rows += [row] }
    continue when fault == "missing" and name == "artifacts/dependency.rlib"
    let actual = if fault == "bytes" and name == "artifacts/dependency.rlib" { bytes.from_text("wrong") } else { content }
    let actual_mode = if fault == "mode" and name == "bin/xsh" { 0o644 } else { mode }
    files += [archives.file(name, actual, actual_mode)]
  }
  if fault == "extra" { files += [archives.file("extra", bytes.from_text("extra"))] }
  if fault == "directory" { files += [archives.directory("empty")] }
  if fault == "duplicate" { files += [files[0]] }
  if fault == "link" { files += [archives.symlink("extra", "bin/xsh")] }
  if fault == "hardlink" { files += [archives.hardlink("extra", "bin/xsh")] }
  let tool = {path: "/not/executed", sha256: translator}
  let no_crabc: List[Member] = []
  let manifest = json.encode({
    source_revision: if fault == "identity" { "another-revision" } else { REVISION },
    target: TARGET, profile: "verification", features: "allocator-bun,native-lex,net,ssh,tools",
    source_root: "/producer/source", target_root: "/producer/target", crabc_root: "/outside/kit/crabc",
    crabc_archive_sha256: envelope, compiler: tool, backend: tool, linker: tool,
    compiler_version: "fixture", sysroot: "/not/executed", envelope: envelope, argv: ["fixture"],
    output_name: "fixture", producer_output_sha256: envelope, members: rows, crabc: no_crabc,
  })? + "\n"
  let manifest_sha256 = hash.sha256(bytes.from_text(if fault == "manifest" { "wrong manifest" } else { manifest })).hex()
  files += [archives.file("manifest.json", bytes.from_text(manifest), if fault == "manifest-mode" { 0o755 } else { 0o644 })]
  let archive_cache = root / "archives"
  archive_cache.mkdir()?
  let payload = archives.tar_bytes(files)?
  let digest = hash.sha256(payload).hex()
  let archive = archive_cache / digest
  archive.write(payload)?
  let input = locks.Input(name: "kit.tar", version: REVISION, sha256: digest, urls: [], size: payload.len(),
                          role: "native-kit", target: TARGET, license: null, purpose: null, extra: {})
  let pin = native_kit.Pin(schema: 1, identity: expected, archive: input, manifest_sha256:)
  Ok(Fixture(pin:, expected:, archive:, archive_cache:, installed_cache: root / "installed"))
}

proc acquire(f: Fixture) -> Result[native_kit_install.InstalledReceipt, Error] {
  native_kit_install.acquire_installed(f.pin, f.expected, f.archive_cache, f.installed_cache, true)
}

proc refused(f: Fixture, message: Str) -> Result[Unit, Error] {
  match acquire(f) {
    Err(failure) => { assert message in failure.message }
    Ok(_) => { fail "invalid kit was installed or reused" }
  }
  Ok()
}

test test_install_and_verify_cache_hit { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-publish")?)?
  let first = acquire(f)?
  assert first.installation == "publish" and first.acquisition == "hit"
  assert first.path == first.path.resolve()?
  assert first.identity == f.expected
  assert first.manifest_sha256 == f.pin.manifest_sha256 and first.archive_sha256 == f.pin.archive.sha256
  assert (first.path / "bin/native-lex").read_text()? == TRANSLATOR
  assert (first.path / "artifacts/dependency.rlib").read_text()? == "artifacts/dependency.rlib"
  let second = acquire(f)?
  assert second.installation == "hit" and second.path == first.path
  assert (fs.children(f.installed_cache)? |> collect()).len() == 1
}

test test_refuses_mismatched_identity_and_members_before_publication { |ctx|
  for trial in [
    {fault: "manifest", detail: "manifest digest or mode mismatch"},
    {fault: "manifest-mode", detail: "manifest digest or mode mismatch"},
    {fault: "identity", detail: "manifest identity mismatch"},
    {fault: "invalid-row", detail: "invalid member"},
    {fault: "duplicate-row", detail: "invalid member"},
    {fault: "required", detail: "lacks required member"},
    {fault: "not-executable", detail: "non-executable tool"},
    {fault: "translator", detail: "translator digest mismatch"},
    {fault: "extra", detail: "unexpected member"},
    {fault: "directory", detail: "unexpected directory"},
    {fault: "missing", detail: "missing a manifest member"},
    {fault: "bytes", detail: "member digest, size or mode mismatch"},
    {fault: "mode", detail: "member digest, size or mode mismatch"},
    {fault: "duplicate", detail: "duplicate or invalid path"},
    {fault: "link", detail: "not a regular file or directory"},
    {fault: "hardlink", detail: "not a regular file or directory"},
  ] {
    let f = fixture(test.temp_dir(ctx, name: trial.fault)?, trial.fault)?
    refused(f, trial.detail)?
    assert !(f.installed_cache / f.pin.archive.sha256).exists(follow_symlinks: false)?
    assert (fs.children(f.installed_cache)? |> collect()).len() == 0
  }
}

test test_cached_tree_corruption_is_not_repaired { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-corrupt")?)?
  let installed = acquire(f)?
  let file = installed.path / "artifacts/dependency.rlib"
  file.write("changed")?
  refused(f, "member digest, size or mode mismatch")?
  assert file.read_text()? == "changed"
}

test test_cached_tree_refuses_links_and_unadmitted_files { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-extra")?)?
  let installed = acquire(f)?
  let extra = installed.path / ".unadmitted"
  extra.write("extra")?
  refused(f, "unexpected member")?
  extra.unlink()?
  let file = installed.path / "artifacts/dependency.rlib"
  file.unlink()?
  file.symlink(to: p"../bin/xsh")?
  refused(f, "not a canonical regular file")?
}

test test_cache_root_entry_must_be_a_directory { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-root")?)?
  f.installed_cache.mkdir()?
  let destination = f.installed_cache / f.pin.archive.sha256
  destination.write("not an installed kit")?
  refused(f, "not a canonical directory")?
  assert destination.read_text()? == "not an installed kit"
}

test test_archive_bytes_reverified_on_installed_cache_hit { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-archive")?)?
  let _ = acquire(f)?
  f.archive.write("changed archive")?
  refused(f, "no matching native kit archive")?
}

test test_installed_tree_refuses_a_link_to_a_component_prefix_sibling { |ctx|
  let f = fixture(test.temp_dir(ctx, name: "kit-prefix")?)?
  let installed = acquire(f)?
  let sibling = installed.path.parent() / f"{installed.path.name()}-other"
  sibling.mkdir()?
  let outside = sibling / "outside"
  outside.write("outside")?
  assert sibling.strip_prefix(installed.path) is Err(_)
  assert (installed.path / "artifacts").strip_prefix(installed.path)?.display() == "artifacts"
  let file = installed.path / "artifacts/dependency.rlib"
  file.unlink()?
  file.symlink(to: outside)?
  refused(f, "not a canonical regular file")?
  assert outside.read_text()? == "outside"
}

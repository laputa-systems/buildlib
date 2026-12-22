use release_assets
use targets

const REVISION = "0123456789abcdef0123456789abcdef01234567"
const LOCK_SHA = "0c030586945fe504b604ecc2e875c38ede400cd5cd73da9730302162e6b02c6f"
const EPOCH = 1700000000
const PYTHON_TAR = "32ad9a3f6cd3707c13efbcfa6fc98e7379f1ca20c98a754827f316036a7571b7"
const NONE_TAR = "92affd0c149c33f33d1b60b7e4f645b08b9e99eacdc766544b7d1b16620525f9"
const P_BIG_TAR = "0893019d94892d0df2d6d30689d467a48ffe062938febdfc44bfe3ccc882f16f"

proc manifest(extra: Map[Any] = {}) -> Result[Map[Any], Error] {
  release_assets.build_manifest("cpython", "3.15.1", "aarch64-apple-darwin", REVISION, LOCK_SHA, extra)
}

proc extra_of(text: Str) -> Result[Map[Any], Error] {
  Ok(json.decode(text)?.require(Map[Any])?)
}

proc make_tree(root: Path) -> Result[Path, Error] {
  for item in [
    {name: "bin/tool", data: bytes.from_text("#!/bin/sh\necho tool\n"), mode: 0o700},
    {name: "lib/libx.so", data: bytes.from_text("\u{7f}ELF-ish").repeat(50)?, mode: 0o600},
    {name: "lib/a-b", data: bytes.from_text("dash"), mode: 0o664},
    {name: "lib/a/inner", data: bytes.from_text("inner"), mode: 0o640},
    {name: "share/doc/LICENSE", data: bytes.from_text("licence é\n"), mode: 0o444},
    {name: "share/" + "long-name-".repeat(20)? + "/file", data: bytes.from_text("long"), mode: 0o644},
    {name: "café", data: bytes.from_text("non-ascii name").repeat(100)?, mode: 0o644},
    {name: "empty-file", data: bytes.from_text(""), mode: 0o644},
    {name: "block", data: bytes.from_text("x").repeat(512)?, mode: 0o644},
  ] {
    let path = fp"{root}/{item.name}"
    path.parent().mkdir(parents: true)?
    path.write(item.data, mode: item.mode)?
  }
  fs.symlink(p"libx.so", fp"{root}/lib/libx.so.1")?
  fp"{root}/empty".mkdir()?
  fs.symlink(p"lib", fp"{root}/linked-lib")?
  fs.symlink(Path("target-".repeat(20)?), fp"{root}/long-link")?
  Ok(root)
}

proc logical_name(entry: ArchiveEntry) -> Str {
  let shown = entry.path.display()
  if entry.kind == .Directory and shown.ends_with("/") {
    shown[0..shown.count_chars() - 1]
  } else {
    shown
  }
}

proc members(path: Path) -> Result[List[ArchiveEntry], Error] {
  Ok(archive.list(path, .Tar, compression: .Xz)? |> collect())
}

proc member_named(found: List[ArchiveEntry], name: Str) -> Result[ArchiveEntry, Error] {
  for entry in found {
    return Ok(entry) when entry.path.display() == name
  }
  Err(error.failure(f"no member {name}"))
}

proc release_directory(directory: Path) -> Result[Path, Error] {
  fp"{directory}/b.tar.xz".write(bytes.from_text("bravo"))
  fp"{directory}/a.tar.xz".write(bytes.from_text("alpha"))
  fp"{directory}/B.manifest.json".write(bytes.from_text("{}"))
  Ok(directory)
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

proc decompressed_sha(path: Path) -> Result[Str, Error] {
  let data = archive.decompress_bytes(path, .Xz)?
  Ok(hash.sha256(data).hex())
}

test test_asset_names_follow_the_contract {
  assert release_assets.archive_name("node", "26.12.1", "x86_64-unknown-linux-musl")? == "node-26.12.1-x86_64-unknown-linux-musl.tar.xz"
  assert release_assets.manifest_name("node", "26.12.1", "x86_64-unknown-linux-musl")? == "node-26.12.1-x86_64-unknown-linux-musl.manifest.json"
}

test test_asset_names_reject_unsafe_parts {
  for item in [
    {product: "../node", version: "1", target: "aarch64-apple-darwin"},
    {product: "node", version: "1/2", target: "aarch64-apple-darwin"},
    {product: "node", version: "", target: "aarch64-apple-darwin"},
    {product: "node", version: "1", target: "x86_64-linux-musl"},
  ] {
    assert release_assets.archive_name(item.product, item.version, item.target) is Err(_)
  }
  match release_assets.archive_name("node", "1/2", "aarch64-apple-darwin") {
    Err(release_assets.ReleaseError.Invalid {message}) => assert message == "invalid version for an asset name: '1/2'", message
    else => fail "an unsafe version was accepted"
  }
}

test test_manifest_has_required_fields_first_then_sorted_extras { |ctx|
  let directory = test.temp_dir(ctx, name: "release-manifest")?
  let built = manifest(extra_of("{\"toolchain\":{\"zeta\":1,\"alpha\":[{\"b\":1,\"a\":2}]},\"hardening\":true,\"archive\":{\"size\":5}}")?)?
  let path = release_assets.write_manifest(directory, built)?
  assert path.name() == "cpython-3.15.1-aarch64-apple-darwin.manifest.json"
  let text = path.read_text()?
  assert text == """{
  "schema_version": 1,
  "product": "cpython",
  "version": "3.15.1",
  "target": "aarch64-apple-darwin",
  "source_revision": "0123456789abcdef0123456789abcdef01234567",
  "sources_lock_sha256": "0c030586945fe504b604ecc2e875c38ede400cd5cd73da9730302162e6b02c6f",
  "archive": {
    "size": 5
  },
  "hardening": true,
  "toolchain": {
    "alpha": [
      {
        "a": 2,
        "b": 1
      }
    ],
    "zeta": 1
  }
}
""", text
  assert json.decode(text)?.require(Map[Any])? == built
}

test test_manifest_bytes_do_not_depend_on_extra_insertion_order { |ctx|
  let directory = test.temp_dir(ctx, name: "release-order")?
  let first = release_assets.write_manifest(fp"{directory}/a", manifest(extra_of("{\"x\":{\"b\":1,\"a\":2},\"y\":3}")?)?)?
  let second = release_assets.write_manifest(fp"{directory}/b", manifest(extra_of("{\"y\":3,\"x\":{\"a\":2,\"b\":1}}")?)?)?
  assert first.read_bytes()? == second.read_bytes()?
}

test test_manifest_has_canonical_complete_bytes { |ctx|
  let directory = test.temp_dir(ctx, name: "release-canonical")?
  let built = manifest(extra_of("{\"z\":[\"caf\\u00e9\",{\"ratio\":-0.000012,\"b\":2,\"a\":1}],\"a\":null}")?)?
  let path = release_assets.write_manifest(directory, built)?
  let expected = "{\n  \"schema_version\": 1,\n  \"product\": \"cpython\",\n  \"version\": \"3.15.1\",\n" +
    "  \"target\": \"aarch64-apple-darwin\",\n" +
    f"  \"source_revision\": \"{REVISION}\",\n  \"sources_lock_sha256\": \"{LOCK_SHA}\",\n" +
    "  \"a\": null,\n  \"z\": [\n    \"caf\\u00e9\",\n    {\n      \"a\": 1,\n      \"b\": 2,\n" +
    "      \"ratio\": -1.2e-05\n    }\n  ]\n}\n"
  assert path.read_bytes()? == bytes.from_text(expected)
}

test test_manifest_validation {
  for item in [
    {args: ["cpython", "3.15.1", "aarch64-apple-darwin", "abc123", LOCK_SHA, "{}"], message: "source_revision"},
    {args: ["cpython", "3.15.1", "aarch64-apple-darwin", "0123456789ABCDEF0123456789ABCDEF01234567", LOCK_SHA, "{}"], message: "source_revision"},
    {args: ["cpython", "3.15.1", "aarch64-apple-darwin", REVISION, "nope", "{}"], message: "sources_lock_sha256"},
    {args: ["cpython", "3.15.1", "x86_64-linux-musl", REVISION, LOCK_SHA, "{}"], message: "not supported"},
    {args: ["bad name", "3.15.1", "aarch64-apple-darwin", REVISION, LOCK_SHA, "{}"], message: "invalid product"},
    {args: ["cpython", "3.15.1", "aarch64-apple-darwin", REVISION, LOCK_SHA, "{\"product\":\"other\"}"], message: "redefine required fields"},
    {args: ["cpython", "3.15.1", "aarch64-apple-darwin", REVISION, LOCK_SHA, "{\"schema_version\":2}"], message: "redefine required fields"},
  ] {
    let extra = extra_of(item.args[5])?
    match release_assets.build_manifest(item.args[0], item.args[1], item.args[2], item.args[3], item.args[4], extra) {
      Err(release_assets.ReleaseError.Invalid {message}) => assert item.message in message, message
      Err(targets.TargetError.Unsupported {message}) => assert item.message in message, message
      Ok(_) => fail f"{json.encode(item.args)?} was accepted"
      Err(failure) => fail failure.message
    }
  }
}

test test_write_manifest_rechecks_required_fields { |ctx|
  let directory = test.temp_dir(ctx, name: "release-recheck")?
  var incomplete = manifest()?
  incomplete = incomplete.remove("source_revision")
  match release_assets.write_manifest(directory, incomplete) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "lacks required fields" in message, message
    else => fail "an incomplete manifest was written"
  }
  var wrong = manifest()?
  wrong = wrong.set("schema_version", 2)
  match release_assets.write_manifest(directory, wrong) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "schema_version" in message, message
    else => fail "schema 2 was written"
  }
  assert child_names(directory)? == []
}

test test_archive_round_trip_normalizes_metadata { |ctx|
  let directory = test.temp_dir(ctx, name: "release-archive")?
  let tree = make_tree(fp"{directory}/tree")?
  let archive_path = release_assets.create_archive(tree, fp"{directory}/out/p.tar.xz", EPOCH, prefix: "python")?
  assert archive_path == fp"{directory}/out/p.tar.xz"
  assert archive_path.read_bytes()?.starts_with(bytes.from_ints([253, 55, 122, 88, 90, 0])?)
  let found = members(archive_path)?
  let names = [logical_name(entry) for entry in found]
  assert names[0] == "python"
  assert names[1..] == (names[1..] |> sort |> collect()), names.join(" ")
  assert names.to_set().len() == names.len()
  for entry in found {
    assert entry.uid == 0 and entry.gid == 0 and entry.modified == EPOCH, entry.path.display()
  }
  let root = member_named(found, "python/")?
  assert root.kind == .Directory and root.mode == 493
  let empty = member_named(found, "python/empty/")?
  assert empty.kind == .Directory and empty.mode == 493
  assert member_named(found, "python/bin/tool")?.mode == 493
  assert member_named(found, "python/lib/libx.so")?.mode == 420
  assert member_named(found, "python/lib/a-b")?.mode == 420
  assert member_named(found, "python/share/doc/LICENSE")?.mode == 420
  assert member_named(found, "python/share/" + "long-name-".repeat(20)? + "/file")?.kind == .File
  assert member_named(found, "python/bin/")?.mode == 493
  assert member_named(found, "python/lib/")?.mode == 493
  let linked = member_named(found, "python/linked-lib")?
  assert linked.kind == .Symlink and linked.link_name?.display() == "lib"
  let link = member_named(found, "python/lib/libx.so.1")?
  assert link.kind == .Symlink and link.link_name?.display() == "libx.so" and link.mode == 511
  let long_link = member_named(found, "python/long-link")?
  assert long_link.kind == .Symlink and long_link.link_name?.display() == "target-".repeat(20)?
  assert member_named(found, "python/café")?.kind == .File
  assert member_named(found, "python/empty-file")?.kind == .File
  assert member_named(found, "python/block")?.kind == .File
  let extracted = fp"{directory}/extracted"
  archive.extract(archive_path, extracted, .Tar, compression: .Xz, links: .Contained)?
  assert fp"{extracted}/python/lib/libx.so".read_bytes()? == fp"{tree}/lib/libx.so".read_bytes()?
  assert fp"{extracted}/python/share/doc/LICENSE".read_text()? == "licence é\n"
  assert fp"{extracted}/python/café".read_bytes()? == bytes.from_text("non-ascii name").repeat(100)?
  assert fp"{extracted}/python/empty-file".read_bytes()?.len() == 0
  assert fp"{extracted}/python/block".read_bytes()?.len() == 512
  assert decompressed_sha(archive_path)? == PYTHON_TAR
}

test test_archive_without_prefix_has_no_root_entry { |ctx|
  let directory = test.temp_dir(ctx, name: "release-noprefix")?
  let tree = make_tree(fp"{directory}/tree")?
  let archive_path = release_assets.create_archive(tree, fp"{directory}/p.tar.xz", 0)?
  let found = members(archive_path)?
  assert logical_name(found[0]) == "bin"
  assert ! (found |> any { |entry| logical_name(entry) == "." })
  assert decompressed_sha(archive_path)? == NONE_TAR
  let other = release_assets.create_archive(tree, fp"{directory}/q.tar.xz", 8589934597, prefix: "p")?
  assert decompressed_sha(other)? == P_BIG_TAR
}

test test_archive_bytes_depend_only_on_content_and_arguments { |ctx|
  let directory = test.temp_dir(ctx, name: "release-deterministic")?
  let first = make_tree(fp"{directory}/one")?
  let second = fp"{directory}/two"
  let _ = make_tree(second)?
  let one = release_assets.create_archive(first, fp"{directory}/one.tar.xz", EPOCH, prefix: "p")?
  let two = release_assets.create_archive(second, fp"{directory}/two.tar.xz", EPOCH, prefix: "p")?
  assert one.read_bytes()? == two.read_bytes()?
  let again = release_assets.create_archive(first, fp"{directory}/again.tar.xz", EPOCH + 1, prefix: "p")?
  assert again.read_bytes()? != one.read_bytes()?
}

test test_archive_publication_is_atomic { |ctx|
  let directory = test.temp_dir(ctx, name: "release-atomic")?
  let tree = make_tree(fp"{directory}/tree")?
  let destination = fp"{directory}/p.tar.xz"
  destination.write(bytes.from_text("previous release"))
  fs.mkfifo(fp"{tree}/pipe", 0o600)?
  match release_assets.create_archive(tree, destination, EPOCH) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "unsupported file type" in message, message
    else => fail "a fifo was archived"
  }
  assert destination.read_text()? == "previous release"
  assert child_names(directory)? == ["p.tar.xz", "tree"]
}

test test_archive_rejects_bad_arguments { |ctx|
  let directory = test.temp_dir(ctx, name: "release-bad-args")?
  let tree = make_tree(fp"{directory}/tree")?
  let link = fp"{directory}/link"
  fs.symlink(tree, link)?
  let destination = fp"{directory}/a.tar.xz"
  match release_assets.create_archive(link, destination, 0) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "not a directory" in message, message
    else => fail "a symlink source was archived"
  }
  match release_assets.create_archive(fp"{directory}/missing", destination, 0) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "not a directory" in message, message
    else => fail "a missing source was archived"
  }
  match release_assets.create_archive(tree, destination, -1) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "mtime" in message, message
    else => fail "a negative mtime was accepted"
  }
  match release_assets.create_archive(tree, destination, 0, prefix: "../x") {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "prefix" in message, message
    else => fail "an escaping prefix was accepted"
  }
  assert ! destination.exists()?
  destination.write(bytes.from_text("previous archive"))
  for prefix in ["", "/absolute", "safe/../escape"] {
    match release_assets.create_archive(tree, destination, 0, prefix: prefix) {
      Err(release_assets.ReleaseError.Invalid {message}) => assert "prefix" in message, message
      else => fail f"prefix {prefix} was accepted"
    }
  }
  assert destination.read_text()? == "previous archive"
  assert child_names(directory)? == ["a.tar.xz", "link", "tree"]
}

test test_archive_execute_mode_uses_each_execute_bit_only { |ctx|
  let directory = test.temp_dir(ctx, name: "release-modes")?
  let tree = fp"{directory}/tree"
  tree.mkdir()?
  for item in [{name: "other-execute", mode: 0o401}, {name: "group-execute", mode: 0o410},
               {name: "group-write", mode: 0o420}, {name: "other-write", mode: 0o402}] {
    let path = fp"{tree}/{item.name}"
    path.write(item.name, mode: item.mode)?
  }
  let archive_path = release_assets.create_archive(tree, fp"{directory}/modes.tar.xz", 0)?
  let found = members(archive_path)?
  assert member_named(found, "group-execute")?.mode == 493
  assert member_named(found, "group-write")?.mode == 420
  assert member_named(found, "other-execute")?.mode == 493
  assert member_named(found, "other-write")?.mode == 420
}

test test_sha256sums_are_sorted_and_cover_every_other_asset { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-sums")?)?
  let sums = release_assets.write_sha256sums(directory)?
  assert sums == fp"{directory}/SHA256SUMS"
  let lines = sums.read_lines()?
  assert lines.len() == 3
  let names = [line.split("  ")[1] for line in lines]
  assert names == ["B.manifest.json", "a.tar.xz", "b.tar.xz"]
  let alpha = hash.sha256(bytes.from_text("alpha")).hex()
  assert lines[1] == f"{alpha}  a.tar.xz"
  release_assets.verify_sha256sums(directory)?
  let _ = release_assets.write_sha256sums(directory)?
  release_assets.verify_sha256sums(directory)?
  assert sums.read_lines()?.len() == 3
}

test test_sha256sums_satisfy_the_system_checker { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-system-sums")?)?
  let _ = release_assets.write_sha256sums(directory)?
  let result = run.capture --text /bin/sh -c "cd \"$1\" && if command -v sha256sum >/dev/null 2>&1; then sha256sum -c SHA256SUMS; else shasum -a 256 -c SHA256SUMS; fi" sh directory.display()
  assert result.status.ok, result.stdout + result.stderr
}

test test_verify_detects_each_kind_of_drift { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-drift")?)?
  let sums = release_assets.write_sha256sums(directory)?
  let original = sums.read_text()?
  fp"{directory}/a.tar.xz".write(bytes.from_text("tampered"))
  match release_assets.verify_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "digest mismatch for a.tar.xz" in message, message
    else => fail "tampering verified"
  }
  fp"{directory}/a.tar.xz".write(bytes.from_text("alpha"))
  fp"{directory}/extra.txt".write(bytes.from_text("new"))
  match release_assets.verify_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "does not cover" in message, message
    else => fail "an extra file verified"
  }
  fp"{directory}/extra.txt".remove()?
  fp"{directory}/b.tar.xz".remove()?
  match release_assets.verify_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "lists missing asset b.tar.xz" in message, message
    else => fail "a missing asset verified"
  }
  fp"{directory}/b.tar.xz".write(bytes.from_text("bravo"))
  let lines = sums.read_text()?.split("\n")
  let content = lines[0..lines.len() - 1]
  var reversed: List[Str] = []
  for line in content { reversed = [line] + reversed }
  for item in [
    {text: reversed.join(separator: "\n") + "\n", message: "not sorted"},
    {text: original + content[0] + "\n", message: "listed twice"},
    {text: original.replace("  ", with: " "), message: "malformed"},
    {text: original.trim_end(), message: "missing trailing newline"},
    {text: original + "../escape\n", message: "malformed line"},
    {text: original + ["0" for _ in range(64)].join(separator: "") + "  sub/c.tar.xz\n", message: "malformed line"},
    {text: original + ["0" for _ in range(64)].join(separator: "") + "  sub\\c.tar.xz\n", message: "malformed line"},
  ] {
    sums.write(item.text)
    match release_assets.verify_sha256sums(directory) {
      Err(release_assets.ReleaseError.Invalid {message}) => assert item.message in message, f"{item.message} not in {message}"
      else => fail f"{item.message} verified"
    }
  }
  sums.write(original)
  release_assets.verify_sha256sums(directory)?
}

test test_sums_reject_nested_or_unlistable_assets { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-unlistable")?)?
  fp"{directory}/sub".mkdir()?
  match release_assets.write_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "not a regular file" in message, message
    else => fail "a nested directory was listed"
  }
  fp"{directory}/sub".remove()?
  fp"{directory}/back\\slash".write(bytes.from_text("x"))
  match release_assets.write_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "cannot be listed" in message, message
    else => fail "a backslash name was listed"
  }
  fp"{directory}/back\\slash".remove()?
  let empty = fp"{ctx.temp_root}/empty-release"
  empty.mkdir()?
  match release_assets.write_sha256sums(empty) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "no assets" in message, message
    else => fail "an empty directory was listed"
  }
  match release_assets.verify_sha256sums(empty) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "cannot read" in message, message
    else => fail "an unchecksummed directory verified"
  }
}

test test_checksums_refuse_unsafe_assets_without_replacing_output { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-unsafe-sums")?)?
  let sums = release_assets.write_sha256sums(directory)?
  let previous = sums.read_bytes()?
  fp"{directory}/line\nbreak".write(bytes.from_text("unsafe name"))
  match release_assets.write_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "cannot be listed" in message, message
    else => fail "a newline name was listed"
  }
  assert sums.read_bytes()? == previous
  match release_assets.verify_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid) => {}
    else => fail "a newline name verified"
  }
  fp"{directory}/line\nbreak".remove()?
  fs.symlink(p"a.tar.xz", fp"{directory}/alias")?
  match release_assets.write_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "not a regular file" in message, message
    else => fail "a symlink asset was listed"
  }
  assert sums.read_bytes()? == previous
  match release_assets.verify_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid) => {}
    else => fail "a symlink asset verified"
  }
}

test test_checksum_utf8_reading_is_independent_of_text_locale { |ctx|
  let directory = release_directory(test.temp_dir(ctx, name: "release-utf8")?)?
  fp"{directory}/café.tar.xz".write(bytes.from_text("unicode asset"))
  env ({LC_ALL: "C"}) {
    let _ = release_assets.write_sha256sums(directory)?
    release_assets.verify_sha256sums(directory)?
  }?
}

test test_checksums_refuse_a_name_that_is_not_utf8 { |ctx|
  let directory = test.temp_dir(ctx, name: "release-bad-name")?
  let raw = Path.parse_bytes(bytes.concat([bytes.from_text(directory.display() + "/bad-"), bytes.from_ints([255])?]))?
  raw.write(bytes.from_text("x"), mode: 0o644)?
  match release_assets.write_sha256sums(directory) {
    Err(release_assets.ReleaseError.Invalid {message}) => assert "cannot be listed" in message, message
    else => fail "a non-UTF8 asset was listed"
  }
}

test test_archive_refuses_a_name_that_is_not_utf8 { |ctx|
  let directory = test.temp_dir(ctx, name: "release-tree-bad-name")?
  let tree = fp"{directory}/tree"
  tree.mkdir()?
  let raw = Path.parse_bytes(bytes.concat([bytes.from_text(tree.display() + "/bad-"), bytes.from_ints([255])?]))?
  raw.write(bytes.from_text("x"), mode: 0o644)?
  match release_assets.create_archive(tree, fp"{directory}/p.tar.xz", EPOCH) {
    Err(release_assets.ReleaseError.Invalid {message}) => {
      assert message == f"archive entry name is not UTF-8: {raw.name()}", message
    }
    else => fail "a non-UTF8 tree name was archived"
  }
  assert ! fp"{directory}/p.tar.xz".exists()?
}

test test_archive_sources_may_be_relative { |ctx|
  let directory = test.temp_dir(ctx, name: "release-relative")?
  fp"{directory}/tree/d".mkdir(parents: true)?
  fp"{directory}/tree/d/f".write(bytes.from_text("x"))
  for source in ["tree", "./tree", "tree/", "."] {
    let target = fp"{directory}/a-{source.replace("/", with: "_").replace(".", with: "dot")}.tar.xz"
    let _ = cd (if source == "." { fp"{directory}/tree" } else { directory }) {
      release_assets.create_archive(Path(source), target, 0)?
    }?
    let found = members(target)?
    assert [logical_name(entry) for entry in found] == ["d", "d/f"], source
  }
}

test test_checksums_cover_the_current_directory { |ctx|
  let directory = test.temp_dir(ctx, name: "release-current")?
  fp"{directory}/asset".write(bytes.from_text("x"))
  let _ = cd (directory) {
    let _ = release_assets.write_sha256sums(Path("."))?
    release_assets.verify_sha256sums(Path("."))?
  }?
  let digest = hash.sha256(bytes.from_text("x")).hex()
  assert fp"{directory}/SHA256SUMS".read_text()? == f"{digest}  asset\n"
}

test test_archive_rejects_unreadable_directory_without_replacing_archive { |ctx|
  if (unix.id()?).euid == 0 {
    test.skip("root ignores file permission bits, so chmod 0 cannot make a path unreadable")?
  }
  let directory = test.temp_dir(ctx, name: "release-unreadable")?
  let tree = make_tree(fp"{directory}/tree")?
  let destination = fp"{directory}/p.tar.xz"
  let _ = release_assets.create_archive(tree, destination, EPOCH)?
  let original = destination.read_bytes()?
  let locked = fp"{tree}/lib"
  let mode = fs.stat(locked, follow_symlinks: false)?.mode.bit_and(0o7777)
  locked.chmod(0)
  match release_assets.create_archive(tree, destination, EPOCH) {
    Err(failure) => assert failure.errno == 13, f"{failure.errno ?? -1}"
    Ok(_) => fail "an unreadable directory was archived"
  }
  assert destination.read_bytes()? == original
  assert child_names(directory)? == ["p.tar.xz", "tree"]
  locked.chmod(mode)
  let _ = release_assets.create_archive(tree, destination, EPOCH)?
  assert destination.read_bytes()? == original
}

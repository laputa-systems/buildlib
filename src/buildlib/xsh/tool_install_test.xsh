use archives
use tool_cache
use tool_install

const TRIPLE = "aarch64-apple-darwin"
const LINUX = "x86_64-unknown-linux-musl"
const LINUX_ARM = "aarch64-unknown-linux-musl"

type PinRec = {name: Str, size: Int, sha256: Str}
type EntryRec = {repository: Str, product: Str, tag: Str, version: Str, assets: Map[PinRec]}
type ArchiveSpec = {tool: Str, tag: Str, version: Str, triple: Str, archive: Path, sha256: Str?, size: Int?, name: Str?}
type Fixture = {lock: Path, directory: Path}

proc spec(tool: Str, tag: Str, version: Str, triple: Str, archive: Path, sha256: Str? = null, size: Int? = null, name: Str? = null) -> ArchiveSpec {
  ArchiveSpec(tool:, tag:, version:, triple:, archive:, sha256:, size:, name:)
}

proc fetch_fixture(url: Str, size: Int, dest: Path) -> Result[Unit, Error] {
  let _ = size
  let directory = env.get_or("INSTALL_FIXTURE", "")?
  let attempts = fp"{directory}/attempts"
  let before = if attempts.exists()? { attempts.read_text()? } else { "" }
  attempts.write(f"{before}{url}\n")
  let files = json.decode(fp"{directory}/urls.json".read_text()?)?.require(Map[Any])?
  if url not in files {
    return Err(tool_cache.CacheError.Unavailable("HTTP Error 404 Not Found"))
  }
  let name = files.get(url)?.require(Str)?
  let _ = fs.copy_file(fp"{directory}/{name}", dest)?
  Ok()
}

proc fixture_multi(ctx: TestContext, name: Str, specs: List[ArchiveSpec]) -> Result[Fixture, Error] {
  let directory = test.temp_dir(ctx, name: f"install-{name}")?
  var entries: Map[EntryRec] = {}
  var urls: Map[Str] = {}
  var index = 0
  for item in specs {
    let asset = item.name ?? tool_cache.expected_asset(item.tool, item.version, item.triple)?
    let repository = tool_cache.release_rules(item.tool)?.repository
    let data = item.archive.read_bytes()?
    let sha = item.sha256 ?? hash.sha256(data).hex()
    let sized = item.size ?? data.len()
    let local = f"asset-{index}.bin"
    fp"{directory}/{local}".write(data)
    let url = f"https://github.com/{repository}/releases/download/{item.tag}/{asset}"
    urls = urls.set(url, local)
    let assets: Map[PinRec] = {[item.triple]: PinRec(name: asset, size: sized, sha256: sha)}
    entries = entries.set(item.tool, EntryRec(repository:, product: item.tool, tag: item.tag, version: item.version, assets:))
    index += 1
  }
  fp"{directory}/urls.json".write(json.encode(urls)?)
  let lock = fp"{directory}/tools.lock.json"
  lock.write(json.encode({schema: 1, tools: entries})?)
  Ok(Fixture(lock:, directory:))
}

proc install_from(fixture: Fixture, tool: Str, cache: Path, triple: Str) -> Result[Path, Error] {
  let inner = env ({INSTALL_FIXTURE: fixture.directory.display()}) {
    tool_install.install(fixture.lock, tool, cache, triple, fetch_fixture)
  }?
  inner
}

proc check_from(fixture: Fixture, tools: List[Str], cache: Path, triple: Str, repair: Bool) -> Result[Bool, Error] {
  let options = tool_install.InstallOptions(lock: fixture.lock, cache: cache, target: triple, tools:)
  let inner = env ({INSTALL_FIXTURE: fixture.directory.display()}) {
    tool_install.check_selected(options, fetch_fixture, repair)
  }?
  inner
}

proc attempts(fixture: Fixture) -> Result[List[Str], Error] {
  let path = fp"{fixture.directory}/attempts"
  if !path.exists()? { return Ok([]) }
  Ok(path.read_lines()?)
}

proc mode_of(path: Path) -> Result[Int, Error] {
  Ok(fs.stat(path, follow_symlinks: false)?.mode.bit_and(0o7777))
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  if !directory.exists()? { return Ok([]) }
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

proc make_archive(ctx: TestContext, name: Str, members: List[archives.Member]) -> Result[Path, Error] {
  let directory = test.temp_dir(ctx, name: f"archive-{name}")?
  archives.write_xz_tar(fp"{directory}/{name}.tar.xz", members)
}

test test_install_downloads_extracts_and_caches { |ctx|
  let archive = make_archive(ctx, "rg", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\necho hi\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "flat-rg", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  let sha = hash.sha256(archive.read_bytes()?).hex()
  assert bindir == fp"{cache}/rg/{sha}"
  assert fp"{bindir}/rg".read_bytes()? == bytes.from_text("#!/bin/sh\necho hi\n")
  assert mode_of(fp"{bindir}/rg")? == 493
  assert ! fp"{bindir}/rg-{TRIPLE}".exists()?
  assert child_names(bindir)? == [".buildlib-manifest", "rg"]
  assert attempts(fixture)? == [f"https://github.com/laputa-systems/rg/releases/download/t1/rg-{TRIPLE}.tar.xz"]
  assert tool_cache.cached_directory(fixture.lock, "rg", cache, TRIPLE)? == bindir
}

test test_install_bare_archives_publish_command_names { |ctx|
  for tool in ["rg", "fd", "jaq", "ast-grep"] {
    let archive = make_archive(ctx, tool, [archives.file(f"{tool}-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
    let fixture = fixture_multi(ctx, f"bare-{tool}", [spec(tool, "t1", "", TRIPLE, archive)])?
    let cache = fp"{fixture.directory}/cache"
    let bindir = install_from(fixture, tool, cache, TRIPLE)?
    assert fp"{bindir}/{tool}".is_file()?
    assert mode_of(fp"{bindir}/{tool}")? == 493
    assert ! fp"{bindir}/{tool}-{TRIPLE}".exists()?
  }
}

test test_install_kache_pairs_locked_binaries { |ctx|
  let frontend = make_archive(ctx, "kache", [archives.file(f"kache-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache\n"), 0o700)])?
  let engine = make_archive(ctx, "kache-engine", [archives.file(f"kache-engine-{TRIPLE}", bytes.from_text("#!/bin/sh\necho kache-engine\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "kache", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "release-kache", "", TRIPLE, engine),
  ])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "kache", cache, TRIPLE)?
  assert fp"{bindir}/kache".read_bytes()? == bytes.from_text("#!/bin/sh\necho kache\n")
  assert fp"{bindir}/kache-engine".read_bytes()? == bytes.from_text("#!/bin/sh\necho kache-engine\n")
  assert child_names(bindir)? == [".buildlib-manifest", "kache", "kache-engine"]
  assert attempts(fixture)?.len() == 2
  assert install_from(fixture, "kache", cache, TRIPLE)? == bindir
  assert attempts(fixture)?.len() == 2
  let mismatched = fixture_multi(ctx, "kache-mismatch", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "other-release", "", TRIPLE, engine),
  ])?
  match install_from(mismatched, "kache", cache, TRIPLE) {
    Err(tool_cache.CacheError.Unavailable {message}) => assert message == "kache and kache-engine must pin the same release tag", message
    else => fail "mismatched kache tags were installed"
  }
  let missing = make_archive(ctx, "kache-engine-missing", [archives.file("unrelated-program", bytes.from_text("no"), 0o700)])?
  let bad = fixture_multi(ctx, "kache-missing", [
    spec("kache", "release-kache", "", TRIPLE, frontend),
    spec("kache-engine", "release-kache", "", TRIPLE, missing),
  ])?
  match install_from(bad, "kache", fp"{bad.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"kache-engine-{TRIPLE}.tar.xz: missing executable kache-engine-{TRIPLE}", message
    else => fail "an engine archive without its binary was installed"
  }
}

test test_install_shuck_alias_and_refusal { |ctx|
  let archive = make_archive(ctx, "shuck", [archives.file(f"shuck-{TRIPLE}", bytes.from_text("#!/bin/sh\necho shellcheck\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "shuck", [spec("shuck", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "shuck", cache, TRIPLE)?
  assert child_names(bindir)? == [".buildlib-manifest", "shellcheck", "shuck"]
  assert fp"{bindir}/shellcheck".readlink()?.display() == "shuck"
  assert tool_cache.cached_directory(fixture.lock, "shuck", cache, TRIPLE)? == bindir
  let conflicting = make_archive(ctx, "shuck-alias", [
    archives.file(f"shuck-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("shellcheck", bytes.from_text("#!/bin/sh\n"), 0o700),
  ])?
  let bad = fixture_multi(ctx, "shuck-conflict", [spec("shuck", "t1", "", TRIPLE, conflicting)])?
  match install_from(bad, "shuck", fp"{bad.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"shuck-{TRIPLE}.tar.xz: archive already has shellcheck", message
    else => fail "an archive shipping shellcheck was installed"
  }
  assert child_names(fp"{bad.directory}/cache/shuck")? == []
}

test test_install_wrapped_mold_and_git_layouts { |ctx|
  let cmake = make_archive(ctx, "cmake", [
    archives.directory("cmake-4.4.5-x/"), archives.directory("cmake-4.4.5-x/bin/"),
    archives.file("cmake-4.4.5-x/bin/cmake", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("cmake-4.4.5-x/README", bytes.from_text("readme\n")),
  ])?
  let fixture = fixture_multi(ctx, "cmake", [spec("cmake", "t1", "4.4.5", LINUX_ARM, cmake)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "cmake", cache, LINUX_ARM)?
  assert fp"{bindir}/cmake".is_file()?
  assert bindir.parent().name() == hash.sha256(cmake.read_bytes()?).hex()
  assert ! fp"{bindir.parent().parent()}/cmake-4.4.5-x".exists()?
  let members = [
    archives.directory("mold-3.0.0-aarch64-linux-musl/"),
    archives.directory("mold-3.0.0-aarch64-linux-musl/bin/"),
    archives.file("mold-3.0.0-aarch64-linux-musl/bin/mold", bytes.from_text("#!/bin/sh\n"), 0o700),
  ]
  let mold = make_archive(ctx, "mold", members)?
  let mold_fixture = fixture_multi(ctx, "mold", [spec("mold", "mold-musl-3.0.0", "3.0.0", LINUX_ARM, mold)])?
  let mold_bindir = install_from(mold_fixture, "mold", fp"{mold_fixture.directory}/cache", LINUX_ARM)?
  assert fp"{mold_bindir}/mold".is_file()?
  let name = "mold-3.0.0-aarch64-linux-musl.tar.gz"
  let old = archives.write_tar(fp"{ctx.temp_root}/{name}", members)?
  let gzip = fixture_multi(ctx, "gzip", [spec("mold", "mold-musl-3.0.0", "3.0.0", LINUX_ARM, old, name:)])?
  let legacy = install_from(gzip, "mold", fp"{gzip.directory}/cache", LINUX_ARM)?
  assert fp"{legacy}/mold".read_text()? == "#!/bin/sh\n"
  assert attempts(gzip)? == [f"https://github.com/joshuarli/mold/releases/download/mold-musl-3.0.0/{name}"]
  let git_flat = make_archive(ctx, "git-flat", [
    archives.file("git", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.hardlink("git-shell", "git"),
  ])?
  let git_fixture = fixture_multi(ctx, "git-flat", [spec("git", "t1", "2.50.0", TRIPLE, git_flat)])?
  let git_cache = fp"{git_fixture.directory}/cache"
  let git_root = install_from(git_fixture, "git", git_cache, TRIPLE)?
  assert git_root == fp"{git_cache}/git/{hash.sha256(git_flat.read_bytes()?).hex()}"
  assert fp"{git_root}/git".is_file()? and fp"{git_root}/git-shell".is_file()?
  let git_bin = make_archive(ctx, "git-bin", [
    archives.directory("bin/"), archives.file("bin/git", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.directory("libexec/"), archives.directory("libexec/git-core/"),
    archives.symlink("libexec/git-core/git-upload-pack", "../../bin/git"),
  ])?
  let bin_fixture = fixture_multi(ctx, "git-bin", [spec("git", "t1", "2.51.0", TRIPLE, git_bin)])?
  let bin_cache = fp"{bin_fixture.directory}/cache"
  let bin_dir = install_from(bin_fixture, "git", bin_cache, TRIPLE)?
  assert fp"{bin_dir}/git".is_file()?
  assert fp"{bin_dir}/git".parent().name() == "bin"
}

test test_install_rejects_unsafe_archive_members_and_link_targets { |ctx|
  let path_cases = ["../evil", "/abs/evil", "a/../../evil", "..", "a/../b", ".", "./"]
  var index = 0
  for name in path_cases {
    let archive = make_archive(ctx, f"badpath-{index}", [archives.file(name, bytes.from_text("x"))])?
    let fixture = fixture_multi(ctx, f"badpath-{index}", [spec("rg", "t1", "", TRIPLE, archive)])?
    let outcome = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)
    let message = match outcome {
      Err(failure) => failure.message
      Ok(_) => {
        assert false, f"{name} was installed"
        ""
      }
    }
    assert "Unsafe" in message or "Corrupt" in message or "verified archive lacks a usable declared executable" in message, f"{name}: {message}"
    assert child_names(fp"{fixture.directory}/cache/rg")? == []
    index += 1
  }
  let link_cases = [
    {target: "", message: "unsafe archive link target: ''"},
    {target: "..", message: "archive link escapes the root: '..'"},
    {target: "../x", message: "archive link escapes the root: '../x'"},
    {target: "../../x", message: "archive link escapes the root: '../../x'"},
  ]
  var link_index = 0
  for item in link_cases {
    let entries = if item.target == "../../x" {
      [archives.symlink("sub/l", item.target), archives.directory("sub/")]
    } else {
      [archives.symlink("l", item.target)]
    }
    let archive = make_archive(ctx, f"badlink-{link_index}", entries)?
    let fixture = fixture_multi(ctx, f"badlink-{link_index}", [spec("rg", "t1", "", TRIPLE, archive)])?
    let message = match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
      Err(failure) => failure.message
      Ok(_) => {
        assert false, f"{item.target} was installed"
        ""
      }
    }
    assert "Unsafe" in message or "Corrupt" in message, f"{item.target}: {message}"
    link_index += 1
  }
}

test test_install_refuses_writes_through_escaping_links_and_rolls_back { |ctx|
  let archive = make_archive(ctx, "through", [
    archives.symlink("s", "."), archives.symlink("a", "s/.."), archives.file("a/evil", bytes.from_text("x"))])?
  let fixture = fixture_multi(ctx, "through", [spec("rg", "t1", "", TRIPLE, archive)])?
  let message = match install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE) {
    Err(failure) => failure.message
    Ok(_) => {
      assert false, "an archive writing through a link was installed"
      ""
    }
  }
  assert "Unsafe" in message or "member path escapes the root: 'a/evil'" in message, message
  assert ! (fs.children(fixture.directory)? |> any { |entry| entry.name == "evil" })
  let rollback = make_archive(ctx, "rollback", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700),
    archives.file("../outside", bytes.from_text("wrong"))])?
  let second = fixture_multi(ctx, "rollback", [spec("rg", "t1", "", TRIPLE, rollback)])?
  assert install_from(second, "rg", fp"{second.directory}/cache", TRIPLE) is Err(_)
  assert child_names(fp"{second.directory}/cache/rg")? == []
  assert ! fp"{second.directory.parent()}/outside".exists()?
}

test test_install_accepts_inside_symlinks_and_replaces_names { |ctx|
  let archive = make_archive(ctx, "inside", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.directory("lib/"), archives.file("lib/libfoo.so.1", bytes.from_text("elf\n")),
    archives.symlink("lib/libfoo.so", "libfoo.so.1"),
    archives.symlink("dup", "first"), archives.symlink("dup", "second"),
    archives.directory("sub/"), archives.symlink("sub/up", "../ok"), archives.file("ok", bytes.from_text("target\n")),
    archives.symlink("alias", "ok"), archives.file("alias", bytes.from_text("updated\n")),
  ])?
  let fixture = fixture_multi(ctx, "inside", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  let link = fp"{bindir}/lib/libfoo.so"
  assert link.is_symlink()?
  assert link.readlink()?.display() == "libfoo.so.1"
  assert fp"{bindir}/lib/libfoo.so.1".is_file()?
  assert fp"{bindir}/dup".readlink()?.display() == "second"
  assert fp"{bindir}/sub/up".readlink()?.display() == "../ok"
  assert fp"{bindir}/ok".is_file()?
  assert fp"{bindir}/alias".is_symlink()? or fp"{bindir}/alias".is_file()?
  assert fp"{bindir}/ok".read_bytes()? == bytes.from_text("updated\n") or fp"{bindir}/alias".read_bytes()? == bytes.from_text("updated\n")
}

test test_install_nested_out_of_order_members { |ctx|
  let archive = make_archive(ctx, "nested", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o755),
    archives.file("deep/nested/dir/tool", bytes.from_text("data\n")),
    archives.file("deep/nested/dir/tool2", bytes.from_text("more\n")),
    archives.directory("deep/nested/dir/"), archives.directory("deep/nested/"),
    archives.directory("deep/"), archives.directory("deep/"),
    archives.directory("lonely/a/b/c/"),
  ])?
  let fixture = fixture_multi(ctx, "nested", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert fp"{bindir}/deep/nested/dir/tool".is_file()?
  assert fp"{bindir}/lonely/a/b/c".is_dir()?
}

test test_install_member_mode_defaults_and_preserves { |ctx|
  let archive = make_archive(ctx, "modes", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o755),
    archives.file("plain", bytes.from_text("x\n"), 0),
    archives.file("exec", bytes.from_text("x\n"), 0o755),
    archives.file("odd", bytes.from_text("x\n"), 0o640),
  ])?
  let fixture = fixture_multi(ctx, "modes", [spec("rg", "t1", "", TRIPLE, archive)])?
  let bindir = install_from(fixture, "rg", fp"{fixture.directory}/cache", TRIPLE)?
  assert mode_of(fp"{bindir}/plain")? == 0o644
  assert mode_of(fp"{bindir}/exec")? == 0o755
  assert mode_of(fp"{bindir}/odd")? == 0o640
}

test test_install_rejects_missing_bin_and_symlink_top { |ctx|
  let missing_bin = make_archive(ctx, "cmake-missing", [
    archives.directory("cmake-4.4.5-x/"), archives.file("cmake-4.4.5-x/README", bytes.from_text("x\n"))])?
  let fixture = fixture_multi(ctx, "missing-bin", [spec("cmake", "t1", "4.4.5", TRIPLE, missing_bin)])?
  match install_from(fixture, "cmake", fp"{fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive has no bin directory", message
    else => fail "a wrapped archive without bin was installed"
  }
  let flat = make_archive(ctx, "cmake-flat", [archives.file("README", bytes.from_text("x"))])?
  let flat_fixture = fixture_multi(ctx, "flat-cmake", [spec("cmake", "t1", "4.4.5", TRIPLE, flat)])?
  match install_from(flat_fixture, "cmake", fp"{flat_fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive lacks a single top-level directory", message
    else => fail "a flat wrapped archive was installed"
  }
  let symlink_top = make_archive(ctx, "cmake-symlink", [archives.symlink("only", "target")])?
  let link_fixture = fixture_multi(ctx, "link-cmake", [spec("cmake", "t1", "4.4.5", TRIPLE, symlink_top)])?
  match install_from(link_fixture, "cmake", fp"{link_fixture.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "cmake: archive lacks a single top-level directory", message
    else => fail "a single symlink top was installed"
  }
}

test test_install_rejects_digest_size_and_missing_archives { |ctx|
  let archive = make_archive(ctx, "digest", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let bad_sha = fixture_multi(ctx, "bad-sha", [spec("rg", "t1", "", TRIPLE, archive, sha256: "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff")])?
  match install_from(bad_sha, "rg", fp"{bad_sha.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "served sha256" in message and "pinned ffffffffffff" in message, message
    else => fail "a wrong digest was accepted"
  }
  assert child_names(fp"{bad_sha.directory}/cache/rg")? == []
  let bad_size = fixture_multi(ctx, "bad-size", [spec("rg", "t1", "", TRIPLE, archive, size: archive.read_bytes()?.len() + 1)])?
  match install_from(bad_size, "rg", fp"{bad_size.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "served" in message and "pinned" in message, message
    else => fail "a wrong size was accepted"
  }
  assert child_names(fp"{bad_size.directory}/cache/rg")? == []
  let missing = fixture_multi(ctx, "missing-url", [spec("rg", "t1", "", TRIPLE, archive)])?
  let urls = fp"{missing.directory}/urls.json"
  urls.write("{}")
  match install_from(missing, "rg", fp"{missing.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert "no URL served the pinned bytes" in message, message
    else => fail "a missing archive was installed"
  }
  let notice = make_archive(ctx, "notice", [archives.file("NOTICE", bytes.from_text("notice"))])?
  let no_program = fixture_multi(ctx, "no-program", [spec("rg", "t1", "", TRIPLE, notice)])?
  match install_from(no_program, "rg", fp"{no_program.directory}/cache", TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == "rg: verified archive lacks a usable declared executable", message
    else => fail "an archive without its declared program was installed"
  }
  assert child_names(fp"{no_program.directory}/cache/rg")? == []
}

test test_install_cache_hit_makes_no_request_and_caches_pair { |ctx|
  let archive = make_archive(ctx, "hit", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "cache-hit", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let first = install_from(fixture, "rg", cache, TRIPLE)?
  let before = attempts(fixture)?.len()
  let second = install_from(fixture, "rg", cache, TRIPLE)?
  assert second == first
  assert attempts(fixture)?.len() == before
  let not_dir = fp"{cache}/fd"
  not_dir.write("not a directory")
  let fd_archive = make_archive(ctx, "fd", [archives.file(f"fd-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fd_fixture = fixture_multi(ctx, "fd-lock", [spec("fd", "t1", "", TRIPLE, fd_archive)])?
  let fd_cache = fp"{fd_fixture.directory}/cache"
  let fd_key = hash.sha256(fd_archive.read_bytes()?).hex()
  fp"{fd_cache}/fd".mkdir(parents: true)?
  fp"{fd_cache}/fd/{fd_key}".write("not a directory")
  match install_from(fd_fixture, "fd", fd_cache, TRIPLE) {
    Err(tool_cache.CacheError.Invalid {message}) => assert message == f"fd: cache path {fd_cache}/fd/{fd_key} is not a directory", message
    else => fail "a file at the cache path was accepted"
  }
}

test test_verify_and_repair_manifests { |ctx|
  let archive = make_archive(ctx, "verify", [
    archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\nexit 0\n"), 0o700),
    archives.file("README", bytes.from_text("readme\n"), 0o644),
  ])?
  let fixture = fixture_multi(ctx, "verify", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let manifest = bindir / ".buildlib-manifest"
  assert manifest.read_text()?.starts_with("buildlib-manifest 1\n")
  assert "README" in manifest.read_text()?
  let fetches = attempts(fixture)?.len()
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert attempts(fixture)?.len() == fetches
  let program = fp"{bindir}/rg"
  program.write("#!/bin/sh\nexit 9\n", mode: 0o700)
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  let before_repair = program.read_bytes()?
  assert ! (before_repair == bytes.from_text("#!/bin/sh\nexit 0\n"))
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert program.read_bytes()? == bytes.from_text("#!/bin/sh\nexit 0\n")
  fp"{bindir}/README".write("changed\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert fp"{bindir}/README".read_text()? == "readme\n"
  manifest.remove()?
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert manifest.exists()?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
}

test test_verify_reports_unusable_or_malformed_entries { |ctx|
  let archive = make_archive(ctx, "badverify", [archives.file(f"rg-{TRIPLE}", bytes.from_text("#!/bin/sh\n"), 0o700)])?
  let fixture = fixture_multi(ctx, "badverify", [spec("rg", "t1", "", TRIPLE, archive)])?
  let cache = fp"{fixture.directory}/cache"
  let bindir = install_from(fixture, "rg", cache, TRIPLE)?
  fp"{bindir}/.buildlib-manifest".write("not a manifest\n")
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  fp"{bindir}/rg".chmod(0o644)
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  fp"{bindir}/rg".remove()?
  assert ! check_from(fixture, ["rg"], cache, TRIPLE, false)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, true)?
  assert check_from(fixture, ["rg"], cache, TRIPLE, false)?
}

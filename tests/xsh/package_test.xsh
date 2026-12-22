const URL = "https://example.invalid/releases/release-example/buildlib-xsh.zip"
const SYSTEM_ATTRIBUTES = 2175008768

type ZipMember = {name: Str, data: Bytes, crc: Int, external: Int, central_version: Int}

proc field(data: Bytes, offset: Int, width: Int) -> Result[Int, Error] {
  bytes.unpack_le(data.slice(offset, width), width)
}

proc zip_members(data: Bytes) -> Result[List[ZipMember], Error> {
  var members: List[ZipMember] = []
  var offset = 0
  loop {
    let sig = field(data, offset, 4)?
    if sig != 67324752 {
      break
    }
    let version = field(data, offset + 4, 2)?
    let flags = field(data, offset + 6, 2)?
    let method = field(data, offset + 8, 2)?
    let time_of_day = field(data, offset + 10, 2)?
    let date = field(data, offset + 12, 2)?
    let crc = field(data, offset + 14, 4)?
    let compressed = field(data, offset + 18, 4)?
    let uncompressed = field(data, offset + 22, 4)?
    let name_len = field(data, offset + 26, 2)?
    let extra_len = field(data, offset + 28, 2)?
    let name = data.slice(offset + 30, name_len).utf8()?
    let body = data.slice(offset + 30 + name_len + extra_len, uncompressed)
    assert version == 20 and flags == 0 and method == 0 and time_of_day == 0 and date == 33, name
    assert compressed == uncompressed and crc == hash.crc32(body), name
    members += [ZipMember(name:, data: body, crc:, external: 0, central_version: 0)]
    offset += 30 + name_len + extra_len + uncompressed
  }
  let end = data.len() - 22
  assert field(data, end, 4)? == 101010256
  let count = field(data, end + 10, 2)?
  let central_size = field(data, end + 12, 4)?
  let central_offset = field(data, end + 16, 4)?
  assert count == members.len() and central_size + central_offset == end
  var cursor = central_offset
  for index in range(count) {
    assert field(data, cursor, 4)? == 33639248
    let made_by = field(data, cursor + 4, 2)?
    let name_len = field(data, cursor + 28, 2)?
    let extra_len = field(data, cursor + 30, 2)?
    let comment_len = field(data, cursor + 32, 2)?
    let external = field(data, cursor + 38, 4)?
    let local = field(data, cursor + 42, 4)?
    let name = data.slice(cursor + 46, name_len).utf8()?
    assert made_by == 788 and external == SYSTEM_ATTRIBUTES and comment_len == 0 and extra_len == 0, name
    assert name == members[index].name, name
    assert local < central_offset, name
    cursor += 46 + name_len + extra_len + comment_len
  }
  Ok(members)
}

proc source_modules(modules: Path) -> Result[List[Str], Error> {
  let entries = fs.children(modules)? |> collect()
  Ok([entry.name for entry in entries if entry.name.ends_with(".xsh") and !entry.name.ends_with("_test.xsh")] |> sort |> collect())
}

proc temporary(ctx: TestContext, name: Str) -> Result[Path, Error] {
  Ok(test.temp_dir(ctx, name: name)?)
}

test test_standalone_xsh_archive_is_deterministic_and_matches_its_lock { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = fp"{root}/src/buildlib/xsh"
  let directory = temporary(ctx, "package-output")?
  let first = fp"{directory}/first.zip"
  let second = fp"{directory}/second.zip"
  var locks: List[Str] = []
  for output in [first, second] {
    let ran = run.capture --text "$ctx.xsh_bin" $package -- --url $URL $output
    assert ran.status.ok, ran.stderr
    locks += [ran.stdout]
  }
  let body = first.read_bytes()?
  assert body == second.read_bytes()?
  assert locks[0] == locks[1]
  let names = source_modules(modules)?
  let source: Map[Bytes] = {}
  var source_map: Map[Bytes] = source
  for name in names {
    source_map = source_map.set(name, fp"{modules}/{name}".read_bytes()?)
  }
  assert "check_graph.xsh" in names and "tool_cache.xsh" in names and "tool_install.xsh" in names and "tool_selection.xsh" in names
  let members = zip_members(body)?
  assert [member.name for member in members] == names
  for member in members {
    assert member.data == source_map.get(member.name)?
  }
  var expected_lines: List[Str] = [f"archive {URL} {body.len()} {hash.sha256(body).hex()}"]
  for name in names {
    expected_lines += [f"module {name} {hash.sha256(source_map.get(name)?).hex()}"]
  }
  assert locks[0].lines() == expected_lines
}

proc git(root: Path, arguments: List[Str]) -> Result[Str, Error] {
  let ran = run.capture --text git -C $root -c user.name=Fixture -c "user.email=fixture@example.invalid" -c commit.gpgsign=false @arguments
  guard ran.status.ok else { fail ran.stderr }
  Ok(ran.stdout.trim())
}

test test_release_stage_uses_the_exact_commit { |ctx|
  let root = fs.gitroot()?
  let directory = temporary(ctx, "stage-repo")?
  let repo = fp"{directory}/repo"
  fp"{repo}/scripts".mkdir(parents: true)?
  for name in ["package_xsh.xsh", "stage_xsh_release.xsh"] {
    fp"{repo}/scripts/{name}".write(fp"{root}/scripts/{name}".read_bytes()?)
  }
  let module = fp"{repo}/src/buildlib/xsh/tool_cache.xsh"
  module.parent().mkdir(parents: true)?
  module.write("## committed module\n")
  let runtime = fp"{repo}/bootstrap/xsh-runtime.lock"
  runtime.parent().mkdir(parents: true)?
  let runtime_rows = [
    f"aarch64-apple-darwin https://example.invalid/xsh 12 {["a" for _ in range(64)].join(separator: "")} {["b" for _ in range(40)].join(separator: "")}",
    f"x86_64-unknown-linux-musl https://example.invalid/xsh 13 {["c" for _ in range(64)].join(separator: "")} {["d" for _ in range(40)].join(separator: "")}",
  ]
  runtime.write(runtime_rows.join(separator: "\n") + "\n")
  let _ = git(repo, ["init", "-q"])?
  let _ = git(repo, ["add", "."])?
  let _ = git(repo, ["commit", "-qm", "fixture"])?
  let commit = git(repo, ["rev-parse", "HEAD"])?
  module.write("## dirty worktree\n")
  let stage = fp"{directory}/stage"
  let ran = run.capture --text "$ctx.xsh_bin" fp"{repo}/scripts/stage_xsh_release.xsh" -- $commit $stage
  assert ran.status.ok, ran.stderr
  let bundle_path = fp"{stage}/assets/buildlib-xsh.zip"
  let members = zip_members(bundle_path.read_bytes()?)?
  assert [member.name for member in members] == ["tool_cache.xsh"]
  assert members[0].data == bytes.from_text("## committed module\n")
  var receipt: Map[Str] = {}
  for line in fp"{stage}/promotion-receipt.txt".read_lines()? {
    let parts = line.split(" ", maxsplit: 1)
    receipt = receipt.set(parts[0], parts[1])
  }
  let zip_bytes = bundle_path.read_bytes()?
  assert receipt.get("state")? == "staged-only"
  assert receipt.get("source_revision")? == commit
  assert receipt.get("archive_url")? == f"https://github.com/laputa-systems/buildlib/releases/download/release-{commit}/buildlib-xsh.zip"
  assert receipt.get("archive_bytes")? == f"{zip_bytes.len()}"
  assert receipt.get("archive_sha256")? == hash.sha256(zip_bytes).hex()
  assert receipt.get("library_lock_sha256")? == hash.sha256(fp"{stage}/xsh-library.lock".read_bytes()?).hex()
  assert fp"{stage}/assets/SHA256SUMS".read_text()? == f"{hash.sha256(zip_bytes).hex()}  buildlib-xsh.zip\n"
  let module_digest = hash.sha256(bytes.from_text("## committed module\n")).hex()
  assert fp"{stage}/xsh-library.lock".read_lines()? == [
    runtime_rows[0], runtime_rows[1],
    f"archive {receipt.get("archive_url")?} {zip_bytes.len()} {hash.sha256(zip_bytes).hex()}",
    f"module tool_cache.xsh {module_digest}",
  ]
  let rejected = run.capture --text "$ctx.xsh_bin" fp"{repo}/scripts/stage_xsh_release.xsh" -- $commit $stage
  assert rejected.status.exit_code()? == 1
  assert "output already exists" in rejected.stderr
}

test test_release_stage_is_deterministic_and_validates_arguments { |ctx|
  let root = fs.gitroot()?
  let directory = temporary(ctx, "stage-deterministic")?
  let commit = git(root, ["rev-parse", "HEAD"])?
  let first = fp"{directory}/first"
  let second = fp"{directory}/second"
  let one = run.capture --text "$ctx.xsh_bin" fp"{root}/scripts/stage_xsh_release.xsh" -- $commit $first
  assert one.status.ok, one.stderr
  let two = run.capture --text "$ctx.xsh_bin" fp"{root}/scripts/stage_xsh_release.xsh" -- $commit $second
  assert two.status.ok, two.stderr
  for name in ["assets/buildlib-xsh.zip", "assets/SHA256SUMS", "xsh-library.lock", "promotion-receipt.txt"] {
    assert fp"{first}/{name}".read_bytes()? == fp"{second}/{name}".read_bytes()?, name
  }
  let bad = run.capture --text "$ctx.xsh_bin" fp"{root}/scripts/stage_xsh_release.xsh" -- abc $first
  assert bad.status.exit_code()? == 1
  assert "source revision must be a full commit SHA" in bad.stderr
  let relative = run.capture --text "$ctx.xsh_bin" fp"{root}/scripts/stage_xsh_release.xsh" -- $commit relative-out
  assert relative.status.exit_code()? == 1
  assert "output must be an absolute path" in relative.stderr
}

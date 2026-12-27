const URL = "https://example.invalid/releases/release-example/buildlib-xsh.zip"
const SYSTEM_ATTRIBUTES = 2175008768

type ZipMember = {name: Str, data: Bytes, crc: Int, external: Int, central_version: Int}
type ArgumentCase = {arguments: List[Str], message: Str}
type ModuleCase = {entry: Str, message: Str}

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

proc nested_root(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = test.temp_dir(ctx, name: name)?
  fp"{root}/mcp".mkdir(parents: true)?
  fp"{root}/mcp/protocol.xsh".write("export pure text() -> Str { \"nested\" }\n")
  fp"{root}/mcp/client.xsh".write("use mcp.protocol\n\nexport pure value() -> Str { protocol.text() }\n")
  fp"{root}/mcp.xsh".write("use mcp.client\n\nexport pure hello() -> Str { client.value() }\n")
  fp"{root}/mcp/extra.xsh".write("export const extra = 1\n")
  fp"{root}/mcp/notes.txt".write("not a module\n")
  fp"{root}/hillclimb".mkdir()
  fp"{root}/hillclimb/runner.xsh".write("export const runner = 1\n")
  Ok(root)
}

proc module_lines(names: List[Str], root: Path) -> Result[List[Str], Error> {
  var lines: List[Str] = []
  for name in names {
    let digest = hash.sha256(fp"{root}/{name}".read_bytes()?).hex()
    lines += [f"module {name} {digest}"]
  }
  Ok(lines)
}

test test_nested_package_is_deterministic_and_exports_the_transitive_closure { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = nested_root(ctx, "nested-package")?
  let directory = temporary(ctx, "nested-output")?
  let first = fp"{directory}/first.zip"
  let second = fp"{directory}/second.zip"
  let plain = fp"{directory}/plain.zip"
  let one = run.capture --text "$ctx.xsh_bin" $package -- --url $URL --root $modules --entry mcp.xsh $first
  assert one.status.ok, one.stderr
  let two = run.capture --text "$ctx.xsh_bin" $package -- --url $URL --root $modules --entry mcp/protocol.xsh --entry mcp.xsh $second
  assert two.status.ok, two.stderr
  let without_url = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry mcp.xsh $plain
  assert without_url.status.ok, without_url.stderr
  assert without_url.stdout == ""
  assert without_url.status.exit_code()? == 0
  let body = first.read_bytes()?
  assert body == second.read_bytes()? and body == plain.read_bytes()?
  assert one.stdout == two.stdout
  let names = ["mcp.xsh", "mcp/client.xsh", "mcp/protocol.xsh"]
  let members = zip_members(body)?
  assert [member.name for member in members] == names
  for member in members {
    assert member.data == fp"{modules}/{member.name}".read_bytes()? , member.name
  }
  let lines = one.stdout.lines()
  assert lines.len() == 2 + names.len()
  assert lines[0] == f"archive {URL} {body.len()} {hash.sha256(body).hex()}"
  let pin_fields = lines[1].split(" ")
  assert pin_fields.len() == 2 and pin_fields[0] == "runtime" and pin_fields[1].byte_len() == 40
  let version = run.capture --text "$ctx.xsh_bin" --version
  assert version.status.ok
  assert f"({pin_fields[1]})" in version.stdout, version.stdout
  let expected = [f"module {name} {hash.sha256(fp"{modules}/{name}".read_bytes()?).hex()}" for name in names]
  assert lines[2..] == expected
  assert lines == two.stdout.lines()
}

test test_nested_package_resolves_imports_beside_the_importer_then_at_the_root { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = test.temp_dir(ctx, name: "nested-resolution")?
  fp"{modules}/pkg".mkdir(parents: true)?
  fp"{modules}/pkg/a.xsh".write("use helper\n\nexport pure a() -> Str { helper.name() }\n")
  fp"{modules}/pkg/helper.xsh".write("export pure name() -> Str { \"beside\" }\n")
  fp"{modules}/helper.xsh".write("export pure name() -> Str { \"root\" }\n")
  fp"{modules}/pkg/root_only.xsh".write("use separate\n\nexport pure r() -> Str { separate.name() }\n")
  fp"{modules}/pkg/builtins.xsh".write("use json\nuse regex\nuse stdlib.git\n\nexport pure ok() -> Bool { true }\n")
  fp"{modules}/separate.xsh".write("export pure name() -> Str { \"separate\" }\n")
  let output = fp"{test.temp_dir(ctx, name: "nested-resolution-output")?}/nested.zip"
  let ran = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry pkg/a.xsh --entry pkg/root_only.xsh --entry pkg/builtins.xsh $output
  assert ran.status.ok, ran.stderr
  assert ran.stdout == ""
  let members = zip_members(output.read_bytes()?)?
  let names = ["pkg/a.xsh", "pkg/builtins.xsh", "pkg/helper.xsh", "pkg/root_only.xsh", "separate.xsh"]
  assert [member.name for member in members] == names
  assert members[2].data == fp"{modules}/pkg/helper.xsh".read_bytes()?
  assert members[2].data != fp"{modules}/helper.xsh".read_bytes()?
}

test test_nested_package_skips_the_importer_when_resolving_imports { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = test.temp_dir(ctx, name: "nested-self-shadow")?
  fp"{modules}/foo".mkdir(parents: true)?
  fp"{modules}/main.xsh".write("use foo.bar\n\nprint bar.value()\n")
  fp"{modules}/bar.xsh".write("##! Root bar module.\n## Returns the root value.\nexport pure root_value() -> Int { 7 }\n")
  fp"{modules}/foo/bar.xsh".write("##! Nested bar module importing root bar.\nuse bar as root\n\n## Returns the root value through bar.\nexport pure value() -> Int { root.root_value() }\n")
  let output = fp"{test.temp_dir(ctx, name: "nested-self-shadow-output")?}/nested.zip"
  let ran = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry main.xsh $output
  assert ran.status.ok, ran.stderr
  assert ran.stdout == ""
  let members = zip_members(output.read_bytes()?)?
  let names = ["bar.xsh", "foo/bar.xsh", "main.xsh"]
  assert [member.name for member in members] == names
  let extracted = test.temp_dir(ctx, name: "nested-self-shadow-extracted")?
  for member in members {
    let target = fp"{extracted}/{member.name}"
    target.parent().mkdir(parents: true)?
    target.write(member.data)
  }
  let executed = run.capture --text env -i f"XSH_MODULE_PATH={extracted}" $ctx.xsh_bin fp"{extracted}/main.xsh"
  assert executed.status.ok, executed.stderr
  assert executed.stdout.trim() == "7"
}

test test_nested_package_validates_arguments_roots_and_paths { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = nested_root(ctx, "nested-refusals")?
  let directory = temporary(ctx, "nested-refusal-output")?
  let absent = fp"{directory}/absent"
  let plain_file = fp"{directory}/plain-file"
  plain_file.write("file\n")
  let linked_root = fp"{directory}/linked-root"
  fs.symlink(modules, linked_root)?
  var cases: List[ArgumentCase] = [
    {arguments: ["--root", absent.display(), "--entry", "mcp.xsh", fp"{directory}/a.zip".display()],
     message: f"module root is not a directory: {absent.display()}"},
    {arguments: ["--root", plain_file.display(), "--entry", "mcp.xsh", fp"{directory}/b.zip".display()],
     message: f"module root is not a directory: {plain_file.display()}"},
    {arguments: ["--root", linked_root.display(), "--entry", "mcp.xsh", fp"{directory}/c.zip".display()],
     message: f"module root is not a directory: {linked_root.display()}"},
    {arguments: ["--root", modules.display(), fp"{directory}/d.zip".display()], message: "argument --root: expected at least one --entry"},
    {arguments: ["--entry", "mcp.xsh", fp"{directory}/e.zip".display()], message: "--entry requires --root"},
    {arguments: ["--root", modules.display(), "--entry", "mcp.xsh", "--entry", "mcp.xsh", fp"{directory}/f.zip".display()], message: "duplicate module name: mcp.xsh"},
    {arguments: ["--root", modules.display(), "--entry", "mcp/absent.xsh", fp"{directory}/g.zip".display()], message: "missing module file: mcp/absent.xsh"},
    {arguments: ["--root", modules.display(), "--entry", "mcp.xsh"], message: "the following arguments are required: output"},
    {arguments: ["--root", modules.display(), "--root", modules.display(), "--entry", "mcp.xsh", fp"{directory}/h.zip".display()], message: "argument --root: repeated"},
    {arguments: ["--root", modules.display(), "--entry"], message: "argument --entry: expected one argument"},
    {arguments: ["--bogus", fp"{directory}/i.zip".display()], message: "unrecognized arguments: --bogus"},
    {arguments: ["--url", "http://example.invalid/x", "--root", modules.display(), "--entry", "mcp.xsh", fp"{directory}/j.zip".display()], message: "--url must be an HTTPS URL without whitespace"},
    {arguments: ["--url", "https://", "--root", modules.display(), "--entry", "mcp.xsh", fp"{directory}/k.zip".display()], message: "--url must be an HTTPS URL without whitespace"},
    {arguments: ["--url", "https://example.invalid/a b", "--root", modules.display(), "--entry", "mcp.xsh", fp"{directory}/l.zip".display()], message: "--url must be an HTTPS URL without whitespace"},
  ]
  for bad in ["../escape.xsh", "/abs.xsh", "mcp//client.xsh", "mcp/client", "mcp/.xsh", "mcp/a.b.xsh", "mcp/", "mcp/extra.txt"] {
    cases += [{arguments: ["--root", modules.display(), "--entry", bad, fp"{directory}/path.zip".display()], message: f"invalid module path: {bad}"}]
  }
  for item in cases {
    let arguments = item.arguments
    let ran = run.capture --text "$ctx.xsh_bin" $package -- @arguments
    assert ran.status.exit_code()? == 2, arguments.join(separator: " ")
    assert ran.stdout == ""
    assert item.message in ran.stderr, ran.stderr
    assert "usage: package_xsh.xsh" in ran.stderr, ran.stderr
  }
  let existing = fp"{directory}/existing.zip"
  existing.write("keep\n")
  let refused = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry mcp.xsh $existing
  assert refused.status.exit_code()? == 2
  assert f"[Errno 17] File exists: '{existing.display()}'" in refused.stderr, refused.stderr
  assert existing.read_text()? == "keep\n"
  let link_target = fp"{directory}/target.zip"
  link_target.write("target\n")
  let link_output = fp"{directory}/link.zip"
  fs.symlink(link_target, link_output)?
  let linked = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry mcp.xsh $link_output
  assert linked.status.exit_code()? == 2
  assert f"[Errno 17] File exists: '{link_output.display()}'" in linked.stderr, linked.stderr
  assert link_output.is_symlink()? and link_target.read_text()? == "target\n"
  for flag in ["-h", "--help"] {
    let helped = run.capture --text "$ctx.xsh_bin" $package -- $flag
    assert helped.status.ok
    assert helped.stdout == "usage: package_xsh.xsh [-h] [--url URL] [--root DIR --entry MODULE ...] output\n"
    assert helped.stderr == ""
  }
  for item in cases {
    let output = item.arguments[item.arguments.len() - 1]
    if output.ends_with(".zip") and output != existing.display() and output != link_output.display() {
      assert ! Path(output).exists()? , output
    }
  }
}

# XSH's own words for an import it cannot load reach the caller, with the importer and candidates.
test test_nested_package_reports_what_xsh_refuses { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = nested_root(ctx, "nested-bad-modules")?.resolve()?
  let directory = temporary(ctx, "nested-bad-output")?
  fp"{modules}/mcp/unknown.xsh".write("use missing.module\n\nexport const unknown = 1\n")
  fp"{modules}/mcp/unknown_library.xsh".write("use stdlib.absent\n\nexport const unknown_library = 1\n")
  fp"{modules}/mcp/alpha.xsh".write("use alpha\n\nexport const alpha_self = 1\n")
  fp"{modules}/root_self.xsh".write("use root_self\n\nexport const root_self_const = 1\n")
  fp"{modules}/mcp/broken.xsh".write("proc broken(\n")
  fp"{modules}/mcp/bytes.xsh".write(bytes.from_ints([255, 254])?)
  fp"{modules}/cycle_a.xsh".write("use cycle_b\n")
  fp"{modules}/cycle_b.xsh".write("use cycle_a\n")
  fp"{modules}/conflict/stdlib".mkdir(parents: true)?
  fp"{modules}/conflict/uses_git.xsh".write("use stdlib.git\n")
  fp"{modules}/conflict/stdlib/git.xsh".write("export const other = 1\n")
  fp"{modules}/imports_program.xsh".write("use program\n")
  fp"{modules}/program.xsh".write("cli main() {}\n")
  let cases: List[ModuleCase] = [
    {entry: "mcp/unknown.xsh", message: f"module search tried `{modules}/mcp/missing/module.xsh`, `{modules}/missing/module.xsh`"},
    {entry: "mcp/unknown_library.xsh", message: f"module search tried `{modules}/mcp/stdlib/absent.xsh`, `{modules}/stdlib/absent.xsh`"},
    {entry: "mcp/alpha.xsh", message: f"module search tried `{modules}/alpha.xsh`"},
    {entry: "root_self.xsh", message: f"{modules}/root_self.xsh:1:1"},
    {entry: "mcp/broken.xsh", message: f"{modules}/mcp/broken.xsh:"},
    {entry: "mcp/bytes.xsh", message: "source file is not valid UTF-8"},
    {entry: "cycle_a.xsh", message: f"`{modules}/cycle_a.xsh` imports `{modules}/cycle_b.xsh` imports `{modules}/cycle_a.xsh`"},
    {entry: "conflict/uses_git.xsh", message: f"`{modules}/conflict/stdlib/git.xsh` is another module of that name"},
    {entry: "imports_program.xsh", message: "`cli main` is only permitted in the entry module"},
  ]
  for index, item in cases {
    let output = fp"{directory}/{index}.zip"
    let ran = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry $item.entry $output
    assert ran.status.exit_code()? == 2, item.entry
    assert ran.stdout == ""
    assert "XSH cannot resolve the modules:" in ran.stderr and item.message in ran.stderr, ran.stderr
    assert ! output.exists()?
  }
}

# Every library that this XSH embeds is left out of the archive, with no list here to extend.
test test_nested_package_leaves_out_what_the_runtime_embeds { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = test.temp_dir(ctx, name: "nested-embedded")?
  fp"{modules}/embedded.xsh".write("use fs\nuse json\nuse stdlib.git\nuse stdlib.redact\n")
  let output = fp"{test.temp_dir(ctx, name: "nested-embedded-output")?}/nested.zip"
  let ran = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry embedded.xsh $output
  assert ran.status.ok, ran.stderr
  assert [member.name for member in zip_members(output.read_bytes()?)?] == ["embedded.xsh"]
}

test test_nested_package_requires_the_xsht_of_its_runtime { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = nested_root(ctx, "nested-tool")?
  let directory = temporary(ctx, "nested-tool-output")?
  let absent = fp"{directory}/absent-xsht"
  let foreign = fp"{directory}/foreign-xsht"
  let newer = fp"{directory}/newer-xsht"
  let graph = "\"entries\":[\"mcp.xsh\"],\"modules\":[{\"path\":\"mcp.xsh\",\"imports\":[]}]"
  let revision = "0000000000000000000000000000000000000000"
  foreign.write(f"#!/bin/sh\necho '{{\"schema_version\":1,\"runtime_revision\":\"{revision}\",{graph}}}'\n", mode: 0o755)?
  newer.write(f"#!/bin/sh\necho '{{\"schema_version\":2,\"runtime_revision\":\"{revision}\",{graph}}}'\n", mode: 0o755)?
  for item in [
    {tool: absent, message: f"cannot find xsht to resolve modules: {absent}"},
    {tool: foreign, message: "xsht and the running xsh are builds of different revisions"},
    {tool: newer, message: "unsupported module graph schema: 2"},
  ] {
    let output = fp"{directory}/refused.zip"
    let ran = run.capture --text XSHT=$item.tool $ctx.xsh_bin $package -- --root $modules --entry mcp.xsh $output
    assert ran.status.exit_code()? == 2, item.message
    assert item.message in ran.stderr, ran.stderr
    assert ! output.exists()?
  }
}

test test_nested_package_rejects_invalid_module_files { |ctx|
  let root = fs.gitroot()?
  let package = fp"{root}/scripts/package_xsh.xsh"
  let modules = nested_root(ctx, "nested-bad-modules")?
  let directory = temporary(ctx, "nested-bad-output")?
  fp"{modules}/mcp/hyphenated.xsh".write("use mcp.hy-phen as mcp_hy\n\nexport const hyphenated = 1\n")
  fp"{modules}/mcp/hy-phen.xsh".write("export const value = 1\n")
  fp"{modules}/mcp/uses_link.xsh".write("use link\n")
  fs.symlink(fp"{modules}/mcp/protocol.xsh", fp"{modules}/mcp/link.xsh")?
  fs.symlink(fp"{modules}/mcp", fp"{modules}/linked")?
  fp"{modules}/mcp/dir.xsh".mkdir()
  fp"{modules}/block".write("block\n")
  let cases: List[ModuleCase] = [
    {entry: "mcp/hyphenated.xsh", message: "invalid module path: mcp/hy-phen.xsh"},
    {entry: "mcp/uses_link.xsh", message: "module path is a symlink: mcp/link.xsh"},
    {entry: "mcp/link.xsh", message: "module path is a symlink: mcp/link.xsh"},
    {entry: "linked/client.xsh", message: "module path is a symlink: linked/client.xsh"},
    {entry: "mcp/dir.xsh", message: "module path is not a regular file: mcp/dir.xsh"},
    {entry: "block/x.xsh", message: "module path component is not a directory: block/x.xsh"},
  ]
  var index = 0
  for item in cases {
    let output = fp"{directory}/{index}.zip"
    index += 1
    let ran = run.capture --text "$ctx.xsh_bin" $package -- --root $modules --entry $item.entry $output
    assert ran.status.exit_code()? == 2, item.entry
    assert ran.stdout == ""
    assert item.message in ran.stderr, ran.stderr
    assert ! output.exists()?
  }
}

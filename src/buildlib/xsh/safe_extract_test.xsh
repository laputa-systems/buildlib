use archives
use safe_extract

type Capture = {name: Str, kind: Str, size: Int, mode: Int, link: Str}

proc described(members: List[safe_extract.Member]) -> List[Capture] {
  [
    match member.kind {
      safe_extract.File => Capture(name: member.name, kind: "file", size: member.size, mode: member.mode, link: "")
      safe_extract.Directory => Capture(name: member.name, kind: "directory", size: member.size, mode: member.mode, link: "")
      safe_extract.Symlink(target) => Capture(name: member.name, kind: "symlink", size: member.size, mode: member.mode, link: target)
      safe_extract.Hardlink(origin) => Capture(name: member.name, kind: "hardlink", size: member.size, mode: member.mode, link: origin)
    }
    for member in members
  ]
}

proc replace_all_bytes(data: Bytes, needle: Bytes, replacement: Bytes) -> Result[Bytes, Error] {
  var result = bytes.from_text("")
  var starting = 0
  loop {
    let found = data.slice(starting).find(needle)
    guard let offset = found else { break }
    let at = starting + offset
    result = bytes.concat([result, data.slice(starting, at - starting), replacement])
    starting = at + needle.len()
  }
  Ok(bytes.concat([result, data.slice(starting)]))
}

proc fix_tar_checksum(data: Bytes) -> Result[Bytes, Error] {
  let block = data.slice(0, 512)
  let blank = bytes.concat([block.slice(0, 148), bytes.from_text("        "), block.slice(156)])
  var sum = 0
  for index in range(blank.len()) {
    sum += blank.byte_at(index) ?? 0
  }
  var digits = ""
  var rest = sum
  for _ in range(6) {
    digits = f"{rest % 8}{digits}"
    rest = rest / 8
  }
  let field = bytes.concat([bytes.from_text(digits), bytes.from_ints([0, 32])?])
  Ok(bytes.concat([block.slice(0, 148), field, block.slice(156), data.slice(512)]))
}

proc record(members: List[safe_extract.Member]) -> Result[Unit, Error] {
  let directory = env.get_or("EXTRACT_CAPTURE", "")?
  let path = fp"{directory}/members.json"
  if !path.exists()? {
    path.write(json.encode(described(members))?)
  }
  Ok()
}

proc refuse(members: List[safe_extract.Member]) -> Result[Unit, Error] {
  record(members)?
  Err(error.failure("refused"))
}

proc fresh(ctx: TestContext, name: Str) -> Result[Path, Error] {
  let root = test.temp_dir(ctx, name: name)?
  let out = fp"{root}/out"
  out.mkdir()
  Ok(out)
}

proc result_of(ctx: TestContext, source: Path, destination: Path) -> Result[Result[Unit, Error], Error] {
  let _ = ctx
  Ok(safe_extract.extract(source, destination))
}

proc unsafe_message(outcome: Result[Unit, Error]) -> Result[Str, Error] {
  match outcome {
    Err(safe_extract.ExtractError.Unsafe {message}) => Ok(message)
    Err(failure) => Ok(failure.message)
    Ok(_) => Err(error.failure("extraction succeeded"))
  }
}

# The native contained-link check now refuses archive-internal escapes in staging,
# before Buildlib replays into the destination. Require the exact typed refusal.
proc native_contained_refusal(outcome: Result[Unit, Error], source: Path) -> Result[Unit, Error] {
  let shape = if source.name().ends_with(".zip") { "zip" } else { "tar" }
  let expected = f"{source.name()}: not a readable {shape} archive: Unsafe: symbolic link target escapes the extraction root through another link"
  match outcome {
    Err(safe_extract.ExtractError.Unsafe {message}) => {
      if message != expected { return Err(error.failure(f"expected {expected}, got {message}")) }
      Ok()
    }
    Err(failure) => Err(failure)
    Ok(_) => Err(error.failure("extraction succeeded"))
  }
}

proc captured(ctx: TestContext, source: Path, destination: Path) -> Result[List[Capture], Error] {
  let directory = test.temp_dir(ctx, name: "extract-capture")?
  fp"{directory}/members.json".remove(missing_ok: true)?
  let outcome = env ({EXTRACT_CAPTURE: directory.display()}) {
    safe_extract.extract(source, destination, accept: refuse)
  }?
  assert outcome is Err(_), "refuse callback was ignored"
  let path = fp"{directory}/members.json"
  assert path.exists()?, "accept never saw the members"
  Ok(json.decode(path.read_text()?)?.require(List[Capture])?)
}

proc mode_of(path: Path) -> Result[Int, Error] {
  Ok(fs.stat(path, follow_symlinks: false)?.mode.bit_and(0o7777))
}

proc child_names(directory: Path) -> Result[List[Str], Error] {
  Ok(fs.children(directory)? |> map { |entry| entry.name } |> collect())
}

proc links(directory: Path, name: Str) -> Result[List[Str], Error] {
  let found: List[Str] = collect {
    for entry in fs.children(directory)? {
      if entry.name == name and entry.kind == "symlink" {
        yield fp"{directory}/{entry.name}".readlink()?.display()
      }
    }
  }
  Ok(found)
}

proc readlink_of(path: Path) -> Result[Str, Error] {
  Ok(path.readlink()?.display())
}

test test_an_archive_over_a_limit_is_refused_before_writing { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-limits")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.file("a", bytes.zero(100000)?), archives.file("b", bytes.from_text("b")),
  ])?
  let enough = safe_extract.Limits(output: 200000, members: 2)
  for limits in [safe_extract.Limits(output: 90000, members: 2), safe_extract.Limits(output: 200000, members: 1)] {
    let message = unsafe_message(safe_extract.extract(source, fp"{directory}/out", limits:))?
    assert "Limit: " in message, message
    assert child_names(directory)? == ["a.tar.gz"]
  }
  safe_extract.extract(source, fp"{directory}/out", limits: enough)?
  assert child_names(fp"{directory}/out")? == ["a", "b"]
}

test test_extracts_tar_files_links_and_hardlink_copies { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-tar")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.directory("pkg/bin/"),
    archives.file("./pkg//bin/tool", bytes.from_text("#!/bin/sh\n"), 0o4755),
    archives.file("pkg/data", bytes.from_text("payload"), 0),
    archives.symlink("pkg/lib", "bin/tool"),
    archives.hardlink("pkg/copy", "pkg/bin/tool"),
  ])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  let seen = captured(ctx, source, destination)?
  assert json.encode(seen)? == json.encode([
    Capture(name: "pkg/bin", kind: "directory", size: 0, mode: 0, link: ""),
    Capture(name: "pkg/bin/tool", kind: "file", size: 10, mode: 493, link: ""),
    Capture(name: "pkg/data", kind: "file", size: 7, mode: 420, link: ""),
    Capture(name: "pkg/lib", kind: "symlink", size: 0, mode: 0, link: "bin/tool"),
    Capture(name: "pkg/copy", kind: "hardlink", size: 0, mode: 0, link: "pkg/bin/tool"),
  ])?
  assert child_names(destination)? == []
  safe_extract.extract(source, destination)?
  let tool = fp"{destination}/pkg/bin/tool"
  assert mode_of(tool)? == 493
  assert mode_of(fp"{destination}/pkg/data")? == 420
  assert readlink_of(fp"{destination}/pkg/lib")? == "bin/tool"
  let copy = fp"{destination}/pkg/copy"
  assert copy.read_bytes()? == bytes.from_text("#!/bin/sh\n")
  assert ! copy.is_symlink()?
  assert fs.stat(copy, follow_symlinks: false)?.ino != fs.stat(tool, follow_symlinks: false)?.ino
  assert mode_of(copy)? == 493
}

test test_extracts_zip_files_directories_and_symlinks { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-zip")?
  let source = archives.write_zip(fp"{directory}/a.zip", [
    archives.zipped("pkg/", bytes.from_text(""), unix: 0o040755),
    archives.zipped("pkg/bin/tool", bytes.from_text("binary"), unix: 0o100750),
    archives.zipped("pkg/plain", bytes.from_text("x"), unix: 0),
    archives.zipped("pkg/current", bytes.from_text("bin/tool"), unix: 0o120777),
  ])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  let seen = captured(ctx, source, destination)?
  assert json.encode(seen)? == json.encode([
    Capture(name: "pkg", kind: "directory", size: 0, mode: 0, link: ""),
    Capture(name: "pkg/bin/tool", kind: "file", size: 6, mode: 488, link: ""),
    Capture(name: "pkg/plain", kind: "file", size: 1, mode: 420, link: ""),
    Capture(name: "pkg/current", kind: "symlink", size: 0, mode: 0, link: "bin/tool"),
  ])?
  assert child_names(destination)? == []
  safe_extract.extract(source, destination)?
  assert mode_of(fp"{destination}/pkg/bin/tool")? == 488
  assert readlink_of(fp"{destination}/pkg/current")? == "bin/tool"
  assert fp"{destination}/pkg/current".read_bytes()? == bytes.from_text("binary")
}

test test_accept_sees_every_member_before_any_write { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-accept")?
  for source in [
    archives.write_tar(fp"{directory}/a.tar.gz", [
      archives.file("a", bytes.from_text("1")), archives.file("b", bytes.from_text("2"))])?,
    archives.write_zip(fp"{directory}/a.zip", [
      archives.zipped("a", bytes.from_text("1")), archives.zipped("b", bytes.from_text("2"))])?,
  ] {
    let destination = fp"{directory}/{source.name()}.d"
    destination.mkdir()
    let capture_dir = test.temp_dir(ctx, name: "extract-accept-capture")?
    env ({EXTRACT_CAPTURE: capture_dir.display()}) {
      let outcome = safe_extract.extract(source, destination, accept: refuse)
      assert outcome is Err(_)
      assert child_names(destination)? == []
      let seen = json.decode(fp"{capture_dir}/members.json".read_text()?)?.require(List[Capture])?
      assert [item.name for item in seen] == ["a", "b"]
    }?
  }
}

test test_rejects_unsafe_zip_paths_and_links { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-unsafe-zip")?
  let cases = [
    {name: "evil", entry: archives.zipped("../evil", bytes.from_text("x"), unix: 0),
     message: "unsafe archive member path: '../evil'"},
    {name: "abs", entry: archives.zipped("/abs", bytes.from_text("x"), unix: 0),
     message: "unsafe archive member path: '/abs'"},
    {name: "up", entry: archives.zipped("up", bytes.from_text("../x"), unix: 0o120777),
     message: "archive link escapes the root: '../x'"},
    {name: "root", entry: archives.zipped("root", bytes.from_text("/etc"), unix: 0o120777),
     message: "unsafe archive link target: '/etc'"},
    {name: "fifo", entry: archives.zipped("fifo", bytes.from_text(""), unix: 0o010644),
     message: "a.zip: unsupported member type '0o10000' in 'fifo'"},
  ]
  for item in cases {
    let source = archives.write_zip(fp"{directory}/a.zip", [item.entry])?
    let destination = fp"{directory}/{item.name}"
    destination.mkdir()
    let outcome = safe_extract.extract(source, destination)
    assert unsafe_message(outcome)? == item.message, f"{item.name}: {unsafe_message(outcome)?}"
    assert child_names(destination)? == []
  }
}

test test_rejects_hardlinks_without_an_earlier_regular_file { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-hardlink")?
  let cases = [
    {name: "later", entries: [archives.hardlink("copy", "later"), archives.file("later", bytes.from_text("x"))]},
    {name: "link", entries: [archives.symlink("link", "elsewhere"), archives.hardlink("copy", "link")]},
    {name: "dir", entries: [archives.file("dir/file", bytes.from_text("x")), archives.hardlink("copy", "dir")]},
  ]
  for item in cases {
    let source = archives.write_tar(fp"{directory}/{item.name}.tar.gz", item.entries)?
    let destination = fp"{directory}/{item.name}"
    destination.mkdir()
    let message = unsafe_message(safe_extract.extract(source, destination))?
    assert "hardlink 'copy' names no earlier file" in message, f"{item.name}: {message}"
  }
  let escaping = archives.write_tar(fp"{directory}/escape.tar.gz", [archives.hardlink("copy", "../outside")])?
  let destination = fp"{directory}/escape"
  destination.mkdir()
  assert unsafe_message(safe_extract.extract(escaping, destination))? == "unsafe archive member path: '../outside'"
}

test test_hardlink_through_an_escaping_directory_link_is_refused { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-hardlink-escape")?
  fp"{directory}/secret".write(bytes.from_text("secret"))
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("s", "."), archives.symlink("up", "s/.."), archives.hardlink("copy", "up/secret")])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  assert safe_extract.extract(source, destination) is Err(_)
  assert ! fp"{destination}/copy".exists()?
}

test test_rejects_unreadable_archives { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-unreadable")?
  let junk = fp"{directory}/junk.tar"
  junk.write(bytes.from_text("not an archive"))
  let first = unsafe_message(safe_extract.extract(junk, fp"{directory}/out"))?
  assert first.starts_with("junk.tar: not a readable tar archive: "), first
  let broken = fp"{directory}/broken.zip"
  broken.write(bytes.concat([bytes.from_text("PK"), bytes.from_ints([3, 4])?, bytes.from_text(" truncated")]))
  let second = unsafe_message(safe_extract.extract(broken, fp"{directory}/zip"))?
  assert second.starts_with("broken.zip: not a readable zip archive: "), second
}

test test_rejects_nul_bytes_that_pax_headers_can_carry { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-nul")?
  var index = 0
  for item in [{name: "a\u{0}b", link: "c"}, {name: "a", link: "c\u{0}d"}] {
    let source = archives.write_tar(fp"{directory}/nul-{index}.tar.gz", [archives.symlink(item.name, item.link)])?
    let destination = fp"{directory}/out-{index}"
    destination.mkdir()
    let outcome = safe_extract.extract(source, destination)
    assert unsafe_message(outcome)? == f"{source.name()}: not a readable tar archive: paths cannot contain NUL bytes", unsafe_message(outcome)?
    assert child_names(destination)? == []
    index += 1
  }
}

test test_listing_errors_name_the_archive { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-device")?
  let source = archives.write_tar(fp"{directory}/dev.tar.gz", [archives.char_device("null")])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  assert unsafe_message(safe_extract.extract(source, destination, accept: record))? == "dev.tar.gz: unsupported member type b'3' in 'null'"
}

test test_a_symlink_replaces_an_earlier_escaping_symlink { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-replace-link")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("s", "."), archives.symlink("a", "s/.."), archives.symlink("a", "x")])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  safe_extract.extract(source, destination)?
  assert readlink_of(fp"{destination}/a")? == "x"
}

test test_no_member_is_written_below_an_earlier_symlink { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-below-link")?
  let cases = [
    {name: "traverse", entries: [archives.directory("real/"), archives.symlink("link", "real"), archives.file("link/file", bytes.from_text("x"))], link: "link/file"},
    {name: "directory", entries: [archives.directory("real/"), archives.symlink("link", "real"), archives.directory("link/")], link: "link"},
    {name: "nested", entries: [archives.directory("a/real/"), archives.symlink("a/link", "real"), archives.file("a/link/file", bytes.from_text("x"))], link: "a/link/file"},
  ]
  for item in cases {
    let source = archives.write_tar(fp"{directory}/{item.name}.tar.gz", item.entries)?
    let destination = fp"{directory}/{item.name}"
    destination.mkdir()
    assert unsafe_message(safe_extract.extract(source, destination))? == f"{item.name}.tar.gz: member is written through a symlink: {quoted_link(item.link)}"
    assert ! (fs.children(destination)? |> any { |entry| entry.kind == "file" })
  }
  let hard = archives.write_tar(fp"{directory}/hard.tar.gz", [
    archives.file("real/file", bytes.from_text("x")), archives.symlink("link", "real"),
    archives.hardlink("copy", "link/file")])?
  let destination = fp"{directory}/hard"
  destination.mkdir()
  assert unsafe_message(safe_extract.extract(hard, destination))? == "hard.tar.gz: hardlink 'copy' names no earlier file: 'link/file'"
}

pure quoted_link(name: Str) -> Str {
  if "'" in name and !("\"" in name) { "\"" + name + "\"" } else { "'" + name + "'" }
}

test test_directory_modes_in_the_archive_do_not_hide_members { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-dir-modes")?
  var index = 0
  for mode in [0o644, 0o555, 0o000] {
    let source = archives.write_tar(fp"{directory}/a-{index}.tar.gz", [
      archives.directory("d", mode: mode), archives.directory("d/e", mode: mode),
      archives.file("d/e/f", bytes.from_text("x"), 0o644)])?
    let destination = fp"{directory}/out-{index}"
    destination.mkdir()
    safe_extract.extract(source, destination)?
    assert fp"{destination}/d/e/f".read_bytes()? == bytes.from_text("x")
    index += 1
  }
}

test test_a_later_member_replaces_an_earlier_one { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-replace")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.file("a", bytes.from_text("first"), 0o644),
    archives.file("a", bytes.from_text("second"), 0o755),
    archives.hardlink("b", "a"),
    archives.hardlink("c", "a"),
    archives.file("c", bytes.from_text("third"), 0o644),
  ])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  safe_extract.extract(source, destination)?
  assert fp"{destination}/a".read_bytes()? == bytes.from_text("second")
  assert fp"{destination}/b".read_bytes()? == bytes.from_text("second")
  assert fp"{destination}/c".read_bytes()? == bytes.from_text("third")
}

test test_replacing_a_member_does_not_change_the_mode_of_another { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-mode-other")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.file("a", bytes.from_text("A"), 0o755), archives.file("b", bytes.from_text("B"), 0o600),
    archives.hardlink("b", "a")])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  safe_extract.extract(source, destination)?
  assert mode_of(fp"{destination}/a")? == 0o755
  assert mode_of(fp"{destination}/b")? == 0o755
}

test test_a_tar_whose_first_name_looks_like_bzip2_is_a_tar { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-bzip2")?
  let source = archives.write_tar(fp"{directory}/a.tar", [archives.directory("BZhello")], gzip: false)?
  let destination = fp"{directory}/out"
  destination.mkdir()
  safe_extract.extract(source, destination)?
  assert fp"{destination}/BZhello".is_dir()?
}

test test_chained_symlinks_cannot_leave_the_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-chain")?
  for order in [["a", "b"], ["b", "a"]] {
    let targets: Map[Str] = {a: ".", b: "a/.."}
    let tar_entries = [archives.symlink(order[0], targets.get(order[0]) ?? ""), archives.symlink(order[1], targets.get(order[1]) ?? "")]
    for source in [
      archives.write_tar(fp"{directory}/{order.join("")}.tar.gz", tar_entries)?,
      archives.write_zip(fp"{directory}/{order.join("")}.zip", [
        archives.zipped(order[0], bytes.from_text(targets.get(order[0]) ?? ""), unix: 0o120777),
        archives.zipped(order[1], bytes.from_text(targets.get(order[1]) ?? ""), unix: 0o120777)])?,
    ] {
      let destination = fp"{directory}/out-{source.name()}"
      destination.mkdir()
      native_contained_refusal(safe_extract.extract(source, destination), source)?
      assert child_names(destination)? == []
    }
  }
}

test test_a_refused_archive_leaves_no_chained_link_out_of_the_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-refused-chain")?
  let outside = fp"{directory}/outside"
  outside.mkdir()
  let destination = fp"{directory}/out"
  destination.mkdir()
  fs.symlink(outside, fp"{destination}/out")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("a", "."), archives.symlink("b", "a/.."), archives.file("out/file", bytes.from_text("x"))])?
  native_contained_refusal(safe_extract.extract(source, destination), source)?
  assert child_names(destination)? == ["out"]
  assert readlink_of(fp"{destination}/out")? == outside.display()
  assert child_names(outside)? == []
}

test test_a_symlink_that_cannot_be_resolved_is_refused { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-unresolved")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [archives.symlink("x", ["n" for _ in range(300)].join(separator: ""))])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  assert unsafe_message(safe_extract.extract(source, destination))? == "a.tar.gz: archive link escapes the root through another link: 'x'"
  assert ! (fp"{destination}/x".is_symlink() ?? false)
}

test test_an_archive_cannot_lead_an_existing_link_out_of_the_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-existing-link")?
  let late_failure = [archives.symlink("q", "."), archives.symlink("escape", "q/.."), archives.file("out/file", bytes.from_text("x"))]
  for case in [
    {name: "whole", members: [archives.symlink("q", ".")], message: "archive link leads an existing link out of the root: 'keep'"},
    {name: "failed", members: late_failure, message: "member path escapes the root: 'out/file'"},
  ] {
    let destination = fp"{directory}/{case.name}"
    destination.mkdir()
    fs.symlink(p"q/..", fp"{destination}/keep")?
    fs.symlink(directory, fp"{destination}/out")?
    let source = archives.write_tar(fp"{directory}/{case.name}.tar.gz", case.members)?
    let outcome = safe_extract.extract(source, destination)
    if case.name == "failed" {
      native_contained_refusal(outcome, source)?
    } else {
      let message = unsafe_message(outcome)?
      assert message == f"{case.name}.tar.gz: {case.message}", message
    }
    assert readlink_of(fp"{destination}/keep")? == "q/.."
    assert readlink_of(fp"{destination}/out")? == directory.display()
    assert child_names(destination)? == ["keep", "out"]
  }
}

test test_a_refused_archive_puts_back_the_links_it_replaced { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-replaced-link")?
  let late_failure = [archives.symlink("d", "q"), archives.symlink("d", "."), archives.symlink("escape", "d/.."), archives.file("out/file", bytes.from_text("x"))]
  for case in [
    {name: "whole", members: [archives.symlink("d", "."), archives.symlink("same", "sub"), archives.symlink("ext", "sub")]},
    {name: "failed", members: late_failure},
  ] {
    let destination = fp"{directory}/{case.name}"
    fp"{destination}/sub/deep".mkdir(parents: true)
    fs.symlink(p"sub/deep", fp"{destination}/d")?
    fs.symlink(p"sub", fp"{destination}/same")?
    fs.symlink(p"d/..", fp"{destination}/up")?
    fs.symlink(p"..", fp"{destination}/ext")?
    fs.symlink(directory, fp"{destination}/out")?
    let source = archives.write_tar(fp"{directory}/{case.name}.tar.gz", case.members)?
    let _ = unsafe_message(safe_extract.extract(source, destination))?
    assert child_names(destination)? == ["d", "ext", "out", "same", "sub", "up"]
    assert readlink_of(fp"{destination}/d")? == "sub/deep"
    assert readlink_of(fp"{destination}/same")? == "sub"
    assert readlink_of(fp"{destination}/ext")? == ".."
  }
}

test test_a_link_that_escapes_once_another_is_removed_is_removed_too { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-second-escape")?
  let destination = fp"{directory}/out"
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("a", "."), archives.symlink("m", "a/.."),
    archives.symlink("l", f"m/../a/../{directory.name()}/out"),
  ])?
  native_contained_refusal(safe_extract.extract(source, destination), source)?
  assert ! destination.exists()?
  assert child_names(directory)? == [source.name()]
}

test test_an_existing_link_that_already_leads_outside_does_not_refuse_an_archive { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-existing-outside")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  fs.symlink(p"..", fp"{destination}/up")?
  fs.symlink(p"q/file", fp"{destination}/keep")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [archives.symlink("q", ".")])?
  safe_extract.extract(source, destination)?
  assert readlink_of(fp"{destination}/q")? == "."
  assert readlink_of(fp"{destination}/up")? == ".."
}

test test_a_link_written_under_another_name_is_still_judged { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-other-name")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  fs.symlink(p".", fp"{destination}/p")?
  fs.symlink(p"p", fp"{destination}/x")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("x/l", ".."), archives.symlink("p", "q")])?
  assert unsafe_message(safe_extract.extract(source, destination))? == "a.tar.gz: archive link escapes the root through another link: 'l'"
  assert ! (fp"{destination}/l".is_symlink() ?? false)
}

test test_removing_an_escaping_link_touches_nothing_outside { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-outside")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  fp"{destination}/sub".mkdir()?
  fs.symlink(p"sub", fp"{destination}/z")?
  fs.symlink(p"z", fp"{destination}/b")?
  fs.symlink(p"kept", fp"{directory}/l")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("b/l", "t"), archives.symlink("a", "."), archives.symlink("z", "a/..")])?
  native_contained_refusal(safe_extract.extract(source, destination), source)?
  assert readlink_of(fp"{directory}/l")? == "kept"
  assert readlink_of(fp"{destination}/z")? == "sub"
  assert readlink_of(fp"{destination}/b")? == "z"
  assert child_names(destination)? == ["b", "sub", "z"]
  assert child_names(fp"{destination}/sub")? == []
}

test test_a_hardlink_cannot_read_from_outside_the_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-hardlink-outside")?
  fp"{directory}/secret".write(bytes.from_text("secret"))
  let destination = fp"{directory}/out"
  destination.mkdir()
  fs.symlink(p".", fp"{destination}/x")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("a", "."), archives.symlink("b", "a/.."), archives.hardlink("c", "x/b/secret")])?
  let message = unsafe_message(safe_extract.extract(source, destination))?
  assert "names no earlier file" in message, message
  assert ! fp"{destination}/c".exists()?
  assert ! (fp"{destination}/b".is_symlink() ?? false)
}

test test_symlinks_that_only_lead_to_each_other_are_kept { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-cycle")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [archives.symlink("x", "y"), archives.symlink("y", "x")])?
  let destination = fp"{directory}/out"
  destination.mkdir()
  safe_extract.extract(source, destination)?
  assert readlink_of(fp"{destination}/x")? == "y"
  assert readlink_of(fp"{destination}/y")? == "x"
}

test test_xsh_refuses_to_write_through_a_link_already_in_the_destination { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-existing-link")?
  let outside = fp"{directory}/outside"
  outside.mkdir()
  let destination = fp"{directory}/out"
  destination.mkdir()
  fs.symlink(outside, fp"{destination}/out")?
  let source = archives.write_tar(fp"{directory}/a.tar", [archives.file("out/file", bytes.from_text("x"))], gzip: false)?
  assert unsafe_message(safe_extract.extract(source, destination))? == "a.tar: member path escapes the root: 'out/file'"
  assert child_names(outside)? == []
}

test test_xsh_creates_a_destination_whose_parents_are_missing { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-parents")?
  let source = archives.write_tar(fp"{directory}/a.tar", [archives.file("dir/file", bytes.from_text("x"), 0o755)], gzip: false)?
  let destination = fp"{directory}/new/deeper"
  safe_extract.extract(source, destination)?
  assert fp"{destination}/dir/file".read_bytes()? == bytes.from_text("x")
  assert mode_of(fp"{destination}/dir/file")? == 0o755
  assert child_names(destination.parent())? == ["deeper"]
}

test test_xsh_refuses_to_read_a_member_that_is_later_replaced { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-later-replace")?
  let cases = [
    [archives.file("a", bytes.from_text("first")), archives.hardlink("b", "a"), archives.file("a", bytes.from_text("second"))],
    [archives.file("a", bytes.from_text("first")), archives.hardlink("b", "a"), archives.symlink("a", "c")],
    [archives.symlink("a", "t"), archives.file("a", bytes.from_text("through")), archives.symlink("a", "u")],
  ]
  var index = 0
  for entries in cases {
    let source = archives.write_tar(fp"{directory}/a-{index}.tar", entries, gzip: false)?
    let destination = fp"{directory}/out-{index}"
    destination.mkdir()
    let message = unsafe_message(safe_extract.extract(source, destination))?
    assert "a replaced member is read before its replacement" in message, message
    assert child_names(destination)? == []
    index += 1
  }
}

test test_xsh_refuses_names_it_cannot_reproduce { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-unreproducible")?
  let cases = [
    {entries: [archives.file("a", bytes.from_text("A")), archives.hardlink("a", "a")], message: "a hardlink names itself: 'a'"},
    {entries: [archives.file("a", bytes.from_text("A")), archives.directory("a")], message: "a member is both a directory and not: 'a'"},
    {entries: [archives.directory("a"), archives.file("a", bytes.from_text("A"))], message: "a member is both a directory and not: 'a'"},
  ]
  for item in cases {
    let source = archives.write_tar(fp"{directory}/a.tar", item.entries, gzip: false)?
    let destination = fp"{directory}/out"
    destination.mkdir()
    let message = unsafe_message(safe_extract.extract(source, destination))?
    assert message.ends_with(item.message), message
    assert child_names(destination)? == []
  }
}

test test_xsh_refuses_a_header_that_would_hide_data { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-hidden-data")?
  let payload = bytes.from_text("HIDDN")
  for item in [
    {name: "l", entry: archives.Member(name: "l", kind: .Symlink("t"), data: payload, mode: 0o777)},
    {name: "d", entry: archives.Member(name: "d", kind: .Directory, data: payload, mode: 0o755)},
  ] {
    let source = archives.write_tar(fp"{directory}/{item.name}.tar", [item.entry], gzip: false)?
    let destination = fp"{directory}/{item.name}"
    destination.mkdir()
    let message = unsafe_message(safe_extract.extract(source, destination))?
    assert "a header that is not a file carries data" in message, message
    assert child_names(destination)? == []
  }
}

test test_xsh_refuses_to_write_a_replaced_member_through_a_destination_link { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-through-dest-link")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  fp"{destination}/other".write(bytes.from_text("old"))
  fs.symlink(p"other", fp"{destination}/f")?
  let source = archives.write_tar(fp"{directory}/a.tar", [
    archives.file("f", bytes.from_text("new")), archives.symlink("f", "keep")], gzip: false)?
  assert unsafe_message(safe_extract.extract(source, destination))? == "a.tar: a replaced member would be written through a link: 'f'"
  assert fp"{destination}/other".read_bytes()? == bytes.from_text("old")
}

test test_xsh_refuses_a_replaced_member_reached_by_another_name { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-other-replace")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  fp"{destination}/d2".mkdir()?
  fs.symlink(p"d2", fp"{destination}/d1")?
  let source = archives.write_tar(fp"{directory}/a.tar", [
    archives.file("d2/f", bytes.from_text("A")), archives.file("d1/f", bytes.from_text("B")),
    archives.hardlink("d1/f", "d2/f")], gzip: false)?
  assert unsafe_message(safe_extract.extract(source, destination))? == "a.tar: a replaced member would be written through a link: 'd1/f'"
}

test test_xsh_judges_links_that_fan_out_without_following_each_path { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-fan-out")?
  var entries: List[archives.Member] = [archives.symlink("l0", ".")]
  for index in range(1, 46) {
    entries += [archives.symlink(f"l{index}", f"l{index - 1}/l{index - 1}")]
  }
  let source = archives.write_tar(fp"{directory}/a.tar", entries, gzip: false)?
  let destination = fp"{directory}/out"
  destination.mkdir()
  assert "archive link escapes the root through another link" in unsafe_message(safe_extract.extract(source, destination))?
}

test test_removes_an_escaping_link_from_a_destination_that_is_a_symlink { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-symlink-dest")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [
    archives.symlink("a", "."), archives.symlink("b", "a/..")])?
  let real = fp"{directory}/out"
  real.mkdir()
  let spelled = fp"{directory}/spelled"
  fs.symlink(real, spelled)?
  native_contained_refusal(safe_extract.extract(source, spelled), source)?
  assert readlink_of(spelled)? == real.display()
  assert child_names(real)? == []
}

test test_xsh_refuses_tar_and_zip_names_that_are_not_utf8 { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-nonutf8")?
  let tar_source = archives.write_tar(fp"{directory}/cafX.tar", [archives.file("cafX", bytes.from_text("x"))], gzip: false)?
  let tar_bytes = tar_source.read_bytes()?
  let tar_at = tar_bytes.find(bytes.from_text("cafX")) ?? 0
  let invalid = bytes.from_ints([99, 97, 102, 130])?
  let bad_tar = fp"{directory}/a.tar"
  bad_tar.write(fix_tar_checksum(bytes.concat([tar_bytes.slice(0, tar_at), invalid, tar_bytes.slice(tar_at + 4)]))?)
  let tar_destination = fp"{directory}/tar-out"
  tar_destination.mkdir()
  let tar_message = unsafe_message(safe_extract.extract(bad_tar, tar_destination))?
  assert "member name is not UTF-8" in tar_message, tar_message
  let zip_source = archives.write_zip(fp"{directory}/cafX.zip", [archives.zipped("cafX", bytes.from_text("x"))])?
  let zip_bytes = zip_source.read_bytes()?
  let bad_zip = fp"{directory}/a.zip"
  bad_zip.write(replace_all_bytes(zip_bytes, bytes.from_text("cafX"), invalid)?)
  let zip_destination = fp"{directory}/zip-out"
  zip_destination.mkdir()
  let zip_message = unsafe_message(safe_extract.extract(bad_zip, zip_destination))?
  assert "member name is not UTF-8" in zip_message, zip_message
}

test test_a_destination_link_through_a_name_that_is_not_utf8_is_refused { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-bad-dest-name")?
  let outside = fp"{directory}/outside"
  outside.mkdir()
  let destination = fp"{directory}/out"
  destination.mkdir()
  let hop = Path.parse_bytes(bytes.concat([bytes.from_text(destination.display() + "/hop"), bytes.from_ints([255])?]))?
  let made = match fs.symlink(outside, hop) {
    Ok(_) => true
    Err(_) => false
  }
  if !made {
    test.skip("the filesystem holds only UTF-8 names")?
  }
  let raw_target = Path.parse_bytes(bytes.concat([bytes.from_text("hop"), bytes.from_ints([255])?]))?
  fs.symlink(raw_target, fp"{destination}/out")?
  let source = archives.write_tar(fp"{directory}/a.tar.gz", [archives.file("out/file", bytes.from_text("x"))])?
  let got = unsafe_message(safe_extract.extract(source, destination))?
  assert "member path escapes the root: 'out/file'" in got, got
  assert child_names(outside)? == []
}

test test_xsh_removes_its_staging_tree_when_a_path_is_too_long { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-long-staging")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  var entries: List[archives.Member] = [
    archives.directory("a", mode: 0o500), archives.directory("b", mode: 0o500),
    archives.directory("y", mode: 0o500), archives.directory("z", mode: 0o500),
    archives.file("a/f", bytes.from_text("x")), archives.file("b/f", bytes.from_text("x")),
    archives.file("y/f", bytes.from_text("x")), archives.file("z/f", bytes.from_text("x")),
  ]
  let limit = fs.path_limits(destination)?.path_max
  let room = limit - 6 - destination.display().byte_len()
  let count = room / 100
  var parts = ["d".repeat(99)? for _ in range(count)]
  if count > 0 {
    parts[count - 1] = parts[count - 1] + "d".repeat(room % 100)?
  }
  let long_name = parts.join(separator: "/")
  entries += [archives.file(long_name, bytes.from_text("x"))]
  let source = archives.write_tar(fp"{directory}/a.tar", entries, gzip: false)?
  let outcome = safe_extract.extract(source, destination)
  assert outcome is Err(_), "a path past the system limit was extracted"
  assert child_names(directory)? == ["a.tar", "out"]
}

test test_removes_an_escaping_link_deeper_than_the_open_file_limit { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-deep")?
  let names = ["a" for _ in range(200)]
  var entries: List[archives.Member] = []
  for count in range(1, names.len() + 1) {
    entries += [archives.directory(names[0..count].join(separator: "/"))]
  }
  let deep = names.join(separator: "/")
  entries += [archives.symlink(f"{deep}/q", "."),
              archives.symlink(f"{deep}/w", "q" + "/..".repeat(names.len() + 1)?)]
  let source = archives.write_tar(fp"{directory}/a.tar", entries, gzip: false)?
  let destination = fp"{directory}/out"
  destination.mkdir()
  native_contained_refusal(safe_extract.extract(source, destination), source)?
  assert child_names(destination)? == []
}

test test_removes_every_escaping_link_when_one_is_past_the_system_limit { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-past-limit")?
  let destination = fp"{directory}/out"
  destination.mkdir()
  let limit = fs.path_limits(destination)?.path_max
  let room = limit - 1 - destination.display().byte_len() - 1
  let depth = room / 248
  let spare = room % 248
  if depth < 1 or spare < 1 {
    test.skip("the destination leaves no room for a path under the system limit")?
  }
  let names = ["d".repeat(247)? for _ in range(depth)]
  var entries: List[archives.Member] = []
  for count in range(1, depth + 1) {
    entries += [archives.directory(names[0..count].join(separator: "/"))]
  }
  let long_link = names.join(separator: "/") + "/" + "a".repeat(spare + 1)?
  entries += [archives.symlink(long_link, "t"), archives.symlink("q", "."), archives.symlink("w", "q/..")]
  let source = archives.write_tar(fp"{directory}/a.tar", entries, gzip: false)?
  let outcome = safe_extract.extract(source, destination)
  assert outcome is Err(_), "a link past the system limit was extracted"
  assert ! (fp"{destination}/w".is_symlink() ?? false)
}

test test_a_path_too_long_to_resolve_cannot_hide_where_a_link_leads { |ctx|
  let directory = test.temp_dir(ctx, name: "extract-long-link")?
  let names = ["d".repeat(247)? for _ in range(16)]
  let hop = names.join(separator: "/") + "/" + "s".repeat(110)?
  var entries: List[archives.Member] = []
  for depth in range(1, names.len() + 1) {
    entries += [archives.directory(names[0..depth].join(separator: "/"))]
  }
  entries += [archives.symlink(hop, "../".repeat(13)?), archives.symlink("escape", f"{hop}/../escaped"),
              archives.file("escape", bytes.from_text("x"))]
  let source = archives.write_tar(fp"{directory}/a.tar.gz", entries, gzip: false)?
  let destination = fp"{directory}/out"
  destination.mkdir()?
  let failed = cd (directory) {
    match safe_extract.extract(source, Path("out")) {
      Err(_) => true,
      Ok(_) => false
    }
  }?
  assert failed, "a link through a too-long path was extracted"
  assert ! fp"{directory}/escaped".exists()?
}

test test_xsh_extracts_into_a_mount_point { |ctx|
  if !(run.capture --text /bin/sh -c "command -v unshare").status.ok {
    test.skip("needs unshare")?
  }
  let directory = test.temp_dir(ctx, name: "extract-mount")?
  let destination = fp"{directory}/mounted"
  destination.mkdir()?
  let source = archives.write_tar(fp"{directory}/a.tar", [archives.file("f", bytes.from_text("payload"), 0o644)], gzip: false)?
  let script = fp"{directory}/extract.xsh"
  script.write("""use safe_extract
let source = Path(args[0])
let destination = Path(args[1])
let _ = safe_extract.extract(source, destination)
""")
  let path_env = env.get_or("PATH", "/usr/bin:/bin")?
  let probe_out = fs.temp_sibling(fp"{directory}/probe-out")?
  let probe_err = fs.temp_sibling(fp"{directory}/probe-err")?
  let probe = spawn process.command_argv("unshare",
    ["unshare", "-rm", "sh", "-c", "mount -t tmpfs tmpfs \"$1\" && shift && exec \"$@\"", "sh",
     destination.display(), "true"],
    cwd: directory, env: {PATH: path_env}, stdout: probe_out, stderr: probe_err, stdin: p"/dev/null")?
  let probe_status = wait probe?
  probe_out.remove(missing_ok: true)?
  probe_err.remove(missing_ok: true)?
  if !probe_status.exited_with(0) {
    test.skip("needs an unprivileged mount namespace")?
  }
  let out = fs.temp_sibling(fp"{directory}/mount-out")?
  let err = fs.temp_sibling(fp"{directory}/mount-err")?
  let script_command = "d=$1; shift; mount -t tmpfs tmpfs \"$d\" && \"$@\" && cat \"$d/f\""
  let handle = spawn process.command_argv("unshare",
    ["unshare", "-rm", "sh", "-c", script_command, "sh", destination.display(),
     ctx.xsh_bin.display(), script.display(), "--", source.display(), destination.display()],
    cwd: directory, env: {XSH_MODULE_PATH: ctx.core_dir.display(), PATH: path_env},
    stdout: out, stderr: err, stdin: p"/dev/null")?
  let status = wait handle?
  assert status.exited_with(0), err.read_text()?
  assert out.read_text()? == "payload", out.read_text()?
}

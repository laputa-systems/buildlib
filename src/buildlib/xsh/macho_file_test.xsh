use binaries
use macho_file

proc place(directory: Path, name: Str, data: Bytes) -> Result[Path, Error] {
  let path = fp"{directory}/{name}"
  path.write(data)
  Ok(path)
}

proc version(major: Int, minor: Int, patch: Int = 0) -> Int {
  major * 65536 + minor * 256 + patch
}

proc sample_parts(trailer: Bytes, uuid: Bytes, signature_at: Int?) -> Result[List[Bytes], Error] {
  var commands: List[Bytes] = [
    binaries.build_version_command(1, version(26, 0), version(26, 4, 1))?,
    binaries.dylib_command(12, "/usr/lib/libSystem.B.dylib")?,
    binaries.dylib_command(2147483672, "@rpath/libweak.dylib")?,
    binaries.macho_string_command(2147483676, "@loader_path/../lib")?,
    binaries.macho_string_command(2147483676, "@executable_path/lib")?,
    binaries.uuid_command(uuid)?,
  ]
  if let at = signature_at {
    commands += [binaries.signature_command(at, 16)?]
  }
  Ok(commands)
}

proc sample(trailer: Bytes = bytes.zero(64)?, uuid: Bytes = bytes.from_ints([index for index in range(16)])?,
            signature_at: Int? = null) -> Result[Bytes, Error] {
  binaries.macho_image(sample_parts(trailer, uuid, signature_at)?, trailer: trailer)
}

proc signed(uuid: Bytes, signature: Bytes) -> Result[Bytes, Error] {
  let empty = binaries.macho_image(sample_parts(bytes.from_text(""), uuid, 0)?, trailer: bytes.from_text(""))?
  let offset = empty.len() + 4
  binaries.macho_image(sample_parts(bytes.from_text(""), uuid, offset)?, trailer: bytes.concat([bytes.from_text("code"), signature]))
}

proc string_command(endian: Bool, command: Int, text: Str, dylib: Bool) -> Result[Bytes, Error] {
  let prefix = if dylib {
    bytes.concat([field(24, 4, endian)?, field(0, 4, endian)?, field(0, 4, endian)?, field(0, 4, endian)?])
  } else {
    field(12, 4, endian)?
  }
  let payload = bytes.concat([prefix, bytes.from_text(text), bytes.from_ints([0])?])
  let size = (8 + payload.len() + 7) / 8 * 8
  Ok(bytes.concat([field(command, 4, endian)?, field(size, 4, endian)?, payload, bytes.zero(size - 8 - payload.len())?]))
}

proc string_command_le(endian: Bool, command: Int, offset: Int, tail: Bytes) -> Result[Bytes, Error] {
  let payload = bytes.concat([field(offset, 4, endian)?, tail])
  let pack = field(command, 4, endian)?
  let size = field(8 + payload.len(), 4, endian)?
  Ok(bytes.concat([pack, size, payload]))
}

proc literal(commands: List[Bytes], endian: Bool = false, is_64: Bool = true, flags: Int = 0, tail: Bytes = bytes.from_text("")) -> Result[Bytes, Error] {
  let pack_magic = if endian { binaries.be(4277009103, 4)? } else { binaries.le(4277009103, 4)? }
  let pack32 = if endian { binaries.be(4277009102, 4)? } else { binaries.le(4277009102, 4)? }
  let cpu = (if endian { 18 } else { 7 }) + (if is_64 { 16777216 } else { 0 })
  var fields = bytes.concat([
    if is_64 { pack_magic } else { pack32 },
    if endian { binaries.be(cpu, 4)? } else { binaries.le(cpu, 4)? },
    if endian { binaries.be(-1, 4)? } else { binaries.le(-1, 4)? },
    if endian { binaries.be(6, 4)? } else { binaries.le(6, 4)? },
    if endian { binaries.be(commands.len(), 4)? } else { binaries.le(commands.len(), 4)? },
    if endian { binaries.be(bytes.concat(commands).len(), 4)? } else { binaries.le(bytes.concat(commands).len(), 4)? },
    if endian { binaries.be(flags, 4)? } else { binaries.le(flags, 4)? },
  ])
  if is_64 {
    fields = bytes.concat([fields, if endian { binaries.be(0, 4)? } else { binaries.le(0, 4)? }])
  }
  Ok(bytes.concat([fields, bytes.concat(commands), tail]))
}

proc field(value: Int, width: Int, endian: Bool) -> Result[Bytes, Error] {
  if endian { binaries.be(value, width) } else { binaries.le(value, width) }
}

proc note_ranges(path: Path) -> Result[List[macho_file.Range], Error] {
  let found = macho_file.signature_metadata_ranges(path)?
  Ok(found)
}

test test_inspect_decodes_header_and_load_commands { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-inspect")?
  let path = place(dir, "tool", sample()?)?
  assert macho_file.inspect(path)? == macho_file.Report(
    arch: "arm64", kind: "execute", is_64: true, pie: true, platform: "macos", minos: "26.0", sdk: "26.4.1",
    install_name: null, dependencies: ["/usr/lib/libSystem.B.dylib", "@rpath/libweak.dylib"],
    rpaths: ["@loader_path/../lib", "@executable_path/lib"])
}

test test_dylib_id_and_legacy_version_min { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-dylib")?
  let legacy = bytes.concat([binaries.le(version(13, 5), 4)?, binaries.le(version(14, 0), 4)?])
  let commands = [
    binaries.dylib_command(13, "@rpath/libx.dylib")?,
    binaries.macho_command(36, legacy)?,
  ]
  let path = place(dir, "libx.dylib", binaries.macho_image(commands, filetype: 6, flags: 0)?)?
  assert macho_file.dylib_id(path)? == "@rpath/libx.dylib"
  let found = macho_file.build_version(path)?
  if let info = found {
    assert info.platform == 1 and info.minos == "13.5" and info.sdk == "14.0", f"{info.platform} {info.minos} {info.sdk}"
    assert macho_file.platform_name(info.platform) == "macos"
  } else {
    fail "legacy version min was not decoded"
  }
  assert macho_file.kind_name(macho_file.read_header(path)?.filetype) == "dylib"
  assert ! macho_file.pie(macho_file.read_header(path)?)
}

test test_load_command_strings_preserve_bytes_and_order { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-strings")?
  let image = binaries.macho_image([
    string_command_le(false, 12, 14, bytes.concat([bytes.from_text("xxfirst"), bytes.from_ints([0])?, bytes.from_text("ignored")]))?,
    string_command_le(false, 2147483676, 12, bytes.concat([bytes.from_text("one"), bytes.from_ints([0])?, bytes.from_text("ignored")]))?,
    string_command_le(false, 2147483672, 12, bytes.concat([bytes.from_text("bad"), bytes.from_ints([255, 0])?, bytes.from_text("ignored")]))?,
    string_command_le(false, 13, 12, bytes.concat([bytes.from_text("id"), bytes.from_ints([0])?, bytes.from_text("ignored")]))?,
    string_command_le(false, 2147483676, 12, bytes.from_text("tail"))?,
    string_command_le(false, 2147483679, 12, bytes.concat([bytes.from_ints([0])?, bytes.from_text("ignored")]))?,
    string_command_le(false, 2147483683, 15, bytes.from_text("abcZ"))?,
    string_command_le(false, 12, 8, bytes.from_text("unused"))?,
  ])?
  let path = place(dir, "strings", image)?
  assert macho_file.dependencies(path)? == ["first", "bad\u{fffd}", "", "Z", "\u{8}"]
  assert macho_file.dylib_id(path)? == "id"
  assert macho_file.rpaths(path)? == ["one", "tail"]
}

test test_load_command_string_rejects_outside_offsets { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-bad-offset")?
  for command in [12, 13, 2147483676] {
    for offset in [7, 16, 17] {
      let path = place(dir, f"bad-{command}-{offset}",
        binaries.macho_image([string_command_le(false, command, offset, bytes.from_text("tail"))?])?)?
      let message = f"string offset {offset} is outside the command"
      match macho_file.load_commands(path) {
        Ok(commands) => {
          assert commands.len() == 1
        }
        Err(failure) => fail failure.message
      }
      let failed = if command == 12 {
        macho_file.dependencies(path) is Err(_)
      } else if command == 13 {
        macho_file.dylib_id(path) is Err(_)
      } else {
        macho_file.rpaths(path) is Err(_)
      }
      assert failed, f"{command} {offset}"
      let specific = if command == 12 {
        match macho_file.dependencies(path) { Err(m) => m.message, Ok(_) => "" }
      } else if command == 13 {
        match macho_file.dylib_id(path) { Err(m) => m.message, Ok(_) => "" }
      } else {
        match macho_file.rpaths(path) { Err(m) => m.message, Ok(_) => "" }
      }
      assert message in specific, specific
    }
  }
}

test test_image_without_build_version_has_none { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-bare")?
  let path = place(dir, "bare", binaries.macho_image([])?)?
  assert macho_file.build_version(path)? is null
  assert macho_file.dependencies(path)? == []
  assert macho_file.load_commands(path)? == []
}

test test_payload_fields_follow_image_byte_order { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-order")?
  for endian in [false, true] {
    for is_64 in [false, true] {
      for version_command in [50, 36] {
        let version_bytes = if version_command == 50 {
          bytes.concat([field(50, 4, endian)?, field(24, 4, endian)?, field(1, 4, endian)?,
                        field(version(13, 5), 4, endian)?, field(version(14, 0), 4, endian)?, field(0, 4, endian)?])
        } else {
          bytes.concat([field(36, 4, endian)?, field(16, 4, endian)?,
                        field(version(13, 5), 4, endian)?, field(version(14, 0), 4, endian)?])
        }
        let commands = [
          version_bytes,
          string_command(endian, 13, "@rpath/libExample.dylib", true)?,
          string_command(endian, 12, "/usr/lib/libOne.dylib", true)?,
          string_command(endian, 2147483672, "@rpath/libTwo.dylib", true)?,
          string_command(endian, 2147483676, "@loader_path/lib", false)?,
          string_command(endian, 2147483676, "@executable_path/plugins", false)?,
        ]
        let cpu = (if endian { 18 } else { 7 }) + (if is_64 { 16777216 } else { 0 })
        let image = if endian {
          bytes.concat([
            binaries.be(if is_64 { 4277009103 } else { 4277009102 }, 4)?, binaries.be(cpu, 4)?, binaries.be(0, 4)?, binaries.be(6, 4)?,
            binaries.be(commands.len(), 4)?, binaries.be(bytes.concat(commands).len(), 4)?, binaries.be(0, 4)?,
            if is_64 { binaries.be(0, 4)? } else { bytes.from_text("") },
            bytes.concat(commands),
          ])
        } else {
          bytes.concat([
            binaries.le(if is_64 { 4277009103 } else { 4277009102 }, 4)?, binaries.le(cpu, 4)?, binaries.le(0, 4)?, binaries.le(6, 4)?,
            binaries.le(commands.len(), 4)?, binaries.le(bytes.concat(commands).len(), 4)?, binaries.le(0, 4)?,
            if is_64 { binaries.le(0, 4)? } else { bytes.from_text("") },
            bytes.concat(commands),
          ])
        }
        let path = place(dir, f"order-{endian}-{is_64}-{version_command}", image)?
        assert macho_file.read_header(path)?.cputype == cpu
        assert macho_file.load_commands(path)?[0].payload == version_bytes.slice(8)
        assert macho_file.build_version(path)? == macho_file.BuildVersion(platform: 1, minos: "13.5", sdk: "14.0")
        assert macho_file.dylib_id(path)? == "@rpath/libExample.dylib"
        assert macho_file.dependencies(path)? == ["/usr/lib/libOne.dylib", "@rpath/libTwo.dylib"]
        assert macho_file.rpaths(path)? == ["@loader_path/lib", "@executable_path/plugins"]
      }
    }
  }
}

test test_load_commands_respects_declared_table_extent { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-extent")?
  let cases = [
    {count: 1, table: 4, body: bytes.concat([binaries.le(30583, 4)?, binaries.le(8, 4)?]), message: "load command 0 runs past the header"},
    {count: 1, table: 8, body: bytes.concat([binaries.le(30583, 4)?, binaries.le(16, 4)?]), message: "malformed load command size 16"},
    {count: 2, table: 8, body: bytes.concat([binaries.le(30583, 4)?, binaries.le(8, 4)?]), message: "load command 1 runs past the header"},
  ]
  for item in cases {
    let image = bytes.concat([
      binaries.le(4277009102, 4)?, binaries.le(7, 4)?, binaries.le(0, 4)?, binaries.le(2, 4)?,
      binaries.le(item.count, 4)?, binaries.le(item.table, 4)?, binaries.le(0, 4)?, item.body,
    ])
    let path = place(dir, f"extent-{item.count}-{item.table}-{item.body.len()}", image)?
    match macho_file.load_commands(path) {
      Err(macho_file.MachOError.Unreadable {message}) => assert message == f"{path}: {item.message}", message
      Ok(_) => fail "a malformed command table was accepted"
    }
  }
}

test test_load_commands_keeps_unknown_commands_and_ignores_non_table_tail { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-unknown")?
  let first = place(dir, "first", bytes.concat([
    binaries.le(4277009102, 4)?, binaries.le(7, 4)?, binaries.le(0, 4)?, binaries.le(2, 4)?,
    binaries.le(1, 4)?, binaries.le(8, 4)?, binaries.le(0, 4)?,
    binaries.le(30583, 4)?, binaries.le(8, 4)?, bytes.from_text("outside table"),
  ]))?
  assert macho_file.load_commands(first)? == [macho_file.LoadCommand(cmd: 30583, payload: bytes.from_text(""), offset: 28)]
  let second = place(dir, "second", bytes.concat([
    binaries.le(4277009102, 4)?, binaries.le(7, 4)?, binaries.le(0, 4)?, binaries.le(2, 4)?,
    binaries.le(0, 4)?, binaries.le(0, 4)?, binaries.le(0, 4)?, bytes.from_text("outside table"),
  ]))?
  assert macho_file.load_commands(second)? == []
}

test test_is_macho_and_find_machos_ignore_other_files_and_symlinks { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-find")?
  fp"{dir}/bin".mkdir(parents: true)?
  let image = place(fp"{dir}/bin", "tool", sample()?)?
  fs.symlink(p"tool", fp"{dir}/bin/alias")?
  fp"{dir}/readme.txt".write("text")
  assert macho_file.is_macho(image)?
  assert ! macho_file.is_macho(fp"{dir}/readme.txt")?
  assert ! macho_file.is_macho(fp"{dir}/missing")?
  assert macho_file.find_machos(dir)? == [image]
}

test test_normalized_bytes_zeroes_uuid_and_signature_only { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-normalize")?
  let first = place(dir, "a", signed(bytes.from_ints([index for index in range(16)])?, bytes.from_text("S").repeat(16)?)?)?
  let reversed = [index for index in range(16)] |> sort-by { |index| -index } |> collect()
  let second = place(dir, "b", signed(bytes.from_ints(reversed)?, bytes.from_text("T").repeat(16)?)?)?
  assert first.read_bytes()? != second.read_bytes()?
  assert macho_file.normalized_bytes(first)? == macho_file.normalized_bytes(second)?
  let ranges = macho_file.signature_metadata_ranges(first)?
  assert ranges.len() == 2
  assert ranges[0].size == 16
  let signature = ranges[1]
  assert signature.size == 16
  let original = first.read_bytes()?
  assert original.slice(signature.offset - 4, 4 + signature.size) == bytes.concat([bytes.from_text("code"), bytes.from_text("S").repeat(16)?])
  let normalized = macho_file.normalized_bytes(first)?
  assert normalized.slice(signature.offset - 4, 4 + signature.size) == bytes.concat([bytes.from_text("code"), bytes.zero(16)?])
}

test test_normalized_bytes_leaves_compiled_content_alone { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-content")?
  let first = place(dir, "a", sample(trailer: bytes.from_text("code-1"))?)?
  let second = place(dir, "b", sample(trailer: bytes.from_text("code-2"))?)?
  assert macho_file.normalized_bytes(first)? != macho_file.normalized_bytes(second)?
}

test test_rejects_fat_foreign_and_truncated_files { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-reject")?
  let cases = [
    {name: "fat", data: bytes.concat([bytes.from_ints([202, 254, 186, 190])?, bytes.zero(60)?]), message: "fat/universal"},
    {name: "foreign", data: bytes.from_text("not a macho file at all"), message: "not a Mach-O"},
    {name: "truncated", data: bytes.from_ints([207, 250, 237, 254, 0])?, message: "truncated Mach-O header"},
  ]
  for item in cases {
    let path = place(dir, item.name, item.data)?
    match macho_file.read_header(path) {
      Err(macho_file.MachOError.Unreadable {message}) => assert item.message in message, message
      else => fail f"{item.name} was accepted"
    }
  }
}

test test_rejects_load_commands_that_run_past_the_header { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-past")?
  let good = sample()?
  let short = place(dir, "short", good.slice(0, 60))?
  match macho_file.load_commands(short) {
    Err(macho_file.MachOError.Unreadable {message}) => assert "truncated load commands" in message, message
    else => fail "a short image was accepted"
  }
  let bad = replace_at(binaries.macho_image([binaries.macho_command(27, bytes.zero(16)?)?])?, 36, binaries.le(4, 4)?)
  let bad_path = place(dir, "bad-size", bad)?
  match macho_file.load_commands(bad_path) {
    Err(macho_file.MachOError.Unreadable {message}) => assert "malformed load command size" in message, message
    else => fail "a malformed command size was accepted"
  }
  for item in [
    {command: 2147483676, reader: "rpaths"},
    {command: 13, reader: "dylib_id"},
    {command: 50, reader: "build_version"},
    {command: 36, reader: "build_version"},
    {command: 12, reader: "dependencies"},
  ] {
    let path = place(dir, f"short-{item.command}", binaries.macho_image([binaries.macho_command(item.command, bytes.from_text(""))?])?)?
    let failed = match item.reader {
      "rpaths" => macho_file.rpaths(path) is Err(_)
      "dylib_id" => macho_file.dylib_id(path) is Err(_)
      "build_version" => macho_file.build_version(path) is Err(_)
      else => macho_file.dependencies(path) is Err(_)
    }
    assert failed, f"{item.reader} {item.command}"
    let message = match item.reader {
      "rpaths" => match macho_file.rpaths(path) { Err(m) => m.message, Ok(_) => "" }
      "dylib_id" => match macho_file.dylib_id(path) { Err(m) => m.message, Ok(_) => "" }
      "build_version" => match macho_file.build_version(path) { Err(m) => m.message, Ok(_) => "" }
      else => match macho_file.dependencies(path) { Err(m) => m.message, Ok(_) => "" }
    }
    assert "too short" in message, message
  }
}

proc replace_at(data: Bytes, at: Int, replacement: Bytes) -> Bytes {
  bytes.concat([data.slice(0, at), replacement, data.slice(at + replacement.len())])
}

test test_signature_status_reports_codesign_result { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-codesign")?
  let bin_dir = fp"{dir}/bin"
  bin_dir.mkdir()
  let image = place(dir, "tool", sample()?)?
  let codesign = fp"{bin_dir}/codesign"
  let argv = fp"{dir}/argv"
  codesign.write(r"""#!/bin/sh
printf '%s\n' "$@" > "$X_TEST_ARGV"
printf '%s' "$X_TEST_STDOUT"
printf '%s' "$X_TEST_STDERR" >&2
exit "$X_TEST_STATUS"
""", mode: 0o755)
  let path = e"PATH"?
  env ({
    PATH: f"{bin_dir}:{path}", X_TEST_ARGV: argv.display(), X_TEST_STATUS: "0",
    X_TEST_STDOUT: "ignored", X_TEST_STDERR: " valid \n",
  }) {
    let status = macho_file.signature_status(image)?
    assert status == macho_file.Signature(valid: true, detail: "valid"), status.detail
    assert argv.read_lines()? == ["--verify", "--strict", image.display()]
  }?
  for item in [
    {status: "7", stderr: " failed \n", stdout: "ignored", valid: false, detail: "failed"},
    {status: "0", stderr: "", stdout: " fallback \n", valid: true, detail: "fallback"},
    {status: "9", stderr: "", stdout: "", valid: false, detail: ""},
  ] {
    env ({
      PATH: f"{bin_dir}:{path}", X_TEST_ARGV: argv.display(), X_TEST_STATUS: item.status,
      X_TEST_STDOUT: item.stdout, X_TEST_STDERR: item.stderr,
    }) {
      let status = macho_file.signature_status(image)?
      assert status.valid == item.valid and status.detail == item.detail, f"{status.valid} {status.detail}"
    }?
  }
}

test test_find_machos_propagates_permission_errors { |ctx|
  if (unix.id()?).euid == 0 {
    test.skip("root ignores file permission bits, so chmod 0 cannot make a path unreadable")?
  }
  let dir = test.temp_dir(ctx, name: "macho-permission")?
  fp"{dir}/nested".mkdir()?
  let image = place(fp"{dir}/nested", "image", sample()?)?
  let other = place(dir, "a-image", image.read_bytes()? )?
  fs.symlink(fp"{dir}/nested", fp"{dir}/linked-directory")?
  assert macho_file.find_machos(dir)? == [other, image]
  for target in [fp"{dir}/nested", image] {
    let original = fs.stat(target, follow_symlinks: false)?.mode.bit_and(0o7777)
    target.chmod(0)
    match macho_file.find_machos(dir) {
      Err(failure) => assert failure.errno == 13, f"{failure.errno ?? -1}"
      Ok(_) => fail f"unreadable {target} was listed"
    }
    target.chmod(original)
  }
  assert macho_file.find_machos(dir)? == [other, image]
}

test test_normalization_rejects_malformed_metadata { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-malformed-meta")?
  let cases = [
    {commands: [binaries.macho_command(27, bytes.from_text(""))?], trailer: bytes.from_text("a").repeat(16)?},
    {commands: [binaries.signature_command(1, 4294967295)?], trailer: bytes.from_text("code")},
    {commands: [binaries.macho_command(29, bytes.from_text(""))?], trailer: bytes.from_text("code")},
    {commands: [binaries.signature_command(32, 16)?], trailer: bytes.from_text("code").repeat(4)?},
    {commands: [binaries.signature_command(48, 8)?], trailer: bytes.from_text("s").repeat(16)?},
    {commands: [binaries.signature_command(64, 8)?, binaries.signature_command(64, 8)?], trailer: bytes.from_text("s").repeat(8)?},
  ]
  var index = 0
  for item in cases {
    let path = place(dir, f"case-{index}", binaries.macho_image(item.commands, trailer: item.trailer)?)?
    assert macho_file.normalized_bytes(path) is Err(_), f"case {index}"
    index += 1
  }
}

test test_signature_normalization_preserves_preceding_content { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-preceding")?
  let first_bytes = signed(bytes.zero(16)?, bytes.from_text("S").repeat(16)?)?
  let tail_at = first_bytes.find(bytes.from_text("code")) ?? 0
  let second_bytes = bytes.concat([first_bytes.slice(0, tail_at), bytes.from_text("diff"), first_bytes.slice(tail_at + 4)])
  let first = place(dir, "first", first_bytes)?
  let second = place(dir, "second", second_bytes)?
  assert macho_file.normalized_bytes(first)? != macho_file.normalized_bytes(second)?
}

test test_empty_header_preserves_every_raw_field { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-header")?
  for endian in [false, true] {
    for is_64 in [false, true] {
      let data = literal([], endian: endian, is_64: is_64, flags: 2149580800)?
      let path = place(dir, f"header-{endian}-{is_64}", data)?
      let cpu = (if endian { 18 } else { 7 }) + (if is_64 { 16777216 } else { 0 })
      assert macho_file.read_header(path)? == macho_file.Header(
        path: path, magic: if is_64 { 4277009103 } else { 4277009102 }, cputype: cpu, cpusubtype: -1, filetype: 6,
        flags: 2149580800, is_64: is_64)
      assert macho_file.load_commands(path)? == []
    }
  }
}

test test_64_bit_header_requires_reserved_word { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-reserved")?
  for endian in [false, true] {
    let full = literal([], endian: endian, is_64: true)?
    let path = place(dir, f"header-{endian}", full.slice(0, full.len() - 4))?
    assert macho_file.read_header(path) is Err(_)
  }
}

test test_signature_ranges_normalize_exact_bytes { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-ranges")?
  for endian in [false, true] {
    for is_64 in [false, true] {
      for gap in [bytes.from_text(""), bytes.from_text("CODE")] {
        let header_size = if is_64 { 32 } else { 28 }
        let offset = header_size + 40 + gap.len()
        let commands = [
          bytes.concat([field(27, 4, endian)?, field(24, 4, endian)?, bytes.from_ints([index for index in range(16)])?]),
          bytes.concat([field(29, 4, endian)?, field(16, 4, endian)?, field(offset, 4, endian)?, field(4, 4, endian)?]),
        ]
        let image = literal(commands, endian: endian, is_64: is_64, tail: bytes.concat([gap, bytes.from_text("SIGN")]))?
        let path = place(dir, f"metadata-{endian}-{is_64}-{gap.len()}", image)?
        assert macho_file.signature_metadata_ranges(path)? == [
          macho_file.Range(offset: header_size + 8, size: 16), macho_file.Range(offset: offset, size: 4)]
        let expected = bytes.concat([
          image.slice(0, header_size + 8), bytes.zero(16)?,
          image.slice(header_size + 24, offset - header_size - 24), bytes.zero(4)?, image.slice(offset + 4),
        ])
        assert macho_file.normalized_bytes(path)? == expected
      }
    }
  }
}

test test_signature_range_refuses_overlap_empty_and_non_tail_data { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-bad-range")?
  for item in [
    {offset: 71, size: 5, tail: bytes.from_text("SIGN")},
    {offset: 72, size: 0, tail: bytes.from_text("")},
    {offset: 72, size: 3, tail: bytes.from_text("SIGN")},
    {offset: 72, size: 5, tail: bytes.from_text("SIGN")},
  ] {
    let commands = [
      bytes.concat([binaries.le(27, 4)?, binaries.le(24, 4)?, bytes.zero(16)?]),
      bytes.concat([binaries.le(29, 4)?, binaries.le(16, 4)?, binaries.le(item.offset, 4)?, binaries.le(item.size, 4)?]),
    ]
    let path = place(dir, f"range-{item.offset}-{item.size}-{item.tail.len()}",
      literal(commands, tail: item.tail)?)?
    assert macho_file.signature_metadata_ranges(path) is Err(_)
  }
}

test test_signature_commands_require_exact_payload_sizes { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-payload-size")?
  for item in [
    {kind: 27, size: 0}, {kind: 27, size: 8}, {kind: 27, size: 24},
    {kind: 29, size: 0}, {kind: 29, size: 4}, {kind: 29, size: 16},
  ] {
    let payload = if item.size >= 8 {
      bytes.concat([bytes.concat([binaries.le(40 + item.size, 4)?, binaries.le(4, 4)?]),
                    bytes.zero(item.size - 8)?])
    } else {
      bytes.zero(item.size)?
    }
    let command = bytes.concat([binaries.le(item.kind, 4)?, binaries.le(8 + item.size, 4)?, payload])
    let path = place(dir, f"size-{item.kind}-{item.size}", literal([command], tail: bytes.from_text("SIGN"))?)?
    assert macho_file.signature_metadata_ranges(path) is Err(_)
  }
}

test test_duplicate_signature_is_rejected_even_when_both_ranges_fit { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-duplicate")?
  let command = bytes.concat([binaries.le(29, 4)?, binaries.le(16, 4)?, binaries.le(64, 4)?, binaries.le(4, 4)?])
  let path = place(dir, "metadata", literal([command, command], tail: bytes.from_text("SIGN"))?)?
  assert macho_file.signature_metadata_ranges(path) is Err(_)
}

test test_read_header_reports_unreadable_images { |ctx|
  let dir = test.temp_dir(ctx, name: "macho-missing")?
  match macho_file.read_header(fp"{dir}/missing") {
    Err(macho_file.MachOError.Unreadable {message}) => assert "cannot read" in message, message
    else => fail "a missing image was accepted"
  }
}

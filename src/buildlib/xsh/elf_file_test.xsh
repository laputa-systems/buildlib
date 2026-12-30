use binaries
use elf_file
use targets

const MIN64 = -9223372036854775807 - 1
const FLAGS1_HIGH = -9223372036720558079

pure high(offset: Int) -> Int {
  MIN64 + offset
}

proc place(directory: Path, name: Str, data: Bytes) -> Result[Path, Error] {
  let path = fp"{directory}/{name}"
  path.write(data)
  Ok(path)
}

proc elf_header(etype: Int, machine: Int, phoff: Int, phentsize: Int, phnum: Int) -> Result[Bytes, Error] {
  let ident = bytes.concat([bytes.from_text("\u{7f}ELF"), bytes.from_ints([2, 1, 1, 0])?, bytes.zero(8)?])
  Ok(bytes.concat([
    ident, binaries.le(etype, 2)?, binaries.le(machine, 2)?, binaries.le(1, 4)?, binaries.le(0, 8)?,
    binaries.le(phoff, 8)?, binaries.le(0, 8)?, binaries.le(0, 4)?, binaries.le(64, 2)?,
    binaries.le(phentsize, 2)?, binaries.le(phnum, 2)?, binaries.le(0, 2)?, binaries.le(0, 2)?, binaries.le(0, 2)?,
  ]))
}

proc program_header_segment(ptype: Int, flags: Int, offset: Int, vaddr: Int, filesz: Int, memsz: Int) -> Result[Bytes, Error] {
  Ok(bytes.concat([
    binaries.le(ptype, 4)?, binaries.le(flags, 4)?, binaries.le(offset, 8)?, binaries.le(vaddr, 8)?,
    binaries.le(0, 8)?, binaries.le(filesz, 8)?, binaries.le(memsz, 8)?, binaries.le(8, 8)?,
  ]))
}

type Seg = {kind: Int, flags: Int, offset: Int, address: Int, data: Bytes}

proc segment(kind: Int, flags: Int, offset: Int, address: Int, data: Bytes) -> Result[Bytes, Error] {
  Ok(bytes.concat([
    binaries.le(kind, 4)?, binaries.le(flags, 4)?, binaries.le(offset, 8)?, binaries.le(address, 8)?,
    binaries.le(0, 8)?, binaries.le(data.len(), 8)?, binaries.le(data.len(), 8)?, binaries.le(1, 8)?,
  ]))
}

proc independent(directory: Path, name: Str, segments: List[Seg], etype: Int = 3) -> Result[Path, Error] {
  let header = elf_header(etype, 62, 64, 56, segments.len())?
  var headers = bytes.from_text("")
  var end = 64 + 56 * segments.len()
  for item in segments {
    headers = bytes.concat([headers, segment(item.kind, item.flags, item.offset, item.address, item.data)?])
    let stop = item.offset + item.data.len()
    if stop > end { end = stop }
  }
  var image = bytes.concat([header, headers])
  if image.len() < end {
    image = bytes.concat([image, bytes.zero(end - image.len())?])
  }
  let path = place(directory, name, image)?
  for item in segments {
    if item.data.len() > 0 {
      let _ = bytes.write_at(path, item.offset, item.data)?
    }
  }
  Ok(path)
}

proc dynamic_entry(tag: Int, value: Int) -> Result[Bytes, Error] {
  Ok(bytes.concat([binaries.le(tag, 8)?, binaries.le(value, 8)?]))
}

proc dynamic_image(directory: Path, name: Str, table: Bytes, table_address: Int, entries: List[List[Int]],
                   auto: Bool = true) -> Result[Path, Error] {
  var data = bytes.from_text("")
  for entry in entries {
    data = bytes.concat([data, dynamic_entry(entry[0], entry[1])?])
  }
  let size = table.len()
  if auto {
    if !(entries |> any { |entry| entry[0] == 5 }) {
      data = bytes.concat([data, dynamic_entry(5, table_address)?])
    }
    if !(entries |> any { |entry| entry[0] == 10 }) {
      data = bytes.concat([data, dynamic_entry(10, size)?])
    }
  }
  data = bytes.concat([data, dynamic_entry(0, 0)?])
  independent(directory, name, [
    Seg(kind: 2, flags: 0, offset: 512, address: 0, data: data),
    Seg(kind: 1, flags: 4, offset: 768, address: table_address, data: table),
  ])
}

proc padded(data: Bytes, multiple: Int) -> Bytes {
  let remainder = data.len() % multiple
  if remainder == 0 { data } else { bytes.concat([data, bytes.zero(multiple - remainder)?]) }
}

proc note_block(namesz: Int, descsz: Int, note_type: Int, name: Bytes, desc: Bytes) -> Result[Bytes, Error] {
  Ok(bytes.concat([
    binaries.le(namesz, 4)?, binaries.le(descsz, 4)?, binaries.le(note_type, 4)?, padded(name, 4), padded(desc, 4),
  ]))
}

proc replace(data: Bytes, at: Int, replacement: Bytes) -> Bytes {
  bytes.concat([data.slice(0, at), replacement, data.slice(at + replacement.len())])
}

test test_header_and_program_headers_preserve_unsigned_fields_and_order { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-unsigned")?
  let header = elf_header(65281, 65282, 80, 56, 2)?
  let first = program_header_segment(2147483649, 2147483650, high(3), high(4), 6, high(7))?
  let second = program_header_segment(4, 5, 6, 7, 9, 10)?
  let path = place(dir, "independent", bytes.concat([header, bytes.zero(16)?, first, second]))?
  let found = elf_file.read_header(path)?
  assert found == elf_file.Header(path: path, etype: 65281, machine: 65282, phoff: 80, phnum: 2,
                                   program_types: [2147483649, 4], dynamic_flags_1: [])
  assert elf_file.machine_name(found.machine) == "machine-65282"
  assert elf_file.kind_name(elf_file.image_kind(found)) == "type-65281"
  assert ! elf_file.pie(found)
  assert elf_file.program_headers(path)? == [
    elf_file.ProgramHeader(ptype: 2147483649, flags: 2147483650, offset: high(3), vaddr: high(4), filesz: 6, memsz: high(7)),
    elf_file.ProgramHeader(ptype: 4, flags: 5, offset: 6, vaddr: 7, filesz: 9, memsz: 10),
  ]
}

test test_empty_program_table_does_not_read_its_offset { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-empty-table")?
  let path = place(dir, "no-program-headers", elf_header(1, 62, MIN64, 0, 0)?)?
  assert elf_file.read_header(path)? == elf_file.Header(path: path, etype: 1, machine: 62, phoff: MIN64, phnum: 0,
                                                        program_types: [], dynamic_flags_1: [])
  assert elf_file.program_headers(path)? == []
}

test test_header_from_fifo_finishes_before_writer_closes { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-fifo")?
  let image = elf_header(1, 62, 0, 0, 0)?
  let regular = place(dir, "regular", image)?
  assert elf_file.read_header(regular)? == elf_file.Header(path: regular, etype: 1, machine: 62, phoff: 0, phnum: 0,
                                                          program_types: [], dynamic_flags_1: [])
  let fifo = fp"{dir}/image.fifo"
  fs.mkfifo(fifo, 0o600)?
  let writer = spawn process.command_argv(
    p"/bin/sh", ["sh", "-c", "sleep 0.15; cat \"$1\" > \"$2\"; sleep 3", "sh", regular.display(), fifo.display()],
    stdout: fp"{dir}/writer.out", stderr: fp"{dir}/writer.err",
  )?
  defer writer.cancel(signal: "TERM", kill_after: 1s)
  let began = time.monotonic()?
  let found = elf_file.read_header(fifo)?
  let elapsed_ms = (time.monotonic()? - began) / 1000000
  assert found == elf_file.Header(path: fifo, etype: 1, machine: 62, phoff: 0, phnum: 0,
                                  program_types: [], dynamic_flags_1: [])
  assert elapsed_ms < 2000, f"header read waited {elapsed_ms} ms"
}

test test_negative_program_header_offset_is_truncated { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-negative-offset")?
  let path = place(dir, "negative-offset", elf_header(3, 62, high(100), 56, 1)?)?
  match elf_file.read_header(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert message == f"{path}: truncated program headers", message
    else => fail "a negative program header offset was accepted"
  }
}

test test_negative_dynamic_offset_with_zero_size_is_truncated { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-negative-dynamic")?
  let image = bytes.concat([
    elf_header(3, 62, 64, 56, 1)?,
    program_header_segment(2, 0, high(100), 0, 0, 0)?,
  ])
  let path = place(dir, "negative-dynamic", image)?
  match elf_file.read_header(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert message == f"{path}: truncated dynamic section", message
    else => fail "a negative dynamic section offset with zero size was accepted"
  }
}

test test_oversized_dynamic_segment_is_truncated { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-segment-limit")?
  let image = bytes.concat([
    elf_header(3, 62, 64, 56, 1)?,
    program_header_segment(2, 0, 512, 0, 1073741825, 1073741825)?,
  ])
  let path = place(dir, "oversized-dynamic", image)?
  match elf_file.read_header(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert message == f"{path}: truncated dynamic section", message
    else => fail "an oversized dynamic segment was accepted"
  }
}

test test_sparse_segment_over_the_limit_is_truncated_before_reading { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-sparse-limit")?
  let image = bytes.concat([
    elf_header(3, 62, 64, 56, 1)?,
    program_header_segment(3, 4, 512, 0, 1073741825, 1073741825)?,
  ])
  let path = place(dir, "sparse-segment", image)?
  bytes.resize(path, 512 + 1073741825)?
  match elf_file.interpreter(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert message == f"{path}: truncated segment", message
    else => fail "a sparse segment over the limit was read"
  }
}

test test_fifo_positioned_read_keeps_the_io_error { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-fifo-error")?
  let header = place(dir, "header", elf_header(3, 62, 64, 56, 1)?)?
  let fifo = fp"{dir}/image.fifo"
  fs.mkfifo(fifo, 0o600)?
  let writer = spawn process.command_argv(
    p"/bin/sh", ["sh", "-c", "sleep 0.15; exec 3>\"$2\"; cat \"$1\" >&3; sleep 3", "sh", header.display(), fifo.display()],
    stdout: fp"{dir}/writer.out", stderr: fp"{dir}/writer.err",
  )?
  defer writer.cancel(signal: "TERM", kill_after: 1s)
  match elf_file.read_header(fifo) {
    Err(failure) => {
      assert failure.errno == 29, f"{failure.errno ?? -1}: {failure.message}"
      assert "truncated" not in failure.message, failure.message
    }
    Ok(_) => fail "a FIFO header with program headers was accepted"
  }
}

test test_fifo_negative_program_offset_is_reported_as_truncated { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-fifo-negative")?
  let header = place(dir, "header", elf_header(3, 62, high(100), 56, 1)?)?
  let fifo = fp"{dir}/image.fifo"
  fs.mkfifo(fifo, 0o600)?
  let writer = spawn process.command_argv(
    p"/bin/sh", ["sh", "-c", "sleep 0.15; exec 3>\"$2\"; cat \"$1\" >&3; sleep 3", "sh", header.display(), fifo.display()],
    stdout: fp"{dir}/writer.out", stderr: fp"{dir}/writer.err",
  )?
  defer writer.cancel(signal: "TERM", kill_after: 1s)
  match elf_file.read_header(fifo) {
    Err(elf_file.ElfError.Unreadable {message}) => assert message == f"{fifo}: truncated program headers", message
    else => fail "a negative program header offset on a FIFO was accepted"
  }
}

test test_public_header_readers_reject_independent_malformed_images { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-malformed")?
  let valid = bytes.concat([bytes.from_text("\u{7f}ELF"), bytes.from_ints([2, 1, 1, 0])?, bytes.zero(8)?,
                            binaries.le(1, 2)?, binaries.le(62, 2)?, binaries.le(1, 4)?, binaries.le(0, 8)?,
                            binaries.le(64, 8)?, binaries.le(0, 8)?, binaries.le(0, 4)?, binaries.le(64, 2)?,
                            binaries.le(56, 2)?, binaries.le(0, 2)?, binaries.le(0, 2)?, binaries.le(0, 2)?, binaries.le(0, 2)?])
  let cases = [
    {name: "short", data: valid.slice(0, valid.len() - 1)},
    {name: "magic", data: replace(valid, 0, bytes.from_text("BAD!"))},
    {name: "class", data: replace(valid, 4, bytes.from_ints([1])?)},
    {name: "byte-order", data: replace(valid, 5, bytes.from_ints([2])?)},
    {name: "version", data: replace(valid, 6, bytes.from_ints([2])?)},
    {name: "entry-size", data: replace(valid, 54, bytes.from_ints([32, 0, 1, 0])?)},
    {name: "truncated-table", data: replace(valid, 56, bytes.from_ints([1, 0])?)},
  ]
  for item in cases {
    let path = place(dir, item.name, item.data)?
    assert elf_file.read_header(path) is Err(_), item.name
    assert elf_file.program_headers(path) is Err(_), item.name
  }
}

test test_inspect_reports_a_hardened_musl_executable { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-inspect")?
  let path = place(dir, "tool", binaries.elf_image(needed: ["libc.musl-x86_64.so.1"], runpath: "$ORIGIN/../lib")?)?
  assert elf_file.inspect(path)? == elf_file.Report(
    arch: "x86_64", kind: "pie-executable", pie: true, interpreter: "/lib/ld-musl-x86_64.so.1",
    dependencies: ["libc.musl-x86_64.so.1"], rpaths: ["$ORIGIN/../lib"], relro: true, bind_now: true, stack_nx: true)
}

test test_comments_name_every_recorded_tool { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-comments")?
  let named = binaries.elf_image(comment: "mold 3.1.0\u{0}\u{0}GCC: (GNU) 15.2.0")?
  assert elf_file.comments(place(dir, "tool", named)?)? == ["mold 3.1.0", "GCC: (GNU) 15.2.0"]
  assert elf_file.comments(place(dir, "stripped", binaries.elf_image()?)?)? == []
  assert elf_file.comments(place(dir, "cut", named.slice(0, named.len() - 1))?) is Err(_)
  # The header gives the size of a section header at 58 and the index of the section names at 62.
  let size = bytes.concat([named.slice(0, 58), bytes.from_text("\u{3f}\u{0}"), named.slice(60)])
  let past = bytes.concat([named.slice(0, 62), bytes.from_text("\u{3}\u{0}"), named.slice(64)])
  for broken in [{data: size, message: "unexpected section header size 63"}, {data: past, message: "truncated section headers"}] {
    if let Err(error) = elf_file.comments(place(dir, "broken", broken.data)?) {
      assert broken.message in error.message, error.message
    } else { fail f"accepted: {broken.message}" }
  }
}

test test_soname_reads_the_declared_library_identity { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-soname")?
  let library = place(dir, "libavutil.so.60.8.100",
                      binaries.elf_image(interp: null, needed: ["libc.so"], soname: "libavutil.so.60")?)?
  assert elf_file.soname(library)? == "libavutil.so.60"
  assert elf_file.dependencies(library)? == ["libc.so"]
  assert elf_file.soname(place(dir, "tool", binaries.elf_image(needed: ["libc.so"])?)?)? is null
  assert elf_file.soname(place(dir, "static", binaries.elf_image(interp: null, flags_1: 134217728)?)?)? is null
  assert elf_file.soname(library)? == "libavutil.so.60"
}

test test_static_image_has_no_interpreter_or_dependencies { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-static")?
  let path = place(dir, "static", binaries.elf_image(interp: null, flags_1: 134217728)?)?
  assert elf_file.interpreter(path)? is null
  assert elf_file.dependencies(path)? == []
  assert elf_file.rpaths(path)? == []
}

type KindCase = {name: Str, interp: Str?, flags_1: Int, kind: Str, pie: Bool}

test test_dynamic_image_kind { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-kind")?
  let cases: List[KindCase] = [
    KindCase(name: "shared", interp: null, flags_1: 0, kind: "shared-library", pie: false),
    KindCase(name: "dynamic-pie", interp: "/lib/ld.so", flags_1: 0, kind: "pie-executable", pie: true),
    KindCase(name: "static-pie", interp: null, flags_1: 134217728, kind: "pie-executable", pie: true),
  ]
  for item in cases {
    let path = place(dir, item.name, binaries.elf_image(interp: item.interp, flags_1: item.flags_1)?)?
    let header = elf_file.read_header(path)?
    assert elf_file.kind_name(elf_file.image_kind(header)) == item.kind, item.name
    assert elf_file.pie(header) == item.pie, item.name
    let report = elf_file.inspect(path)?
    assert report.kind == item.kind and report.pie == item.pie, item.name
    if item.pie {
      assert elf_file.hardening_violations(path)? == [], item.name
    }
  }
}

test test_shared_library_hardening_policy { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-shared")?
  let path = place(dir, "library", binaries.elf_image(interp: null)?)?
  assert elf_file.hardening_violations(path)? == ["image is shared-library, not a PIE"]
  assert elf_file.hardening_violations(path, require_pie: false)? == []
  let weak = place(dir, "weak-library", binaries.elf_image(interp: null, relro: false)?)?
  assert elf_file.hardening_violations(weak, require_pie: false)? == ["missing PT_GNU_RELRO"]
}

test test_header_rejects_32_bit_images { |ctx|
  let dir = test.temp_dir(ctx, name: "elf32")?
  let raw = replace(binaries.elf_image()?, 4, bytes.from_ints([1])?)
  let path = place(dir, "elf32", raw)?
  match elf_file.read_header(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert "only 64-bit ELF is supported" in message, message
    else => fail "a 32-bit image was accepted"
  }
  match elf_file.inspect(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert "only 64-bit ELF is supported" in message, message
    else => fail "a 32-bit image was inspected"
  }
}

test test_header_decodes_machine_and_type { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-arm")?
  let path = place(dir, "arm", binaries.elf_image(machine: 183, etype: 2)?)?
  let header = elf_file.read_header(path)?
  assert elf_file.machine_name(header.machine) == "aarch64"
  assert elf_file.kind_name(elf_file.image_kind(header)) == "executable"
  assert ! elf_file.pie(header)
}

test test_hardening_passes_for_the_baseline_on_every_linux_target { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-baseline")?
  for target in targets.all() {
    let details = targets.linux_details(target)
    if details != null {
      let machine = (details ?? targets.LinuxDetails(docker_platform: "", alpine_arch: "", musl_loader: "", elf_machine: 0)).elf_machine
      let path = place(dir, target.triple, binaries.elf_image(machine: machine)?)?
      assert elf_file.hardening_violations(path, machine: machine)? == [], target.triple
    }
  }
}

test test_hardening_reports_every_missing_property { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-weak")?
  let path = place(dir, "weak", binaries.elf_image(
    machine: 183, etype: 2, bind_now: false, relro: false, stack_flags: 7, load_flags: 7)?)?
  assert elf_file.hardening_violations(path, machine: 62)? == [
    "machine is aarch64, expected x86_64",
    "image is executable, not a PIE",
    "executable stack requested",
    "missing PT_GNU_RELRO",
    "lazy binding: neither DF_BIND_NOW nor DF_1_NOW is set",
    "writable and executable LOAD segment",
  ]
}

test test_only_a_writable_and_executable_load_segment_is_flagged { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-flags")?
  let data = place(dir, "data", binaries.elf_image(load_flags: 6)?)?
  assert elf_file.hardening_violations(data)? == []
  let stack = place(dir, "stack", binaries.elf_image(stack_flags: 7)?)?
  assert elf_file.hardening_violations(stack)? == ["executable stack requested"]
  let load = place(dir, "load", binaries.elf_image(load_flags: 7)?)?
  assert elf_file.hardening_violations(load)? == ["writable and executable LOAD segment"]
}

test test_missing_gnu_stack_is_a_violation { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-nostack")?
  let path = place(dir, "nostack", binaries.elf_image(stack_flags: null)?)?
  assert elf_file.hardening_violations(path)? == ["missing PT_GNU_STACK"]
  assert ! elf_file.stack_nx(path)?
}

test test_machine_is_only_checked_when_requested { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-machine")?
  let path = place(dir, "arm", binaries.elf_image(machine: 183)?)?
  assert elf_file.hardening_violations(path)? == []
}

test test_build_id_is_zeroed_for_reproducibility_comparison { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-build-id")?
  let first = place(dir, "a", binaries.elf_image(build_id: bytes.from_ints([index for index in range(20)])?)?)?
  let second = place(dir, "b", binaries.elf_image(build_id: bytes.from_ints([index for index in range(100, 120)])?)?)?
  assert first.read_bytes()? != second.read_bytes()?
  assert elf_file.normalized_bytes(first)? == elf_file.normalized_bytes(second)?
  assert elf_file.build_id_ranges(first)? == [elf_file.Range(offset: 512, size: 20)]
  let original = first.read_bytes()?
  assert original.slice(512, 20) == bytes.from_ints([index for index in range(20)])?
  let expected = bytes.concat([original.slice(0, 512), bytes.zero(20)?, original.slice(532)])
  assert elf_file.normalized_bytes(first)? == expected
}

test test_find_elfs_skips_symlinks_and_other_files { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-find")?
  fp"{dir}/bin".mkdir(parents: true)?
  let real = place(fp"{dir}/bin", "tool", binaries.elf_image()? )?
  fs.symlink(p"tool", fp"{dir}/bin/alias")?
  fp"{dir}/notes.txt".write("not an image")
  assert elf_file.find_elfs(dir)? == [real]
}

test test_rejects_unsupported_or_malformed_images { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-bad")?
  let good = binaries.elf_image()?
  let cases = [
    {name: "text", data: bytes.from_text("hello world, not an elf image at all, padding padding padding padding padding!!")},
    {name: "elf32", data: replace(good, 4, bytes.from_ints([1])?)},
    {name: "big-endian", data: replace(good, 5, bytes.from_ints([2])?)},
    {name: "short-headers", data: good.slice(0, 100)},
    {name: "bad-phentsize", data: replace(good, 54, binaries.le(32, 2)?)},
  ]
  for item in cases {
    let path = place(dir, item.name, item.data)?
    assert elf_file.program_headers(path) is Err(_), item.name
  }
}

test test_unmapped_string_table_is_an_error { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-strtab")?
  let table = bytes.from_text("\u{0}libx.so\u{0}")
  let path = dynamic_image(dir, "broken", table, 16384, [[1, 1], [5, 1048576], [10, table.len()]], auto: false)?
  match elf_file.dependencies(path) {
    Err(elf_file.ElfError.Unreadable {message}) => assert "not mapped" in message, message
    else => fail "an unmapped string table was read"
  }
}

test test_find_elfs_propagates_permission_errors { |ctx|
  let identity = unix.id()?
  if identity.euid == 0 {
    test.skip("root ignores file permission bits, so chmod 0 cannot make a path unreadable")?
  }
  let dir = test.temp_dir(ctx, name: "elf-permission")?
  fp"{dir}/nested".mkdir()?
  let image = place(fp"{dir}/nested", "image", binaries.elf_image()? )?
  let other = place(dir, "a-image", image.read_bytes()? )?
  fs.symlink(fp"{dir}/nested", fp"{dir}/linked-directory")?
  assert elf_file.find_elfs(dir)? == [other, image]
  for target in [fp"{dir}/nested", image] {
    let original = fs.stat(target, follow_symlinks: false)?.mode.bit_and(0o7777)
    target.chmod(0)
    match elf_file.find_elfs(dir) {
      Err(failure) => assert failure.errno == 13, f"{failure.errno ?? -1}"
      Ok(_) => fail f"unreadable {target} was listed"
    }
    target.chmod(original)
  }
  assert elf_file.find_elfs(dir)? == [other, image]
}

test test_magic_reader_handles_files_and_missing_paths { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-magic")?
  let image = place(dir, "image", bytes.from_text("\u{7f}ELFmore"))?
  assert elf_file.is_elf(image)
  image.write(bytes.from_text("\u{7f}EL"))
  assert ! elf_file.is_elf(image)
  assert ! elf_file.is_elf(fp"{dir}/missing")
}

test test_dynamic_strings_mapping_and_entry_boundaries { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-dynamic")?
  let table = bytes.from_ints([0, 108, 105, 98, 255, 46, 115, 111, 0, 102, 105, 114, 115, 116, 0, 108, 97, 115, 116])?
  let path = dynamic_image(dir, "dynamic", table, 16384,
    [[1, 1], [15, 9], [29, 15], [1, 0], [5, 16384], [10, table.len()], [0, 0], [1, 999]],
    auto: false)?
  assert elf_file.dependencies(path)? == ["lib\u{fffd}.so", ""]
  assert elf_file.rpaths(path)? == ["first", "last"]

  for broken in [
    [[1, 1], [5, 16383], [10, table.len()], [0, 0]],
    [[1, 1], [5, 16384], [10, table.len() + 1], [0, 0]],
  ] {
    let image = dynamic_image(dir, f"mapped-{broken[2][1]}", table, 16384, broken, auto: false)?
    assert elf_file.dependencies(image) is Err(_)
  }
  for offset in [table.len(), -1] {
    let broken = dynamic_image(dir, f"offset-{offset}", table, 16384,
      [[1, offset], [5, 16384], [10, table.len()], [0, 0]], auto: false)?
    assert elf_file.dependencies(broken) is Err(_)
  }
  for entries in [[[1, 0], [10, 3]], [[1, 0], [5, 16384]]] {
    let broken = dynamic_image(dir, f"missing-{entries.len()}-{entries[1][0]}", table, 16384, entries, auto: false)?
    assert elf_file.dependencies(broken) is Err(_)
  }

  let flags = dynamic_image(dir, "flags", bytes.from_text(""), 16384, [[1879048187, -9223372036720558079]], auto: false)?
  assert elf_file.read_header(flags)?.dynamic_flags_1 == [FLAGS1_HIGH]
  assert elf_file.has_bind_now(flags)?
  let now = dynamic_image(dir, "now", bytes.from_text(""), 16384, [[1879048187, 1]], auto: false)?
  assert elf_file.has_bind_now(now)?
}

test test_dynamic_string_table_edge_cases { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-dynamic-edges")?
  let table = bytes.from_ints([88])?
  let wrong_size = dynamic_image(dir, "wrong-size", table, 16384, [[1, 0], [5, 16384], [10, 2]], auto: false)?
  assert elf_file.dependencies(wrong_size) is Err(_)
  let one_table = dynamic_image(dir, "one-table", table, 16384, [[1, 0], [5, 16384], [10, 1]], auto: false)?
  assert elf_file.dependencies(one_table)? == ["X"]
  let no_size = dynamic_image(dir, "no-size", table, 16384, [[1, 0], [10, 1]], auto: false)?
  assert elf_file.dependencies(no_size) is Err(_)
  let beyond = dynamic_image(dir, "beyond", table, 16384, [[1, 0], [5, 16384], [10, 2]], auto: false)?
  assert elf_file.dependencies(beyond) is Err(_)
}

test test_interpreter_and_hardening_flags { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-interp")?
  let dynamic = bytes.concat([
    binaries.le(30, 8)?, binaries.le(0, 8)?, binaries.le(1879048187, 8)?, binaries.le(0, 8)?,
  ])
  let path = independent(dir, "flags", [
    Seg(kind: 3, flags: 4, offset: 512, address: 0, data: bytes.from_ints([47, 108, 100, 255, 0, 105, 103, 110, 111, 114, 101, 100])?),
    Seg(kind: 2, flags: 0, offset: 544, address: 0, data: dynamic),
    Seg(kind: 1685382481, flags: 1, offset: 600, address: 0, data: bytes.from_text("")),
  ])?
  assert elf_file.interpreter(path)? == "/ld\u{fffd}"
  assert ! elf_file.stack_nx(path)?
  assert ! elf_file.has_relro(path)?
  assert ! elf_file.has_bind_now(path)?
  assert elf_file.hardening_violations(path, machine: 999)?[0] == "machine is x86_64, expected 999"
}

test test_note_ranges_preserve_padding_and_ignore_other_notes { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-notes")?
  let notes = bytes.concat([
    note_block(4, 3, 3, bytes.from_text("GNU"), bytes.from_text("abc"))?,
    note_block(4, 2, 1, bytes.from_text("GNU"), bytes.from_text("de"))?,
    note_block(4, 1, 3, bytes.from_text("XYZ"), bytes.from_text("f"))?,
    note_block(4, 5, 3, bytes.from_text("GNU"), bytes.from_text("12345"))?,
    note_block(4, 1, 3, bytes.from_text("GNUX"), bytes.from_text("z"))?,
    bytes.concat([binaries.le(4294967295, 4)?, binaries.le(0, 4)?, binaries.le(3, 4)?, bytes.from_text("short")]),
  ])
  let data = independent(dir, "notes", [Seg(kind: 4, flags: 4, offset: 512, address: 0, data: notes)])?
  assert elf_file.build_id_ranges(data)? == [elf_file.Range(offset: 528, size: 3), elf_file.Range(offset: 588, size: 5)]
  let original = data.read_bytes()?
  let expected = bytes.concat([original.slice(0, 528), bytes.zero(3)?, original.slice(531, 57), bytes.zero(5)?, original.slice(593)])
  assert elf_file.normalized_bytes(data)? == expected
  let empty = independent(dir, "empty-notes", [Seg(kind: 4, flags: 4, offset: 512, address: 0, data: bytes.zero(12)?)])?
  assert elf_file.build_id_ranges(empty)? == []
  let ignored = independent(dir, "ignored", [Seg(kind: 4, flags: 4, offset: 512, address: 0,
    data: bytes.concat([binaries.le(4, 4)?, binaries.le(4294967295, 4)?, binaries.le(3, 4)?, bytes.from_text("GNU"), bytes.from_ints([0])?]))])?
  assert elf_file.build_id_ranges(ignored)? == []
}

test test_empty_segments_and_zero_offset_are_readable { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-zero")?
  let path = independent(dir, "empty", [
    Seg(kind: 3, flags: 4, offset: 0, address: 0, data: bytes.from_text("")),
    Seg(kind: 2, flags: 0, offset: 0, address: 0, data: bytes.from_text("")),
    Seg(kind: 4, flags: 0, offset: 0, address: 0, data: bytes.from_text("")),
  ])?
  assert elf_file.interpreter(path)? == ""
  assert elf_file.build_id_ranges(path)? == []
  assert elf_file.dependencies(path)? == []
}

test test_header_kind_preserves_relocatable_and_unknown_types { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-types")?
  for item in [{etype: 1, kind: "relocatable"}, {etype: 4660, kind: "type-4660"}] {
    let path = place(dir, item.kind, bytes.concat([elf_header(item.etype, 62, 0, 56, 0)?]))?
    assert elf_file.inspect(path)?.kind == item.kind
  }
}

test test_zero_length_build_id_at_file_end_preserves_image { |ctx|
  let dir = test.temp_dir(ctx, name: "elf-zero-id")?
  let notes = bytes.concat([binaries.le(4, 4)?, binaries.le(0, 4)?, binaries.le(3, 4)?, bytes.from_text("GNU"), bytes.from_ints([0])?])
  let path = independent(dir, "empty-build-id", [Seg(kind: 4, flags: 4, offset: 512, address: 0, data: notes)])?
  assert elf_file.build_id_ranges(path)? == [elf_file.Range(offset: 528, size: 0)]
  assert elf_file.normalized_bytes(path)? == path.read_bytes()?
}

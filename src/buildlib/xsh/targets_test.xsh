use targets

type Expect = {triple: Str, machine: Str, os: Str, family: Str, format: Str, docker: Str?, alpine: Str?,
               loader: Str?, machine_id: Int?}

pure expected() -> List[Expect] {
  [
    Expect(triple: "aarch64-apple-darwin", machine: "arm64", os: "darwin", family: "macos", format: "mach-o",
           docker: null, alpine: null, loader: null, machine_id: null),
    Expect(triple: "aarch64-unknown-linux-musl", machine: "aarch64", os: "linux", family: "linux-musl", format: "elf",
           docker: "linux/arm64", alpine: "aarch64", loader: "/lib/ld-musl-aarch64.so.1", machine_id: 183),
    Expect(triple: "x86_64-unknown-linux-musl", machine: "x86_64", os: "linux", family: "linux-musl", format: "elf",
           docker: "linux/amd64", alpine: "x86_64", loader: "/lib/ld-musl-x86_64.so.1", machine_id: 62),
  ]
}

test test_supported_triples_are_exactly_the_released_targets {
  assert targets.TRIPLES == ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]
  assert [target.triple for target in targets.all()] == targets.TRIPLES
}

test test_platform_strings_per_target {
  for wanted in expected() {
    let target = targets.target_for_triple(wanted.triple)?
    assert target.os == wanted.os and target.machine == wanted.machine
    assert targets.family(target) == wanted.family
    assert targets.executable_format(target) == wanted.format
    let details = targets.linux_details(target)
    if wanted.docker == null {
      assert details is null
    } else {
      let found = details ?? targets.LinuxDetails(docker_platform: "", alpine_arch: "", musl_loader: "", elf_machine: 0)
      assert found.docker_platform == (wanted.docker ?? "")
      assert found.alpine_arch == (wanted.alpine ?? "")
      assert found.musl_loader == (wanted.loader ?? "")
      assert found.elf_machine == (wanted.machine_id ?? 0)
    }
  }
}

test test_every_target_pairs_its_family_with_one_executable_format {
  for target in targets.all() {
    let wanted = if targets.family(target) == "macos" { "mach-o" } else { "elf" }
    assert targets.executable_format(target) == wanted
    let linux = targets.linux_details(target) != null
    let musl = targets.family(target) == "linux-musl"
    assert linux == musl
  }
}

test test_unsupported_triples_are_rejected {
  for triple in ["x86_64-linux-musl", "aarch64-unknown-linux", "arm64-apple-darwin", "aarch64-apple-darwin ", ""] {
    match targets.target_for_triple(triple) {
      Err(targets.TargetError.Unsupported {message}) => {
        assert message == f"target not supported: {targets.quoted(triple)} (supported: ['aarch64-apple-darwin', 'aarch64-unknown-linux-musl', 'x86_64-unknown-linux-musl'])", message
      }
      Ok(_) => fail f"{triple} was accepted"
      Err(failure) => fail failure.message
    }
  }
}

test test_native_target_maps_host_spellings {
  let cases = [
    {system: "Darwin", machine: "arm64", triple: "aarch64-apple-darwin"},
    {system: "Linux", machine: "aarch64", triple: "aarch64-unknown-linux-musl"},
    {system: "Linux", machine: "arm64", triple: "aarch64-unknown-linux-musl"},
    {system: "Linux", machine: "x86_64", triple: "x86_64-unknown-linux-musl"},
    {system: "Linux", machine: "AMD64", triple: "x86_64-unknown-linux-musl"},
  ]
  for item in cases {
    assert targets.target_for_host(item.system, item.machine)?.triple == item.triple
  }
}

test test_native_target_rejects_unsupported_hosts {
  for item in [{system: "Darwin", machine: "x86_64"}, {system: "Windows", machine: "AMD64"},
               {system: "Linux", machine: "riscv64"}] {
    match targets.target_for_host(item.system, item.machine) {
      Err(targets.TargetError.Unsupported {message}) => assert message == f"no target for host {item.system} {item.machine}; supported: ['aarch64-apple-darwin', 'aarch64-unknown-linux-musl', 'x86_64-unknown-linux-musl']", message
      Ok(_) => fail f"{item.system} {item.machine} was accepted"
      Err(failure) => fail failure.message
    }
  }
}

test test_native_target_defaults_to_this_host_or_fails_cleanly {
  match targets.native_target() {
    Ok(found) => assert found.triple in targets.TRIPLES
    Err(targets.TargetError.Unsupported) => {}
    Err(failure) => fail failure.message
  }
}

test test_quoted_renders_strings_as_python_repr {
  assert targets.quoted("") == "''"
  assert targets.quoted("plain") == "'plain'"
  assert targets.quoted("a'b") == "\"a'b\""
  assert targets.quoted("a'b\"") == "'a\\'b\"'"
  assert targets.quoted("a\nb\tc\r\\d") == "'a\\nb\\tc\\r\\\\d'"
  assert targets.quoted("café") == "'café'"
  assert targets.quoted("\u{0}\u{7}\u{b}\u{c}\u{1b}\u{1f} ") == "'\\x00\\x07\\x0b\\x0c\\x1b\\x1f '"
  assert targets.quoted("é😀\u{7f}\u{80}\u{9f}\u{a0}¡\u{ad}®") == "'é😀\\x7f\\x80\\x9f\\xa0¡\\xad®'"
  assert targets.quoted("a'\u{b}") == "\"a'\\x0b\""
}

use image_bytes

test test_until_nul_stops_at_the_first_zero {
  assert image_bytes.until_nul(bytes.from_text("lib.so")).utf8()? == "lib.so"
  assert image_bytes.until_nul(bytes.from_ints([97, 98, 0, 99])?).utf8()? == "ab"
  assert image_bytes.until_nul(bytes.from_text("")).len() == 0
}

type LossyCase = {data: Bytes, text: Str}

test test_decode_lossy_matches_python_replace {
  let cases = [
    LossyCase(data: bytes.from_text("abc"), text: "abc"),
    LossyCase(data: bytes.from_ints([108, 105, 98, 255, 46, 115, 111])?, text: "lib\u{fffd}.so"),
    LossyCase(data: bytes.from_ints([226, 130])?, text: "\u{fffd}"),
    LossyCase(data: bytes.from_ints([226, 130, 65])?, text: "\u{fffd}A"),
    LossyCase(data: bytes.from_ints([240, 159, 152, 128])?, text: "\u{1f600}"),
    LossyCase(data: bytes.from_ints([240, 159, 152])?, text: "\u{fffd}"),
    LossyCase(data: bytes.from_ints([192, 175])?, text: "\u{fffd}\u{fffd}"),
    LossyCase(data: bytes.from_ints([237, 160, 128])?, text: "\u{fffd}\u{fffd}\u{fffd}"),
    LossyCase(data: bytes.from_ints([97, 128, 128, 98])?, text: "a\u{fffd}\u{fffd}b"),
    LossyCase(data: bytes.from_ints([244, 144, 128, 128])?, text: "\u{fffd}\u{fffd}\u{fffd}\u{fffd}"),
  ]
  for entry in cases {
    assert image_bytes.decode_lossy(entry.data)? == entry.text, f"{entry.data.hex()}: {image_bytes.decode_lossy(entry.data)?}"
  }
}

test test_hex_digits_are_lowercase_without_prefix {
  assert image_bytes.hex_digits(0) == "0"
  assert image_bytes.hex_digits(1) == "1"
  assert image_bytes.hex_digits(15) == "f"
  assert image_bytes.hex_digits(16) == "10"
  assert image_bytes.hex_digits(255) == "ff"
  assert image_bytes.hex_digits(48879) == "beef"
}

test test_regular_files_skips_links_and_sorts_by_component { |ctx|
  let root = test.temp_dir(ctx, name: "regular")?
  fp"{root}/bin".mkdir(parents: true)?
  fp"{root}/bin/tool".write("tool")
  fp"{root}/notes.txt".write("notes")
  fp"{root}/a-file".write("a")
  fp"{root}/a".mkdir()?
  fp"{root}/a/inner".write("inner")
  fs.symlink(fp"{root}/bin/tool", fp"{root}/bin/alias")?
  fs.symlink(fp"{root}/bin", fp"{root}/linked-dir")?
  let found = image_bytes.regular_files(root)? |> map { |path| path.display().replace(root.display() + "/", with: "") } |> collect()
  assert found == ["a/inner", "a-file", "bin/tool", "notes.txt"], found.join(" ")
}

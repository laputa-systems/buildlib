##! Byte helpers shared by the ELF and Mach-O inspectors.

## The bytes before the first NUL, or all of them when there is none.
export pure until_nul(data: Bytes) -> Bytes {
  var end = 0
  while end < data.len() and data.byte_at(end) != 0 {
    end += 1
  }
  data.slice(0, end)
}

type Bounds = {low: Int, high: Int}

pure continuation_bounds(lead: Int, position: Int) -> Bounds {
  if position == 1 and lead == 224 {
    Bounds(low: 160, high: 191)
  } else if position == 1 and lead == 237 {
    Bounds(low: 128, high: 159)
  } else if position == 1 and lead == 240 {
    Bounds(low: 144, high: 191)
  } else if position == 1 and lead == 244 {
    Bounds(low: 128, high: 143)
  } else {
    Bounds(low: 128, high: 191)
  }
}

pure sequence_width(lead: Int) -> Int {
  if lead < 128 {
    1
  } else if lead >= 194 and lead <= 223 {
    2
  } else if lead >= 224 and lead <= 239 {
    3
  } else if lead >= 240 and lead <= 244 {
    4
  } else {
    0
  }
}

## Decode UTF-8 as Python's `errors="replace"` does: one U+FFFD per maximal invalid subpart.
export proc decode_lossy(data: Bytes) -> Result[Str, Error] {
  match data.utf8() {
    Ok(text) => { return Ok(text) }
    Err(_) => {}
  }
  var pieces: List[Str] = []
  var index = 0
  while index < data.len() {
    let lead = data.byte_at(index) ?? 0
    let width = sequence_width(lead)
    var taken = 1
    while taken < width {
      let bounds = continuation_bounds(lead, taken)
      let next = data.byte_at(index + taken) ?? -1
      if next < bounds.low or next > bounds.high { break }
      taken += 1
    }
    pieces += [if width > 0 and taken == width { data.slice(index, width).utf8()? } else { "\u{FFFD}" }]
    index += taken
  }
  Ok(pieces.join(separator: ""))
}

## Lowercase hexadecimal digits of a non-negative integer, without a prefix.
export pure hex_digits(value: Int) -> Str {
  let digits = "0123456789abcdef"
  var text = digits[value % 16..value % 16 + 1]
  var rest = value / 16
  while rest > 0 {
    text = digits[rest % 16..rest % 16 + 1] + text
    rest = rest / 16
  }
  text
}

proc walk(directory: Path) -> Result[List[Path], Error] {
  var found: List[Path] = []
  for entry in fs.children(directory)? {
    if entry.kind == "dir" {
      found += walk(entry.path)?
    } else if entry.kind == "file" {
      found += [entry.path]
    }
  }
  Ok(found)
}

## Regular (non-symlink) files under a tree, sorted by path component.
export proc regular_files(root: Path) -> Result[List[Path], Error] {
  Ok(walk(root)? |> sort-by { |found| found.display().replace("/", with: "\u{1}") } |> collect())
}

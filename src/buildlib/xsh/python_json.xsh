##! JSON text exactly as Python's `json.dumps(value, indent=2)` writes it.

use image_bytes

## A value has no JSON form.
export error PythonJsonError = Unsupported

pure escaped_unit(unit: Int) -> Str {
  let digits = image_bytes.hex_digits(unit)
  "\\u" + "0000"[0..4 - digits.byte_len()] + digits
}

# Escape as Python's `json.dumps` does with its default `ensure_ascii`.
proc json_string(text: Str) -> Result[Str, Error] {
  let data = bytes.from_text(text)
  var pieces: List[Str] = ["\""]
  var index = 0
  while index < data.len() {
    let lead = data.byte_at(index) ?? 0
    let width = if lead < 128 { 1 } else if lead < 224 { 2 } else if lead < 240 { 3 } else { 4 }
    var point = if width == 1 { lead } else if width == 2 { lead % 32 } else if width == 3 { lead % 16 } else { lead % 8 }
    for step in range(1, width) {
      point = point * 64 + (data.byte_at(index + step) ?? 0) % 64
    }
    pieces += [match point {
      34 => "\\\""
      92 => "\\\\"
      8 => "\\b"
      9 => "\\t"
      10 => "\\n"
      12 => "\\f"
      13 => "\\r"
      else => if point >= 32 and point < 127 {
        data.slice(index, 1).utf8()?
      } else if point < 65536 {
        escaped_unit(point)
      } else {
        escaped_unit(55296 + (point - 65536) / 1024) + escaped_unit(56320 + (point - 65536) % 1024)
      }
    }]
    index += width
  }
  pieces += ["\""]
  Ok(pieces.join(separator: ""))
}

pure indentation(depth: Int) -> Str {
  var text = ""
  for _ in range(depth) {
    text = text + "  "
  }
  text
}

pure python_float(text: Str) -> Str {
  let small = rx"^(-?)0\.0000([1-9])([0-9]*)$".captures(text)
  if small.is_empty() {
    rx"e([+-])([0-9])$".replace(text, with: r"""e${1}0${2}""")
  } else {
    let fraction = if small[3] == "" { "" } else { "." + small[3] }
    small[1] + small[2] + fraction + "e-05"
  }
}

## Render `value` indented for nesting level `depth`, with object keys sorted.
export proc render(value: Any, depth: Int = 0) -> Result[Str, Error] {
  match value {
    null => Ok("null")
    flag is Bool => Ok(if flag { "true" } else { "false" })
    number is Int => Ok(f"{number}")
    number is Float => Ok(python_float(json.encode(number)?))
    text is Str => json_string(text)
    items is List[Any] => {
      return Ok("[]") when items.len() == 0
      let inner = indentation(depth + 1)
      var lines: List[Str] = []
      for item in items {
        lines += [inner + render(item, depth + 1)?]
      }
      Ok("[\n" + lines.join(separator: ",\n") + "\n" + indentation(depth) + "]")
    }
    fields is Map[Any] => {
      let table = value.require(Map[Any])?
      render_object(table, table.keys(), depth)
    }
    else => Err(PythonJsonError.Unsupported("only JSON values can be written"))
  }
}

## Render an object with its own keys in `order`; nested object keys are sorted.
export proc render_object(fields: Map[Any], order: List[Str], depth: Int = 0) -> Result[Str, Error] {
  return Ok("{}") when order.len() == 0
  let inner = indentation(depth + 1)
  var lines: List[Str] = []
  for key in order {
    let name = json_string(key)?
    let value = render(fields.get(key)?, depth + 1)?
    lines += [f"{inner}{name}: {value}"]
  }
  Ok("{\n" + lines.join(separator: ",\n") + "\n" + indentation(depth) + "}")
}

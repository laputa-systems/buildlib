##! Read JSON lock documents with the diagnostics buildlib reports for them.
use targets

## A document that cannot be read or parsed.
export error LockDocumentError = Invalid(path: Path, reason: Str, message: Str)

## Read one lock document's text, following links as `open` does.
export proc read_text(source: Path) -> Result[Str, Error] {
  let resolved = source.resolve()?
  let parent = resolved.parent()
  let root = fs.open_root(parent)?
  defer { root.close()? }
  root.read_regular(resolved.strip_prefix(parent)?, max_bytes: 16777216)?.data.utf8()
}

proc suffix_start(pattern: Regex, prefix: Str, fallback: Int) -> Int {
  let matches = pattern.find(prefix)
  if matches.len() == 0 { fallback } else { matches[0].start }
}

proc character_boundary(data: Bytes, offset: Int) -> Result[Int, Error] {
  var boundary = offset
  while boundary > 0 and boundary < data.len() {
    let byte = bytes.unpack_be(data.slice(boundary, 1), 1)?
    if byte < 128 or byte >= 192 { break }
    boundary -= 1
  }
  Ok(boundary)
}

proc syntax_detail(text: Str, message: Str, offset: Int) -> Result[Str, Error] {
  let data = bytes.from_text(text)
  let boundary = character_boundary(data, offset)?
  let prefix = data.slice(0, boundary).utf8()?
  let kind = if message == "unexpected end of file" {
    # A sentinel makes the decoder disclose which token it expected at EOF.
    match json.decode(text + "?") {
      Err(CodecError.Syntax {message: expected}) => expected
      else => message
    }
  } else { message }
  let rest = data.slice(boundary).utf8()?
  let comma = suffix_start(rx",[ \t\r\n]*$", prefix, offset)
  let delimiter = if rx"^[ \t\r\n]*-?[0-9]".matches(text) { "Extra data" } else { "Expecting ',' delimiter" }
  let problem = match kind {
    "expected map key" => if rest.starts_with("}") and comma < offset {
      {message: "Illegal trailing comma before end of object", offset: comma}
    } else {
      {message: "Expecting property name enclosed in double quotes", offset: offset}
    }
    "expected colon" => {message: "Expecting ':' delimiter", offset: offset}
    "garbage after input" => {message: "Extra data", offset: offset}
    "expected a comma" | "unexpected end of seq" | "unexpected end of map" | "only a single leading 0 is allowed" => {
      {message: delimiter, offset: offset}
    }
    "expected a digit" => {
      {message: delimiter, offset: suffix_start(rx"\.$", prefix, offset)}
    }
    "expected digit after exponent" => {
      {message: delimiter, offset: suffix_start(rx"[eE][+-]?[\s\S]?$", prefix, offset)}
    }
    "unexpected character in string" => {message: "Invalid control character at", offset: boundary}
    "invalid hex escape" => {
      let escape = rx"\\u[0-9a-fA-F]{0,3}[^0-9a-fA-F]?$"
      {message: "Invalid \\uXXXX escape", offset: suffix_start(escape, prefix, boundary - 1) + 1}
    }
    "invalid escape in string" if message == kind => {
      {message: "Invalid \\escape", offset: suffix_start(rx"\\[^\\]*$", prefix, boundary)}
    }
    "invalid escape in string" | "unexpected end of string" => {
      let strings = regex.compile("\"(?:[^\"\\\\]|\\\\[\\s\\S])*(?:\"|\\\\?$)")?
      let spans = strings.find(prefix)
      let start = if spans.len() == 0 { offset } else { spans[spans.len() - 1].start }
      {message: "Unterminated string starting at", offset: start}
    }
    "expected a value" if rest.starts_with("]") and comma < offset => {
      {message: "Illegal trailing comma before end of array", offset: comma}
    }
    "invalid integer" => {message: "Expecting value", offset: suffix_start(rx"-[^0-9]?$", prefix, offset)}
    "unexpected character" => {
      let prior = if message == "unexpected end of file" or prefix == "" { prefix } else { prefix[0..prefix.count_chars() - 1] }
      let literal = rx"(?:t(?:r(?:u)?)?|f(?:a(?:l(?:s)?)?)?|n(?:u(?:l)?)?)$"
      {message: "Expecting value", offset: suffix_start(literal, prior, offset)}
    }
    "expected a value" | "unexpected comma" | "unexpected colon" | "unexpected end of file" => {
      {message: "Expecting value", offset: offset}
    }
    else => {message: message, offset: offset}
  }
  let before = data.slice(0, problem.offset).utf8()?
  let lines = before.split("\n")
  let column = lines[lines.len() - 1].count_chars() + 1
  Ok(f"{problem.message}: line {lines.len()} column {column} (char {before.count_chars()})")
}

## Decode a JSON document with its path and a character-based syntax diagnostic.
export proc decode_json(source: Path, text: Str) -> Result[Any, Error] {
  match json.decode(text) {
    Ok(value) => Ok(value)
    Err(CodecError.Syntax {message, offset}) => {
      let detail = if let location = offset { syntax_detail(text, message, location) ?? message } else { message }
      Err(LockDocumentError.Invalid(message: f"{source}: invalid JSON: {detail}", path: source, reason: f"invalid JSON: {detail}"))
    }
    Err(failure) => {
      let reason = f"invalid JSON: {failure.message}"
      Err(LockDocumentError.Invalid(message: f"{source}: {reason}", path: source, reason:))
    }
  }
}

## Render a list of strings the way Python renders it.
export pure listed(values: List[Str]) -> Str {
  "[" + [targets.quoted(value) for value in values].join(separator: ", ") + "]"
}

## Read a document's text, describing failures as buildlib's readers do.
export proc read_document(source: Path) -> Result[Str, Error] {
  match read_text(source) {
    Ok(value) => Ok(value)
    Err(failure) => {
      var reason = f"cannot read: {failure.message}"
      if let errno = failure.errno {
        let message = failure.message.replace(f" (os error {errno})", with: "")
        reason = f"cannot read: [Errno {errno}] {message}: {targets.quoted(source.display())}"
      }
      Err(LockDocumentError.Invalid(message: f"{source}: {reason}", path: source, reason:))
    }
  }
}

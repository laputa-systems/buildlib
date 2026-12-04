##! Recover declaration order erased when a TOML table becomes an XSH Map.

error SourceOrder = Invalid

proc quote_end(text: Str, start: Int) -> Int {
  let quote = text.byte_at(start)
  let multiline = text.byte_at(start + 1) == quote and text.byte_at(start + 2) == quote
  let delimiter = text.byte_slice(start, if multiline { 3 } else { 1 })
  var at = start + delimiter.byte_len()
  while at < text.byte_len() {
    let close = text.find(delimiter, at) ?? text.byte_len()
    let escape = if quote == 34 { text.find("\\", at) ?? close } else { close }
    if escape < close {
      at = escape + 2
    } else {
      var end = close + delimiter.byte_len()
      while multiline and text.byte_at(end) == quote {
        end += 1
      }
      return end
    }
  }
  at
}

proc trivia_end(text: Str, start: Int) -> Int {
  var at = start
  while at < text.byte_len() {
    let byte = text.byte_at(at)
    if byte == 35 {
      at = text.find("\n", at) ?? text.byte_len()
    } else if byte == 32 or byte == 9 or byte == 10 or byte == 13 {
      at += 1
    } else {
      return at
    }
  }
  at
}

proc key_end(text: Str, start: Int, terminator: Str, limit: Int) -> Int {
  let found = text.find(terminator, start) ?? limit
  let stop = if found < limit { found } else { limit }
  let key = text.byte_slice(start, stop - start)
  if key.find("\"") == null and key.find("'") == null {
    return stop
  }
  let wanted = terminator.byte_at(0)
  var at = start
  while at < limit {
    let byte = text.byte_at(at)
    if byte == wanted {
      return at
    }
    at = if byte == 34 or byte == 39 { quote_end(text, at) } else { at + 1 }
  }
  at
}

proc key_path(text: Str, start: Int, end: Int, bare: Regex) -> Result[List[Str], Error] {
  var parts: List[Str] = []
  var at = start
  while at < end {
    let stop = key_end(text, at, ".", end)
    let part = text.byte_slice(at, stop - at)
    let trimmed = part.trim()
    if bare.matches(trimmed) {
      parts += [trimmed]
    } else {
      let key = toml.decode(part + " = true")?.require(Map[Any])?.keys()
      if key.len() != 1 {
        return Err(SourceOrder.Invalid("invalid TOML key while recovering declaration order"))
      }
      parts += key
    }
    at = stop + 1
  }
  Ok(parts)
}

proc value_end(text: Str, start: Int, inline: Bool) -> Int {
  var at = start
  var depth = 0
  while at < text.byte_len() {
    let byte = text.byte_at(at)
    if depth == 0 and (byte == 10 or (inline and (byte == 44 or byte == 125))) {
      return at
    }
    if byte == 34 or byte == 39 {
      at = quote_end(text, at)
    } else if byte == 35 {
      at = text.find("\n", at) ?? text.byte_len()
    } else {
      if byte == 91 or byte == 123 {
        depth += 1
      } else if byte == 93 or byte == 125 {
        depth -= 1
      }
      at += 1
    }
  }
  at
}

proc inline_names(text: Str, start: Int, bare: Regex) -> Result[List[Str], Error] {
  var names: List[Str] = []
  var at = trivia_end(text, start + 1)
  while at < text.byte_len() and text.byte_at(at) != 125 {
    let stop = key_end(text, at, "=", text.byte_len())
    let parts = key_path(text, at, stop, bare)?
    names += [parts[0]]
    at = value_end(text, trivia_end(text, stop + 1), true)
    if text.byte_at(at) != 44 {
      return Ok(names)
    }
    at = trivia_end(text, at + 1)
  }
  Ok(names)
}

## List a validated top-level table's immediate keys in declaration order.
export proc table_keys(text: Str, table: Str, keys: List[Str]) -> Result[List[Str], Error] {
  if keys.len() <= 1 {
    return Ok(keys)
  }
  let bare = regex.compile(r"^[A-Za-z0-9_-]+$")?
  var table_path: List[Str] = []
  var candidates: List[Str] = []
  var at = trivia_end(text, 0)
  while at < text.byte_len() {
    if text.byte_at(at) == 91 {
      let first = at + (if text.byte_at(at + 1) == 91 { 2 } else { 1 })
      let stop = key_end(text, first, "]", text.byte_len())
      table_path = key_path(text, first, stop, bare)?
      if table_path.len() >= 2 and table_path[0] == table {
        candidates += [table_path[1]]
      }
      at = (text.find("\n", stop) ?? text.byte_len()) + 1
    } else {
      let stop = key_end(text, at, "=", text.byte_len())
      let value = trivia_end(text, stop + 1)
      if table_path.len() == 0 or table_path == [table] {
        let parts = table_path + key_path(text, at, stop, bare)?
        if parts.len() >= 2 and parts[0] == table {
          candidates += [parts[1]]
        } else if parts == [table] and text.byte_at(value) == 123 {
          candidates += inline_names(text, value, bare)?
        }
      }
      at = value_end(text, value, false) + 1
    }
    at = trivia_end(text, at)
  }
  var order: List[Str] = []
  var seen: Set[Str] = set.empty()
  for name in candidates {
    if name not in seen {
      seen = seen.add(name)
      order += [name]
    }
  }
  if seen != keys.to_set() {
    return Err(SourceOrder.Invalid("cannot recover the TOML table declaration order"))
  }
  Ok(order)
}

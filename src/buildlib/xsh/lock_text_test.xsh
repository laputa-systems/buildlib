use lock_text

test test_read_text_reads_utf8_and_follows_links { |ctx|
  let dir = test.temp_dir(ctx, name: "lock-text")?
  let source = fp"{dir}/document.json"
  source.write("{\"café\": 1}\n")
  let linked = fp"{dir}/link.json"
  fs.symlink(source, linked)?
  assert lock_text.read_text(source)? == "{\"café\": 1}\n"
  assert lock_text.read_text(linked)? == "{\"café\": 1}\n"
}

test test_read_document_names_missing_files { |ctx|
  let dir = test.temp_dir(ctx, name: "lock-missing")?
  let missing = fp"{dir}/missing.json"
  match lock_text.read_document(missing) {
    Err(lock_text.LockDocumentError.Invalid {path, reason, message}) => {
      assert path == missing
      assert reason == f"cannot read: [Errno 2] No such file or directory: '{missing}'", reason
      assert message == f"{missing}: {reason}"
    }
    else => fail "a missing document was accepted"
  }
}

proc invalid_detail(text: Str, dir: Path, name: Str) -> Result[Str, Error] {
  let path = fp"{dir}/{name}"
  path.write(text)
  match lock_text.decode_json(path, text) {
    Err(lock_text.LockDocumentError.Invalid {reason, message, path: where}) => {
      assert where == path
      assert message == f"{path}: {reason}"
      Ok(reason)
    }
    Ok(_) => Err(error.failure(f"{name}: malformed JSON decoded"))
    Err(failure) => Err(failure)
  }
}

test test_decode_json_reports_python_diagnostics { |ctx|
  let dir = test.temp_dir(ctx, name: "json-errors")?
  let cases = [
    ["{", "invalid JSON: Expecting property name enclosed in double quotes: line 1 column 2 (char 1)"],
    ["{\n  \"schema\":", "invalid JSON: Expecting value: line 2 column 12 (char 13)"],
    ["{\n  \"é\": 1 x}", "invalid JSON: Expecting ',' delimiter: line 2 column 10 (char 11)"],
    ["{\"schema\": 1,\n}", "invalid JSON: Illegal trailing comma before end of object: line 1 column 13 (char 12)"],
    ["{\"bad\": \"\\é\"}", "invalid JSON: Invalid \\escape: line 1 column 10 (char 9)"],
    ["{\"k\":\"\\u12\\u01\"}", "invalid JSON: Invalid \\uXXXX escape: line 1 column 8 (char 7)"],
    ["{\"k\":1e-.}", "invalid JSON: Expecting ',' delimiter: line 1 column 7 (char 6)"],
    ["{\"a\":\"abc\\q", "invalid JSON: Invalid \\escape: line 1 column 10 (char 9)"],
    ["[\"\\u123", "invalid JSON: Invalid \\uXXXX escape: line 1 column 4 (char 3)"],
    ["[1.e]", "invalid JSON: Expecting ',' delimiter: line 1 column 3 (char 2)"],
    ["[1e-]", "invalid JSON: Expecting ',' delimiter: line 1 column 3 (char 2)"],
    ["0.", "invalid JSON: Extra data: line 1 column 2 (char 1)"],
    ["  -01", "invalid JSON: Extra data: line 1 column 5 (char 4)"],
    ["-2.75E+", "invalid JSON: Extra data: line 1 column 6 (char 5)"],
    ["[-01]", "invalid JSON: Expecting ',' delimiter: line 1 column 4 (char 3)"],
    ["[1e\n]", "invalid JSON: Expecting ',' delimiter: line 1 column 3 (char 2)"],
    ["{\"é\":-1e-\r\n}", "invalid JSON: Expecting ',' delimiter: line 1 column 8 (char 7)"],
    ["{\"💡\":\n0e-}", "invalid JSON: Expecting ',' delimiter: line 2 column 2 (char 7)"],
    ["[true false]", "invalid JSON: Expecting ',' delimiter: line 1 column 7 (char 6)"],
    ["[\"abc\\", "invalid JSON: Unterminated string starting at: line 1 column 2 (char 1)"],
  ]
  var index = 0
  for entry in cases {
    let got = invalid_detail(entry[0], dir, f"case-{index}.json")?
    assert got == entry[1], f"{entry[0]}: {got}"
    index += 1
  }
}

test test_decode_json_accepts_documents_and_lists_quoted_names { |ctx|
  let dir = test.temp_dir(ctx, name: "json-ok")?
  let path = fp"{dir}/ok.json"
  let text = "{\"schema_version\": 1, \"name\": \"café\"}"
  path.write(text)
  let document = lock_text.decode_json(path, text)?.require(Map[Any])?
  assert document.get("name")? == "café"
  assert lock_text.listed(["a", "b'c"]) == "['a', \"b'c\"]"
  assert lock_text.listed(["file\u{0}", "café\u{1b}"]) == "['file\\x00', 'café\\x1b']"
  assert lock_text.listed([]) == "[]"
}

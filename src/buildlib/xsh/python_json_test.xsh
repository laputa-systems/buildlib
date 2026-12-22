use python_json

const COMPLEX = r"""{
  "schema_version": 1,
  "product": "p",
  "version": "1",
  "target": "x86_64-unknown-linux-musl",
  "source_revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "sources_lock_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "a": {
    "b": {
      "c": 2,
      "d": 1
    }
  },
  "z": [
    "caf\u00e9 \ud83d\ude00 \u007f \u0000 \\ \"",
    1.5,
    -0.25,
    1.5e-07,
    1e+300,
    {},
    [],
    null,
    true
  ]
}
"""

test test_render_object_writes_python_indented_json { |_|
  let extra = json.decode(r"""{"a":{"b":{"d":1,"c":2}},"z":["caf\u00e9 \ud83d\ude00 \u007f \u0000 \\ \"",1.5,-0.25,1.5e-7,1e300,{},[],null,true]}""")?.require(Map[Any])?
  var manifest: Map[Any] = extra
  manifest = manifest.set("schema_version", 1)
  manifest = manifest.set("product", "p")
  manifest = manifest.set("version", "1")
  manifest = manifest.set("target", "x86_64-unknown-linux-musl")
  manifest = manifest.set("source_revision", ["a" for _ in range(40)].join(separator: ""))
  manifest = manifest.set("sources_lock_sha256", ["b" for _ in range(64)].join(separator: ""))
  let order = ["schema_version", "product", "version", "target", "source_revision", "sources_lock_sha256", "a", "z"]
  let rendered = python_json.render_object(manifest, order)? + "\n"
  assert rendered == COMPLEX, rendered
}

test test_render_matches_python_for_scalars_and_floats {
  assert python_json.render(null)? == "null"
  assert python_json.render(true)? == "true"
  assert python_json.render(false)? == "false"
  assert python_json.render(42)? == "42"
  assert python_json.render(json.decode("1.5")?)? == "1.5"
  assert python_json.render(json.decode("-0.25")?)? == "-0.25"
  assert python_json.render(json.decode("1.5e-7")?)? == "1.5e-07"
  assert python_json.render(json.decode("1e-6")?)? == "1e-06"
  assert python_json.render(json.decode("0.00001")?)? == "1e-05"
  assert python_json.render(json.decode("-1.2345678901234567e-5")?)? == "-1.2345678901234568e-05"
  assert python_json.render(json.decode("0.0001")?)? == "0.0001"
  assert python_json.render(json.decode("1e300")?)? == "1e+300"
  assert python_json.render(json.decode("1.0")?)? == "1.0"
  assert python_json.render(json.decode("0.0")?)? == "0.0"
  assert python_json.render(json.decode("-0.0")?)? == "-0.0"
  assert python_json.render(json.decode("1e16")?)? == "1e+16"
  assert python_json.render(json.decode("1000000000000000.0")?)? == "1000000000000000.0"
  assert python_json.render(json.decode("1.2345678901234567e20")?)? == "1.2345678901234567e+20"
}

test test_render_escapes_as_python_ensure_ascii {
  assert python_json.render("")? == "\"\""
  assert python_json.render("a\"b\\c")? == "\"a\\\"b\\\\c\""
  assert python_json.render("\u{8}\t\n\u{c}\r")? == "\"\\b\\t\\n\\f\\r\""
  assert python_json.render("café")? == "\"caf\\u00e9\""
  assert python_json.render("\u{1f600}")? == "\"\\ud83d\\ude00\""
  assert python_json.render("\u{7f}")? == "\"\\u007f\""
  assert python_json.render("\u{0}")? == "\"\\u0000\""
  assert python_json.render("\u{2028}")? == "\"\\u2028\""
}

test test_render_writes_nested_objects_in_sorted_key_order { |_|
  let value = json.decode(r"""{"b":[1,{"d":2,"c":[3]}],"a":{}}""")?
  let expected = """{
  "a": {},
  "b": [
    1,
    {
      "c": [
        3
      ],
      "d": 2
    }
  ]
}"""
  assert python_json.render(value)? == expected
}

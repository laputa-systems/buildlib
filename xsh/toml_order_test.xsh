use toml_order

test test_order_for_headers_dotted_keys_and_inline_tables {
  for source in [
    "[checks.'z.first']\ncommand = ['true']\n[checks.a]\ncommand = ['true']\n",
    "checks.'z.first'.command = ['true']\nchecks.a.command = ['true']\n",
    "checks = {'z.first' = {command = ['true']}, a = {command = ['true']}}\n",
    "checks = {'z.first'.command = ['true'], a.command = ['true']}\n",
    "[checks]\n'z.first' = {command = ['true']}\na = {command = ['true']}\n",
  ] {
    let parsed = toml.decode(source)?.require(Map[Map[Any]])?
    assert toml_order.table_keys(source, "checks", parsed.get("checks")?.keys())? == ["z.first", "a"]
  }
}

test test_order_ignores_headers_inside_multiline_values {
  let source = r"""
[project.env]
SAMPLE = '''
[checks.a]
'''
[checks.z]
command = [
  "true", # [checks.a]
]
[checks.a]
command = ["true"]
"""
  let parsed = toml.decode(source)?.require(Map[Map[Any]])?
  assert toml_order.table_keys(source, "checks", parsed.get("checks")?.keys())? == ["z", "a"]
}

test test_order_survives_quoted_delimiters_escapes_and_whitespace {
  let source = [
    "[project]",
    "note = \"escaped \\\" quote, [checks.fake] and \\\\\"",
    "literal = 'C:\\path\\[checks.fake]'",
    "block = \"\"\"",
    "[checks.fake]",
    "escaped \\\"\"\" still open",
    "\"\"\"\"\"",
    "raw = '''",
    "[checks.fake]",
    "''''",
    "[checks.\"b=c]d\"]",
    "command = [\"true\"]",
    "[checks . 'é.x']",
    "command = [\"true\"]",
    "[checks]",
    "a . command = [\"true\"]",
    "\"z=y\".command = [\"true\"]",
  ].join("\n")
  let parsed = toml.decode(source)?.require(Map[Map[Any]])?
  assert toml_order.table_keys(source, "checks", parsed.get("checks")?.keys())? == ["b=c]d", "é.x", "a", "z=y"]
}

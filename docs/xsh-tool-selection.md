# XSH tool selection

`tool_selection.record_selection(lock_path, names, cache, receipt, triple, search_path)`
checks already-installed tools and writes a schema-1 selection receipt. It calls
`tool_cache.cached_directory` for each requested name; it never installs tools.
`names` must be nonempty and `triple` and `search_path` are explicit. Each retained
receipt program is checked again against the first executable found on PATH. Paths
in the receipt are lexical absolute paths, so symlink aliases remain distinct.
The receipt is atomically replaced only after validation succeeds. The supported
names and layouts are those of `tool_cache.cached_directory`, including populated
paired Kache caches. The local program table must stay aligned with that resolver.

For coordinator integration, import `tool_selection` and call the procedure above;
it returns `Result[Map[SelectionRecord], Error]`. It does not wire the setup action
or choose defaults. An independently runnable fixture entry takes positional
`LOCK CACHE RECEIPT TARGET PATH TOOL [TOOL ...]` arguments:

```sh
XSH_SELECTION=/absolute/path/to/xsh uv run --locked pytest -q tests/test_xsh_tool_selection.py
```

The fixture suite invokes `src/buildlib/xsh/tool_selection_entry.xsh` and compares
receipt bytes and failure state with Python `tools.record_selection`. It uses
synthetic, disposable caches, including both executables in a paired Kache cache.
The runtime must support the XSH module and filesystem operations at the pinned
version used by the caller. No cold installation is performed by this component.

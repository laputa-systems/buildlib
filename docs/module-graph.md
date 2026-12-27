# Module graph boundary

Buildlib packages XSH module closures. XSH owns module resolution: which file a `use` path names, which names are standard modules, which are embedded `stdlib.*` libraries, and how candidate order, shadows, project roots and errors behave. Buildlib owns the deterministic archive, the lock rows and consumer verification. The two boundaries must not both define resolution.

## How the producer reads the graph

`package_xsh.xsh --root DIR --entry MODULE ...` runs

```text
xsht module-graph --root DIR --entry MODULE [--entry MODULE ...] --format json
```

and archives the files that `modules[].path` names. The producer defines no search order, no list of standard modules or libraries, and no import syntax. `xsht help module-graph` describes the resolution, the fields and the exit statuses; XSH's `tests/xsh/module-graph.xsh` holds their tests.

- The `xsht` is the one `XSHT` names, or the file `xsht` beside the running `xsh`. Its `runtime_revision` must be the revision of that `xsh`; the producer refuses another pair, because the lock row `runtime` promises that this XSH resolved the closure.
- A graph with a `schema_version` other than 1 is refused.
- When XSH refuses an import, the producer writes nothing, prints XSH's report with the importer and the candidate files, and exits with 2.
- The producer still refuses what the archive cannot hold: a path with segments other than `[A-Za-z_][A-Za-z0-9_]*`, a symbolic link in a path, and a file that is not regular.

`tests/xsh/package_test.xsh` runs the producer against the pinned pair. It covers the `foo/bar.xsh` module that imports the root `bar.xsh`, each refusal, every embedded library, and a pair with different revisions.

## Consumer requirements

The real consumer exercise is XFX importing `mcp.client` from XMCP and its development server fixture importing `mcp` and `mcp.stdio`. XFX consumes the 14-module closure rooted at `mcp.xsh`, `mcp/client.xsh` and `mcp/stdio.xsh`, resolves imports from the package root via `XSH_MODULE_PATH`, and has no `foo/bar` shadowing. XMCP's module files are ordinary importable modules. XMCP's own tests and XFX's fixture remain the qualification that a packaged closure loads under the pinned runtime.

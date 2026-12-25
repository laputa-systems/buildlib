# Module graph boundary

Buildlib packages XSH module closures. XSH owns module resolution: which file a `use` path names, which names are standard modules, which are embedded `stdlib.*` libraries, and how candidate order, shadows, project roots and errors behave. Buildlib owns the deterministic archive, the lock rows and consumer verification. The two boundaries must not both define resolution.

Today the nested producer in [`scripts/package_xsh.xsh`](../scripts/package_xsh.xsh) crosses that boundary. This page records the interim heuristic, its limits, the upstream XSH proposal and the acceptance criteria for deleting the heuristic.

## Interim producer

`package_xsh.xsh --root DIR --entry MODULE ...` walks the closure itself:

- `syntax.inspect` reports `use` findings and `USE_STATEMENT` extracts the dotted path from the statement text.
- `STANDARD_MODULES` and `STDLIB_LIBRARIES` copy XSH's standard module list and embedded `stdlib.*` library list.
- For each import, the producer tries a candidate beside the importing module, skipping the importing file itself, and then a candidate at the module root.
- Selected files must be valid UTF-8, parse without syntax diagnostics, be regular files without symlinks, and have valid slash paths. The archive and lock format are independent of how the closure was found.

The copied lists and candidate search stay bounded to this command until XSH exposes the resolved graph. The producer does not read `xsht-config.ini` project module roots or `XSH_MODULE_PATH`, does not report the file versus embedded-library conflict that XSH refuses for a `stdlib.*` import, does not diagnose import cycles, and does not reject a file whose `cli main` makes it unimportable as a module. If XSH adds or renames a standard module, the copied list can disagree with the pinned runtime before Buildlib notices. None of these requires growing the producer's parser. They require the graph from XSH.

## Minimal divergence repro

Create three files in an empty directory:

```xsh
## main.xsh
use foo.bar

print bar.value()
```

```xsh
## bar.xsh
##! Root bar module.
## Returns the root value.
export pure root_value() -> Int { 7 }
```

```xsh
## foo/bar.xsh
##! Nested bar module importing root bar.
use bar as root

## Returns the root value through bar.
export pure value() -> Int { root.root_value() }
```

With XSH `93f6b993363e156332401516cb284a055220232c`, run from that directory:

```sh
env -i XSH_MODULE_PATH=$PWD /path/to/xsh main.xsh
```

XSH prints `7` and exits 0. For `foo/bar.xsh`'s `use bar`, XSH skips the importing file `foo/bar.xsh` itself, then finds root `bar.xsh` through `XSH_MODULE_PATH`.

The producer previously resolved `use bar` to `foo/bar.xsh` because it did not skip the importer. It emitted only `foo/bar.xsh` and `main.xsh`, omitting root `bar.xsh`, so the packaged closure failed under the runtime that accepts the source tree. The producer now skips the importer in both candidate positions and emits `bar.xsh`, `foo/bar.xsh` and `main.xsh`; `tests/xsh/package_test.xsh` covers this fixture and executes the extracted archive.

Skipping the importer fixes one divergence. The heuristic still cannot reproduce XSH's builtin registry, project roots, `XSH_MODULE_PATH` or resolver errors, so the second authority remains until the upstream interface below exists.

## Upstream proposal

Expose the graph that the XSH loader already builds as typed JSON for tooling. The natural surface is an `xsht` command beside `check` and `ast`, using the same resolver and registry code as the runtime; a typed `xsh` runtime entry is equivalent if the owner prefers that surface. Buildlib runs the pinned XSH pair and can invoke either.

```text
xsht module-graph --root DIR --entry MODULE [--entry MODULE ...] --format json
```

The command resolves each entry under the explicit module root with runtime candidate order: beside the importer, skipping the importer itself, then the root. Explicit-root mode ignores ambient `XSH_MODULE_PATH` and project configuration so packaging is hermetic; a `--project` mode can use the runtime's project roots later if a consumer needs it. Entries load as entry modules, so `cli main` is allowed in an entry and refused in an imported module, matching the runtime. The command emits one object on stdout and exits nonzero on any missing, unreadable, cyclic or conflicting import, naming the importer, import, reason and candidate paths.

```json
{
  "schema_version": 1,
  "runtime_revision": "93f6b993363e156332401516cb284a055220232c",
  "entries": ["mcp.xsh"],
  "modules": [
    {
      "path": "mcp.xsh",
      "imports": [
        {"name": "json", "resolution": "standard"},
        {"name": "mcp.client", "resolution": "file", "path": "mcp/client.xsh"},
        {"name": "stdlib.git", "resolution": "library", "library": "git"}
      ]
    }
  ]
}
```

Fields the packaging producer needs:

| Field | Contract |
| --- | --- |
| `schema_version` | Integer 1. A change in meaning changes the version. |
| `runtime_revision` | The 40-hex source revision of the executable that resolved the graph. |
| `entries` | Entry paths exactly as passed, in slash form. |
| `modules[].path` | Module path relative to the explicit root, slash-separated. |
| `modules[].imports[].name` | The dotted import path as resolved by XSH. |
| `modules[].imports[].resolution` | `file`, `standard` or `library`. Unresolved imports fail the command instead of emitting a partial graph. |
| `modules[].imports[].path` | For `file`, the slash path relative to the root. |
| `modules[].imports[].library` | For `library`, the embedded library name, such as `git`. |

Buildlib keeps its `--root` and `--entry` interface, member ordering, compression, ZIP metadata and lock row format. The change is only the source of the closure: the producer reads this JSON, reads the named files once, hashes the bytes it archives, and removes `STANDARD_MODULES`, `STDLIB_LIBRARIES`, `USE_STATEMENT` and `imports_of`.

Acceptance for removing the heuristic:

1. The `bar.xsh` repro resolves `foo/bar.xsh`'s `use bar` to root `bar.xsh` and yields `bar.xsh`, `foo/bar.xsh` and `main.xsh`, matching runtime execution.
2. Adding, removing or renaming a standard module or an embedded `stdlib.*` library in XSH changes the command's classification without a Buildlib edit.
3. A `stdlib.git` import reports the same candidate-file conflict the runtime reports, and a module cycle or missing import fails with the same candidate list.
4. The producer has no hardcoded builtin names or import regex, and native tests cover the divergence fixture, a registry change and a conflicting library file.
5. The XMCP closure rooted at `mcp.xsh`, `mcp/client.xsh` and `mcp/stdio.xsh` (14 modules) produces the same archive bytes and lock rows as the current producer.

## Consumer requirements

The real consumer exercise is XFX importing `mcp.client` from XMCP and its development server fixture importing `mcp` and `mcp.stdio`. XFX consumes the 14-module closure rooted at `mcp.xsh`, `mcp/client.xsh` and `mcp/stdio.xsh`, resolves imports from the package root via `XSH_MODULE_PATH`, and has no `foo/bar` shadowing. XMCP's module files are ordinary importable modules. Any new resolution surface must at least reproduce that closure and the `bar.xsh` precedence case. XMCP's own tests and XFX's fixture remain the qualification that a packaged closure loads under the pinned runtime.

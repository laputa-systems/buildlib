Prefix: BLIB
Next: 29
### BLIB-28 · P2 · Replace Buildlib's interim module closure heuristic with XSH's resolved module graph

- **Area:** packaging
- **Where:** `scripts/package_xsh.xsh` (`nested_archive`, `imports_of`, `is_builtin`), [`docs/module-graph.md`](docs/module-graph.md)
- **Problem:** `scripts/package_xsh.xsh --root` reconstructs each nested module's closure from `syntax.inspect` findings, a regex over the `use` statement, a copied `STANDARD_MODULES` list and a copied `STDLIB_LIBRARIES` list. XSH owns module resolution in `src/loader.rs` (`resolve_user_module`, `UserModuleResolution`, `CompactModuleGraph`) and the registry in `src/modules` and `src/stdlib.rs`, but exposes no typed resolved graph to XSH callers: the Rust frontend exposes resolver internals, `xsht ast` prints the parse tree, and `xsht check --format json` emits diagnostics. The copied lists can drift when XSH changes, and project config, `XSH_MODULE_PATH`, file versus embedded-library conflicts and import cycles cannot be reproduced by the producer. The importer self-shadow divergence is fixed with a regression test, but the second authority remains.
- **Recommendation:** Ask XSH to expose its authoritative resolved module graph as typed JSON for one or more entries under explicit module roots, including standard and embedded-library classification, resolved file paths, missing candidates and errors. Then replace the closure walk in `package_xsh.xsh` with that output, delete `STANDARD_MODULES`, `STDLIB_LIBRARIES`, `USE_STATEMENT` and `imports_of`, keep the CLI and archive and lock formats unchanged, and keep the divergence fixture and a registry-drift case as native tests. The proposed fields, minimal repro and acceptance criteria are in [`docs/module-graph.md`](docs/module-graph.md). Do not edit XSH from Buildlib; coordinate the producer change with the XSH owner.
- **Fix with:** do
- **Effort:** M
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/github-actions-report .github/workflows/lint.yml and test.yml (bleep test.yml/lint.yml and laputa-ui-dashboard ci.yml already use the setup action at v0.15.0)
- **Problem:** The setup action runs in container jobs since v0.13.0 (PR #91): its steps call "$GITHUB_ACTION_PATH/run" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. bleep and laputa-ui-dashboard now use laputa-systems/buildlib/setup@v0.15.0 for their Alpine pnpm jobs. joshuarli/github-actions-report still checks out buildlib v0.9.0 in lint.yml and test.yml and runs setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** Replace github-actions-report's "Check out buildlib" and "Install owned tools" steps in lint.yml and test.yml with laputa-systems/buildlib/setup at a release that contains the container fix (v0.13.0 or later; bleep and laputa-ui-dashboard use v0.15.0) with tools node and lock .github/tools.lock.json, keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

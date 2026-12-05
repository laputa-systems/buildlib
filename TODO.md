Prefix: BLIB
Next: 14
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/bleep .github/workflows/test.yml and lint.yml; laputa-systems/laputa-ui-dashboard .github/workflows/ci.yml; joshuarli/github-actions-report#5
- **Problem:** The setup action now runs in container jobs: its steps call "$GITHUB_ACTION_PATH/buildlib" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. No release carries the change yet. bleep, laputa-ui-dashboard and github-actions-report#5 run their pnpm jobs on Alpine and still check out buildlib v0.9.0 and run setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** After a buildlib release that contains the container fix, replace each consumer's "Check out buildlib" and "Install owned tools" steps with laputa-systems/buildlib/setup at the release SHA (tools: git node, lock: .github/tools.lock.json), keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-12 · P2 · Verify and repair an installed tool cache entry

- **Area:** tools
- **Where:** src/buildlib/tools.py install and cached; xsh/tool_install.xsh install and cached_directory
- **Problem:** An existing `<cache>/<tool>/<digest>/` program directory is trusted without rehashing, in Python and XSH alike, so a flipped or truncated installed binary stays in use and every later install reports it current. usr's XS-5 qualification journey reproduces this for rg, fd, jaq and ctrs on three platforms (usr USR-175). Rehashing every entry on every call is too costly.
- **Recommendation:** Write a manifest (relative path, mode, size, SHA-256) when an entry is published, and add a verify mode that checks an entry against it and a repair mode that replaces a failing entry through the normal staged install. Expose both through the CLI and the XSH entry so sync's doctor can report and repair (USR-175). Acceptance: a test that corrupts an installed program fails verify and is restored by repair, in both implementations.
- **Fix with:** durable-state
- **Effort:** M

### BLIB-13 · P2 · Reclaim staging that a killed install left in the tool cache

- **Area:** tools
- **Where:** src/buildlib/tools.py (`tempfile.mkdtemp(dir=cache)`); xsh/tool_install.xsh (`fs.tempdir_in`)
- **Problem:** A SIGKILL during an install leaves `tmpXXXX` (Python) or `.tmpXXXX` (XSH) staging with partial archives and trees under `<cache>/<tool>/`, and no later install removes it. Reproduced through usr's XS-5 journey phase 6 on macOS arm64 and Alpine x86-64 and arm64 (usr USR-176): kill `sync tools rg fd jaq` once a `.tmp*` directory appears, rerun, and the staging remains.
- **Recommendation:** Name staging so it is recognisable, and remove stale staging at the start of an install only when no other install can own it (for example under a per-tool cache lock), in both implementations; sync calls it under its writer lease (USR-176). Acceptance: a test that leaves a stale staging directory sees it removed by the next install, and a live concurrent install's staging is never removed.
- **Fix with:** durable-state
- **Effort:** S

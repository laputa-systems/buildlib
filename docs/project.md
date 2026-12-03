# Project readiness

`python -m buildlib check PROFILE --json` evaluates the selected checks
and their prerequisites. Run it in the project root, which must contain
`buildlib.toml`. `python -m buildlib exec --require PROFILE -- COMMAND
ARGS...` resolves the same tools and runs the checks before replacing itself with
the command in the same directory and environment. A failed, blocked, missing,
or empty selection prevents execution. Checks execute their commands and must be
safe to run whenever readiness is requested.

```toml
[project]
tools = []
jobs = 4

[profiles.dev]
checks = ["tests"]

[checks.tests]
command = ["python3", "-m", "pytest"]
needs = []
resources = ["workspace"]
timeout = 60
hint = "Run the tests locally and repair failures"
level = "local"
```

`tools` lists entries in `tools.lock.json`; set `lock` in `[project]` to use
another lock path. Previously installed locked tool directories are prepended to PATH for
both checks and the requested command. Readiness never installs tools; prepare them explicitly with `buildlib tools install`. Jobs defaults to 4 and must be 1–64; timeout defaults to 30 seconds
and must be greater than zero and no more than 3600 seconds. Checks sharing a
resource do not overlap. Commands execute without a shell; dependencies must
pass before their dependents start. Results appear in dependency order, including
blocked checks. Ordinary output is discarded, and the report contains only
status, configured hints and levels, root, timing, and target information.

A check with `kind = "native"` with `native_operation` set to the expected operation and `level` set to the required evidence key consumes the
bounded JSON output of a provider such as `stuff preflight ... --json`. It requires successful
exit, all required checks passing, and evidence matching its declared level. Missing,
invalid, skipped, or excessive output fails the check. Evidence other than the selected level is not promoted.
Ordinary command checks use exit status only and their configured level is a
claim by the project configuration, not inspected evidence. Standard error is
never included in reports. Avoid placing secrets in configuration hints.

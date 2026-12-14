# Project readiness

`python -m buildlib check PROFILE --json` evaluates the selected checks
and their prerequisites. Run it in the project root, which must contain
`buildlib.toml`. `python -m buildlib exec --require PROFILE -- COMMAND
ARGS...` resolves the same tools and runs the checks before replacing itself with
the command in the same directory and environment. A failed, blocked, missing,
or empty selection prevents execution. Checks execute their commands and must be
safe to run whenever readiness is requested.

The XSH entry point accepts the same configuration, commands and report format:

```sh
xsh /path/to/buildlib/src/buildlib/xsh/buildlib.xsh -- check dev --json
xsh /path/to/buildlib/src/buildlib/xsh/buildlib.xsh -- exec --require dev -- make test
```

It sends a native reporter's standard output to a private temporary file, so any process
left in the reporter's group after it exits counts as holding the output open.

```toml
[project]
tools = []
jobs = 4

[project.env]
RUSTUP_AUTO_INSTALL = "0"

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
both checks and the requested command. Required executables in each locked product are checked before either runs; a damaged cache entry must be removed and reinstalled using the reported command. Other system commands remain available on PATH. `[project.env]` supplies string overrides to the
inherited environment for tool cache resolution, every check, and the requested command.
Names must match `[A-Za-z_][A-Za-z0-9_]*`; values cannot contain NUL. `PATH` is reserved
to preserve locked tool precedence. Do not put secrets in this tracked configuration.
Readiness never installs tools; prepare them explicitly with `buildlib tools install`. Jobs defaults to 4 and must be 1–64; timeout defaults to 30 seconds
and must be greater than zero and no more than 3600 seconds. Checks sharing a
resource do not overlap. Commands execute without a shell; dependencies must
pass before their dependents start. Results appear in dependency order, including
blocked checks. Each result identifies its direct failed prerequisites and the
original failed checks in `root`. Configuration and tool resolution errors also
produce a JSON not-ready report with a remediation hint. Ordinary output is
discarded; opted-in native reporters supply bounded public target and check details.

A check with `kind = "native"` with `native_operation` set to the expected operation and `level` set to the required evidence key consumes the
bounded JSON output of a provider such as `stuff preflight ... --json`. It requires successful
exit, all required checks passing, and evidence matching its declared level. Missing,
invalid, skipped, or excessive output fails the check. Evidence other than the selected level is not promoted.
Ordinary command checks use exit status only and their configured level is a
claim by the project configuration, not inspected evidence. Standard error is
never included in reports. Native reporters must sanitize every public target and
hint. Avoid placing secrets in configuration hints. SIGINT and SIGTERM stop
active checks and terminate by the signal; a second signal forces immediate exit.

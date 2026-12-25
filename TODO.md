Prefix: BLIB
Next: 28
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/github-actions-report .github/workflows/lint.yml and test.yml (bleep test.yml/lint.yml and laputa-ui-dashboard ci.yml already use the setup action at v0.15.0)
- **Problem:** The setup action runs in container jobs since v0.13.0 (PR #91): its steps call "$GITHUB_ACTION_PATH/run" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. bleep and laputa-ui-dashboard now use laputa-systems/buildlib/setup@v0.15.0 for their Alpine pnpm jobs. joshuarli/github-actions-report still checks out buildlib v0.9.0 in lint.yml and test.yml and runs setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** Replace github-actions-report's "Check out buildlib" and "Install owned tools" steps in lint.yml and test.yml with laputa-systems/buildlib/setup at a release that contains the container fix (v0.13.0 or later; bleep and laputa-ui-dashboard use v0.15.0) with tools node and lock .github/tools.lock.json, keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

### BLIB-21 · P3 · The task runner keeps running independent steps after a failure

- **Area:** tasks
- **Where:** `src/buildlib/xsh/task_runner.xsh`; stuff fleet/tasks.xsh lint graph (stuff #473 recorded the difference from Make)
- **Problem:** When one step of a task graph fails, the runner still runs the remaining independent steps, where Make stops scheduling. Local lint runs take longer after a failure and print errors past the first.
- **Recommendation:** Add a fail-fast option (default for interactive runs) that stops scheduling new steps after the first failure while letting running ones finish, with a test in `task_runner_test.xsh`.
- **Fix with:** none
- **Effort:** S

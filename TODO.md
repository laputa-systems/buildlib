Prefix: BLIB
Next: 12
### BLIB-11 · P2 · Move the container-job consumers to a released setup action

- **Area:** setup
- **Where:** joshuarli/bleep .github/workflows/test.yml and lint.yml; laputa-systems/laputa-ui-dashboard .github/workflows/ci.yml; joshuarli/github-actions-report#5
- **Problem:** The setup action now runs in container jobs: its steps call "$GITHUB_ACTION_PATH/buildlib" and take the cache directory and receipt from $RUNNER_TEMP, and setup.yml runs the install and cached legs in an alpine:3.24.2 container on ubuntu-26.04. No release carries the change yet. bleep, laputa-ui-dashboard and github-actions-report#5 run their pnpm jobs on Alpine and still check out buildlib v0.9.0 and run setup/buildlib tools install instead of the action, without the tool cache or the selection receipt.
- **Recommendation:** After a buildlib release that contains the container fix, replace each consumer's "Check out buildlib" and "Install owned tools" steps with laputa-systems/buildlib/setup at the release SHA (tools: git node, lock: .github/tools.lock.json), keeping the apk step for bash curl tar xz before the first checkout.
- **Fix with:** do
- **Effort:** S

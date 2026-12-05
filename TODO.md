Prefix: BLIB
Next: 12
### BLIB-11 · P2 · Run the setup action in container jobs

- **Area:** setup
- **Where:** setup/action.yml; .github/workflows/setup.yml
- **Problem:** In a job with a container, the setup steps run "${{ github.action_path }}/buildlib", which expands to the runner host path (/home/runner/work/_actions/laputa-systems/buildlib/<sha>/setup) instead of the container path (/__w/_actions/...). The Compute tool cache key step exits 127 with "No such file or directory". The cache-dir default ${{ runner.temp }} is a host path too. Reproduction: v0.9.0 in an alpine:3.24.2 container job on ubuntu-26.04, laputa-systems/laputa-ui-dashboard#25 run 47539975515. Impact: bleep, github-actions-report and laputa-ui-dashboard run their pnpm jobs on Alpine so pnpm installs the -musl bindings the stuff npm mirror serves (stuff#249); they check out buildlib and run setup/buildlib tools install instead of the action, without the tool cache.
- **Recommendation:** Run "$GITHUB_ACTION_PATH/buildlib", which the runner translates for container steps, and derive the cache directory from $RUNNER_TEMP at run time. Add install and cached legs in an alpine:3.24.2 container to .github/workflows/setup.yml. Done when setup.yml passes install and cached legs in an alpine:3.24.2 container job on ubuntu-26.04 and the three consumers above use the released action again.
- **Fix with:** do
- **Effort:** S


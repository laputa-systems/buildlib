type Run = {code: Int, stdout: Str, stderr: Str}
type Runner = {root: Path, workspace: Path, temp: Path, env_file: Path, output: Path, links: Path, payload: Path}

const CACHE_ACTION = "actions/cache/{}@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0"
const INPUT_HASH = "c0ffee"
const PREFIX = "forge-build-Linux-X64-x86_64-unknown-linux-musl-"

proc run_program(program: Path, directory: Path, extras: Map[Str] = {}) -> Result[Run, Error] {
  let out = fs.temp_sibling(fp"{directory}/run-out")?
  let err = fs.temp_sibling(fp"{directory}/run-err")?
  let result = env (extras) {
    let handle = spawn process.command_argv(program, [program.display()], cwd: directory, stdout: out, stderr: err, stdin: p"/dev/null")?
    let status = wait handle?
    let code = status.shell_code()?
    let stdout = out.read_text()?
    let stderr = err.read_text()?
    out.remove(missing_ok: true)?
    err.remove(missing_ok: true)?
    Run(code:, stdout:, stderr:)
  }?
  Ok(result)
}

proc runner(ctx: TestContext, name: Str) -> Result[Runner, Error] {
  let root = fs.gitroot()?
  let base = test.temp_dir(ctx, name: name)?
  let workspace = fp"{base}/workspace"
  fp"{workspace}/.github".mkdir(parents: true)?
  let temp = fp"{base}/temp"
  temp.mkdir()
  let payload = fp"{base}/laputa-tools/forge/{["a" for _ in range(64)].join(separator: "")}"
  fp"{payload}/bin".mkdir(parents: true)?
  fp"{payload}/lib".mkdir()
  let resolved = payload.resolve()?
  let forge = fp"{resolved}/bin/forge"
  forge.write("#!/bin/sh\nexit 0\n", mode: 0o755)?
  fp"{resolved}/lib/librustc_codegen_forge.so".write(bytes.from_text("backend"))
  let links = fp"{base}/links"
  links.mkdir()
  fs.symlink(forge, fp"{links}/forge")?
  let env_file = fp"{base}/github_env"
  let output = fp"{base}/github_output"
  env_file.write("")
  output.write("")
  fp"{workspace}/.github/forge.env".write("")
  Ok(Runner(root:, workspace:, temp:, env_file:, output:, links:, payload: resolved))
}

proc settings(runner: Runner, text: Str) -> Result[Unit, Error] {
  fp"{runner.workspace}/.github/forge.env".write(text)
  Ok(())
}

proc run_script(runner: Runner, script: Path, overrides: Map[Str] = {}) -> Result[Run, Error] {
  var environment: Map[Str] = {
    PATH: f"{runner.links.display()}:{env.get_or("PATH", "/usr/bin:/bin")?}",
    GITHUB_JOB: "build", GITHUB_SHA: "abc123", GITHUB_WORKSPACE: runner.workspace.display(),
    GITHUB_ENV: runner.env_file.display(), GITHUB_OUTPUT: runner.output.display(),
    RUNNER_OS: "Linux", RUNNER_ARCH: "X64", RUNNER_TEMP: runner.temp.display(),
    FORGE_TARGET: "x86_64-unknown-linux-musl", FORGE_ENV_FILE: ".github/forge.env",
    FORGE_INPUT_HASH: INPUT_HASH, FORGE_CONTAINER: "false",
  }
  for item in overrides { environment = environment.set(item.key, item.value) }
  run_program(script, runner.workspace, environment)
}

proc outputs(path: Path) -> Result[Map[Str], Error] {
  var found: Map[Str] = {}
  for line in path.read_lines()? {
    let parts = line.split("=", maxsplit: 1)
    found = found.set(parts[0], parts[1])
  }
  Ok(found)
}

type OverrideCase = {message: Str, overrides: Map[Str]}

test test_restore_exports_settings_store_home_and_backend { |ctx|
  let selected = runner(ctx, "forge-restore")?
  settings(selected, "# Settings that change Forge output.\n\nFORGE_OPT_LEVEL=3\n  # indented comment\nFORGE_FLAGS=a=b c\n")?
  let ran = run_script(selected, fp"{selected.root}/forge-restore/configure")?
  assert ran.code == 0, ran.stdout + ran.stderr
  let store = fp"{selected.temp}/forge-store"
  let home = fp"{selected.temp}/forge-home"
  assert selected.env_file.read_text()? == f"FORGE_OPT_LEVEL=3\nFORGE_FLAGS=a=b c\nFORGE_STORE={store}\nFORGE_HOME={home}\nFORGE_BACKEND={selected.payload}/lib/librustc_codegen_forge.so\n"
  assert home.is_dir()?
  let expected_outputs: Map[Str] = {
    key: f"{PREFIX}{INPUT_HASH}-abc123", scope: f"{PREFIX}{INPUT_HASH}-", prefix: PREFIX, store: store.display(),
  }
  assert outputs(selected.output)? == expected_outputs
}

test test_restore_accepts_a_file_without_settings_or_final_newline { |ctx|
  let selected = runner(ctx, "forge-restore-minimal")?
  settings(selected, "FORGE_OPT_LEVEL=3")?
  assert run_script(selected, fp"{selected.root}/forge-restore/configure")?.code == 0
  assert selected.env_file.read_lines()?[0] == "FORGE_OPT_LEVEL=3"
  selected.env_file.write("")
  settings(selected, "# nothing yet\n")?
  assert run_script(selected, fp"{selected.root}/forge-restore/configure")?.code == 0
  assert selected.env_file.read_text()?.starts_with("FORGE_STORE=")
}

test test_restore_selects_the_dylib_on_macos { |ctx|
  let selected = runner(ctx, "forge-restore-macos")?
  fp"{selected.payload}/lib/librustc_codegen_forge.dylib".write(bytes.from_text("backend"))
  fp"{selected.payload}/lib/librustc_codegen_forge.so".remove()?
  let ran = run_script(selected, fp"{selected.root}/forge-restore/configure",
    {RUNNER_OS: "macOS", RUNNER_ARCH: "ARM64", FORGE_TARGET: "aarch64-apple-darwin"})?
  assert ran.code == 0, ran.stdout + ran.stderr
  assert f"FORGE_BACKEND={selected.payload}/lib/librustc_codegen_forge.dylib\n" in selected.env_file.read_text()?
  assert outputs(selected.output)?.get("key")? == f"forge-build-macOS-ARM64-aarch64-apple-darwin-{INPUT_HASH}-abc123"
}

test test_restore_rejects_settings_it_cannot_export { |ctx|
  let cases = [
    ["FORGE_STORE=/elsewhere\n", ".github/forge.env:1: forge-restore sets FORGE_STORE itself"],
    ["# x\nFORGE_HOME=/elsewhere\n", ".github/forge.env:2: forge-restore sets FORGE_HOME itself"],
    ["FORGE_BACKEND=/lib.so\n", ".github/forge.env:1: forge-restore sets FORGE_BACKEND itself"],
    ["RUSTFLAGS=-Copt-level=3\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    ["forge_opt=1\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    ["FORGE_OPT\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    ["export FORGE_OPT=1\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    [" FORGE_OPT=1\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    ["FORGE_OPT<<EOF\n", ".github/forge.env:1: expected FORGE_NAME=value"],
    ["FORGE_OPT=1\r\n", ".github/forge.env:1: carriage return; save the file with LF line endings"],
    ["FORGE_OPT=1\nFORGE_OPT=2\n", ".github/forge.env:2: FORGE_OPT is already set on line 1"],
  ]
  for item in cases {
    let selected = runner(ctx, "forge-restore-reject")?
    settings(selected, item[0])?
    let ran = run_script(selected, fp"{selected.root}/forge-restore/configure")?
    assert ran.code == 1, item[0]
    assert ran.stdout == f"::error::{item[1]}\n", f"{item[0]}: {ran.stdout}"
    assert selected.env_file.read_text()? == ""
    assert selected.output.read_text()? == ""
  }
}

test test_restore_rejects_inputs_and_requires_forge_backend { |ctx|
  let selected = runner(ctx, "forge-restore-inputs")?
  let cases: List[OverrideCase] = [
    OverrideCase(overrides: {FORGE_TARGET: "x86_64 linux"}, message: "invalid forge target"),
    OverrideCase(overrides: {FORGE_TARGET: ""}, message: "invalid forge target"),
    OverrideCase(overrides: {FORGE_ENV_FILE: "/etc/forge.env"}, message: "env-file must be a relative path inside the workspace: /etc/forge.env"),
    OverrideCase(overrides: {FORGE_ENV_FILE: "../forge.env"}, message: "env-file must be a relative path inside the workspace: ../forge.env"),
    OverrideCase(overrides: {FORGE_ENV_FILE: "a/../../forge.env"}, message: "env-file must be a relative path inside the workspace: a/../../forge.env"),
    OverrideCase(overrides: {FORGE_ENV_FILE: "forge.env"}, message: "env-file forge.env does not exist; create it, even empty, so the cache key covers the Forge settings"),
    OverrideCase(overrides: {FORGE_INPUT_HASH: ""}, message: "hashFiles found none of the cache key inputs"),
  ]
  for item in cases {
    let ran = run_script(selected, fp"{selected.root}/forge-restore/configure", item.overrides)?
    assert ran.code == 1
    assert ran.stdout == f"::error::{item.message}\n", f"{item.message}: {ran.stdout}"
    assert selected.env_file.read_text()? == ""
  }
  let missing_backend = runner(ctx, "forge-restore-backend")?
  fp"{missing_backend.payload}/lib/librustc_codegen_forge.so".remove()?
  let backend = fp"{missing_backend.payload}/lib/librustc_codegen_forge.so"
  let ran = run_script(missing_backend, fp"{missing_backend.root}/forge-restore/configure")?
  assert ran.code == 1
  assert ran.stdout == f"::error::{backend} is missing beside {missing_backend.payload}/bin/forge; install forge with laputa-systems/buildlib/setup first\n", ran.stdout
  let missing_forge = runner(ctx, "forge-restore-forge")?
  fp"{missing_forge.links}/forge".remove()?
  let second = run_script(missing_forge, fp"{missing_forge.root}/forge-restore/configure", {PATH: f"{missing_forge.links.display()}:/usr/bin:/bin"})?
  assert second.code == 1
  assert second.stdout == "::error::forge is not on PATH; install forge with laputa-systems/buildlib/setup first\n"
  assert missing_forge.env_file.read_text()? == ""
}

test test_save_verifies_output_and_container { |ctx|
  let selected = runner(ctx, "forge-save")?
  let store = fp"{selected.temp}/forge-store"
  let missing = run_script(selected, fp"{selected.root}/forge-save/verify")?
  assert missing.code == 1
  assert missing.stdout == f"::error::Forge store {store} is missing; run forge-restore before the build\n"
  fp"{store}/units".mkdir(parents: true)?
  fp"{store}/units/empty".write(bytes.from_text(""))
  let empty = run_script(selected, fp"{selected.root}/forge-save/verify")?
  assert empty.code == 1
  assert empty.stdout == f"::error::Forge stored no build output in {store}\n"
  fp"{store}/units/unit".write(bytes.from_text("object"))
  let valid = run_script(selected, fp"{selected.root}/forge-save/verify")?
  assert valid.code == 0, valid.stdout + valid.stderr
  let expected_path: Map[Str] = {path: store.display()}
  assert outputs(selected.output)? == expected_path
  let container = run_script(selected, fp"{selected.root}/forge-save/verify", {FORGE_CONTAINER: "yes"})?
  assert container.code == 1
  assert container.stdout == "::error::container must be true or false\n"
}

test test_actions_pin_the_cache_and_run_their_scripts { |ctx|
  let root = fs.gitroot()?
  let restore = fp"{root}/forge-restore/action.yml".read_text()?
  assert r"""FORGE_INPUT_HASH: ${{ hashFiles('Cargo.lock', 'rust-toolchain.toml', '.github/tools.lock.json', inputs.env-file) }}""" in restore
  assert "default: .github/forge.env\n" in restore
  assert f"uses: {CACHE_ACTION.replace("{}", with: "restore")}\n" in restore
  assert r"""        restore-keys: |
          ${{ steps.keys.outputs.scope }}
          ${{ steps.keys.outputs.prefix }}
""" in restore
  assert "\"$GITHUB_ACTION_PATH/configure\"" in restore
  assert fs.access(fp"{root}/forge-restore/configure", execute: true) ?? false
  let save = fp"{root}/forge-save/action.yml".read_text()?
  assert f"      if: inputs.cache-hit != 'true'\n      uses: {CACHE_ACTION.replace("{}", with: "save")}\n" in save
  assert "\"$GITHUB_ACTION_PATH/verify\"" in save
  assert fs.access(fp"{root}/forge-save/verify", execute: true) ?? false
}

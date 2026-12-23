##! Check the Kache store actions from the consumer's side: `compile` builds a fixture crate, `clean`
##! moves its store aside, and `verify` requires a clean build to hit the restored store.
type Stats = {local_hits: Int}

proc variable(name: Str) -> Result[Str, Error] {
  env.get(name)?
}

proc fixture() -> Result[Path, Error] {
  fp"{variable("RUNNER_TEMP")?}/kache-fixture"
}

proc local_hits() -> Result[Int, Error] {
  let text = run.text kache stats --json
  json.decode(text)?.require(Stats)?.local_hits
}

proc build() -> Result[Unit, Error] {
  let target = variable("KACHE_TEST_TARGET")?
  cd (fixture()?) {
    run cargo test --offline --target $target
  }?
}

proc compile() -> Result[Unit, Error] {
  let root = fixture()?
  fp"{root}/src".mkdir(parents: true)?
  fp"{root}/Cargo.toml".write("[package]\nname = \"kache_probe\"\nversion = \"0.1.0\"\nedition = \"2021\"\n")?
  fp"{root}/src/lib.rs".write(
    "pub fn answer() -> u32 { 42 }\n#[test]\nfn computes_answer() { assert_eq!(answer(), 42); }\n")?
  build()?
}

proc clean() -> Result[Unit, Error] {
  Path(variable("KACHE_CACHE_DIR")?).rename(to: fp"{variable("RUNNER_TEMP")?}/kache-store-first", overwrite: false)?
  cd (fixture()?) {
    run cargo clean
  }?
}

proc verify() -> Result[Unit, Error] {
  if variable("CACHE_HIT")? != "true" {
    fail "GitHub Actions did not restore the exact Kache cache key"
  }
  let before = local_hits()?
  build()?
  let after = local_hits()?
  if after <= before {
    fail f"no compiler hit after cache restore ({before} → {after})"
  }
  print f"Kache local hits increased from {before} to {after}"
}

cli main(phase: Str) {
  match phase {
    "compile" => compile()?
    "clean" => clean()?
    "verify" => verify()?
    else => {
      eprint "usage: kache_smoke.xsh compile|clean|verify"
      exit 2
    }
  }
}

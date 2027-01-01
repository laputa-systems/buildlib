##! Write, check or extend the macOS link stubs that replace Apple's SDK.

use darwin_abi
use darwin_sdk

const HEADER = "##! Symbols of macOS system libraries that owned programs import.\n##!\n##! Written by `scripts/darwin_sdk.xsh learn`; add a stub file name to a `library` line by hand.\n\n## The table `darwin_sdk` reads.\nexport const TABLE = r\"\"\"\n"

cli main(action: Str, target: Path, ...names: List[Str]) {
  match action {
    "write" => {
      for file in darwin_sdk.write(target, names)? { print f"{file}" }
    }
    "check" => {
      fail "check takes one stub directory" if !names.is_empty()
      darwin_sdk.check(target)?
    }
    "learn" => {
      let table = darwin_sdk.learn(darwin_sdk.parse(darwin_abi.TABLE)?, [Path(name) for name in names])?
      target.write_atomic(HEADER + darwin_sdk.render(table) + "\"\"\"\n")?
    }
    else => fail f"unknown action {action}: expected write, check or learn"
  }
}

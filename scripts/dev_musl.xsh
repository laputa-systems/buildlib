##! Export the pinned native compiler root from three already-cached SDK archives.

use dev_musl

cli main(cache: Path, output: Path) {
  let result = dev_musl.build(cache, output)?
  print (json.encode(result)?)
}

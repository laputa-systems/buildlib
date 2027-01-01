##! Export the pinned native compiler root from three already-cached SDK archives.

use dev_musl

cli main(cache: Path, output: Path, boxes_dir: Str = "") {
  let boxes = if boxes_dir == "" { null } else { Path(boxes_dir) }
  let result = dev_musl.build(cache, output, boxes:)?
  print (json.encode(result)?)
}

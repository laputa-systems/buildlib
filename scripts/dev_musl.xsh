##! Export an offline compiler root with optional Boxes tools.

use dev_musl

cli main(cache: Path, output: Path, boxes_dir: List[Path] = [], acquire: Bool = false) {
  if acquire {
    fail "--boxes-dir cannot be used with --acquire" if !boxes_dir.is_empty()
    dev_musl.acquire(cache, output)?
    return
  }
  let boxes = if boxes_dir.is_empty() { null } else {
    fail "expected a single nonempty --boxes-dir" if boxes_dir.len() != 1 or boxes_dir[0].display() == ""
    boxes_dir[0]
  }
  let result = dev_musl.build(cache, output, boxes:)?
  print (json.encode(result)?)
}

##! Print the recording c_build_test.xsh compares, for a new epoch file. Run in src/buildlib/xsh:
##! XSH_MODULE_PATH=.:fixtures xsh fixtures/c_build/record.xsh "$(command -v xsh)" > fixtures/c_build/epoch-N.txt

use c_build_recording

if args.len() != 1 {
  eprint "usage: record.xsh XSH"
  exit 2
}
let scratch = fs.tempdir()?
let root = fp"{scratch.host_path()?}/fixture"
root.mkdir()?
let text = c_build_recording.recording(root, path.absolute(fp"{args[0]}")?)?
print (text.trim_end())

##! Standalone fixture entry for the tool selection module.
use tool_selection

if args.len() < 6 {
  eprint "usage: tool_selection_entry LOCK CACHE RECEIPT TARGET PATH TOOL [TOOL ...]"
  exit 2
}
let result = tool_selection.record_selection(Path(args[0]), args[5..], Path(args[1]), Path(args[2]), args[3], args[4])
match result {
  Ok(_) => print "ok"
  Err(failure) => { eprint $failure.message; exit 1 }
}

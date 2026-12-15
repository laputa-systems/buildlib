##! `tools cached` alone, so its launch prepares only what a cache lookup needs.
##! A `cli` entry is pruned to what it reaches; it receives raw arguments after `-- --`.
use tool_query

cli main(...args: List[Str]) {
  let options = tool_query.cached_options(args[2..])?
  match tool_query.cached(options) {
    Ok(_) => {}
    Err(failure) => {
      eprint f"buildlib: {failure.message}"
      exit 1
    }
  }
}

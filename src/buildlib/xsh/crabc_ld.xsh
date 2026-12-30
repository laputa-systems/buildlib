##! The linker Cargo runs in a build started by `crabc_cargo.xsh`. rustc passes it the arguments of a C compiler
##! driver. It runs mold and leaves mold's input trace beside the output for `crabc.static_link`.
use crabc

cli main(...args: List[Str]) {
  let link = crabc.plan_link(env.path("CRABC_SYSROOT")?, args)?
  let trace = Path(f"{link.output}.crabc-link-trace")
  let status = process.run(process.command_argv("mold", ["mold"] + link.arguments, stdout: trace))?
  exit status.shell_code()? unless status.ok
}

##! The linker Cargo runs in a build started by `crabc_cargo.xsh`. rustc passes it the arguments of a C compiler
##! driver. It leaves the linker's input trace beside the output for `crabc.static_link` and `crabc.shared_link`.
use crabc

cli main(...args: List[Str]) {
  let interpreter = env.get_or("CRABC_INTERPRETER", "")?
  let inputs = crabc.LinkInputs(sysroot: env.path("CRABC_SYSROOT")?, unwinder: env.path("CRABC_UNWINDER")?,
                                interpreter: if interpreter == "" { null } else { interpreter })
  let link = crabc.plan_link(inputs, args)?
  let linker = env.get("CRABC_LINKER")?
  let trace = Path(f"{link.output}.crabc-link-trace")
  let status = process.run(process.command_argv(linker, [linker] + link.arguments, stdout: trace))?
  exit status.shell_code()? unless status.ok
}

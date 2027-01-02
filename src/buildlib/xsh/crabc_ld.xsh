##! The linker Cargo runs in a build started by `crabc_cargo.xsh`. rustc passes it the arguments of a C compiler
##! driver. It leaves the linker's input trace beside the output for `crabc.static_link` and `crabc.shared_link`.
use crabc

cli main(...args: List[Str]) {
  let interpreter = env.get_or("CRABC_INTERPRETER", "")?
  let inputs = crabc.LinkInputs(sysroot: env.path("CRABC_SYSROOT")?, unwinder: env.path("CRABC_UNWINDER")?,
                                interpreter: if interpreter == "" { null } else { interpreter })
  let link = crabc.plan_link(inputs, args)?
  let trace = Path(f"{link.output}.crabc-link-trace")
  match env.get("CRABC_XLD_ROOT") {
    Ok(root) => {
      let identity = crabc.LinkerIdentity(
        name: "xld",
        revision: env.get("CRABC_XLD_REVISION")?,
        sha256: env.get("CRABC_XLD_SHA256")?,
        xsh_sha256: env.get("CRABC_XSH_SHA256")?,
      )
      let xsh = env.path("CRABC_XSH")?
      trace.write(crabc.linker_header(identity) + "\n")?
      let argv = [xsh.display(), (Path(root) / "src/main.xsh").display(), "--"] + link.arguments
      let status = process.run(process.command_argv(xsh, argv, stdout: trace, stdout_append: true))?
      exit status.shell_code()? unless status.ok
    }
    Err(_) => {
      let linker = env.get("CRABC_LINKER")?
      let status = process.run(process.command_argv(linker, [linker] + link.arguments, stdout: trace))?
      exit status.shell_code()? unless status.ok
    }
  }
}

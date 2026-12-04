on INT [process] {
  exit 130
}
on TERM [process] {
  exit 143
}
let argv = ["/bin/sh", "-c", args[0], "probe", args[1]]
let plan = process.command_argv(argv[0], argv, stdin: p"/dev/null", stdout: p"/dev/null", stderr: p"/dev/null")
let child = spawn plan?
let status = wait child?
exit status.shell_code()?

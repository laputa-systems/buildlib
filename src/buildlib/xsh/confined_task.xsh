##! Runs one task of `c_build.run_tasks` with access only to the paths it declares. The kernel enforces it; without Landlock ABI 6 the task fails before its command starts.

type Request = {task: Str, read: List[Str], write: List[Str]}

let request = json.decode(args[0])?.require(Request)?
let command = args[1..]
let status = linux.run_confined(
  process.command_argv(command[0], command),
  read: [Path(entry) for entry in request.read],
  write: [Path(entry) for entry in request.write],
)?
if ! status.ok {
  eprint f"make task '{request.task}' ran with access only to its declared paths"
}
exit status.shell_code()?

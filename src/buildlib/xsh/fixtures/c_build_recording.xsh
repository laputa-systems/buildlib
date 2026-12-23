##! A fixture build through every generator in c_build.xsh, rendered as text: the graph, the commands that ran, and every file they left. Fake compilers write their own argv, so the text changes when a generated command, an output name or a rebuild decision does.

use c_build

const fake_tool = r"""let root = env.get("C_BUILD_FIXTURE_ROOT")?
let tool = process.script_path()?.name
let words = [word.replace(root, with: "@") for word in args]
proc near(words: List[Str], option: Str, offset: Int) -> Str {
  var found = ""
  for index, word in words {
    if word == option { found = words[index + offset] }
  }
  found
}
let output = if tool == "ar" { args[1] } else { near(args, "-o", 1) }
fp"{output}".write(f"{tool}\n{words.join("\n")}\n")?
if "-MF" in args {
  let source = near(args, "-o", -1)
  fp"{near(args, "-MF", 1)}".write(f"{output}: {source} \\\n {root}/include/api.h\n\n{root}/include/api.h:\n")?
}
let calls = fp"{root}/calls"
calls.write((calls.read_text() ?? "") + f"{output.replace(root, with: "@")}\n")?
"""

type Fixture = {tasks: List[c_build.MakeTask], relative: List[c_build.MakeTask], discovered: List[Path]}

proc fake_toolchain(root: Path, xsh: Path) -> Result[Path, Error] {
  let bin = fp"{root}/bin"
  bin.mkdir()?
  for name in ["cc", "c++", "ar"] {
    fp"{bin}/{name}".write(f"#!{xsh}\n{fake_tool}", mode: 0o755)?
  }
  Ok(bin)
}

proc sources(root: Path) -> Result[Unit, Error] {
  for name in [
    "src/main.c", "src/util/list.c", "src/util/z.c", "src/gui/window.cxx", "src/gui/draw.cpp", "src/gui/font.cc", "src/skip.c",
    "src/arch/start.S", "src/arch/stop.s", "include/api.h", "include/sys/types.h", "include/private.h",
  ] {
    let file = fp"{root}/{name}"
    file.parent().mkdir(parents: true)?
    file.write(f"{name}\n", mode: 0o600)?
    fs.set_times(file, mtime_sec: 1000000000)?
  }
  Ok()
}

proc fixture(root: Path, cc: Path, defs: List[Str]) -> Result[Fixture, Error] {
  let src = fp"{root}/src"
  let out = fp"{root}/out"
  let triple = "x86_64-linux-musl"
  let includes = ["-I", f"{root}/include"]
  let discovered = c_build.discover_sources(src, ["c"], [p"skip.c"])?
  let program = c_build.c_program({
    cc, triple, cflags: ["-O2"], defs, includes, root: src, sources: discovered, out_dir: fp"{out}/program", out: fp"{out}/bin/program",
    libs: [fp"{out}/lib/libstatic.a"], ldflags: ["-static"], deps: [f"{out}/lib/libstatic.a"],
  })
  let shared = c_build.c_shared_library({
    cc, triple, cflags: ["-O2"], defs, includes, root: src, sources: [p"util/list.c", p"util/z.c"], out_dir: fp"{out}/shared",
    out: fp"{out}/lib/libshared.so", soname: "libshared.so.1", ldflags: ["-Wl,-z,now"], deps: [],
  })
  let archived = c_build.c_static_library({
    cc, triple, cflags: ["-Os"], defs: [], includes, root: src, sources: [p"util/z.c", p"util/list.c"], out_dir: fp"{out}/static",
    out: fp"{out}/lib/libstatic.a", deps: [],
  })
  let several = c_build.c_multi_program({
    cc, triple, cflags: ["-O1"], defs, includes, root: src, out_dir: fp"{out}/multi",
    groups: [
      {name: "util", cflags: ["-fno-common"], defs: ["-DUTIL"], includes: [], root: p"", sources: [p"util/list.c"], out_dir: p"", deps: []},
      {name: "gui", cflags: [], defs: [], includes: ["-Igui"], root: fp"{src}/gui", sources: [p"window.cxx", p"draw.cpp", p"font.cc"], out_dir: fp"{out}/gui", deps: []},
    ],
    targets: [
      {name: "plain", groups: ["util"], sources: [p"main.c"], libs: [], ldflags: [], out: fp"{out}/bin/plain", deps: []},
      {name: "window", groups: ["util", "gui"], sources: [], libs: [fp"{out}/lib/libshared.so"], ldflags: ["-pie"], out: fp"{out}/bin/window", deps: [f"{out}/lib/libshared.so"]},
      {name: "own", groups: [], sources: [p"gui/window.cxx"], libs: [], ldflags: [], out: fp"{out}/bin/own", deps: []},
    ],
  })?
  let assembled = c_build.compile_asm_lo_tasks(cc, triple, includes, src, [p"arch/start.S", p"arch/stop.s"], fp"{out}/asm")
  let relative = [
    @c_build.compile_cxx_tasks(cc, triple, ["-O2"], [], [], p"", [p"gui/font.cc"], p"out").tasks,
    @c_build.compile_mixed_tasks(cc, triple, ["-O2"], [], [], p".", [p"src/main.c", p"gui/draw.cpp"], p"out", ["headers"]).tasks,
  ]
  let custom: c_build.MakeTask = {
    name: "custom",
    outputs: [fp"{out}/custom/tool"],
    inputs: [fp"{src}/main.c"],
    deps: c_build.task_deps(program.tasks, [program.output]),
    argv: ["cc", "relative words", "-o", fp"{out}/custom/tool"],
    cwd: src,
    env: {CUSTOM_FLAG: "a literal value"},
    depfile: p"",
    stamp: fp"{out}/custom/tool.cmd",
  }
  Ok({
    tasks: [custom, @program.tasks, @shared.tasks, @archived.tasks, @several.tasks, @assembled.tasks],
    relative,
    discovered,
  })
}

proc task_line(task: c_build.MakeTask) -> Result[Str, Error] {
  json.encode({
    name: task.name,
    outputs: [output.display() for output in task.outputs],
    inputs: [input.display() for input in task.inputs],
    deps: task.deps,
    argv: c_build.effective_task_argv(task.argv, task.env)?,
    cwd: task.cwd.display(),
    env: c_build.effective_task_env(task.argv, task.env)?,
    depfile: task.depfile.display(),
    stamp: task.stamp.display(),
  })
}

proc calls_since(root: Path) -> Result[List[Str], Error] {
  let calls = fp"{root}/calls"
  let ran = if calls.exists()? { calls.read_text()?.lines() } else { [] }
  calls.remove(missing_ok: true)?
  Ok(ran)
}

proc tree(root: Path) -> Result[List[Str], Error] {
  var lines: List[Str] = []
  for entry in fs.walk(root, gitignore: false)? |> sort-by .path {
    if entry.kind == "file" {
      lines += [f"-- {entry.path}", @entry.path.read_text()?.trim_end().lines()]
    }
  }
  Ok(lines)
}

## Build the fixture below the empty directory ROOT with fake compilers that run under XSH, and return what happened with ROOT shown as @.
export proc recording(root: Path, xsh: Path) -> Result[Str, Error] {
  let bin = fake_toolchain(root, xsh)?
  sources(root)?
  let first = fixture(root, fp"{bin}/cc", ["-DMODE=1"])?
  let changed = fixture(root, fp"{bin}/cc", ["-DMODE=2"])?
  var lines = ["== discovered", @[source.display() for source in first.discovered], "== graph"]
  for task in [@c_build.plan_tasks(first.tasks)?, @first.relative] {
    lines += [task_line(task)?]
  }
  env ({PATH: f"{bin}:{env.get("PATH") ?? ""}", C_BUILD_FIXTURE_ROOT: root.display()}) {
    c_build.run_tasks(first.tasks, 1)?
    lines += ["== first build", @calls_since(root)?, "== files", @tree(fp"{root}/out")?]
    c_build.run_tasks(first.tasks, 1)?
    lines += ["== unchanged build", @calls_since(root)?]
    fs.set_times(fp"{root}/include/api.h", mtime_sec: 4000000000)?
    c_build.run_tasks(first.tasks, 1)?
    lines += ["== newer header", @calls_since(root)?]
    fs.set_times(fp"{root}/include/api.h", mtime_sec: 1000000000)?
    c_build.run_tasks(changed.tasks, 1)?
    lines += ["== changed define", @calls_since(root)?]
    fp"{root}/out/shared/util_z.lo".remove()?
    c_build.run_tasks(changed.tasks, 1)?
    lines += ["== missing object", @calls_since(root)?]
  }?
  let headers = fp"{root}/headers"
  c_build.install_header_tree(fp"{root}/include", headers, [p"private.h"])?
  lines += ["== installed headers"]
  for entry in fs.walk(headers, gitignore: false)? |> sort-by .path {
    if entry.kind == "file" {
      lines += [f"{entry.path} {entry.mode.bit_and(0o777)} {entry.path.read_text()?.trim()}"]
    }
  }
  Ok(lines.join("\n").replace(root.display(), with: "@") + "\n")
}

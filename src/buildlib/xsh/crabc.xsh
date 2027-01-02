##! Acquire a released Crabc sysroot from a consumer's Buildlib sources lock and link Rust programs with it.
use elf_file
use hashing
use locks
use safe_extract
use targets

## The two published Linux archive layouts.
export enum Linkage: Str { Static = "static", Dynamic = "dynamic" }

## Target-specific link inputs measured against the manifest in the locked archive.
export type Provider = {root: Path, target: targets.Target, linkage: Linkage, libc_sha256: Str}

## A digest-pinned xld source tree and the commit its lock names.
export type XldProvider = {root: Path, revision: Str, source_sha256: Str}

## The opt-in linker that produced a link, recorded in its trace header and link receipt. `xsh_sha256` is the
## interpreter that ran it.
export type LinkerIdentity = {name: Str, revision: Str, sha256: Str, xsh_sha256: Str}

## Evidence from the paired linker output and trace, before any post-link edits.
export type StaticLink = {triple: Str, binary_sha256: Str, libc_sha256: Str, trace_sha256: Str, libc_members: Int,
                          linker: LinkerIdentity?}

## The same evidence for a program that loads libc at run time. `interpreter` is the loader it names.
export type SharedLink = {triple: Str, binary_sha256: Str, libc_sha256: Str, trace_sha256: Str, interpreter: Str,
                          linker: LinkerIdentity?}

## The parts of a release that one link takes. A static link has no interpreter.
export type LinkInputs = {sysroot: Path, unwinder: Path, interpreter: Str?}

type Manifest = {format: Str, target: Str}
type Files = {files: Map[Str]}
type StaticManifest = {installed: Files}

proc verify(root: Path, target: targets.Target, linkage: Linkage) -> Result[Provider, Error] {
  let triple = target.triple
  let arch = target.machine.replace("_", with: "-")
  let document = json.read(root / "share/crabc/manifest.json")?
  let manifest = document.require(Manifest)?
  guard manifest.target == triple and manifest.format == f"crabc-{arch}-owned-{linkage}-sysroot-v1" else { fail "wrong Crabc target or linkage" }
  let files = if linkage == Static { document.require(StaticManifest)?.installed.files } else { document.require(Files)?.files }
  let libc = if linkage == Static { "usr/lib/libc.a" } else { "usr/lib/libc.so" }
  let startup = if linkage == Static { ["usr/lib/rcrt1.o"] } else {
    ["usr/lib/Scrt1.o", "usr/lib/crabc-dynamic-attach.o", f"lib/ld-crabc-{target.machine}.so.1"]
  }
  for name in [libc, "usr/lib/crti.o", "usr/lib/crtn.o", "usr/lib/libcrabc-builtins.a", @startup] {
    guard fs.stat(root / name, follow_symlinks: false)?.kind == "file" else { fail f"expected regular Crabc input: {name}" }
    guard hashing.sha256_file(root / name)? == files.get(name)? else { fail f"Crabc digest mismatch: {name}" }
  }
  if linkage == Dynamic and target.machine == "aarch64" {
    # Crabc's owned_dynamic_package extractor restores the merged ELF from two regular tar entries.
    let loader = "lib/ld-crabc-aarch64.so.1"
    guard files.get(loader)? == files.get(libc)? else { fail "Crabc loader differs from libc" }
    (root / loader).unlink()?
    fs.link(root / libc, root / loader, follow_symlinks: false)?
  }
  Ok(Provider(root:, target:, linkage:, libc_sha256: files.get(libc)?))
}

## Extract into a fresh directory. The sources lock authenticates the archive before extraction.
export proc acquire(lock: locks.SourcesLock, triple: Str, linkage: Linkage, cache: Path, destination: Path) -> Result[Provider, Error] {
  let target = targets.target_for_triple(triple)?
  if targets.linux_details(target) == null { return Err(targets.TargetError.Unsupported(f"Crabc requires a Linux target: {triple}")) }
  let stem = f"crabc-{linkage}-{triple}"
  let input = locks.find_input(lock, f"{stem}.tar.xz")?
  guard input.target == triple and input.size != null else { fail "wrong Crabc lock target or missing size" }
  let source = locks.fetch_input(input, cache / input.name)?
  let parent = path.absolute(destination)?.parent()
  parent.mkdir(parents: true)?
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let tree = stage.host_path()? / "product"
  safe_extract.extract(source, tree)?
  let provider = verify(if linkage == Static { tree / stem / "sysroot" } else { tree }, target, linkage)?
  tree.rename(to: destination, overwrite: false)?
  Ok({...provider, root: if linkage == Static { destination / stem / "sysroot" } else { destination }})
}

## Verify and extract the xld source archive named `name` in `lock` into a fresh directory. The input pins
## the full commit in `version`, its byte size and SHA-256, and names no target; the tree must hold a regular
## `src/main.xsh`, the entry xsh runs.
export proc acquire_xld(lock: locks.SourcesLock, name: Str, cache: Path, destination: Path) -> Result[XldProvider, Error] {
  let input = locks.find_input(lock, name)?
  guard input.size != null else { fail f"xld input must pin its size: {name}" }
  guard input.target == null else { fail f"xld source input must not name a target: {name}" }
  guard rx"^[0-9a-f]{40}$".matches(input.version) else { fail f"xld input must pin a full commit id: {name}" }
  let source = locks.fetch_input(input, cache / input.name)?
  let parent = path.absolute(destination)?.parent()
  parent.mkdir(parents: true)?
  let stage = fs.tempdir_in(parent)?
  defer { stage.close()? }
  let tree = stage.host_path()? / "product"
  safe_extract.extract(source, tree)?
  guard fs.stat(tree / "src/main.xsh", follow_symlinks: false)?.kind == "file" else {
    fail f"xld input has no regular src/main.xsh: {name}"
  }
  tree.rename(to: destination, overwrite: false)?
  Ok(XldProvider(root: destination, revision: input.version, source_sha256: input.sha256))
}

## The inputs of a static link, or of a link that shares `runtime`'s libc. Only the static archive of a release
## carries the unwinder, so a shared link needs both.
export pure link_inputs(static: Provider, runtime: Provider? = null) -> Result[LinkInputs, Error] {
  guard static.linkage == Static else { fail "expected a static Crabc provider" }
  let unwinder = static.root.parent() / "unwind/libcrabc-unwind.a"
  guard let shared = runtime else { return Ok(LinkInputs(sysroot: static.root, unwinder:, interpreter: null)) }
  guard shared.linkage == Dynamic and shared.target == static.target else { fail "expected a dynamic Crabc provider for the same target" }
  Ok(LinkInputs(sysroot: shared.root, unwinder:, interpreter: f"/lib/ld-crabc-{shared.target.machine}.so.1"))
}

enum Argument {
  Option(List[Str]), Object, Archive, Native, Search,
  Output, Unwind, Pie(Bool), Supplied, Unadmitted,
}

# The names rustc passes to a C compiler driver. Anything else fails, so a new rustc cannot change the link unnoticed.
pure classify(argument: Str) -> Argument {
  let plain = if argument.starts_with("-Wl,") { argument.byte_slice(4) } else { argument }
  return .Output when argument == "-o"
  return .Search when argument == "-L"
  return .Pie(argument == "-static-pie") when argument in ["-static-pie", "-pie"]
  return .Unwind when argument in ["-lunwind", "-lgcc_s", "-lgcc", "-lgcc_eh"]
  return .Supplied when argument in [
    "-lc", "-lpthread", "-lm", "-ldl", "-lrt", "-lutil",
    "-static", "-no-pie", "-nodefaultlibs", "-nostartfiles", "-m64", "-Wl,--as-needed", "-Wl,-Bstatic",
    "-Wl,-Bdynamic", "-Wl,--eh-frame-hdr", "-Wl,-z,noexecstack", "-Wl,--gc-sections", "-Wl,-z,relro,-z,now", "-Wl,-O1",
  ] or argument.starts_with("-B") or argument.starts_with("-fuse-ld=") or rx"/libcompiler_builtins-[^/]*\.rlib$".matches(argument)
  return .Option(["--fix-cortex-a53-843419"]) when argument == "-mfix-cortex-a53-843419"
  return .Option([plain]) when plain in ["--strip-all", "--strip-debug", "--build-id=sha1", "--icf=safe"] or plain.starts_with("--defsym=__isoc23_")
  return .Native when rx"^-[lL].".matches(argument)
  return .Unadmitted when argument.starts_with("-") or argument.starts_with("@")
  return .Object when argument.ends_with(".o")
  if argument.ends_with(".rlib") or argument.ends_with(".a") { return .Archive }
  return .Unadmitted
}

# The objects before `crti.o`, in link order. Crabc's ARM64 `Scrt1.o` already contains the attach object.
pure startup(interpreter: Str?) -> List[Str] {
  match interpreter {
    null => ["rcrt1.o"]
    "/lib/ld-crabc-aarch64.so.1" => ["Scrt1.o"]
    else => ["Scrt1.o", "crabc-dynamic-attach.o"]
  }
}

## The arguments for mold or `ld.lld` and the file they write.
export type Link = {output: Path, arguments: List[Str]}

## Turn the arguments rustc gives a C compiler driver into the PIE link Crabc qualifies: its startup objects,
## libc, compiler helpers and unwinder in place of the ones rustc and the host would supply.
export pure plan_link(inputs: LinkInputs, arguments: List[Str]) -> Result[Link, Error] {
  var options: List[Str] = []
  var objects: List[Str] = []
  var archives: List[Str] = []
  var native: List[Str] = []
  var output: Str? = null
  var pie = false
  var unwind = false
  var index = 0
  while index < arguments.len() {
    let argument = arguments[index]
    index += 1
    match classify(argument) {
      Option(found) => { options += found }
      Object => { objects += [argument] }
      Archive => { archives += [argument] }
      Native => { native += [argument] }
      Pie(static) => {
        guard static == (inputs.interpreter == null) else { fail f"{argument} does not match the selected Crabc linkage" }
        pie = true
      }
      Unwind => { unwind = true }
      Supplied => {}
      Unadmitted => fail f"unadmitted Crabc linker argument: {argument}"
      else => {
        guard index < arguments.len() else { fail f"missing value for {argument}" }
        if argument == "-o" { output = arguments[index] } else { native += [f"-L{arguments[index]}"] }
        index += 1
      }
    }
  }
  guard let file = output else { fail "Crabc link without an output" }
  guard pie else { fail "Crabc links only PIE executables" }
  let lib = inputs.sysroot / "usr/lib"
  let unwinder = if unwind { [inputs.unwinder.display()] } else { [] }
  # The attach object has an optional import that the loader resolves only while it stays in the symbol table.
  let mode = if let interpreter = inputs.interpreter {
    ["-pie", "--dynamic-linker", interpreter, "-z", "dynamic-undefined-weak"]
  } else { ["-static", "-pie", "--no-dynamic-linker"] }
  let runtime = if inputs.interpreter == null { [f"{lib}/libc.a", f"{lib}/libcrabc-builtins.a"] } else {
    [f"{lib}/libcrabc-builtins.a", f"{lib}/libc.so"]
  }
  Ok(Link(output: fp"{file}", arguments: [
    @mode, "--no-undefined", "--eh-frame-hdr", "--gc-sections",
    "-z", "text", "-z", "noexecstack", "-z", "relro", "-z", "now", "-e", "_start", "--trace", "-o", file,
    @options, @[f"{lib}/{name}" for name in startup(inputs.interpreter)], f"{lib}/crti.o",
    @objects, @archives, @native, @unwinder, @runtime, f"{lib}/crtn.o",
  ]))
}

## The Cargo settings that link `provider`'s target through `linker`. Build scripts and procedural macros keep
## `host_linker`, because the host may be the same musl triple. `rustflags` are the caller's own flags for the target.
export pure cargo_environment(provider: Provider, linker: Path, host_linker: Str, rustflags: Str) -> Result[Map[Str], Error] {
  let name = provider.target.triple.upper().replace("-", with: "_")
  let static = provider.linkage == Static
  let feature = if static { "+" } else { "-" }
  # rustc makes a static PIE by default only on x86-64.
  let pie = if static and provider.target.machine == "aarch64" { " -C link-arg=-static-pie" } else { "" }
  var settings: Map[Str] = {
    CARGO_UNSTABLE_TARGET_APPLIES_TO_HOST: "true",
    CARGO_TARGET_APPLIES_TO_HOST: "false",
    CARGO_UNSTABLE_HOST_CONFIG: "true",
    CARGO_HOST_LINKER: host_linker,
  }
  settings[f"CARGO_TARGET_{name}_LINKER"] = linker.display()
  settings[f"CARGO_TARGET_{name}_RUSTFLAGS"] = (
    f"{rustflags} --cfg=rustix_use_libc -C target-feature={feature}crt-static -C link-self-contained=no{pie}"
  ).trim()
  Ok(settings)
}

## Settings that make the `cc` crate compile C for the target against Crabc's headers. `compiler` must accept
## `--sysroot`, and `cflags` follow it.
export pure c_environment(static: Provider, compiler: Str, cflags: Str) -> Map[Str] {
  let name = static.target.triple.replace("-", with: "_")
  {[f"CC_{name}"]: compiler, [f"CFLAGS_{name}"]: f"--sysroot={static.root} {cflags}".trim()}
}

## The trace header that records `identity` for an opt-in linker, before its input lines.
export pure linker_header(identity: LinkerIdentity) -> Str {
  f"linker: {identity.name} {identity.revision} sha256={identity.sha256} xsh={identity.xsh_sha256}"
}

proc parse_linker(line: Str) -> Result[LinkerIdentity, Error] {
  let fields = line.split(" ")
  guard fields.len() == 5 and fields[0] == "linker:" and fields[1] == "xld" else { fail f"unrecognized linker trace header: {line}" }
  guard rx"^[0-9a-f]{40}$".matches(fields[2]) else { fail f"invalid xld revision in linker trace: {fields[2]}" }
  guard fields[3].starts_with("sha256=") and rx"^[0-9a-f]{64}$".matches(fields[3].byte_slice(7)) else { fail f"invalid xld source digest in linker trace: {fields[3]}" }
  guard fields[4].starts_with("xsh=") and rx"^[0-9a-f]{64}$".matches(fields[4].byte_slice(4)) else { fail f"invalid xsh digest in linker trace: {fields[4]}" }
  Ok(LinkerIdentity(name: fields[1], revision: fields[2], sha256: fields[3].byte_slice(7), xsh_sha256: fields[4].byte_slice(4)))
}

type Trace = {sha256: Str, inputs: List[Str], linker: LinkerIdentity?}

# The trace beside the one output in `build` that has the binary's bytes.
proc find_trace(build: Path, digest: Str) -> Result[Trace, Error] {
  let suffix = ".crabc-link-trace"
  var matches: List[Path] = []
  for entry in fs.walk(build)? {
    continue unless entry.kind == "file" and entry.name.ends_with(suffix)
    let text = entry.path.display()
    let output = Path(text[..text.byte_len() - suffix.byte_len()])
    if output.exists()? and hashing.sha256_file(output)? == digest { matches += [entry.path] }
  }
  guard matches.len() == 1 else { fail f"expected one Crabc link trace for these bytes, found {matches.len()}" }
  let text = matches[0].read_text()?
  var lines = text.lines()
  var linker: LinkerIdentity? = null
  if !lines.is_empty() and lines[0].starts_with("linker: ") {
    linker = parse_linker(lines[0])?
    lines = lines[1..]
  }
  # mold labels each line, and ld.lld writes only the input.
  let inputs = [if line.starts_with("trace: ") { line[7..] } else { line } for line in lines]
  for input in inputs { guard "/../" not in input else { fail f"noncanonical linker input: {input}" } }
  Ok(Trace(sha256: bytes.from_text(text).sha256().hex(), inputs:, linker:))
}

## Where `crabc_cargo` extracts releases inside a Cargo target directory.
export pure products(build: Path) -> Path { build / "crabc" }

pure from_rust(input: Str, build: Path, rust_std: List[Path] = []) -> Bool {
  let file = input.split("(")[0]
  (file.ends_with(".o") or file.ends_with(".rlib")) and !file.starts_with(f"{products(build)}/") and
    ([build, @rust_std] |> any { |root| file.starts_with(f"{root}/") })
}

proc check_image(provider: Provider, binary: Path, interpreter: Str?, dependencies: List[Str]) -> Result[Unit, Error] {
  guard let linux = targets.linux_details(provider.target) else { fail "expected a Linux target" }
  let image = elf_file.inspect(binary)?
  guard image.interpreter == interpreter and image.dependencies == dependencies and image.rpaths.is_empty() else {
    fail f"wrong run-time dependencies in {provider.linkage} Crabc product"
  }
  let problems = elf_file.hardening_violations(binary, machine: linux.elf_machine)?
  guard problems.is_empty() else { fail problems.join(", ") }
  let gcc = [entry for entry in elf_file.comments(binary)? if entry.starts_with("GCC:")]
  guard gcc.is_empty() else { fail f"links GCC-built objects: {gcc.join("; ")}" }
}

## Check one Cargo static PIE against its adjacent linker trace in a trusted, private build directory.
export proc static_link(provider: Provider, build: Path, binary: Path) -> Result[StaticLink, Error] {
  let inputs = link_inputs(provider)?
  let digest = hashing.sha256_file(binary)?
  check_image(provider, binary, null, [])?
  let cargo = path.absolute(build)?
  let trace = find_trace(cargo, digest)?
  let lib = path.absolute(provider.root)? / "usr/lib"
  let libc = lib / "libc.a"
  guard hashing.sha256_file(libc)? == provider.libc_sha256 else { fail "Crabc libc changed after acquisition" }
  let crt = [f"{lib}/{name}" for name in ["rcrt1.o", "crti.o", "crtn.o"]]
  var seen: List[Str] = []
  var members = 0
  for input in trace.inputs {
    if input in crt {
      seen += [input]
    } else if input.starts_with(f"{libc}(") and input.ends_with(")") and !input.ends_with("()") {
      members += 1
    } else {
      let file = input.split("(")[0]
      guard from_rust(input, cargo) or file == f"{lib}/libcrabc-builtins.a" or file == path.absolute(inputs.unwinder)?.display() else {
        fail f"unexpected static linker input: {input}"
      }
    }
  }
  guard seen == crt and members > 0 else { fail "incomplete Crabc startup or libc link" }
  Ok(StaticLink(triple: provider.target.triple, binary_sha256: digest, libc_sha256: provider.libc_sha256,
                trace_sha256: trace.sha256, libc_members: members, linker: trace.linker))
}

## Check one Cargo PIE that shares `runtime`'s libc in the same way. `rust_std` is the directory of a prebuilt
## standard library that the link may also take Rust inputs from.
export proc shared_link(static: Provider, runtime: Provider, build: Path, binary: Path, rust_std: Path? = null) -> Result[SharedLink, Error] {
  let inputs = link_inputs(static, runtime)?
  guard let interpreter = inputs.interpreter else { fail "expected a dynamic Crabc provider" }
  let digest = hashing.sha256_file(binary)?
  check_image(runtime, binary, interpreter, ["libc.so"])?
  let cargo = path.absolute(build)?
  let trace = find_trace(cargo, digest)?
  let lib = path.absolute(runtime.root)? / "usr/lib"
  guard hashing.sha256_file(lib / "libc.so")? == runtime.libc_sha256 else { fail "Crabc libc changed after acquisition" }
  let expected = [f"{lib}/{name}" for name in [@startup(interpreter), "crti.o", "libc.so", "crtn.o"]]
  let prebuilt = if let directory = rust_std { [path.absolute(directory)?] } else { [] }
  let owned = [f"{lib}/libcrabc-builtins.a", path.absolute(inputs.unwinder)?.display()]
  let others = [input for input in trace.inputs if input not in expected]
  guard [input for input in trace.inputs if input in expected] == expected else { fail "incomplete Crabc startup or libc link" }
  for input in others {
    guard from_rust(input, cargo, prebuilt) or input.split("(")[0] in owned else { fail f"unexpected shared linker input: {input}" }
  }
  Ok(SharedLink(triple: runtime.target.triple, binary_sha256: digest, libc_sha256: runtime.libc_sha256,
                trace_sha256: trace.sha256, interpreter:, linker: trace.linker))
}

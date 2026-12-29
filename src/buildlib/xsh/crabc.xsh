##! Acquire a released Crabc sysroot from a consumer's Buildlib sources lock.
use elf_file
use hashing
use locks
use safe_extract
use targets

## The two published Linux archive layouts.
export enum Linkage: Str { Static = "static", Dynamic = "dynamic" }

## Target-specific link inputs measured against the manifest in the locked archive.
export type Provider = {root: Path, target: targets.Target, linkage: Linkage, libc_sha256: Str}

## Evidence from the paired linker output and trace, before any post-link edits.
export type StaticLink = {triple: Str, binary_sha256: Str, libc_sha256: Str, trace_sha256: Str, libc_members: Int}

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

## Check one Cargo static PIE against its adjacent mold trace in a trusted, private build directory.
export proc static_link(provider: Provider, build: Path, binary: Path) -> Result[StaticLink, Error] {
  guard provider.linkage == Static else { fail "expected a static Crabc provider" }
  guard let linux = targets.linux_details(provider.target) else { fail "expected a Linux target" }
  let root = path.absolute(provider.root)?
  let cargo = path.absolute(build)?
  let digest = hashing.sha256_file(binary)?
  let image = elf_file.inspect(binary)?
  guard image.interpreter == null and image.dependencies.is_empty() else { fail "dynamic dependency in static Crabc product" }
  let problems = elf_file.hardening_violations(binary, machine: linux.elf_machine)?
  guard problems.is_empty() else { fail problems.join(", ") }
  let suffix = ".crabc-link-trace"
  var matches: List[Path] = []
  for entry in fs.walk(cargo)? {
    continue unless entry.kind == "file" and entry.name.ends_with(suffix)
    let text = entry.path.display()
    let output = Path(text[..text.byte_len() - suffix.byte_len()])
    if output.exists()? and hashing.sha256_file(output)? == digest { matches += [entry.path] }
  }
  guard matches.len() == 1 else { fail f"expected one matching Crabc link trace, found {matches.len()}" }
  let trace = matches[0].read_text()?
  let lib = root / "usr/lib"
  let libc = lib / "libc.a"
  guard hashing.sha256_file(libc)? == provider.libc_sha256 else { fail "Crabc libc changed after acquisition" }
  let crt = [f"{lib}/{name}" for name in ["rcrt1.o", "crti.o", "crtn.o"]]
  var seen: List[Str] = []
  var members = 0
  for line in trace.lines() {
    guard line.starts_with("trace: ") else { fail "expected a mold trace record" }
    let input = line[7..]
    guard "/../" not in input else { fail "noncanonical linker input" }
    if input in crt {
      seen += [input]
    } else if input.starts_with(f"{libc}(") and input.ends_with(")") and !input.ends_with("()") {
      members += 1
    } else {
      let file = input.split("(")[0]
      let rust = file.starts_with(f"{cargo}/") and (file.ends_with(".o") or file.ends_with(".rlib"))
      guard rust or file == f"{lib}/libcrabc-builtins.a" or file == f"{root.parent()}/unwind/libcrabc-unwind.a" else {
        fail f"unexpected static linker input: {input}"
      }
    }
  }
  guard seen == crt and members > 0 else { fail "incomplete Crabc startup or libc link" }
  Ok(StaticLink(triple: provider.target.triple, binary_sha256: digest, libc_sha256: provider.libc_sha256,
                trace_sha256: bytes.from_text(trace).sha256().hex(), libc_members: members))
}

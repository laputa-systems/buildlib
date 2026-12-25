##! Extraction of tar and zip archives that cannot write outside the destination.
##!
##! Members apply in archive order and a later member replaces an earlier one, as tar does.
##! Paths must be relative without `..`, links must stay inside the destination, and no member
##! is written below an earlier symlink member. Regular files, directories, symlinks, and
##! hardlinks to earlier files are supported.
##!
##! Member names, link targets and the destination must be UTF-8. An archive is refused when it
##! hardlinks to, or writes through a symlink, a file that a later member of the same name
##! replaces, hardlinks a name to itself, names one path as both a directory and something
##! else, or gives data to a tar header that is not a file's.
##!
##! After the last member, or a failure, a symlink from the archive that leads outside the
##! destination through other links, or takes more than 40 links to resolve, is removed and the
##! archive refused. An archive is also refused when its symlinks make one that was already in the
##! destination do so: all of them are removed and the ones they replaced are put back. A symlink
##! that already did, or whose path or target is not UTF-8, is left alone. Extracting an archive with
##! symlinks fails when a directory in the destination cannot be read.

use targets

## An archive is unreadable, holds an unsafe member, or would escape the destination.
export error ExtractError = Unsafe

## What a member extracts to. `Symlink` carries its target text and `Hardlink` the name of
## the earlier member it copies.
export enum Kind { File, Directory, Symlink(Str), Hardlink(Str) }

## One archive member as it will be extracted. `name` is the normalized relative path, `size`
## the byte count of a file and 0 otherwise, and `mode` the permission bits a file receives.
export type Member = {name: Str, kind: Kind, size: Int, mode: Int}

## Inspect every member before anything is written; return an error to refuse the archive.
export type Accept = proc(members: List[Member]) -> Result[Unit, Error]

proc accept_all(members: List[Member]) -> Result[Unit, Error] {
  Ok()
}

## The most an archive may unpack to: `output` bytes, headers included, and `members` members. Null keeps XSH's
## own limit.
export type Limits = {output: UInt?, members: UInt?}

const NO_LIMITS = Limits(output: null, members: null)

type Source = {path: Path, label: Str, format: archive.Format, wrapper: archive.Compression}

proc unsafe_archive(message: Str) -> Error {
  ExtractError.Unsafe(message)
}

pure quoted(value: Str) -> Str {
  targets.quoted(value).replace("\u{0}", with: "\\x00")
}

# `BZh`, a block size digit, then a block or end-of-stream marker. The prefix alone would
# also match a tar whose first member name starts with it.
pure bzip2_magic(magic: Bytes) -> Bool {
  let level = magic.byte_at(3) ?? 0
  let marker = magic.byte_at(4) ?? 0
  magic.starts_with(bytes.from_text("BZh")) and level >= 49 and level <= 57 and (marker == 49 or marker == 23)
}

proc identify(location: Path) -> Result[Source, Error] {
  let magic = location.read_prefix(10)?
  let label = location.name()
  if magic.starts_with(bytes.from_ints([80, 75, 3, 4])?) {
    return Ok(Source(path: location, label:, format: .Zip, wrapper: .Plain))
  }
  let wrapper: archive.Compression = if magic.starts_with(bytes.from_ints([31, 139])?) {
    .Gzip
  } else if magic.starts_with(bytes.from_ints([253, 55, 122, 88, 90, 0])?) {
    .Xz
  } else if bzip2_magic(magic) {
    .Bzip2
  } else if magic.starts_with(bytes.from_ints([40, 181, 47, 253])?) {
    .Zstd
  } else {
    .Plain
  }
  Ok(Source(path: location, label:, format: .Tar, wrapper:))
}

proc unreadable(source: Source, detail: Str) -> Error {
  let shape = if source.format == .Zip { "zip" } else { "tar" }
  unsafe_archive(f"{source.label}: not a readable {shape} archive: {detail}")
}

proc normalize(name: Str) -> Result[Str, Error] {
  if name.starts_with("/") or "\u{0}" in name {
    return Err(unsafe_archive(f"unsafe archive member path: {quoted(name)}"))
  }
  let parts = [part for part in name.split("/") if part != "" and part != "."]
  if parts.len() == 0 or ".." in parts {
    return Err(unsafe_archive(f"unsafe archive member path: {quoted(name)}"))
  }
  Ok(parts.join(separator: "/"))
}

pure escapes(name: Str, linkname: Str) -> Bool {
  var parts = name.split("/")
  parts = parts[0..parts.len() - 1]
  for component in linkname.split("/") {
    if component == "" or component == "." { continue }
    if component == ".." {
      if parts.len() == 0 { return true }
      parts = parts[0..parts.len() - 1]
    } else {
      parts += [component]
    }
  }
  false
}

proc symlink_target(name: Str, linkname: Str) -> Result[Str, Error] {
  if linkname == "" or linkname.starts_with("/") or "\u{0}" in linkname {
    return Err(unsafe_archive(f"unsafe archive link target: {quoted(linkname)}"))
  }
  if escapes(name, linkname) {
    return Err(unsafe_archive(f"archive link escapes the root: {quoted(linkname)}"))
  }
  Ok(linkname)
}

pure file_mode(mode: Int) -> Int {
  let bits = mode.bit_and(0o777)
  if bits == 0 { 0o644 } else { bits }
}

# Python names a zip member by its `S_IFMT` bits and a tar member by its type byte.
pure unsupported_type(source: Source, kind: archive.EntryKind) -> Str {
  let zipped = source.format == .Zip
  match kind {
    archive.EntryKind.CharDevice => if zipped { "'0o20000'" } else { "b'3'" }
    archive.EntryKind.BlockDevice => if zipped { "'0o60000'" } else { "b'4'" }
    archive.EntryKind.Fifo => if zipped { "'0o10000'" } else { "b'6'" }
    else => if zipped { "'0o140000'" } else { "b'?'" }
  }
}

# Listing is lazy, so a damaged archive fails while its entries are collected.
proc entries_of(source: Source, limits: Limits) -> Result[List[ArchiveEntry], Error] {
  let entries = archive.list(source.path, source.format, compression: source.wrapper, max_output: limits.output,
                             max_entries: limits.members)? |> collect()
  Ok(entries)
}

proc member_text(source: Source, name: Path) -> Result[Str, Error] {
  match name.bytes().utf8() {
    Ok(text) => Ok(text)
    Err(_) => Err(unsafe_archive(f"{source.label}: member name is not UTF-8: {quoted(name.display())}"))
  }
}

# The native reader and tarfile disagree on where the next header starts after such a member.
proc bare_header(source: Source, size: Int, name: Str) -> Result[Unit, Error] {
  if source.format == .Tar and size != 0 {
    return Err(unsafe_archive(f"{source.label}: a header that is not a file carries data: {quoted(name)}"))
  }
  Ok()
}

proc read_members(source: Source, limits: Limits) -> Result[List[Member], Error] {
  let listed = match entries_of(source, limits) {
    Ok(entries) => entries
    Err(failure) => { return Err(unreadable(source, failure.message)) }
  }
  var members: List[Member] = []
  for entry in listed {
    let raw = member_text(source, entry.path)?
    let name = normalize(raw)?
    let mode = entry.mode ?? 0
    let link = if let target = entry.link_name { member_text(source, target)? } else { "" }
    let size = entry.size ?? 0
    let member = match entry.kind {
      archive.EntryKind.File => Member(name:, kind: File, size:, mode: file_mode(mode))
      archive.EntryKind.Directory => {
        bare_header(source, size, raw)?
        Member(name:, kind: Directory, size: 0, mode: 0)
      }
      archive.EntryKind.Symlink => {
        bare_header(source, size, raw)?
        Member(name:, kind: Symlink(symlink_target(name, link)?), size: 0, mode: 0)
      }
      archive.EntryKind.Hardlink => {
        bare_header(source, size, raw)?
        Member(name:, kind: Hardlink(normalize(link)?), size: 0, mode: 0)
      }
      else => {
        return Err(unsafe_archive(
          f"{source.label}: unsupported member type {unsupported_type(source, entry.kind)} in {quoted(raw)}"))
      }
    }
    members += [member]
  }
  Ok(members)
}

pure below_link(name: Str, links: Set[Str]) -> Bool {
  let parts = name.split("/")
  for depth in range(1, parts.len()) {
    if parts[0..depth].join(separator: "/") in links { return true }
  }
  false
}

# The archive's own link structure, checked before anything is written so a refusal
# leaves the destination untouched.
proc check_links(source: Source, members: List[Member]) -> Result[Unit, Error] {
  var links: Set[Str] = set.empty()
  var files: Set[Str] = set.empty()
  for member in members {
    if below_link(member.name, links) or (member.kind == Directory and member.name in links) {
      return Err(unsafe_archive(f"{source.label}: member is written through a symlink: {quoted(member.name)}"))
    }
    match member.kind {
      Directory => {}
      Symlink(_) => {
        links = links.add(member.name)
        files = files.remove(member.name)
      }
      Hardlink(link) => {
        if below_link(link, links) or link in links or !(link in files) {
          return Err(unsafe_archive(
            f"{source.label}: hardlink {quoted(member.name)} names no earlier file: {quoted(link)}"))
        }
        files = files.add(member.name)
      }
      File => { files = files.add(member.name) }
    }
  }
  Ok()
}

pure last_indexes(members: List[Member]) -> Map[Int] {
  var last: Map[Int] = {}
  for index in range(members.len()) {
    last = last.set(members[index].name, index)
  }
  last
}

# The staging tree keeps only the last bytes unpacked under a name, so an archive that would
# observe an earlier file's bytes is refused before anything is written.
proc check_repeats(source: Source, members: List[Member]) -> Result[Unit, Error] {
  let last = last_indexes(members)
  var directories: Set[Str] = set.empty()
  var others: Set[Str] = set.empty()
  var links: Set[Str] = set.empty()
  var stale: Set[Str] = set.empty()
  for index in range(members.len()) {
    let member = members[index]
    let directory = member.kind == Directory
    if (directory and member.name in others) or (!directory and member.name in directories) {
      return Err(unsafe_archive(
        f"{source.label}: a member is both a directory and not: {quoted(member.name)}"))
    }
    if directory {
      directories = directories.add(member.name)
    } else {
      others = others.add(member.name)
    }
    var superseded = false
    var observed = false
    match member.kind {
      File => {
        superseded = last.get(member.name)? != index
        observed = superseded and member.name in links
      }
      Hardlink(link) => {
        # The native extractor removes the name before it links to it, and fails.
        if link == member.name {
          return Err(unsafe_archive(f"{source.label}: a hardlink names itself: {quoted(member.name)}"))
        }
        observed = link in stale
      }
      Symlink(_) => { links = links.add(member.name) }
      Directory => {}
    }
    if observed {
      return Err(unsafe_archive(
        f"{source.label}: a replaced member is read before its replacement: {quoted(member.name)}"))
    }
    stale = if superseded { stale.add(member.name) } else { stale.remove(member.name) }
  }
  Ok()
}

type Reached = {location: Path, followed: Int}

error Resolution = Cycle

# Resolve like Python's `realpath` with missing names allowed: they are kept as written. No
# more links are followed than the kernel would follow, however they nest.
proc resolve_loose(start: Path, parts: List[Str], followed: Int,
                   expanding: Set[Str] = set.empty()) -> Result[Reached, Error] {
  var current = start
  var count = followed
  for part in parts {
    if part == "" or part == "." { continue }
    if part == ".." {
      current = current.parent()
      continue
    }
    let candidate = fp"{current}/{part}"
    let linked = match candidate.is_symlink() {
      Ok(flag) => flag
      # Nothing can be followed below a missing name or a file. Any other failure could hide
      # a link, so it is not resolved.
      Err(failure) if failure.errno == 2 or failure.errno == 20 => false
      Err(failure) => { return Err(failure) }
    }
    if !linked {
      current = candidate
      continue
    }
    let key = candidate.display()
    if key in expanding {
      return Err(Resolution.Cycle("path has cyclic links"))
    }
    if count >= 40 {
      return Err(unsafe_archive("path follows too many links"))
    }
    let link = candidate.readlink()?
    let target = match link.bytes().utf8() {
      Ok(text) => text
      Err(_) => { return Err(unsafe_archive("path holds a link whose target is not UTF-8")) }
    }
    let from = if target.starts_with("/") { p"/" } else { current }
    let reached = resolve_loose(from, target.split("/"), count + 1, expanding.add(key))?
    current = reached.location
    count = reached.followed
  }
  Ok(Reached(location: current, followed: count))
}

proc resolved(location: Path) -> Result[Path, Error] {
  let absolute = path.absolute(location)?
  match absolute.bytes().utf8() {
    Ok(text) => Ok((resolve_loose(p"/", text.split("/"), 0)?).location)
    Err(_) => Err(unsafe_archive("path is not UTF-8"))
  }
}

# A link's own path can pass the system limit although its directory's does not, so it is
# removed relative to an open directory, reached a few components at a time.
proc remove_below(directory: FsRoot, parts: List[Str]) -> Result[Unit, Error] {
  if parts.len() == 1 {
    return directory.remove(Path(parts[0]).require(RelPath)?)
  }
  var taken = 1
  var length = parts[0].byte_len()
  # 700 bytes stays under the shortest system limit, 1024 on macOS.
  while taken < parts.len() - 1 and length + parts[taken].byte_len() < 700 {
    length += parts[taken].byte_len() + 1
    taken += 1
  }
  let child = directory.open_root(Path(parts[0..taken].join(separator: "/")).require(RelPath)?)?
  defer { child.close()? }
  remove_below(child, parts[taken..parts.len()])
}

proc remove_long(root: Path, name: Str) -> Result[Unit, Error] {
  let top = fs.open_root(root)?
  defer { top.close()? }
  remove_below(top, name.split("/"))
}

proc leads_inside(root: Path, location: Path) -> Bool {
  match resolved(location) {
    Ok(found) => found.starts_with(root)
    # Nothing can follow a cycle anywhere.
    Err(Resolution.Cycle) => true
    Err(_) => false
  }
}

# The symlinks already in `root` that do not lead outside it.
proc contained_links(root: Path) -> Result[List[Path], Error] {
  return Ok([]) unless root.exists()?
  let found = fs.walk(root, gitignore: false, hidden: true)? |> collect()
  Ok([entry.path for entry in found if entry.kind == "symlink" and leads_inside(root, entry.path)])
}

# Unlink every created symlink that does not resolve beneath `root`, or all of them when they
# make one of `existing` lead outside, and say why. `created` holds real locations, so removing
# one cannot reach outside. `replaced` maps those that were symlinks before to their old targets.
proc remove_escaping(root: Path, created: Set[Str], existing: List[Path], replaced: Map[Path]) -> Result[Str?, Error] {
  let links = created.to_list() |> sort |> collect()
  let prefix = root.display().byte_len() + 1
  var escaped: Str? = null
  var kept = links
  while true {
    # Judge them all first: removing one changes where another leads, so judge the rest again.
    let escaping = [location for location in kept if !leads_inside(root, Path(location))]
    break when escaping.is_empty()
    escaped = escaped ?? escaping[0]
    remove_links(root, [location.byte_slice(prefix) for location in escaping])?
    kept = [location for location in kept if location not in escaping]
  }
  for location in existing {
    if location.display() in created or !(location.is_symlink() ?? true) or leads_inside(root, location) { continue }
    remove_links(root, [link.byte_slice(prefix) for link in links])?
    for link in replaced {
      if !(Path(link.key).is_symlink() ?? false) { fs.symlink(link.value, Path(link.key))? }
    }
    return Ok(f"archive link leads an existing link out of the root: {quoted(location.display().byte_slice(prefix))}") when escaped == null
    break
  }
  guard let first = escaped else { return Ok(null) }
  Ok(f"archive link escapes the root through another link: {quoted(first.byte_slice(prefix))}")
}

proc remove_links(root: Path, names: List[Str]) -> Result[Unit, Error] {
  # Try every removal before reporting the first that failed.
  var failed: Error? = null
  for name in names {
    # Opening directories needs more permission than removing by path, so it is the fallback.
    if let Err(_) = fp"{root}/{name}".remove(missing_ok: true) {
      if let Err(failure) = remove_long(root, name) { failed = failed ?? failure }
    }
  }
  if let failure = failed { return Err(failure) }
  Ok()
}

proc exists_following(location: Path, kind: Str) -> Bool {
  match fs.stat(location, follow_symlinks: true) {
    Ok(info) => info.kind == kind
    Err(_) => false
  }
}

proc write_member(source: Source, staging: Path, destination: Path, root: Path, links: Set[Str],
                  member: Member, final: Bool) -> Result[Unit, Error] {
  let target = fp"{destination}/{member.name}"
  let is_link = match member.kind {
    Symlink(_) => true
    else => false
  }
  let replaces_link = !is_link and (target.is_symlink() ?? false)
  let contained = match resolved(target.parent()) {
    Ok(parent) => parent.starts_with(root) and
      (!replaces_link or (resolved(target) ?? p"/").starts_with(root))
    Err(_) => false
  }
  if !contained {
    return Err(unsafe_archive(f"{source.label}: member path escapes the root: {quoted(member.name)}"))
  }
  let directory_over_link = member.kind == Directory and member.name in links
  if below_link(member.name, links) or directory_over_link {
    return Err(unsafe_archive(f"{source.label}: member is written through a symlink: {quoted(member.name)}"))
  }
  if member.kind == Directory {
    target.mkdir(parents: true)?
    return Ok()
  }
  target.parent().mkdir(parents: true)?
  match member.kind {
    Symlink(linkname) => {
      if (target.is_symlink() ?? false) or (target.exists() ?? false) {
        target.unlink()?
      }
      fs.symlink(Path(linkname), target)?
    }
    Hardlink(link) => {
      let origin = fp"{destination}/{link}"
      if below_link(link, links) or (origin.is_symlink() ?? false) or !exists_following(origin, "file")
         or !(resolved(origin) ?? p"/").starts_with(root) {
        return Err(unsafe_archive(
          f"{source.label}: hardlink {quoted(member.name)} names no earlier file: {quoted(link)}"))
      }
      let real = resolved(target)?
      if resolved(origin)? != real {
        origin.copy(to: real, overwrite: true)?
      }
      real.chmod(fs.stat(origin, follow_symlinks: true)?.mode.bit_and(0o777))?
    }
    else => {
      if !final {
        # A later member replaces this one and check_repeats refused any archive that reads it
        # first. Its staged node may share an inode with another name, so it is left alone.
        if resolved(target)? != fp"{root}/{member.name}" {
          return Err(unsafe_archive(
            f"{source.label}: a replaced member would be written through a link: {quoted(member.name)}"))
        }
        return Ok()
      }
      let staged = fp"{staging}/{member.name}"
      if (staged.is_symlink() ?? false) or !exists_following(staged, "file") {
        return Err(unsafe_archive(f"{source.label}: member was not unpacked: {quoted(member.name)}"))
      }
      let real = resolved(target)?
      staged.chmod(member.mode.bit_or(0o400))?
      if !(real.exists() ?? false) {
        match staged.rename(to: real) {
          Ok(_) => {}
          # A destination that is a mount point is on another file system than the staging tree.
          Err(failure) if failure.errno == 18 => { staged.copy(to: real)? }
          Err(failure) => { return Err(failure) }
        }
      } else {
        staged.copy(to: real, overwrite: true)?
      }
      real.chmod(member.mode)?
    }
  }
  Ok()
}

proc replay(source: Source, staging: Path, destination: Path, members: List[Member]) -> Result[Unit, Error] {
  let root = resolved(destination)?
  let last = last_indexes(members)
  var links: Set[Str] = set.empty()
  var created: Set[Str] = set.empty()
  let linked = [member for member in members if member.kind is Symlink(_)].len() > 0
  let existing = if linked { contained_links(root)? } else { [] }
  var replaced: Map[Path] = {}
  var judged = false
  errdefer {
    # A second pass would take a link that was put back for one from the archive.
    if !judged {
      let _ = remove_escaping(root, created, existing, replaced)?
    }
  }
  for index in range(members.len()) {
    let member = members[index]
    let target = fp"{destination}/{member.name}"
    # Resolved before writing: a new link can change where its own parent leads.
    let parent = resolved(target.parent())
    if member.kind is Symlink(_) and (target.is_symlink() ?? false) {
      let location = fp"{parent?}/{target.name()}".display()
      if location not in created and location not in replaced {
        replaced = replaced.set(location, target.readlink()?)
      }
    }
    write_member(source, staging, destination, root, links, member, last.get(member.name)? == index)?
    match member.kind {
      Symlink(_) => {
        let directory = parent?
        links = links.add(member.name)
        created = created.add(fp"{directory}/{target.name()}".display())
      }
      else => {}
    }
  }
  judged = true
  if let reason = remove_escaping(root, created, existing, replaced)? {
    return Err(unsafe_archive(f"{source.label}: {reason}"))
  }
  Ok()
}

# A directory mode in the archive must not hide what was unpacked beneath it, or stop the
# staging tree from being removed.
proc unlock(directory: Path) -> Result[Unit, Error] {
  directory.chmod(0o700)?
  for child in fs.children(directory)? {
    if child.kind == "dir" { unlock(child.path)? }
  }
  Ok()
}

# Unlock whatever can be reached: a directory whose path is too long keeps its mode, and the
# removal that follows reports it.
proc loosen(directory: Path) -> Result[Unit, Error] {
  let _ = directory.chmod(0o700)
  if let Ok(children) = fs.children(directory) {
    for child in children {
      if child.kind == "dir" { loosen(child.path)? }
    }
  }
  Ok()
}

proc discard(staging: Path) -> Result[Unit, Error] {
  if !staging.exists()? { return Ok() }
  # Unlocking walks full paths, which a deep member can push past the system limit, so it
  # runs only when the plain removal cannot.
  match staging.remove(missing_ok: true) {
    Ok(_) => Ok()
    Err(_) => {
      loosen(staging)?
      staging.remove(missing_ok: true)
    }
  }
}

## Extract a tar (uncompressed, gzip, xz, bzip2 or zstd) or zip archive into `destination`.
##
## Every member is read and validated before anything is written; `accept` then sees the whole
## list and refuses the archive by returning an error, which propagates unchanged. A failure
## while writing can leave a partial tree; extract into a staging directory the caller discards
## on error.
##
## The archive is read more than once, so it must not change during the call. Files are first
## unpacked beside `destination`, whose parent therefore has to be writable. A hardlink must
## name an earlier member of the archive, not a file that was already in `destination`. An archive over
## `limits` is refused before anything is written.
export proc extract(location: Path, destination: Path, accept: Accept = accept_all,
                    limits: Limits = NO_LIMITS) -> Result[Unit, Error] {
  let source = identify(location)?
  let members = read_members(source, limits)?
  accept(members)?
  check_links(source, members)?
  check_repeats(source, members)?
  let nonce = hash.sha256(random.bytes(32)?).hex()[0..16]
  let absolute = path.absolute(destination)?
  absolute.parent().mkdir(parents: true)?
  let staging = fp"{absolute.parent()}/.extract-{nonce}"
  # The extractor publishes a destination that does not exist yet by renaming its whole tree,
  # which works for every directory mode; merging into an existing directory does not.
  defer discard(staging)
  match archive.extract(source.path, staging, source.format, compression: source.wrapper,
                        collision: .Replace, links: .Contained, modes: .Plain, max_output: limits.output,
                        max_entries: limits.members) {
    Ok(_) => {}
    Err(failure) => { return Err(unreadable(source, failure.message)) }
  }
  unlock(staging)?
  replay(source, staging, absolute, members)
}

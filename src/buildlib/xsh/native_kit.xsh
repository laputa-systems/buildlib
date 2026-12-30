##! Acquire the immutable archive for a revision-bound native kit; installed members require independent verification.
use hashing
use locks

## An invalid pin and an unavailable offline archive are distinct failures.
export error NativeKitError = Invalid | Unavailable

## The complete revision, target, profile, toolchain and translator identity.
export type Identity = {
  runtime_revision: Str, target: Str, profile: Str,
  toolchain_envelope: Str, translator_sha256: Str,
}

## The trusted pin binding that identity to an archive and manifest digest.
export type Pin = {
  schema: Int, identity: Identity, archive: locks.Input,
  manifest_sha256: Str,
}

## Verified archive evidence only, not evidence of installed members.
export type ArchiveReceipt = {
  path: Path, identity: Identity, archive_sha256: Str,
  manifest_sha256: Str, acquisition: Str,
}

pure same_identity(left: Identity, right: Identity) -> Bool {
  left.runtime_revision == right.runtime_revision and left.target == right.target and
    left.profile == right.profile and left.toolchain_envelope == right.toolchain_envelope and
    left.translator_sha256 == right.translator_sha256
}

proc validate(pin: Pin, expected: Identity) -> Result[Unit, Error] {
  if pin.schema != 1 or !same_identity(pin.identity, expected) {
    return Err(NativeKitError.Invalid("native kit identity does not match the requested identity"))
  }
  if expected.runtime_revision == "" or expected.target == "" or expected.profile == "" or
    !hashing.is_sha256(expected.toolchain_envelope) or !hashing.is_sha256(expected.translator_sha256) or
    !hashing.is_sha256(pin.manifest_sha256) or !hashing.is_sha256(pin.archive.sha256) {
    return Err(NativeKitError.Invalid("native kit identity or digest is invalid"))
  }
  if pin.archive.role != "native-kit" or pin.archive.target != expected.target or
    pin.archive.version != expected.runtime_revision {
    return Err(NativeKitError.Invalid("native kit archive does not match the requested target and revision"))
  }
  if let size = pin.archive.size {
    if size <= 0 {
      return Err(NativeKitError.Invalid("native kit archive size must be positive"))
    }
  } else {
    return Err(NativeKitError.Invalid("native kit archive requires a pinned size"))
  }
  Ok()
}

## The caller supplies a trusted, validated pin, independently expected identity, and trusted cache directory.
## The manifest digest is pinned metadata here, not an observed member-verification result.
## A hit is reverified. An ensure operation uses Buildlib's verified fetch;
## it may reuse a matching file published concurrently by another caller.
export proc acquire_archive(pin: Pin, expected: Identity, cache: Path, offline: Bool) -> Result[ArchiveReceipt, Error] {
  validate(pin, expected)?
  let destination = fp"{cache}/{pin.archive.sha256}"
  let acquisition = if locks.verify_file(destination, pin.archive) is Ok(_) {
    "hit"
  } else {
    if offline {
      return Err(NativeKitError.Unavailable("no matching native kit archive in the offline cache"))
    }
    let _ = locks.fetch_input(pin.archive, destination)?
    "ensure"
  }
  locks.verify_file(destination, pin.archive)?
  Ok(ArchiveReceipt(path: destination, identity: pin.identity, archive_sha256: pin.archive.sha256,
                    manifest_sha256: pin.manifest_sha256, acquisition:))
}

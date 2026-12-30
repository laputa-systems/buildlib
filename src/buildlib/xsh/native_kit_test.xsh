use locks
use native_kit

const BYTES = "native-kit acquisition fixture\n"
const REVISION = "0123456789abcdef0123456789abcdef01234567"

proc identity() -> native_kit.Identity {
  let envelope = hash.sha256(bytes.from_text("envelope")).hex()
  let translator = hash.sha256(bytes.from_text("translator")).hex()
  native_kit.Identity(runtime_revision: REVISION, target: "x86_64-unknown-linux-musl",
                      profile: "verification", toolchain_envelope: envelope,
                      translator_sha256: translator)
}

proc pin() -> native_kit.Pin {
  let expected = identity()
  let data = bytes.from_text(BYTES)
  let archive = locks.Input(name: "native-kit-fixture.tar", version: REVISION,
                            sha256: hash.sha256(data).hex(), urls: [],
                            size: data.len(), role: "native-kit", target: expected.target,
                            license: null, purpose: null, extra: {})
  native_kit.Pin(schema: 1, identity: expected, archive:,
                 manifest_sha256: hash.sha256(bytes.from_text("manifest")).hex())
}

test test_verified_archive_offline_hit { |ctx|
  let cache = test.temp_dir(ctx, name: "native-kit-hit")?
  let spec = pin()
  let destination = fp"{cache}/{spec.archive.sha256}"
  destination.write(BYTES)?
  let result = native_kit.acquire_archive(spec, identity(), cache, true)?
  assert result.path == destination
  assert result.acquisition == "hit"
  assert result.archive_sha256 == spec.archive.sha256 and result.manifest_sha256 == spec.manifest_sha256
  assert result.path.read_text()? == BYTES
  assert native_kit.acquire_archive(spec, identity(), cache, true)?.acquisition == "hit"
}

test test_missing_archive_offline_is_unavailable { |ctx|
  let cache = test.temp_dir(ctx, name: "native-kit-offline")?
  let spec = pin()
  assert native_kit.acquire_archive(spec, identity(), cache, true) is Err(native_kit.NativeKitError.Unavailable {message: _})
  assert !fp"{cache}/{spec.archive.sha256}".exists()?
}

test test_archive_identity_mismatch_is_refused { |ctx|
  let cache = test.temp_dir(ctx, name: "native-kit-identity")?
  let spec = pin()
  let other: native_kit.Identity = {...identity(), target: "aarch64-unknown-linux-musl"}
  assert native_kit.acquire_archive(spec, other, cache, true) is Err(native_kit.NativeKitError.Invalid {message: _})
  assert !fp"{cache}/{spec.archive.sha256}".exists()?
}

test test_schema_and_identity_refused_even_with_a_verified_archive { |ctx|
  let cache = test.temp_dir(ctx, name: "native-kit-schema")?
  let spec = pin()
  let destination = fp"{cache}/{spec.archive.sha256}"
  destination.write(BYTES)?
  locks.verify_file(destination, spec.archive)?
  assert native_kit.acquire_archive(spec, identity(), cache, true)?.acquisition == "hit"
  let unsupported: native_kit.Pin = {...spec, schema: 2}
  assert native_kit.acquire_archive(unsupported, identity(), cache, true) is Err(native_kit.NativeKitError.Invalid {message: _})
  # Profile and translator do not participate in the archive role/target/version check.
  let other_profile: native_kit.Identity = {...identity(), profile: "release"}
  let other_translator: native_kit.Identity = {...identity(), translator_sha256: hash.sha256(bytes.from_text("other translator")).hex()}
  for other in [other_profile, other_translator] {
    assert native_kit.acquire_archive(spec, other, cache, true) is Err(native_kit.NativeKitError.Invalid {message: _})
  }
  assert destination.read_text()? == BYTES
}

test test_empty_archive_with_matching_digest_and_size_is_refused { |ctx|
  let cache = test.temp_dir(ctx, name: "native-kit-empty")?
  let spec = pin()
  let data = bytes.from_text("")
  let empty_archive: locks.Input = {...spec.archive, sha256: hash.sha256(data).hex(), size: 0}
  let empty_pin: native_kit.Pin = {...spec, archive: empty_archive}
  let destination = fp"{cache}/{empty_archive.sha256}"
  destination.write(data)?
  # The existing byte verifier really accepts this stored object; the native-kit
  # positive-size requirement must be responsible for the refusal.
  locks.verify_file(destination, empty_archive)?
  assert native_kit.acquire_archive(empty_pin, identity(), cache, true) is Err(native_kit.NativeKitError.Invalid {message: _})
  assert destination.read_text()? == ""
}

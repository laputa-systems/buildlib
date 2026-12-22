use hashing

const RANGE_SHA = "ad4707187ce2c9c3d16909bd20eb1c440fa9d2717bff5b836db2d32f997da4d2"

test test_file_hash_and_size_match_the_entire_binary_payload { |ctx|
  let dir = test.temp_dir(ctx, name: "hashing")?
  let empty = fp"{dir}/empty"
  empty.write(bytes.from_text(""))
  assert hashing.digest_file(empty)? == hashing.FileDigest(
    sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", size: 0)
  assert hashing.sha256_file(empty)? == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
  let all = fp"{dir}/all"
  all.write(bytes.from_ints([index for index in range(256)])?.repeat(8193)?)
  assert hashing.digest_file(all)? == hashing.FileDigest(sha256: RANGE_SHA, size: 2097408)
  assert hashing.sha256_file(all)? == RANGE_SHA
}

test test_sha256_accepts_only_lowercase_hex_digests {
  assert hashing.is_sha256("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef")
  let short = ["a" for _ in range(63)].join(separator: "")
  let long = ["a" for _ in range(65)].join(separator: "")
  assert ! hashing.is_sha256(short)
  assert ! hashing.is_sha256(long)
  assert ! hashing.is_sha256(short + "A")
  assert ! hashing.is_sha256(short + "X")
  assert ! hashing.is_sha256(short + "g")
  assert ! hashing.is_sha256("")
}

test test_digest_of_a_missing_file_fails { |ctx|
  let missing = fp"{test.temp_dir(ctx, name: "missing")?}/absent"
  assert hashing.sha256_file(missing) is Err(_)
  assert hashing.digest_file(missing) is Err(_)
}

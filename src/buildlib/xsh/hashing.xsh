##! SHA-256 helpers for files.

## The lowercase hex SHA-256 and byte size of one file.
export type FileDigest = {sha256: Str, size: Int}

## Return the lowercase hex SHA-256 of a file.
export proc sha256_file(source: Path) -> Result[Str, Error] {
  Ok(hash.digest_file(source, "sha256")?.hex())
}

## Return the lowercase hex SHA-256 and byte size of a file, reading it in bounded chunks.
export proc digest_file(source: Path) -> Result[FileDigest, Error] {
  let sha256 = sha256_file(source)?
  Ok(FileDigest(sha256:, size: fs.stat(source, follow_symlinks: true)?.size))
}

## True for a 64-character lowercase hexadecimal string.
export pure is_sha256(value: Str) -> Bool {
  value.byte_len() == 64 and rx"^[0-9a-f]+$".matches(value)
}

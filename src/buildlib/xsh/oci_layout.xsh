##! Write a deterministic single-layer OCI image layout from an uncompressed root tar.

use hashing

## OCI manifest identity and exported layout archive identity.
export type Image = {manifest: hashing.FileDigest, layout: hashing.FileDigest}

proc blob(directory: Path, text: Str) -> Result[hashing.FileDigest, Error] {
  let digest = hash.sha256(bytes.from_text(text)).hex()
  let file = directory / digest
  file.write(text, mode: 0o644)?
  Ok(hashing.FileDigest(sha256: digest, size: fs.stat(file)?.size))
}

## Package the exact tar as an OCI layer, retaining its uncompressed digest as the diff ID.
export proc write(layer: Path, output: Path, machine: Str) -> Result[Image, Error] {
  let architecture = if machine == "x86_64" { "amd64" } else if machine == "aarch64" { "arm64" } else {
    fail f"unsupported OCI machine {machine}"
  }
  let stage = fs.tempdir_in(path.absolute(output)?.parent())?
  defer { stage.close()? }
  let root = stage.host_path()?
  root.chmod(0o755)?
  let blobs = root / "blobs/sha256"
  blobs.mkdir()?
  (root / "blobs").chmod(0o755)?
  blobs.chmod(0o755)?
  let layer_digest = hashing.digest_file(layer)?
  let _ = fs.copy_file(layer, blobs / layer_digest.sha256, overwrite: false)?
  (blobs / layer_digest.sha256).chmod(0o644)?
  let config: Map[Any] = {
    architecture: architecture,
    config: {Cmd: ["/bin/sh"], Env: ["PATH=/usr/bin"], WorkingDir: "/workspace"},
    created: "1970-01-01T00:00:00Z",
    os: "linux",
    rootfs: {diff_ids: [f"sha256:{layer_digest.sha256}"], type: "layers"},
  }
  let config_digest = blob(blobs, json.encode(config)?)?
  let manifest: Map[Any] = {
    config: {digest: f"sha256:{config_digest.sha256}", mediaType: "application/vnd.oci.image.config.v1+json", size: config_digest.size},
    layers: [{digest: f"sha256:{layer_digest.sha256}", mediaType: "application/vnd.oci.image.layer.v1.tar", size: layer_digest.size}],
    mediaType: "application/vnd.oci.image.manifest.v1+json",
    schemaVersion: 2,
  }
  let manifest_digest = blob(blobs, json.encode(manifest)?)?
  let index: Map[Any] = {
    manifests: [{digest: f"sha256:{manifest_digest.sha256}", mediaType: "application/vnd.oci.image.manifest.v1+json",
      platform: {architecture: architecture, os: "linux"}, size: manifest_digest.size}],
    schemaVersion: 2,
  }
  (root / "index.json").write(json.encode(index)?, mode: 0o644)?
  (root / "oci-layout").write("{\"imageLayoutVersion\":\"1.0.0\"}", mode: 0o644)?
  archive.create(dest: output, root:, entries: [p"blobs", p"index.json", p"oci-layout"], format: .Tar, compression: .Plain)?
  output.chmod(0o644)?
  Ok(Image(manifest: manifest_digest, layout: hashing.digest_file(output)?))
}

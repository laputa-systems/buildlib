##! Deterministic OCI descriptors and layer identity.

use oci_layout

test writes_a_single_reproducible_layer { |ctx|
  let dir = test.temp_dir(ctx, name: "oci")?
  let source = dir / "source"
  source.mkdir()?
  (source / "file").write("content\n", mode: 0o644)?
  let layer = dir / "root.tar"
  archive.create(dest: layer, root: source, entries: [p"file"], format: .Tar, compression: .Plain)?
  for {machine, arch} in [{machine: "x86_64", arch: "amd64"}, {machine: "aarch64", arch: "arm64"}] {
    let first = dir / f"{machine}-a.tar"
    let second = dir / f"{machine}-b.tar"
    let image = oci_layout.write(layer, first, machine)?
    let repeated = oci_layout.write(layer, second, machine)?
    assert image == repeated
    assert first.read_bytes()? == second.read_bytes()?
    assert hash.sha256(first)?.hex() == image.layout.sha256
    let unpacked = dir / machine
    archive.extract(first, unpacked, .Tar, compression: .Plain)?
    assert (unpacked / "oci-layout").read_text()? == "{\"imageLayoutVersion\":\"1.0.0\"}"
    let index = json.decode((unpacked / "index.json").read_text()?)?.require(Map[Any])?
    let descriptors = index.get("manifests")?.require(List[Any])?
    assert descriptors.len() == 1
    let descriptor = descriptors[0].require(Map[Any])?
    assert descriptor.get("digest")? == f"sha256:{image.manifest.sha256}"
    assert descriptor.get("size")? == image.manifest.size
    assert descriptor.get("platform")?.require(Map[Any])?.get("architecture")? == arch
    let manifest_file = unpacked / "blobs/sha256" / image.manifest.sha256
    assert hash.sha256(manifest_file)?.hex() == image.manifest.sha256
    let manifest = json.decode(manifest_file.read_text()?)?.require(Map[Any])?
    let layers = manifest.get("layers")?.require(List[Any])?
    assert layers.len() == 1
    let layer_descriptor = layers[0].require(Map[Any])?
    let layer_sha = hash.sha256(layer)?.hex()
    assert layer_descriptor.get("digest")? == f"sha256:{layer_sha}"
    assert (unpacked / "blobs/sha256" / layer_sha).read_bytes()? == layer.read_bytes()?
    let config_descriptor = manifest.get("config")?.require(Map[Any])?
    let config_name = config_descriptor.get("digest")?.require(Str)?.replace("sha256:", with: "")
    let config_file = unpacked / "blobs/sha256" / config_name
    assert hash.sha256(config_file)?.hex() == config_name
    let config = json.decode(config_file.read_text()?)?.require(Map[Any])?
    assert config.get("created")? == "1970-01-01T00:00:00Z"
    assert config.get("architecture")? == arch
    let runtime = config.get("config")?.require(Map[Any])?
    assert runtime.get("Cmd")?.require(List[Any])?[0] == "/bin/sh"
    assert runtime.get("Env")?.require(List[Any])?[0] == "PATH=/usr/bin"
    assert runtime.get("WorkingDir")? == "/workspace"
    assert !("Entrypoint" in runtime)
    assert config.get("rootfs")?.require(Map[Any])?.get("diff_ids")?.require(List[Any])?[0] == f"sha256:{layer_sha}"
  }
  assert oci_layout.write(layer, dir / "wrong.tar", "other") is Err(_)
  assert !(dir / "wrong.tar").exists()?
}

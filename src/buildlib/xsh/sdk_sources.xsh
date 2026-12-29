##! Pinned closure shipped in the module-only Buildlib archive.

## Buildlib sources lock for supported native SDK targets.
export const LOCK = r"""
{
  "schema_version": 1,
  "inputs": [
    {
      "role": "sdk",
      "name": "laputa-sdk-x86_64-linux-musl.tar.gz",
      "size": 2749330,
      "sha256": "bce6a2831c926360ecc8cdde7bc216930207d863c0a2989918ec25a2acc7ab9f",
      "target": "x86_64-unknown-linux-musl",
      "version": "sdk-x86_64-linux-musl-64cb803d",
      "url": "https://github.com/laputa-systems/laputa/releases/download/sdk-x86_64-linux-musl-64cb803d/laputa-sdk-x86_64-linux-musl.tar.gz"
    },
    {
      "role": "loader",
      "name": "laputa-loader-x86_64-linux-musl.tar.gz",
      "size": 486932,
      "sha256": "02ba6c068e11c9b152026c7927ef0641dee0eb1320a3eb1d5bf6913d0ff9ebd8",
      "loader_sha256": "cd97123d7ef859a60f4587042965d6f11008769809f174d359081593c661328a",
      "target": "x86_64-unknown-linux-musl",
      "version": "sdk-x86_64-linux-musl-64cb803d",
      "url": "https://github.com/laputa-systems/laputa/releases/download/sdk-x86_64-linux-musl-64cb803d/laputa-loader-x86_64-linux-musl.tar.gz"
    },
    {
      "role": "llvm",
      "name": "clang+llvm-23.1.5-x86_64-linux-musl.tar.xz",
      "size": 100671508,
      "sha256": "c43f18f143cc17f49814b6c5dda8a1122d17b6bcdff9848b6f77e97b33026dfe",
      "target": "x86_64-unknown-linux-musl",
      "version": "llvm-musl-23.1.5-dc0d9b9",
      "url": "https://github.com/laputa-systems/llvm-prebuilt-musl/releases/download/llvm-musl-23.1.5-dc0d9b9/clang%2Bllvm-23.1.5-x86_64-linux-musl.tar.xz"
    },
    {
      "role": "sdk",
      "name": "laputa-sdk-aarch64-linux-musl.tar.gz",
      "size": 2702055,
      "sha256": "b3afab09401e6303f612a7e71b9040355adee7b1c54666b5f27618d8b930471c",
      "target": "aarch64-unknown-linux-musl",
      "version": "sdk-aarch64-linux-musl-64cb803d",
      "url": "https://github.com/laputa-systems/laputa/releases/download/sdk-aarch64-linux-musl-64cb803d/laputa-sdk-aarch64-linux-musl.tar.gz"
    },
    {
      "role": "loader",
      "name": "laputa-loader-aarch64-linux-musl.tar.gz",
      "size": 489034,
      "sha256": "33d81ac414e7f00b79ebd6d1ce12a97ede66dc7285c62a1ef47cd2699767f312",
      "loader_sha256": "570b402503893c466b1fa2a99f7f4a334f1683d9c569b543c1dd204efdaf1caf",
      "target": "aarch64-unknown-linux-musl",
      "version": "sdk-aarch64-linux-musl-64cb803d",
      "url": "https://github.com/laputa-systems/laputa/releases/download/sdk-aarch64-linux-musl-64cb803d/laputa-loader-aarch64-linux-musl.tar.gz"
    },
    {
      "role": "llvm",
      "name": "clang+llvm-23.1.5-aarch64-linux-musl.tar.xz",
      "size": 93784384,
      "sha256": "fe0a382993c36a04a505157b59503a7294db97e2ac9923e5630f8b393b78f118",
      "target": "aarch64-unknown-linux-musl",
      "version": "llvm-musl-23.1.5-dc0d9b9",
      "url": "https://github.com/laputa-systems/llvm-prebuilt-musl/releases/download/llvm-musl-23.1.5-dc0d9b9/clang%2Bllvm-23.1.5-aarch64-linux-musl.tar.xz"
    }
  ]
}
"""

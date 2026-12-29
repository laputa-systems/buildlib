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
    }
  ]
}
"""

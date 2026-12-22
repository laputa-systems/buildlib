##! The target triples the build repositories release, and the strings each one maps to.

## The container, package, loader and ELF strings of one Linux target.
export type LinuxDetails = {docker_platform: Str, alpine_arch: Str, musl_loader: Str, elf_machine: Int}

## A target's operating system family, carrying the details only that family has.
export enum Platform { MacOS, LinuxMusl(LinuxDetails) }

## One released target. `machine` is the spelling `uname -m` reports on that target.
export type Target = {triple: Str, machine: Str, os: Str, platform: Platform}

## No target description exists for this triple or machine.
export error TargetError = Unsupported

## Every supported triple in sorted order.
export const TRIPLES = ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"]

## Describe every supported target, in `TRIPLES` order.
export pure all() -> List[Target] {
  [
    Target(triple: "aarch64-apple-darwin", machine: "arm64", os: "darwin", platform: MacOS),
    Target(triple: "aarch64-unknown-linux-musl", machine: "aarch64", os: "linux", platform: LinuxMusl(LinuxDetails(
      docker_platform: "linux/arm64", alpine_arch: "aarch64", musl_loader: "/lib/ld-musl-aarch64.so.1", elf_machine: 183))),
    Target(triple: "x86_64-unknown-linux-musl", machine: "x86_64", os: "linux", platform: LinuxMusl(LinuxDetails(
      docker_platform: "linux/amd64", alpine_arch: "x86_64", musl_loader: "/lib/ld-musl-x86_64.so.1", elf_machine: 62))),
  ]
}

## The family name a manifest or report uses.
export pure family(target: Target) -> Str {
  match target.platform {
    MacOS => "macos"
    LinuxMusl(_) => "linux-musl"
  }
}

## The object format of the executables a target runs.
export pure executable_format(target: Target) -> Str {
  match target.platform {
    MacOS => "mach-o"
    LinuxMusl(_) => "elf"
  }
}

## The Linux strings of a target, or null on macOS.
export pure linux_details(target: Target) -> LinuxDetails? {
  match target.platform {
    MacOS => null
    LinuxMusl(details) => details
  }
}

pure listed_triples() -> Str {
  "[" + [f"'{triple}'" for triple in TRIPLES].join(separator: ", ") + "]"
}

## Render a value the way Python's `repr` renders a string.
export pure quoted(value: Str) -> Str {
  let quote = if "'" in value and !("\"" in value) { "\"" } else { "'" }
  let digits = "0123456789abcdef"
  let escaped = collect {
    for ch in value {
      let n = ch.ord() ?? 0
      yield match ch {
        "\n" => "\\n"
        "\r" => "\\r"
        "\t" => "\\t"
        "\\" => "\\\\"
        else => if ch == quote {
          "\\" + ch
        } else if n < 32 or (n >= 127 and n <= 160) or n == 173 {
          "\\x" + digits[n / 16..n / 16 + 1] + digits[n % 16..n % 16 + 1]
        } else { ch }
      }
    }
  }
  quote + escaped.join(separator: "") + quote
}

## Return the description of a supported triple.
export proc target_for_triple(triple: Str) -> Result[Target, Error] {
  for target in all() {
    return Ok(target) when target.triple == triple
  }
  Err(TargetError.Unsupported(f"target not supported: {quoted(triple)} (supported: {listed_triples()})"))
}

pure architecture(machine: Str) -> Str {
  match machine.lower() {
    "amd64" => "x86_64"
    "arm64" => "aarch64"
    else => machine.lower()
  }
}

## Return the target matching the given `uname` system and machine names.
export proc target_for_host(sysname: Str, machine: Str) -> Result[Target, Error] {
  for target in all() {
    return Ok(target) when target.os == sysname.lower() and architecture(target.machine) == architecture(machine)
  }
  Err(TargetError.Unsupported(f"no target for host {sysname} {machine}; supported: {listed_triples()}"))
}

## Return the target matching this host.
export proc native_target() -> Result[Target, Error] {
  let host = system.uname()?
  target_for_host(host.sysname, host.machine)
}

##! Linux qualification of the locked Zig, bundled Darwin headers, and rust-lld link.
use darwin_cc
use darwin_sdk
use macho_file

cli main(lock: Path, cache: Path, sysroot: Path, rustc: Path, lld: Path) {
  tempdir dir {
    let sdk = dir / "sdk"
    let _ = darwin_sdk.write(sdk, [])?
    let fake = dir / "fake"
    fake.mkdir()?
    let marker = dir / "xcrun-used"
    let xcrun = fake / "xcrun"
    xcrun.write("#!/bin/sh\n: > \"$FAKE_XCRUN_MARKER\"\nexit 91\n")?
    xcrun.chmod(0o755)?
    let control = env ({FAKE_XCRUN_MARKER: marker.display()}) { run.status $xcrun }?
    fail "xcrun control did not execute" unless control.shell_code()? == 91 and marker.exists()?
    marker.unlink()?
    let source = dir / "probe.c"
    source.write("#include <stdio.h>\n#include <pthread.h>\n#include <sys/event.h>\nint c_probe(void) { return (int)sizeof(struct kevent) + (int)sizeof(FILE *) + (pthread_self() != 0); }\n")?
    let cpp = dir / "probe.cpp"
    cpp.write("#include <stdio.h>\n#include <pthread.h>\n#include <sys/event.h>\nint cpp_probe() { return sizeof(struct kevent); }\n")?
    let rust = dir / "probe.rs"
    rust.write("#![no_std]\n#![no_main]\nuse core::panic::PanicInfo;\nunsafe extern \"C\" { fn c_probe() -> i32; }\n#[unsafe(no_mangle)] pub extern \"C\" fn main() -> i32 { unsafe { c_probe() } }\n#[panic_handler] fn panic(_: &PanicInfo) -> ! { loop {} }\n")?
    let object = dir / "probe.o"
    let archive = dir / "libprobe.a"
    let output = dir / "probe"
    var settings = darwin_cc.environment(lock, cache, sdk)?
    settings["PATH"] = f"{fake}:{env.get_or("PATH", "")?}"
    settings["FAKE_XCRUN_MARKER"] = marker.display()
    settings["ZIG_GLOBAL_CACHE_DIR"] = (dir / "zig-cache").display()
    settings["ZIG_LOCAL_CACHE_DIR"] = (dir / "zig-local").display()
    let cc = settings.get("CC_aarch64_apple_darwin")?.fields()
    let cxx = settings.get("CXX_aarch64_apple_darwin")?.fields()
    let ar = settings.get("AR_aarch64_apple_darwin")?.fields()
    let ranlib = settings.get("RANLIB_aarch64_apple_darwin")?.fields()
    let cc_tool = cc[0]
    let cc_flags = cc[1..]
    let cflags = settings.get("CFLAGS_aarch64_apple_darwin")?.fields()
    let cxx_tool = cxx[0]
    let cxx_flags = cxx[1..]
    let cxxflags = settings.get("CXXFLAGS_aarch64_apple_darwin")?.fields()
    let cpp_object = dir / "probe-cpp.o"
    let ar_tool = ar[0]
    let ar_flags = ar[1..]
    let ranlib_tool = ranlib[0]
    let ranlib_flags = ranlib[1..]
    env (settings) {
      # cc-rs supplies this Clang target before the environment's target flags.
      run $cc_tool @cc_flags --target=arm64-apple-macosx -mmacosx-version-min=11.0 @cflags -c $source -o $object
      run $cxx_tool @cxx_flags --target=arm64-apple-macosx -mmacosx-version-min=11.0 @cxxflags -c $cpp -o $cpp_object
      run $ar_tool @ar_flags crs $archive $object
      run $ranlib_tool @ranlib_flags $archive
      run $rustc --sysroot $sysroot --target aarch64-apple-darwin -C panic=abort -C f"linker={lld}" -C linker-flavor=ld64.lld -C "link-args=-platform_version macos 11.0 11.0" -L f"native={dir}" -l static=probe -l System $rust -o $output
    }?
    fail "Apple xcrun was invoked" if marker.exists()?
    for compiled in [object, cpp_object] {
      let header = macho_file.read_header(compiled)?
      let version = macho_file.build_version(compiled)?
      fail "unexpected compiled object target" unless header.cputype == macho_file.CPU_TYPE_ARM64 and header.filetype == macho_file.MH_OBJECT
      guard let found = version else { fail "compiled object has no build version" }
      fail "unexpected C/C++ deployment floor" unless found.platform == macho_file.PLATFORM_MACOS and found.minos == "11.0"
    }
    let image = macho_file.inspect(output)?
    fail "unexpected Mach-O header, platform, or libraries" unless image.arch == "arm64" and image.kind == "execute" and image.pie and image.platform == "macos" and image.minos == "11.0" and image.sdk == "11.0" and image.dependencies == ["/usr/lib/libSystem.B.dylib"]
    let commands = macho_file.load_commands(output)?
    fail "missing ad-hoc code signature command" unless commands |> any { .cmd == macho_file.LC_CODE_SIGNATURE }
    let imports = macho_file.imports(output)?
    fail "C archive was not linked against libSystem" unless imports |> any { .symbol == "_pthread_self" and .install_name == "/usr/lib/libSystem.B.dylib" }
    print "PASS: arm64 Mach-O, macOS 11.0, libSystem, pthread import and code signature; xcrun control worked and was unused"
  }
}

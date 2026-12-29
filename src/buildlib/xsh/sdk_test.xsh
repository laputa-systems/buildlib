use sdk
use targets

test refuses_corrupt_sdk_before_execution { |ctx|
  let host = targets.native_target()?
  if host.triple == "x86_64-unknown-linux-musl" {
    let dir = test.temp_dir(ctx, name: "sdk-corrupt")?
    let archive = fp"{dir}/corrupt"
    archive.write("not the SDK")?
    let closure = sdk.Closure(sdk: archive, loader: archive, llvm: archive)
    let output = fp"{dir}/program"
    assert sdk.compile_static(closure, p"missing.c", output, []) is Err(sdk.SdkError.Invalid {message: _})
    assert !output.exists()?
  }
}

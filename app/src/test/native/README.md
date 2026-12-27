# Native regression tests

`ScrcpyProtocolTest` exercises the production scrcpy 5.2 reader with consecutive
session, config, key frame and resize packets. It also checks both tunnel modes,
audio, codec IDs, clipboard lengths and malformed input. `VideoTimingTest` covers
frame pacing and buffering.

Run both from the repository root on a host with CMake and GCC or Clang.

```sh
cmake -S app/src/test/native -B Temp/native-host
cmake --build Temp/native-host
cd Temp/native-host && ctest --output-on-failure
```

From the repository root, with the DevEco SDK available (set `DEVECO_SDK_ROOT` to the SDK root):

```powershell
$cmake = Join-Path $env:DEVECO_SDK_ROOT 'default\openharmony\native\build-tools\cmake\bin\cmake.exe'
$toolchain = Join-Path $env:DEVECO_SDK_ROOT 'default\openharmony\native\build\cmake\ohos.toolchain.cmake'
$build = 'Temp/native-ohos'
& $cmake -S app/src/test/native -B $build -G Ninja `
  ("-DCMAKE_TOOLCHAIN_FILE=$toolchain") `
  '-DOHOS_ARCH=arm64-v8a' '-DOHOS_PLATFORM=OHOS' '-DOHOS_STL=c++_static'
& $cmake --build $build
```

If the SDK installation exposes CMake elsewhere, use its bundled `cmake` and
Ninja paths; do not hard-code a machine-specific installation directory. The
successful local run used the SDK-bundled `native/build-tools/cmake/bin/cmake.exe`
and matching `ninja.exe`.

The OHOS build produces aarch64 executables. Run them on a compatible device
that permits standalone native binaries. The expected markers are
`SCRCPY_PROTOCOL_REGRESSION_PASS` and `VIDEO_TIMING_REGRESSION_PASS`.

#!/usr/bin/env bash
set -euo pipefail
# Match rpc_dart_wasm/tool/guest_sdk.json (Flutter 3.47.1). Dart 3.14
# emits exnref, disabled in the pinned V8 DrumBrake interpreter.
curl -fsSL --retry 3 https://storage.googleapis.com/dart-archive/channels/stable/release/3.13.1/sdk/dartsdk-macos-arm64-release.zip -o sdk.zip
echo '367984941d8d14c653789f6f787312e715e5c546f6e9f5d30d86615c692907a9  sdk.zip' | shasum -a 256 -c -
unzip -q sdk.zip
dart-sdk/bin/dart compile wasm ci/guest.dart -o guest.wasm
sed 's/^export //g' guest.mjs > loader.js
cat >> loader.js <<'JS'
;(async () => {
  const module = await compile(moduleBytes);
  const app = await module.instantiate({});
  app.invokeMain();
  return bytes => {
    if (bytes) nativePost(Uint8Array.of(compute(bytes[0])));
    return -1;
  };
})().catch(error => {
  nativePost(String(error) + "\n" + (error.stack || ""));
  throw error;
})
JS
xcrun --sdk iphonesimulator clang++ -std=c++17 -target arm64-apple-ios18.0-simulator \
  -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -Idart-sdk/include ci/probe.cpp -o probe
udid=$(xcrun simctl list devices available -j | jq -er '[.devices[][] | select(.name | startswith("iPhone"))][0].udid')
xcrun simctl bootstatus "$udid" -b
xcrun simctl spawn "$udid" "$PWD/probe" "$PWD/dist/rpc_dart_wasm_v8-ios-simulator-arm64.dylib" "$PWD/guest.wasm" "$PWD/loader.js"

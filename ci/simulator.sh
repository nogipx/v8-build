#!/usr/bin/env bash
set -euo pipefail
curl -fsSL --retry 3 https://storage.googleapis.com/dart-archive/channels/stable/release/3.14.0/sdk/dartsdk-macos-arm64-release.zip -o sdk.zip
echo '84ce7e50f18a724d6a29b33af5c4a16b160e9fb64622e12d575b3c9e3420509b  sdk.zip' | shasum -a 256 -c -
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
xcrun --sdk iphonesimulator clang++ -std=c++17 -target arm64-apple-ios26.0-simulator \
  -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -Idart-sdk/include ci/probe.cpp -o probe
runtime=$(xcrun simctl list runtimes -j | jq -er '[.runtimes[] | select(.isAvailable and (.identifier | contains(".iOS-")) and ((.version | split(".")[0] | tonumber) >= 26))] | sort_by(.version | split(".") | map(tonumber)) | first.identifier')
echo "Testing Dart 3.14.0 on $runtime"
udid=$(xcrun simctl create V8Probe com.apple.CoreSimulator.SimDeviceType.iPhone-16 "$runtime")
trap 'xcrun simctl shutdown "$udid" || true; xcrun simctl delete "$udid"' EXIT
xcrun simctl bootstatus "$udid" -b
xcrun simctl spawn "$udid" "$PWD/probe" "$PWD/dist/rpc_dart_wasm_v8-ios-simulator-arm64.dylib" "$PWD/guest.wasm" "$PWD/loader.js"

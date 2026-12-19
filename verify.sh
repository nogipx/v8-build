#!/usr/bin/env bash
set -euo pipefail
target=$1
case "$target" in
  android-arm64) ext=so ;;
  macos-arm64|macos-x64) ext=dylib ;;
  *) exit 2 ;;
esac
lib="dist/rpc_dart_wasm_v8-$target.$ext"
test -s "dist/NOTICE-$target.txt"
test -s "dist/$target.gn"
symbols=$(mktemp)
trap 'rm -f "$symbols"' EXIT
if [[ $target == android-arm64 ]]; then
  readelf -h "$lib" | grep AArch64
  readelf -W --dyn-syms "$lib" > "$symbols"
  readelf -d "$lib" | grep NEEDED
else
  arch=arm64
  if [[ $target == macos-x64 ]]; then arch=x86_64; fi
  lipo "$lib" -verify_arch "$arch"
  codesign --verify "$lib"
  nm -gU "$lib" > "$symbols"
  otool -L "$lib"
fi
for symbol in start send ack stop; do
  grep "rpc_wasm_v8_$symbol$" "$symbols"
done

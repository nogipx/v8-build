#!/usr/bin/env bash
set -euo pipefail
target=$1
case "$target" in
  android-arm64|linux-x64) ext=so ;;
  windows-x64) ext=dll ;;
  ios-simulator-arm64) ext=dylib; platform=IOSSIMULATOR ;;
  ios-device-arm64) ext=dylib; platform=IOS ;;
  macos-arm64|macos-x64) ext=dylib ;;
  *) exit 2 ;;
esac
lib="dist/rpc_dart_wasm_v8-$target.$ext"
test -s "dist/NOTICE-$target.txt"
test -s "dist/$target.gn"
symbols=$(mktemp)
trap 'rm -f "$symbols"' EXIT
if [[ $target == windows-x64 ]]; then
  vs=$("/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products '*' -property installationPath | tr -d '\r')
  dump=$(find "$(cygpath -u "$vs")/VC/Tools/MSVC" -iname dumpbin.exe | grep -i '/Hostx64/x64/' | sort | tail -1)
  "$dump" -headers "$lib" > "$symbols"
  grep -i '8664 machine' "$symbols"
  "$dump" -exports "$lib" | tr -d '\r' > "$symbols"
elif [[ $ext == so ]]; then
  machine=AArch64
  if [[ $target == linux-x64 ]]; then machine='Advanced Micro Devices X86-64'; fi
  readelf -h "$lib" | grep "$machine"
  readelf -W --dyn-syms "$lib" > "$symbols"
  readelf -d "$lib" | grep NEEDED
else
  arch=arm64
  if [[ $target == macos-x64 ]]; then arch=x86_64; fi
  lipo "$lib" -verify_arch "$arch"
  if [[ $target == ios-* ]]; then
    xcrun vtool -show-build "$lib" | grep -E "platform +$platform$"
    if otool -L "$lib" | grep -E "BrowserEngine(Core|Kit)\.framework"; then
      echo "Unexpected browser engine dependency in jitless build" >&2
      exit 1
    fi
    for flag in v8_jitless v8_enable_webassembly v8_enable_drumbrake v8_drumbrake_bounds_checks; do
      grep -Fx "$flag=true" "dist/$target.gn"
    done
  fi
  codesign --verify "$lib"
  nm -gU "$lib" > "$symbols"
  otool -L "$lib"
fi
for symbol in start send ack stop; do
  grep "rpc_wasm_v8_$symbol$" "$symbols"
done

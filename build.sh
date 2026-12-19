#!/usr/bin/env bash
set -euo pipefail
v8=ac27cdef9f6b34eb0df0842974001cc4fcca4dbc
tools=089bd9e1507f6c3aa468cdbda1ec8b644c1b6a04
dart=fa8c1270c374c1346931583a17c3b7f278d3822d
root=$PWD
dest="$root/dist"
target=$1
case "$target" in
  android-arm64) os=android; ext=so; flags='android_ndk_api_level=26' ;;
  macos-arm64|macos-x64) os=mac; ext=dylib; flags='mac_deployment_target="13.0"' ;;
  *) exit 2 ;;
esac
work=$(mktemp -d)
cd "$work"
checkout() {
  git init -q "$1"
  git -C "$1" remote add origin "$2"
  git -C "$1" fetch -q --depth=1 origin "$3"
  git -C "$1" checkout -q --detach FETCH_HEAD
  test "$(git -C "$1" rev-parse HEAD)" = "$3"
}
checkout depot_tools https://chromium.googlesource.com/chromium/tools/depot_tools.git "$tools"
export PATH="$work/depot_tools:$PATH" DEPOT_TOOLS_UPDATE=0
"$work/depot_tools/ensure_bootstrap"
url=https://chromium.googlesource.com/v8/v8.git
checkout v8 "$url" "$v8"
gclient config --unmanaged --name v8 "$url"
if [[ $os == android ]]; then
  echo "target_os = ['android']" >> .gclient
fi
gclient sync --no-history --nohooks --revision "v8@$v8" -j 4
test "$(git -C v8 rev-parse HEAD)" = "$v8"
gclient runhooks
git init -q dart
git -C dart remote add origin https://dart.googlesource.com/sdk.git
git -C dart fetch --filter=blob:none --depth=1 origin "$dart"
git -C dart checkout FETCH_HEAD -- runtime/include LICENSE
cd v8
mkdir rpc_bridge
cp -R ../dart/runtime/include rpc_bridge/
cp "$root/native/v8.cpp" rpc_bridge/
cat "$root/bridge.gn" >> BUILD.gn
mkdir -p out/release "$dest"
cat > out/release/args.gn <<ARGS
target_os="$os"
target_cpu="${target#*-}"
is_debug=false
is_component_build=false
symbol_level=0
use_remoteexec=false
use_thin_lto=false
treat_warnings_as_errors=false
v8_enable_webassembly=true
v8_enable_temporal_support=false
v8_enable_i18n_support=true
icu_use_data_file=false
v8_use_external_startup_data=false
use_allocator_shim=false
use_partition_alloc_as_malloc=false
$flags
ARGS
gn gen out/release
df -h .
echo "::notice::Compiling $target"
autoninja -C out/release -j 3 rpc_dart_wasm_v8
lib="$dest/rpc_dart_wasm_v8-$target.$ext"
cp "out/release/librpc_dart_wasm_v8.$ext" "$lib"
if [[ $os == android ]]; then
  strip_tool=third_party/llvm-build/Release+Asserts/bin/llvm-strip
  if [[ ! -x $strip_tool ]]; then
    strip_tool=third_party/android_toolchain/ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
  fi
  "$strip_tool" "$lib"
  readelf -h "$lib" | grep AArch64
  readelf -W --dyn-syms "$lib" > ../symbols
  readelf -d "$lib" | grep NEEDED
else
  strip -x "$lib"
  arch=arm64
  if [[ $target == macos-x64 ]]; then arch=x86_64; fi
  lipo "$lib" -verify_arch "$arch"
  codesign --force --sign - "$lib"
  nm -gU "$lib" > ../symbols
  otool -L "$lib"
fi
for symbol in start send ack stop; do
  grep "rpc_wasm_v8_$symbol$" ../symbols
done
cp out/release/args.gn "$dest/$target.gn"
{
  for f in "$root/LICENSE" ../dart/LICENSE LICENSE* third_party/{icu,libc++/src,libc++abi/src,abseil-cpp,zlib,fast_float,fp16,highway,simdutf,utf8-decoder}/LICENSE*; do
    if [[ -f $f ]]; then echo "=== $(basename "$(dirname "$f")")/$(basename "$f") ==="; cat "$f"; echo; fi
  done
} > "$dest/NOTICE-$target.txt"
test -s third_party/icu/LICENSE

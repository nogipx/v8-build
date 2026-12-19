#!/usr/bin/env bash
set -euo pipefail
source ./v8.env
tools=089bd9e1507f6c3aa468cdbda1ec8b644c1b6a04
dart=fa8c1270c374c1346931583a17c3b7f278d3822d
root=$PWD
dest="$root/dist"
target=$1
case "$target" in
  android-arm64|macos-arm64|macos-x64|ios-simulator-arm64|ios-device-arm64|linux-x64|windows-x64) ;;
  *) exit 2 ;;
esac
source "targets/${target%%-*}.sh"
work=$(mktemp -d)
if [[ $os == win ]]; then
  work=$(mktemp -d /c/v8.XXXXXX)
fi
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
if [[ $os == win ]]; then
  export DEPOT_TOOLS_WIN_TOOLCHAIN=0
  cmd.exe //c depot_tools\\bootstrap\\win_tools.bat
  gclient() { gclient.bat "$@"; }
  gn() { gn.bat "$@"; }
  autoninja() { autoninja.bat "$@"; }
else
  "$work/depot_tools/ensure_bootstrap"
fi
url=https://chromium.googlesource.com/v8/v8.git
checkout v8 "$url" "$v8"
actual=$(awk '/^#define V8_(MAJOR_VERSION|MINOR_VERSION|BUILD_NUMBER|PATCH_LEVEL) / {
  value[$2]=$3
} END {
  print value["V8_MAJOR_VERSION"] "." value["V8_MINOR_VERSION"] "." value["V8_BUILD_NUMBER"] "." value["V8_PATCH_LEVEL"]
}' v8/include/v8-version.h)
if [[ "$actual" != "$v8_version" ]]; then
  echo "Expected V8 $v8_version at $v8, found $actual" >&2
  exit 1
fi
gclient config --unmanaged --name v8 "$url"
if [[ $os == android || $os == ios ]]; then
  echo "target_os = ['$os']" >> .gclient
fi
gclient sync --no-history --nohooks --revision "v8@$v8" -j 4
test "$(git -C v8 rev-parse HEAD)" = "$v8"
gclient runhooks
git init -q dart
git -C dart remote add origin https://dart.googlesource.com/sdk.git
# Git for Windows failed to materialize the filtered header blobs at checkout.
if [[ $os == win ]]; then
  git -C dart fetch --depth=1 origin "$dart"
else
  git -C dart fetch --filter=blob:none --depth=1 origin "$dart"
fi
git -C dart checkout FETCH_HEAD -- runtime/include LICENSE
cd v8
mkdir rpc_bridge
cp -R ../dart/runtime/include rpc_bridge/
cp "$root/native/v8.cpp" "$root/native/android.exports" rpc_bridge/
cat "$root/bridge.gn" >> BUILD.gn
mkdir -p out/release "$dest"
cat > out/release/args.gn <<ARGS
target_os="$os"
target_cpu="${target##*-}"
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
autoninja -C out/release -j "$jobs" rpc_dart_wasm_v8
lib="$dest/rpc_dart_wasm_v8-$target.$ext"
if [[ $os == win ]]; then
  cp out/release/rpc_dart_wasm_v8.dll "$lib"
else
  cp "out/release/librpc_dart_wasm_v8.$ext" "$lib"
fi
if [[ $os == android ]]; then
  strip_tool=third_party/llvm-build/Release+Asserts/bin/llvm-strip
  if [[ ! -x $strip_tool ]]; then
    strip_tool=third_party/android_toolchain/ndk/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
  fi
  "$strip_tool" "$lib"
elif [[ $os == linux ]]; then
  strip --strip-unneeded "$lib"
elif [[ $os != win ]]; then
  strip -x "$lib"
  codesign --force --sign - "$lib"
fi
cp out/release/args.gn "$dest/$target.gn"
{
  for f in "$root/LICENSE" ../dart/LICENSE LICENSE* third_party/{icu,libc++/src,libc++abi/src,abseil-cpp,zlib,fast_float,fp16,highway,simdutf,utf8-decoder}/LICENSE*; do
    if [[ -f $f ]]; then echo "=== $(basename "$(dirname "$f")")/$(basename "$f") ==="; cat "$f"; echo; fi
  done
} > "$dest/NOTICE-$target.txt"
test -s third_party/icu/LICENSE

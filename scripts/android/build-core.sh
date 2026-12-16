#!/bin/bash
# Собирает libnexuscore.so (Swift-ядро) для Android и кладёт в android/app/src/main/jniLibs/<abi>.
#   scripts/android/build-core.sh [arm64-v8a] [armeabi-v7a] [x86_64]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# Локально инструменты берутся из _Shared, на GitHub Actions переменные задаёт сам сборочный сценарий.
S="${NEXUS_SHARED:-/Users/ivanmakhnach/Projects/_Shared}"
[ -f "$S/Scripts/android-env.sh" ] && source "$S/Scripts/android-env.sh"
HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
ABIS=("$@"); [ ${#ABIS[@]} -eq 0 ] && ABIS=(arm64-v8a)
STRIP=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG/bin/llvm-strip
for abi in "${ABIS[@]}"; do
  case $abi in
    arm64-v8a) triple=aarch64-unknown-linux-android24; triple_dir=aarch64-linux-android;;
    armeabi-v7a) triple=armv7-unknown-linux-android24; triple_dir=arm-linux-androideabi;;
    x86_64) triple=x86_64-unknown-linux-android24; triple_dir=x86_64-linux-android;;
    *) echo "Unsupported ABI: $abi" >&2; exit 1;;
  esac
  export NEXUS_NATIVE_DIR=$S/BuildCache/android-native/$abi
  [ -f $NEXUS_NATIVE_DIR/lib/libssh2.a ] || "$ROOT/scripts/android/build-native.sh" $abi
  cd "$ROOT/android/core"
  build_args=(--swift-sdks-path "$SWIFT_SDKS_PATH" --swift-sdk "$triple" -c release --static-swift-stdlib)
  swift build "${build_args[@]}" --product nexuscore
  bin_dir=$(swift build "${build_args[@]}" --show-bin-path)
  out="$ROOT/android/app/src/main/jniLibs/$abi"; mkdir -p "$out"
  cp "$bin_dir/libnexuscore.so" "$out/libnexuscore.so"
  $STRIP --strip-unneeded "$out/libnexuscore.so"
  # Ядро зависит от libc++_shared.so, в системе Android её нет: кладём из NDK рядом.
  cp "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG/sysroot/usr/lib/$triple_dir/libc++_shared.so" "$out/"
  echo "OK $abi: $(ls -lh "$out/libnexuscore.so" | awk '{print $5}')"
done

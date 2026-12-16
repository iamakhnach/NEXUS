#!/bin/bash
# Собирает libnexuscore.so (Swift-ядро) для Android и кладёт в android/app/src/main/jniLibs/<abi>.
#   scripts/android/build-core.sh [arm64-v8a] [x86_64]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
source /Users/ivanmakhnach/Projects/_Shared/Scripts/android-env.sh
ABIS=("$@"); [ ${#ABIS[@]} -eq 0 ] && ABIS=(arm64-v8a)
STRIP=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/llvm-strip
for abi in "${ABIS[@]}"; do
  case $abi in arm64-v8a) triple=aarch64-unknown-linux-android24;; x86_64) triple=x86_64-unknown-linux-android24;; *) echo "ABI?"; exit 1;; esac
  export NEXUS_NATIVE_DIR=/Users/ivanmakhnach/Projects/_Shared/BuildCache/android-native/$abi
  [ -f $NEXUS_NATIVE_DIR/lib/libssh2.a ] || "$ROOT/scripts/android/build-native.sh" $abi
  cd "$ROOT/android/core"
  swift build --swift-sdks-path "$SWIFT_SDKS_PATH" --swift-sdk $triple --product nexuscore -c release --static-swift-stdlib
  so=$(find .build -path "*Release*" -name libnexuscore.so | head -1)
  out="$ROOT/android/app/src/main/jniLibs/$abi"; mkdir -p "$out"
  cp "$so" "$out/libnexuscore.so"
  $STRIP --strip-unneeded "$out/libnexuscore.so"
  # Ядро зависит от libc++_shared.so, в системе Android её нет: кладём из NDK рядом.
  case $abi in arm64-v8a) triple_dir=aarch64-linux-android;; x86_64) triple_dir=x86_64-linux-android;; esac
  cp "$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/sysroot/usr/lib/$triple_dir/libc++_shared.so" "$out/"
  echo "OK $abi: $(ls -lh "$out/libnexuscore.so" | awk '{print $5}')"
done

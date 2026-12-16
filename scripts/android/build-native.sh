#!/bin/bash
# Собирает статические OpenSSL и libssh2 для Android (NDK из _Shared).
#   scripts/android/build-native.sh [arm64-v8a] [armeabi-v7a] [x86_64]
set -euo pipefail
# Локально инструменты берутся из _Shared, на GitHub Actions переменные задаёт сам сборочный сценарий.
S="${NEXUS_SHARED:-/Users/ivanmakhnach/Projects/_Shared}"
[ -f "$S/Scripts/android-env.sh" ] && source "$S/Scripts/android-env.sh"
HOST_TAG="$(uname -s | tr '[:upper:]' '[:lower:]')-x86_64"
SRC=$S/Dependencies/Sources
OUT=$S/BuildCache/android-native
API=24
TC=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/$HOST_TAG
export PATH=$TC/bin:$PATH
ABIS=("$@"); [ ${#ABIS[@]} -eq 0 ] && ABIS=(arm64-v8a)

for abi in "${ABIS[@]}"; do
  case $abi in
    arm64-v8a) ossl=android-arm64; triple=aarch64-linux-android;;
    armeabi-v7a) ossl=android-arm; triple=armv7a-linux-androideabi;;
    x86_64)    ossl=android-x86_64; triple=x86_64-linux-android;;
    *) echo "ABI?"; exit 1;;
  esac
  P=$OUT/$abi; mkdir -p $P
  if [ ! -f $P/lib/libssl.a ]; then
    rm -rf $OUT/build-ossl-$abi && cp -R $SRC/openssl-3.5.10 $OUT/build-ossl-$abi && cd $OUT/build-ossl-$abi
    ANDROID_NDK_ROOT=$ANDROID_NDK_HOME ./Configure $ossl -D__ANDROID_API__=$API no-shared no-tests no-apps no-docs no-engine no-legacy no-comp no-dso no-ssl3 no-dtls no-ct no-srp no-psk no-cms no-ocsp no-ts no-ui-console no-afalgeng \
      --prefix=$P --openssldir=$P/ssl -Wl,-z,max-page-size=16384 >/dev/null
    make -j8 build_libs >/dev/null && make install_dev >/dev/null
  fi
  if [ ! -f $P/lib/libssh2.a ]; then
    # Без CMake: libssh2 состоит из нескольких C-файлов, собираем напрямую NDK-компилятором.
    B=$OUT/build-ssh2-$abi; rm -rf $B && mkdir -p $B $P/include && cd $B
    SRCD=$SRC/libssh2-1.11.1/src
    cat > libssh2_config.h <<'CFG'
#define HAVE_UNISTD_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDLIB_H 1
#define HAVE_SYS_SELECT_H 1
#define HAVE_SYS_UIO_H 1
#define HAVE_SYS_SOCKET_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_UN_H 1
#define HAVE_NETINET_IN_H 1
#define HAVE_ARPA_INET_H 1
#define HAVE_O_NONBLOCK 1
#define HAVE_GETTIMEOFDAY 1
#define HAVE_STRTOLL 1
#define HAVE_SNPRINTF 1
#define LIBSSH2_OPENSSL 1
#define HAVE_LIBZ 1
#define LIBSSH2_HAVE_ZLIB 1
#define HAVE_EVP_AES_128_CTR 1
#define HAVE_OPAQUE_STRUCTS 1
CFG
    for f in $SRCD/*.c; do
      case $(basename $f) in wincng.c|mbedtls.c|libgcrypt.c|os400qc3.c|wolfssl.c) continue;; esac
      $TC/bin/${triple}$API-clang -c -O2 -fPIC -DHAVE_CONFIG_H -DLIBSSH2_OPENSSL -I. -I$SRCD/../include -I$SRCD -I$P/include $f -o $(basename $f .c).o
    done
    $TC/bin/llvm-ar rcs $P/lib/libssh2.a *.o
    cp $SRCD/../include/*.h $P/include/
  fi
  echo "OK $abi: $(ls $P/lib | tr '\n' ' ')"
done

#!/bin/bash
set -euo pipefail

scripts=$(cd "$(dirname "$0")" && pwd)
out="$scripts/../../client/assets/binaries/aria2/android-aarch64"
export ANDROID_NDK_ROOT="${ANDROID_NDK_HOME:-${ANDROID_HOME:?Set ANDROID_HOME}/ndk/28.2.13676358}"
export PATH="$ANDROID_NDK_ROOT/toolchains/llvm/prebuilt/linux-x86_64/bin:$PATH"
export SOURCE_DATE_EPOCH=1700000000 LC_ALL=C
jobs=${JOBS:-3}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"

fetch() {
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 -o "$1" "$2/$1"
  echo "$3  $1" | sha256sum -c -
  tar -xf "$1"
}

fetch aria2-1.37.0.tar.xz https://github.com/aria2/aria2/releases/download/release-1.37.0 \
  60a420ad7085eb616cb6e2bdf0a7206d68ff3d37fb5a956dc44242eb2f79b66b
fetch openssl-3.5.10.tar.gz https://github.com/openssl/openssl/releases/download/openssl-3.5.10 \
  809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
fetch expat-2.11.0.tar.xz https://github.com/libexpat/libexpat/releases/download/R_2_11_0 \
  61e7614b602201c28a189dafee78f5bceaee192bbde46a930752ff09cf5542fa
patch -d aria2-1.37.0 --batch --fuzz=0 -p1 -i "$scripts/aria2-android-parent.patch"

(
  cd openssl-3.5.10
  ./Configure android-arm64 -D__ANDROID_API__=24 -Os -fPIC \
    no-shared no-tests no-apps no-module no-dso no-engine no-autoload-config no-docs \
    --prefix=/sena --openssldir=/sena/ssl --libdir=lib
  make -j"$jobs" build_sw
  make install_sw DESTDIR="$tmp/deps"
)

export CC=aarch64-linux-android24-clang CXX=aarch64-linux-android24-clang++
export AR=llvm-ar RANLIB=llvm-ranlib STRIP=llvm-strip NM=llvm-nm LD=ld.lld
export CFLAGS="-Os -ffile-prefix-map=$tmp=."
(
  cd expat-2.11.0
  CFLAGS="$CFLAGS -fPIC" ./configure --host=aarch64-linux-android --prefix=/sena \
    --enable-static --disable-shared --without-xmlwf --without-examples \
    --without-tests --without-docbook --disable-dependency-tracking
  make -j"$jobs" install DESTDIR="$tmp/deps"
)

deps="$tmp/deps/sena"
export CXXFLAGS="$CFLAGS -Wno-deprecated-declarations"
export CPPFLAGS="-fPIE -I$deps/include"
export LDFLAGS="-pie -Wl,-z,max-page-size=16384 -static-libstdc++ -L$deps/lib"
export PKG_CONFIG_LIBDIR="$deps/lib/pkgconfig" PKG_CONFIG_PATH=''
export ZLIB_CFLAGS=' ' ZLIB_LIBS=-lz EXPAT_CFLAGS="-I$deps/include" EXPAT_LIBS=-lexpat
export OPENSSL_CFLAGS="-I$deps/include" OPENSSL_LIBS='-lssl -lcrypto -ldl'
mkdir android
(
  cd android
  ../aria2-1.37.0/configure --host=aarch64-linux-android --build="$(sh ../aria2-1.37.0/config.guess)" \
    --disable-shared --enable-static --disable-nls --disable-websocket --disable-dependency-tracking \
    --with-openssl --with-libexpat --with-libz --without-libxml2 --without-sqlite3 \
    --without-gnutls --without-libgcrypt --without-libnettle --without-libgmp \
    --without-libcares --without-libssh2 --without-libuv
  make -j"$jobs" -C src aria2c
  llvm-strip src/aria2c
)
bin=android/src/aria2c
test "$(readelf -lW "$bin" | awk '/LOAD/{print $NF}' | sort -u)" = 0x4000
readelf -dW "$bin" | awk '/NEEDED/ && !/\[lib(c|dl|m|z)\.so\]/{bad=1} END{exit bad}'
grep -aq SENA_PARENT_CHANGED "$bin"
install -m755 "$bin" "$out/aria2c"
install -m644 aria2-1.37.0/COPYING "$out/COPYING"
install -m644 openssl-3.5.10/LICENSE.txt "$out/LICENSE.OpenSSL"
install -m644 expat-2.11.0/COPYING "$out/LICENSE.Expat"

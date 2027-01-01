#!/bin/bash
set -euo pipefail

out="$PWD/build/macos-tools"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$out/licenses"
cp "$0" "$out/licenses/build_macos_tools.sh"
cd "$tmp"

fetch() {
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 -o "$1" "$2"
  echo "$3  $1" | shasum -a 256 -c -
}

seven=https://github.com/ip7z/7zip/releases/download/26.07
fetch arm.tar.xz "$seven/7z2607-mac.tar.xz" c3278c141c50d4dbd3a6e884a88ef25802f1b64bdbdd49ee1525c180c58cf400
fetch intel.tar.xz "$seven/7z2607-mac-x64.tar.xz" 83490a0d33191e104116c885673b9f1174e78884e70d981dbdc513e027dac359
mkdir arm intel
tar -xf arm.tar.xz -C arm 7zz License.txt readme.txt
tar -xf intel.tar.xz -C intel 7zz
lipo -create arm/7zz intel/7zz -output "$out/7zz"
cp arm/License.txt "$out/licenses/7-Zip.txt"
cp arm/readme.txt "$out/licenses/7-Zip-readme.txt"
echo '7-Zip 26.07 sources: https://github.com/ip7z/7zip/tree/26.07' > "$out/licenses/7-Zip-source.txt"

src=aria2-1.37.0
fetch "$src.tar.xz" "https://github.com/aria2/aria2/releases/download/release-1.37.0/$src.tar.xz" \
  60a420ad7085eb616cb6e2bdf0a7206d68ff3d37fb5a956dc44242eb2f79b66b
tar -xf "$src.tar.xz"
cp "$src.tar.xz" "$out/licenses/"
cp "$src/COPYING" "$out/licenses/aria2.txt"
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export MACOSX_DEPLOYMENT_TARGET=12.0
# Both slices must use SDK libraries rather than the runner's architecture-specific Homebrew cellar.
export PKG_CONFIG_LIBDIR="$tmp/empty" PKG_CONFIG_PATH=''
export EXPAT_CFLAGS="-isysroot $SDKROOT" EXPAT_LIBS=-lexpat
export ZLIB_CFLAGS="-isysroot $SDKROOT" ZLIB_LIBS=-lz
build=$(sh "$src/config.guess")
for arch in arm64 x86_64; do
  mkdir "$arch"
  (
    cd "$arch"
    CC="clang -arch $arch" CXX="clang++ -arch $arch" CFLAGS=-O2 CXXFLAGS='-O2 -Wno-deprecated-declarations' \
      "../$src/configure" --build="$build" --host="$arch-apple-darwin" \
      --disable-shared --enable-static --disable-nls --disable-websocket --disable-dependency-tracking \
      --with-appletls --with-libexpat --with-libz --without-libxml2 --without-sqlite3 \
      --without-gnutls --without-openssl --without-libgcrypt --without-libnettle \
      --without-libgmp --without-libcares --without-libssh2 --without-libuv
    make -C src -j"$(sysctl -n hw.ncpu)" aria2c
  )
done
lipo -create arm64/src/aria2c x86_64/src/aria2c -output "$out/aria2c"
for tool in "$out/aria2c" "$out/7zz"; do
  chmod 755 "$tool"
  lipo "$tool" -verify_arch x86_64 arm64
  otool -arch all -L "$tool" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\// {print; exit 1}'
  codesign --force --sign - "$tool"
done

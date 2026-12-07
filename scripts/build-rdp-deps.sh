#!/bin/bash
# Builds OpenSSL and a FreeRDP without FFmpeg (so no GPL codecs) from source into a
# prefix. Release builds use this instead of Homebrew's FreeRDP. Needs cmake.
#   scripts/build-rdp-deps.sh "$PWD/.build-rdp"
#   TERMDECK_RDP_PREFIX="$PWD/.build-rdp" scripts/build-app.sh
set -euo pipefail

PREFIX="${1:?usage: build-rdp-deps.sh <absolute-prefix>}"
case "$PREFIX" in /*) ;; *) echo "prefix must be absolute" >&2; exit 1 ;; esac

OPENSSL_VERSION=3.5.10
OPENSSL_SHA256=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
FREERDP_VERSION=3.34.2
FREERDP_SHA256=257b0a89562166adc3e752a2425a4e26dead741f2eaed8afefb741c8f631d187

export MACOSX_DEPLOYMENT_TARGET=14.0
JOBS=$(sysctl -n hw.ncpu)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$PREFIX/licenses/OpenSSL" "$PREFIX/licenses/FreeRDP"

fetch() { # url sha256 file
  curl -fsSL --retry 3 -o "$3" "$1"
  echo "$2  $3" | shasum -a 256 -c -
  tar -xzf "$3" -C "$WORK"
}

fetch "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL_VERSION/openssl-$OPENSSL_VERSION.tar.gz" \
  "$OPENSSL_SHA256" "$WORK/openssl.tar.gz"
(
  cd "$WORK/openssl-$OPENSSL_VERSION"
  ./Configure darwin64-arm64-cc shared no-tests no-docs no-module no-legacy \
    --prefix="$PREFIX" --libdir=lib --openssldir=/private/etc/ssl
  make -j"$JOBS" >/dev/null
  make install_sw >/dev/null
  cp LICENSE.txt "$PREFIX/licenses/OpenSSL/"
)

fetch "https://github.com/FreeRDP/FreeRDP/archive/refs/tags/$FREERDP_VERSION.tar.gz" \
  "$FREERDP_SHA256" "$WORK/freerdp.tar.gz"
SRC="$WORK/FreeRDP-$FREERDP_VERSION"
# Internal MD4/MD5/RC4: NTLM needs them and OpenSSL 3 only has them in the legacy provider.
cmake -S "$SRC" -B "$WORK/freerdp-build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib \
  -DCMAKE_INSTALL_NAME_DIR="$PREFIX/lib" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_PREFIX_PATH="$PREFIX" -DOPENSSL_ROOT_DIR="$PREFIX" \
  -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
  -DBUILD_SHARED_LIBS=ON -DBUILD_TESTING=OFF -DBUILTIN_CHANNELS=ON \
  -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_VIDEO_FFMPEG=OFF \
  -DWITH_OPENH264=OFF -DWITH_CAIRO=OFF -DWITH_JPEG=OFF -DWITH_OPUS=OFF \
  -DWITH_FAAC=OFF -DWITH_FAAD2=OFF -DWITH_SOXR=OFF -DWITH_LAME=OFF -DWITH_GSM=OFF \
  -DWITH_CLIENT=ON -DWITH_CLIENT_COMMON=ON -DWITH_CLIENT_MAC=OFF -DWITH_CLIENT_SDL=OFF \
  -DWITH_X11=OFF -DWITH_SERVER=OFF -DWITH_PROXY=OFF -DWITH_SHADOW=OFF -DWITH_SAMPLE=OFF \
  -DWITH_PLATFORM_SERVER=OFF -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=OFF \
  -DWITH_CUPS=OFF -DWITH_PCSC=OFF -DWITH_PKCS11=OFF -DWITH_KRB5=OFF -DWITH_FUSE=OFF \
  -DWITH_AAD=OFF -DWITH_JSON_DISABLED=ON -DWITH_URIPARSER=OFF -DWITH_WEBVIEW=OFF \
  -DCHANNEL_URBDRC=OFF -DWITH_MACAUDIO=ON \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_MD5=ON -DWITH_INTERNAL_RC4=ON
cmake --build "$WORK/freerdp-build" --parallel "$JOBS"
cmake --install "$WORK/freerdp-build" >/dev/null
cp "$SRC/LICENSE" "$PREFIX/licenses/FreeRDP/"
echo "Installed OpenSSL $OPENSSL_VERSION and FreeRDP $FREERDP_VERSION into $PREFIX"

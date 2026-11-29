#!/usr/bin/env bash
# Builds OpenSSL + FreeRDP as static libraries for iOS (arm64 device) and installs
# them into ./Vendor, which the Xcode project links against.
#
# Requirements: macOS with Xcode, cmake, ninja (brew install cmake ninja).
# Usage:        scripts/build-deps-ios.sh            # device (arm64)
#               PLATFORM=SIMULATORARM64 scripts/build-deps-ios.sh   # Apple-silicon simulator
#
# Takes ~10 minutes on an M-series Mac. Re-running is incremental.

set -euo pipefail

FREERDP_VERSION="${FREERDP_VERSION:-3.33.1}"
OPENSSL_VERSION="${OPENSSL_VERSION:-3.6.5}"
IOS_MIN="${IOS_MIN:-17.0}"
PLATFORM="${PLATFORM:-OS64}" # OS64 = device arm64, SIMULATORARM64 = simulator

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.deps/$PLATFORM"
VENDOR="$ROOT/Vendor"
OSSL_PREFIX="$WORK/openssl"
RDP_PREFIX="$WORK/freerdp"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

mkdir -p "$WORK"
cd "$WORK"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------------------------------
log "OpenSSL $OPENSSL_VERSION for $PLATFORM"
if [ ! -f "$OSSL_PREFIX/lib/libcrypto.a" ]; then
  if [ ! -d "openssl-src" ]; then
    git clone --depth 1 --branch "openssl-$OPENSSL_VERSION" https://github.com/openssl/openssl.git openssl-src
  fi
  pushd openssl-src >/dev/null
  if [ "$PLATFORM" = "OS64" ]; then
    TARGET="ios64-xcrun"
    MINFLAG="-mios-version-min=$IOS_MIN"
  else
    TARGET="iossimulator-arm64-xcrun"
    MINFLAG="-mios-simulator-version-min=$IOS_MIN"
  fi
  ./Configure "$TARGET" no-shared no-tests no-apps no-docs no-engine no-async \
    --prefix="$OSSL_PREFIX" --openssldir="$OSSL_PREFIX/ssl" "$MINFLAG"
  make -j"$JOBS" build_libs
  make install_dev
  popd >/dev/null
fi

# ---------------------------------------------------------------------------------------
log "FreeRDP $FREERDP_VERSION for $PLATFORM"
if [ ! -d "freerdp-src" ]; then
  git clone --depth 1 --branch "$FREERDP_VERSION" https://github.com/FreeRDP/FreeRDP.git freerdp-src
fi

cmake -S freerdp-src -B freerdp-build -G Ninja \
  -C freerdp-src/ci/cmake-preloads/config-ios.cmake \
  -DCMAKE_TOOLCHAIN_FILE="$WORK/freerdp-src/cmake/ios.toolchain.cmake" \
  -DPLATFORM="$PLATFORM" \
  -DDEPLOYMENT_TARGET="$IOS_MIN" \
  -DENABLE_BITCODE=OFF -DENABLE_ARC=OFF -DENABLE_VISIBILITY=OFF \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_INSTALL_PREFIX="$RDP_PREFIX" \
  -DCMAKE_FIND_ROOT_PATH="$OSSL_PREFIX" \
  -DOPENSSL_ROOT_DIR="$OSSL_PREFIX" \
  -DOPENSSL_USE_STATIC_LIBS=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILD_TESTING=OFF \
  -DWITH_CLIENT=OFF -DWITH_CLIENT_COMMON=ON -DWITH_CLIENT_IOS=OFF -DWITH_CLIENT_SDL=OFF \
  -DWITH_SERVER=OFF -DWITH_SAMPLE=OFF -DWITH_SHADOW=OFF -DWITH_PROXY=OFF -DWITH_PLATFORM_SERVER=OFF \
  -DWITH_CHANNELS=ON -DBUILTIN_CHANNELS=ON \
  -DWITH_X11=OFF -DWITH_WAYLAND=OFF -DWITH_FFMPEG=OFF -DWITH_SWSCALE=OFF -DWITH_DSP_FFMPEG=OFF \
  -DWITH_VIDEO_FFMPEG=OFF -DWITH_CAIRO=OFF -DWITH_CUPS=OFF -DWITH_PCSC=OFF -DWITH_KRB5=OFF \
  -DWITH_FUSE=OFF -DWITH_OPUS=OFF -DWITH_SOXR=OFF -DWITH_LAME=OFF -DWITH_FAAD2=OFF -DWITH_FAAC=OFF \
  -DWITH_GSM=OFF -DWITH_OPENH264=OFF -DWITH_APPLE_VIDEOTOOLBOX=ON -DWITH_MACAUDIO=OFF \
  -DWITH_JSON_DISABLED=ON -DWITH_CJSON=OFF -DWITH_AAD=OFF -DWITH_WEBVIEW=OFF -DWITH_URIPARSER=OFF \
  -DWITH_PNG=OFF -DWITH_JPEG=OFF -DWITH_WEBP=OFF \
  -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=OFF -DWITH_UNICODE_BUILTIN=ON \
  -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON -DWITH_INTERNAL_MD5=ON \
  -DCHANNEL_URBDRC=OFF -DCHANNEL_RDPEAR=OFF -DCHANNEL_RDPECAM=OFF -DCHANNEL_RDPSND=OFF \
  -DCHANNEL_AUDIN=OFF -DCHANNEL_TSMF=OFF -DCHANNEL_PRINTER=OFF -DCHANNEL_SMARTCARD=OFF \
  -DCHANNEL_SERIAL=OFF -DCHANNEL_PARALLEL=OFF -DCHANNEL_DRIVE=OFF -DCHANNEL_SSHAGENT=OFF

cmake --build freerdp-build -j"$JOBS"
cmake --install freerdp-build

# ---------------------------------------------------------------------------------------
log "Bundling into $VENDOR"
rm -rf "$VENDOR/include" "$VENDOR/lib"
mkdir -p "$VENDOR/include" "$VENDOR/lib"
cp -R "$RDP_PREFIX/include/freerdp3" "$RDP_PREFIX/include/winpr3" "$VENDOR/include/"

# With BUILD_SHARED_LIBS=OFF every channel is its own archive; merge them all (plus
# OpenSSL) into one so the Xcode project only needs a single -l flag.
# (macOS ships bash 3.2, so no mapfile.)
ARCHIVES=()
while IFS= read -r a; do ARCHIVES+=("$a"); done < <(find freerdp-build -name '*.a' -not -path '*/CMakeFiles/*' | sort)
ARCHIVES+=("$OSSL_PREFIX/lib/libssl.a" "$OSSL_PREFIX/lib/libcrypto.a")
printf '  %s\n' "${ARCHIVES[@]}"
libtool -static -no_warning_for_no_symbols -o "$VENDOR/lib/libfreerdp-bundle.a" "${ARCHIVES[@]}"

echo "$FREERDP_VERSION" > "$VENDOR/FREERDP_VERSION"
log "Done: $(du -h "$VENDOR/lib/libfreerdp-bundle.a" | cut -f1) static bundle"

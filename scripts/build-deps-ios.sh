#!/usr/bin/env bash
# Builds OpenSSL as static libraries for iOS (arm64 device) and installs them into
# ./Vendor, which the Xcode project links against. (moonlight-common-c itself is
# compiled by the Xcode project from ThirdParty/.)
#
# Requirements: macOS with Xcode.
# Usage:        scripts/build-deps-ios.sh            # device (arm64)
#               PLATFORM=SIMULATORARM64 scripts/build-deps-ios.sh   # Apple-silicon simulator
#
# Takes ~5 minutes on an M-series Mac. Re-running is incremental.

set -euo pipefail

OPENSSL_VERSION="${OPENSSL_VERSION:-3.6.5}"
IOS_MIN="${IOS_MIN:-17.0}"
PLATFORM="${PLATFORM:-OS64}" # OS64 = device arm64, SIMULATORARM64 = simulator

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.deps/$PLATFORM"
VENDOR="$ROOT/Vendor"
OSSL_PREFIX="$WORK/openssl"
JOBS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"

mkdir -p "$WORK"
cd "$WORK"

log() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }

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

log "Installing into $VENDOR"
rm -rf "$VENDOR/include" "$VENDOR/lib"
mkdir -p "$VENDOR/include" "$VENDOR/lib"
cp -R "$OSSL_PREFIX/include/openssl" "$VENDOR/include/"
cp "$OSSL_PREFIX/lib/libssl.a" "$OSSL_PREFIX/lib/libcrypto.a" "$VENDOR/lib/"
echo "$OPENSSL_VERSION" > "$VENDOR/OPENSSL_VERSION"
log "Done: $(du -sh "$VENDOR/lib" | cut -f1) of static libraries"

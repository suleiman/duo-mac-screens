#!/usr/bin/env bash
# Builds FreeRDP for Linux (with its sample server), then runs the RDPBridge
# integration test against it — the same C bridge the iOS app ships.
#   Requires: cmake ninja gcc libssl-dev zlib1g-dev
set -euo pipefail

FREERDP_VERSION="${FREERDP_VERSION:-3.33.1}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.deps/linux"
PREFIX="$WORK/prefix"
mkdir -p "$WORK"; cd "$WORK"

if [ ! -x "$PREFIX/bin/sfreerdp-server" ]; then
  [ -d freerdp-src ] || git clone --depth 1 --branch "$FREERDP_VERSION" https://github.com/FreeRDP/FreeRDP.git freerdp-src
  cmake -S freerdp-src -B build -G Ninja -DCMAKE_BUILD_TYPE=Debug -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DWITH_CLIENT=OFF -DWITH_CLIENT_COMMON=ON -DWITH_SERVER=ON -DWITH_SAMPLE=ON -DWITH_SHADOW=OFF \
    -DWITH_PROXY=OFF -DWITH_PLATFORM_SERVER=OFF -DWITH_X11=OFF -DWITH_WAYLAND=OFF -DWITH_FFMPEG=OFF \
    -DWITH_SWSCALE=OFF -DWITH_DSP_FFMPEG=OFF -DWITH_VIDEO_FFMPEG=OFF -DWITH_CAIRO=OFF -DWITH_CUPS=OFF \
    -DWITH_PCSC=OFF -DWITH_KRB5=OFF -DWITH_FUSE=OFF -DWITH_ALSA=OFF -DWITH_PULSE=OFF -DWITH_OSS=OFF \
    -DWITH_OPUS=OFF -DWITH_SOXR=OFF -DWITH_LAME=OFF -DWITH_FAAD2=OFF -DWITH_FAAC=OFF -DWITH_GSM=OFF \
    -DWITH_OPENH264=OFF -DWITH_JSON_DISABLED=ON -DWITH_AAD=OFF -DWITH_WEBVIEW=OFF -DWITH_URIPARSER=OFF \
    -DWITH_MANPAGES=OFF -DWITH_WINPR_TOOLS=OFF -DWITH_CLIENT_SDL=OFF -DWITH_UNICODE_BUILTIN=ON \
    -DCHANNEL_URBDRC=OFF -DCHANNEL_RDPEAR=OFF -DCHANNEL_RDPECAM=OFF -DCHANNEL_TSMF=OFF \
    -DCHANNEL_PRINTER=OFF -DCHANNEL_SMARTCARD=OFF -DCHANNEL_SERIAL=OFF -DCHANNEL_PARALLEL=OFF \
    -DWITH_INTERNAL_MD4=ON -DWITH_INTERNAL_RC4=ON -DWITH_INTERNAL_MD5=ON
  cmake --build build
  cmake --install build
fi

gcc -std=c11 -D_GNU_SOURCE -Wall -Wextra -Werror -Wno-unused-parameter -Wno-deprecated-declarations \
  -g -fsanitize=address,undefined \
  -I"$PREFIX/include/freerdp3" -I"$PREFIX/include/winpr3" \
  "$ROOT/Foldside/Bridge/RDPBridge.c" "$ROOT/tests/bridge_test.c" \
  -L"$PREFIX/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -lpthread -o "$WORK/bridge_test"

[ -f server.key ] || openssl req -x509 -newkey rsa:2048 -nodes -keyout server.key -out server.crt \
  -days 30 -subj "/CN=foldside-test" 2>/dev/null

export LD_LIBRARY_PATH="$PREFIX/lib"
"$PREFIX/bin/sfreerdp-server" --cert=server.crt --key=server.key --port=33890 > server.log 2>&1 &
SERVER=$!
trap 'kill $SERVER 2>/dev/null || true' EXIT
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/33890) 2>/dev/null && break; sleep 0.2; done

"$WORK/bridge_test" 127.0.0.1 33890 test test 3 2>&1 | grep -v '\[WARN\]\|\[INFO\]'
exit "${PIPESTATUS[0]}"

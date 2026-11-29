#!/usr/bin/env bash
# Fast checks that don't need a Mac:
#  1. builds the vendored moonlight-common-c with its own CMake (-Werror), and
#  2. runs the pairing-crypto unit test under AddressSanitizer/UBSan.
# Needs: cmake, ninja, a C compiler, OpenSSL dev headers.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.deps/linux"
mkdir -p "$OUT"

cmake -S "$ROOT/ThirdParty/moonlight-common-c" -B "$OUT/mcc" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF
cmake --build "$OUT/mcc"

cc -std=gnu11 -Wall -Wextra -Werror -g -fsanitize=address,undefined -fno-omit-frame-pointer \
  -I"$ROOT/Foldside/Bridge" \
  "$ROOT/Foldside/Bridge/MLCrypto.c" "$ROOT/tests/crypto_test.c" \
  -lcrypto -o "$OUT/crypto_test"
"$OUT/crypto_test"

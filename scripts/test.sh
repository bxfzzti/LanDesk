#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SDK="$(xcrun --show-sdk-path)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"

echo "=== 1. Running build.sh ==="
bash "$ROOT_DIR/scripts/build.sh" "$@"

CLIENT_BIN="$DIST_DIR/LanDeskClient.app/Contents/MacOS/LanDeskClient"
HOST_BIN="$DIST_DIR/LanDeskHost.app/Contents/MacOS/LanDeskHost"

echo "=== 2. Verifying Universal Architectures & Deployment Targets ==="
LIPO_CLIENT="$(lipo -info "$CLIENT_BIN")"
echo "$LIPO_CLIENT"
echo "$LIPO_CLIENT" | grep -q "x86_64"
echo "$LIPO_CLIENT" | grep -q "arm64"

LIPO_HOST="$(lipo -info "$HOST_BIN")"
echo "$LIPO_HOST"
echo "$LIPO_HOST" | grep -q "x86_64"
echo "$LIPO_HOST" | grep -q "arm64"

VTOOL_CLIENT="$(vtool -show-build -arch x86_64 "$CLIENT_BIN")"
echo "$VTOOL_CLIENT" | grep -E "minos 11\.0|sdk"
echo "$VTOOL_CLIENT" | grep -q "minos 11.0"

VTOOL_HOST="$(vtool -show-build -arch x86_64 "$HOST_BIN")"
echo "$VTOOL_HOST" | grep -E "minos 14\.0|sdk"
echo "$VTOOL_HOST" | grep -q "minos 14.0"

echo "=== 3. Verifying Code Signatures & DMG ==="
codesign --verify --deep --strict "$DIST_DIR/LanDeskHost.app"
codesign --verify --deep --strict "$DIST_DIR/LanDeskClient.app"
echo "Codesign strict verification PASSED"

hdiutil verify "$DIST_DIR/LanDesk-v2.0.0-macOS.dmg"
echo "DMG integrity verification PASSED"

echo "=== 4. Running Host Component Self-Tests (VideoToolbox H.264, InputInjector, LanShareServer) ==="
H264_BLOB="$BUILD_DIR/selftest_h264.bin"
rm -f "$H264_BLOB"
"$HOST_BIN" --selftest-components --h264-out "$H264_BLOB"

echo "=== 5. Compiling & Running Full E2E Client + TLS 1.2 PSK Loopback Suite ==="
clang -fobjc-arc -O2 -Wall -Wno-unused-parameter -isysroot "$SDK" -arch arm64 -mmacosx-version-min=11.0 \
  "$ROOT_DIR/Tests/LoopbackTest.m" \
  "$ROOT_DIR/Client/LDLogger.m" \
  "$ROOT_DIR/Client/LDUDPAssembler.m" \
  "$ROOT_DIR/Client/LDNetworkClient.m" \
  "$ROOT_DIR/Client/LDMetalRenderer.m" \
  "$ROOT_DIR/Client/LDVideoView.m" \
  "$ROOT_DIR/Client/LDAudioPlayer.m" \
  -framework Cocoa -framework Network -framework Security -framework AVFoundation -framework AudioToolbox \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework IOSurface -framework QuartzCore -framework Metal \
  -lcompression \
  -o "$BUILD_DIR/LoopbackTest"

TEST_PIN="592831"
HOST_LOG="$BUILD_DIR/selftest_host.log"
rm -f "$HOST_LOG"

"$HOST_BIN" --selftest --port 0 --pin "$TEST_PIN" > "$HOST_LOG" 2>&1 &
HOST_PID=$!
trap 'kill "$HOST_PID" 2>/dev/null || true' EXIT

PORT=""
for _ in $(seq 1 50); do
  if grep -q "LANDESK_SELFTEST_PORT=" "$HOST_LOG" 2>/dev/null; then
    PORT="$(grep "LANDESK_SELFTEST_PORT=" "$HOST_LOG" | head -n1 | cut -d= -f2)"
    break
  fi
  sleep 0.1
done

if [ -z "$PORT" ]; then
  echo "Failed to start LanDeskHost --selftest"
  cat "$HOST_LOG" || true
  exit 1
fi

echo "LanDeskHost --selftest (TLS 1.2 PSK) listening on port $PORT"
"$BUILD_DIR/LoopbackTest" "$PORT" "$TEST_PIN" "$H264_BLOB"
rm -f "$H264_BLOB"

echo "=== ALL VERIFICATION CHECKS PASSED ==="

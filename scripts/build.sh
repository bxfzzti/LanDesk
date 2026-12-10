#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
DIST_DIR="$ROOT_DIR/dist"
SDK="$(xcrun --show-sdk-path)"

RELEASE_MODE=0
for arg in "$@"; do
  if [ "$arg" = "--release" ]; then
    RELEASE_MODE=1
  fi
done

rm -rf "$BUILD_DIR" "$DIST_DIR"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

HOST_SIGN_ID="-"
if [ "$RELEASE_MODE" -eq 0 ] && security find-identity -p codesigning 2>/dev/null | grep -q '"LanDesk Local Dev"'; then
  HOST_SIGN_ID="LanDesk Local Dev"
  echo "Using local code-signing identity for Host: $HOST_SIGN_ID (Client uses ad-hoc -)"
else
  echo "Using ad-hoc signing (-)"
fi
CLIENT_SIGN_ID="-"

echo "=== 1. Generating .icns icons ==="
swift "$ROOT_DIR/scripts/gen-icons.swift" "$BUILD_DIR/icons"

echo "=== 2. Building LanDeskClient.app (Universal x86_64 + arm64 · macOS 11.0+) ==="
CLIENT_SRCS=(
  "$ROOT_DIR/Client/LDLogger.m"
  "$ROOT_DIR/Client/LDUDPAssembler.m"
  "$ROOT_DIR/Client/LDNetworkClient.m"
  "$ROOT_DIR/Client/LDMetalRenderer.m"
  "$ROOT_DIR/Client/LDVideoView.m"
  "$ROOT_DIR/Client/LDAudioPlayer.m"
  "$ROOT_DIR/Client/LDShortcutGrabber.m"
  "$ROOT_DIR/Client/LDClipboardSync.m"
  "$ROOT_DIR/Client/LDAppDelegate.m"
  "$ROOT_DIR/Client/main.m"
)
CLIENT_FRAMEWORKS=(
  -framework Cocoa
  -framework Network
  -framework Security
  -framework AVFoundation
  -framework AudioToolbox
  -framework VideoToolbox
  -framework CoreMedia
  -framework CoreVideo
  -framework IOSurface
  -framework CoreGraphics
  -framework QuartzCore
  -framework Metal
  -framework ApplicationServices
  -lcompression
)

for ARCH in x86_64 arm64; do
  clang -fobjc-arc -O2 -Wall -Wno-unused-parameter \
    -isysroot "$SDK" -arch "$ARCH" -mmacosx-version-min=11.0 \
    "${CLIENT_SRCS[@]}" \
    "${CLIENT_FRAMEWORKS[@]}" \
    -o "$BUILD_DIR/LanDeskClient_$ARCH"
done

lipo -create "$BUILD_DIR/LanDeskClient_x86_64" "$BUILD_DIR/LanDeskClient_arm64" \
  -output "$BUILD_DIR/LanDeskClient"

CLIENT_APP="$DIST_DIR/LanDeskClient.app"
mkdir -p "$CLIENT_APP/Contents/MacOS" "$CLIENT_APP/Contents/Resources"
cp "$BUILD_DIR/LanDeskClient" "$CLIENT_APP/Contents/MacOS/LanDeskClient"
cp "$BUILD_DIR/icons/Client.icns" "$CLIENT_APP/Contents/Resources/Client.icns"

cat > "$CLIENT_APP/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>LanDeskClient</string>
    <key>CFBundleIconFile</key>
    <string>Client</string>
    <key>CFBundleIdentifier</key>
    <string>com.landesk.client</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LanDeskClient</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>11.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>LanDeskClient 需要发现并加密直连局域网内的被控端 Mac。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_landesk._tcp</string>
    </array>
</dict>
</plist>
PLIST

codesign --force --deep --sign "$CLIENT_SIGN_ID" "$CLIENT_APP"

CLIENT_ZIP="$DIST_DIR/LanDeskClient-macOS11+-Universal.zip"
(cd "$DIST_DIR" && ditto -c -k --sequesterRsrc --keepParent "LanDeskClient.app" "LanDeskClient-macOS11+-Universal.zip")

echo "=== 3. Building LanDeskHost.app (Universal x86_64 + arm64 · macOS 14.0+) ==="
HOST_SWIFT_SRCS=(
  "$ROOT_DIR/Host/HostLogger.swift"
  "$ROOT_DIR/Host/HostConfig.swift"
  "$ROOT_DIR/Host/VideoEncoder.swift"
  "$ROOT_DIR/Host/AudioEncoder.swift"
  "$ROOT_DIR/Host/CursorTracker.swift"
  "$ROOT_DIR/Host/DirtyTileEncoder.swift"
  "$ROOT_DIR/Host/HostUDPSocket.swift"
  "$ROOT_DIR/Host/ScreenCaptureManager.swift"
  "$ROOT_DIR/Host/InputInjector.swift"
  "$ROOT_DIR/Host/ClipboardManager.swift"
  "$ROOT_DIR/Host/FileReceiver.swift"
  "$ROOT_DIR/Host/LanShareServer.swift"
  "$ROOT_DIR/Host/OnboardingWindow.swift"
  "$ROOT_DIR/Host/HostServer.swift"
  "$ROOT_DIR/Host/StatusBarApp.swift"
  "$ROOT_DIR/Host/main.swift"
)

for ARCH in x86_64 arm64; do
  clang -c -fobjc-arc -O2 -isysroot "$SDK" -arch "$ARCH" -mmacosx-version-min=14.0 \
    "$ROOT_DIR/Host/VirtualDisplayBridge.m" \
    -o "$BUILD_DIR/VirtualDisplayBridge_$ARCH.o"

  swiftc -O -sdk "$SDK" -target "${ARCH}-apple-macosx14.0" -swift-version 5 \
    -import-objc-header "$ROOT_DIR/Host/Host-Bridging-Header.h" \
    -lcompression \
    "$BUILD_DIR/VirtualDisplayBridge_$ARCH.o" \
    "${HOST_SWIFT_SRCS[@]}" \
    -o "$BUILD_DIR/LanDeskHost_$ARCH"
done

lipo -create "$BUILD_DIR/LanDeskHost_x86_64" "$BUILD_DIR/LanDeskHost_arm64" \
  -output "$BUILD_DIR/LanDeskHost"

HOST_APP="$DIST_DIR/LanDeskHost.app"
mkdir -p "$HOST_APP/Contents/MacOS" "$HOST_APP/Contents/Resources"
cp "$BUILD_DIR/LanDeskHost" "$HOST_APP/Contents/MacOS/LanDeskHost"
cp "$BUILD_DIR/icons/Host.icns" "$HOST_APP/Contents/Resources/Host.icns"
cp "$CLIENT_ZIP" "$HOST_APP/Contents/Resources/LanDeskClient-macOS11+-Universal.zip"

cat > "$HOST_APP/Contents/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>LanDeskHost</string>
    <key>CFBundleIconFile</key>
    <string>Host</string>
    <key>CFBundleIdentifier</key>
    <string>com.landesk.host</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>LanDeskHost</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>2.0.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>LanDeskHost 需要在局域网内广播与接收加密远程桌面控制请求。</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_landesk._tcp</string>
    </array>
    <key>NSScreenCaptureUsageDescription</key>
    <string>LanDeskHost 需要录制当前 Mac 屏幕画面与系统声音并加密推送给局域网内的主控设备。</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign "$HOST_SIGN_ID" "$HOST_APP"
(cd "$DIST_DIR" && ditto -c -k --sequesterRsrc --keepParent "LanDeskHost.app" "LanDeskHost-macOS14+-Universal.zip")

echo "=== 4. Packaging Gatekeeper-friendly .dmg ==="
DMG_STAGE="$BUILD_DIR/dmg_stage"
rm -rf "$DMG_STAGE"
mkdir -p "$DMG_STAGE"
cp -R "$HOST_APP" "$DMG_STAGE/"
cp -R "$CLIENT_APP" "$DMG_STAGE/"
ln -s /Applications "$DMG_STAGE/Applications"

cat > "$DMG_STAGE/首次打开修复.command" << 'CMD'
#!/bin/bash
set -e
echo "正在清除 LanDesk 的 Gatekeeper 隔离属性 (com.apple.quarantine)..."
TARGETS=()
for APP in "/Applications/LanDeskHost.app" "/Applications/LanDeskClient.app"; do
  if [ -d "$APP" ]; then
    xattr -cr "$APP"
    TARGETS+=("$APP")
    echo "✓ 已修复: $APP"
  fi
done
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
for APP in "$SCRIPT_DIR/LanDeskHost.app" "$SCRIPT_DIR/LanDeskClient.app"; do
  if [ -d "$APP" ] && [ -w "$APP" ]; then
    xattr -cr "$APP" || true
  fi
done
if [ ${#TARGETS[@]} -eq 0 ]; then
  echo "请先将 LanDeskHost.app 或 LanDeskClient.app 拖入「应用程序」(Applications) 文件夹后，再双击本脚本。"
else
  echo "全部完成！现在可以在「应用程序」中直接双击打开 LanDesk。"
fi
CMD
chmod +x "$DMG_STAGE/首次打开修复.command"

hdiutil create -volname "LanDesk 2.0" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DIST_DIR/LanDesk-v2.0.0-macOS.dmg"

echo "=== Build Succeeded ==="
ls -lh "$DIST_DIR"
lipo -info "$HOST_APP/Contents/MacOS/LanDeskHost"
lipo -info "$CLIENT_APP/Contents/MacOS/LanDeskClient"

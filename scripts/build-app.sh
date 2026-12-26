#!/bin/zsh
# 构建 LidSleep.app：swift build + 手工组装 bundle + ad-hoc 签名
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"

APP="build/LidSleep.app"
mkdir -p build
STAGING="$(mktemp -d build/.lidsleep.XXXXXXXX)"
trap 'rm -rf "$STAGING"' EXIT
STAGED_APP="$STAGING/LidSleep.app"
mkdir -p "$STAGED_APP/Contents/MacOS"

cp "$BIN_DIR/LidSleep" "$STAGED_APP/Contents/MacOS/LidSleep"
/usr/bin/strip -S "$STAGED_APP/Contents/MacOS/LidSleep"

cat > "$STAGED_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>LidSleep</string>
    <key>CFBundleDisplayName</key><string>LidSleep</string>
    <key>CFBundleIdentifier</key><string>com.halo.lidsleep</string>
    <key>CFBundleVersion</key><string>0.4.3</string>
    <key>CFBundleShortVersionString</key><string>0.4.3</string>
    <key>CFBundleExecutable</key><string>LidSleep</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSUIElement</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHumanReadableCopyright</key><string>© 2026</string>
</dict>
</plist>
PLIST

plutil -lint "$STAGED_APP/Contents/Info.plist"
codesign --force --sign - "$STAGED_APP"
codesign --verify --strict "$STAGED_APP"
rm -rf "$APP"
mv "$STAGED_APP" "$APP"
echo "✅ 已生成 $APP"

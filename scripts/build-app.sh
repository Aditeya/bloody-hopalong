#!/bin/sh
# Builds ./Bloody Hopalong.app: a macOS application bundle with Info.plist and AppIcon.icns so
# LaunchServices, Mission Control, and the Command-Tab switcher show the app name and icon.
set -eu

cd "$(dirname "$0")/.."

APP_NAME="Bloody Hopalong"
EXECUTABLE="bloody_hopalong"
BUNDLE="${APP_NAME}.app"
VERSION=$(sed -n 's/^pub const APP_VERSION: str = "\(.*\)"/\1/p' app.blood)
[ -n "$VERSION" ] || VERSION="0.1.0"

if [ "${SKIP_BUILD:-0}" != "1" ]; then
    blood build
fi

if [ ! -f "./${EXECUTABLE}" ]; then
    echo "missing ./${EXECUTABLE}; run blood build first" >&2
    exit 1
fi

rm -rf "${BUNDLE}"
mkdir -p "${BUNDLE}/Contents/MacOS" "${BUNDLE}/Contents/Resources"
cp "./${EXECUTABLE}" "${BUNDLE}/Contents/MacOS/${EXECUTABLE}"
chmod +x "${BUNDLE}/Contents/MacOS/${EXECUTABLE}"
cp assets/icon.icns "${BUNDLE}/Contents/Resources/AppIcon.icns"

cat > "${BUNDLE}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
    <key>CFBundleExecutable</key><string>${EXECUTABLE}</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>com.aditeya.bloodyhopalong</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>${APP_NAME}</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - "${BUNDLE}" >/dev/null 2>&1 || true
fi

echo "built ${BUNDLE}"

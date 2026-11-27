#!/bin/bash
# Builds build/SlapBack.app (menu bar app + root sensor helper). Needs only the
# Xcode Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/SlapBack.app"
SWIFTC=(swiftc -O -target arm64-apple-macos13.0)

# Some Command Line Tools installs ship a stale usr/include/swift/module.modulemap
# next to bridging.modulemap, which breaks every Swift build ("redefinition of
# module 'SwiftBridging'"). Hide the stale file with a VFS overlay instead of
# touching the system install.
CLT_SWIFT=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f $CLT_SWIFT/module.modulemap && -f $CLT_SWIFT/bridging.modulemap ]]; then
  mkdir -p build
  : > build/empty.modulemap
  cat > build/overlay.yaml <<EOF
{ "version": 0, "case-sensitive": "false", "roots": [
  { "type": "directory", "name": "$CLT_SWIFT",
    "contents": [ { "type": "file", "name": "module.modulemap",
                    "external-contents": "$PWD/build/empty.modulemap" } ] } ] }
EOF
  SWIFTC+=(-vfsoverlay build/overlay.yaml)
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "• compiling slapd (sensor helper)"
"${SWIFTC[@]}" Sources/Shared/*.swift Sources/Helper/*.swift -o "$APP/Contents/Resources/slapd"

echo "• compiling SlapBack (menu bar app)"
"${SWIFTC[@]}" Sources/Shared/*.swift Sources/App/*.swift -o "$APP/Contents/MacOS/SlapBack"

echo "• copying resources"
cp -R Resources/Sounds Resources/TurnSounds Resources/CREDITS.md Resources/helper.sh "$APP/Contents/Resources/"
chmod +x "$APP/Contents/Resources/helper.sh"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"

echo "• signing (ad-hoc)"
codesign --force --sign - "$APP/Contents/Resources/slapd"
codesign --force --sign - "$APP"

echo "✓ built $APP"

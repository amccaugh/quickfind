#!/bin/bash
# Builds QuickFind.app. Usage: ./build.sh [--install]   (--install copies it to ~/Applications)
set -euo pipefail
cd "$(dirname "$0")"

# Plain swiftc (SwiftPM needs a full Xcode/CLT platform setup that isn't always present).
mkdir -p .build
BIN=".build/QuickFind"
swiftc -Ounchecked -target "$(uname -m)-apple-macos13.0" -sdk "$(xcrun --show-sdk-path)" \
    -module-name QuickFind Sources/QuickFind/*.swift \
    -framework AppKit -framework Carbon -framework Quartz -framework CoreServices -framework ServiceManagement -framework IOKit \
    -o "$BIN"

APP="QuickFind.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/QuickFind"
cp Resources/Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null
echo "Built $(pwd)/$APP"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    pkill -x QuickFind 2>/dev/null || true
    rm -rf "$HOME/Applications/$APP"
    cp -R "$APP" "$HOME/Applications/"
    echo "Installed to ~/Applications/$APP"
fi

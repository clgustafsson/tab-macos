#!/bin/sh
# Builds Tab.app from Sources/main.swift.
#
# Usage:  ./build.sh
#         BUNDLE_ID=com.example.tab ./build.sh     # use your own identifier
#
# Requires the Xcode command line tools (xcode-select --install).

set -eu
cd "$(dirname "$0")"

APP_NAME="Tab"
BUNDLE_ID="${BUNDLE_ID:-local.tab}"
APP="$APP_NAME.app"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "swiftc not found. Install the Xcode command line tools: xcode-select --install" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -wmo Sources/main.swift -o "$APP/Contents/MacOS/$APP_NAME"

# LSUIElement hides the app from the Dock and the Cmd+Tab list.
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$APP_NAME</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleName</key><string>$APP_NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST

# Ad-hoc signing. The designated requirement ties the signature to the bundle
# identifier instead of the binary's hash, so macOS keeps the Accessibility and
# Input Monitoring permissions across rebuilds.
codesign --force --sign - -i "$BUNDLE_ID" -r="designated => identifier \"$BUNDLE_ID\"" "$APP"

echo "Built $APP ($BUNDLE_ID)"
echo "Run it with: open $APP"

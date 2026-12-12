#!/bin/zsh
# Build "MacBook Desktop Widget.app" (universal: Apple Silicon + Intel, macOS 14+).
#   ./build.sh            build and install to ~/Applications
#   ./build.sh --zip      also create build/MacBookDesktopWidget.zip for a GitHub release
# Needs only the Xcode Command Line Tools (xcode-select --install).
set -e
cd "$(dirname "$0")"
VERSION=${VERSION:-2.3.0}
APP="build/MacBook Desktop Widget.app"
rm -rf build && mkdir -p "$APP/Contents/MacOS"

for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -target $arch-apple-macos14.0 -o build/bin-$arch Sources/*.swift
done
lipo -create build/bin-arm64 build/bin-x86_64 -output "$APP/Contents/MacOS/MacBookDesktopWidget"
rm build/bin-arm64 build/bin-x86_64

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MacBook Desktop Widget</string>
  <key>CFBundleDisplayName</key><string>MacBook Desktop Widget</string>
  <key>CFBundleIdentifier</key><string>io.github.nbb2026.macbookdesktopwidget</string>
  <key>CFBundleExecutable</key><string>MacBookDesktopWidget</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force -s - "$APP"

if [[ "$1" == "--zip" ]]; then
  ditto -c -k --keepParent "$APP" build/MacBookDesktopWidget.zip
  echo "Created build/MacBookDesktopWidget.zip"
else
  mkdir -p ~/Applications
  rm -rf ~/Applications/"MacBook Desktop Widget.app"
  cp -R "$APP" ~/Applications/
  echo "Installed ~/Applications/MacBook Desktop Widget.app"
fi

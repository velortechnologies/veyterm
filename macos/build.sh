#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build --release --locked --bin veyterm
cargo build --release --locked --no-default-features --bin veyterm-gui-bridge
app="$PWD/target/macos/Veyterm.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Optional local artwork is intentionally not stored in Git.
if [[ -f macos/assets/veyterm.png ]]; then
iconset="$PWD/target/macos/Veyterm.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" macos/assets/veyterm.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" macos/assets/veyterm.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/Veyterm.icns"

fi

swiftc -O -target arm64-apple-macos14.0 macos/App.swift -o "$app/Contents/MacOS/veyterm-macos" -framework AppKit -framework SwiftUI -framework AVKit -framework UniformTypeIdentifiers
cp target/release/veyterm-gui-bridge "$app/Contents/MacOS/"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.velortechnologies.veyterm</string>
<key>CFBundleName</key><string>Veyterm</string>
<key>CFBundleIconFile</key><string>Veyterm.icns</string>
<key>CFBundleExecutable</key><string>veyterm-macos</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --deep --sign - "$app"
printf '%s\n' "$app"

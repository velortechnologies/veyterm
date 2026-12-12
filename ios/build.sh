#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export IPHONEOS_DEPLOYMENT_TARGET=18.0
config=Release
case ${1:-device} in
  debug) config=Debug; rust=aarch64-apple-ios-sim; sdk=iphonesimulator;;
  sim) rust=aarch64-apple-ios-sim; sdk=iphonesimulator;;
  device) rust=aarch64-apple-ios; sdk=iphoneos;;
  *) exit 2;;
esac
set --
if [[ $sdk == iphoneos ]]; then
  if [[ ! -f ios/Signing.local.xcconfig ]]; then
    echo "Missing ios/Signing.local.xcconfig (see ios/README.md)" >&2
    exit 1
  fi
  set -- -xcconfig Signing.local.xcconfig
fi
cargo rustc --release --locked --lib --no-default-features --target "$rust" --crate-type staticlib
cd ios
sips -z 1024 1024 icon.png --out App/Assets.xcassets/AppIcon.appiconset/Icon.png >/dev/null
cp icon.png App/Mark.png
xcodegen generate
xcodebuild -quiet "$@" -scheme Veyterm -configuration "$config" -sdk "$sdk" -derivedDataPath ../target/Xcode-$sdk ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build
cd ../target/Xcode-$sdk/Build/Products/"$config"-"$sdk"
codesign --verify --strict Veyterm.app
if [[ $sdk == iphoneos ]]; then
 stage=$(mktemp -d)
 mkdir "$stage/Payload"
 ditto Veyterm.app "$stage/Payload/Veyterm.app"
 ditto -c -k --keepParent "$stage/Payload" "$PWD/Veyterm.ipa"
 unzip -tq Veyterm.ipa
fi

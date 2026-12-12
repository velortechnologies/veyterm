# Veyterm for iPhone
SwiftUI for iOS 18+ on arm64. The CLI and macOS app keep their own frontends.
The shared GUI protocol is src/gui.rs. On iOS the Rust library runs in-process,
with a bounded event channel; the main actor owns and releases all C handles.
No gateway, credentials or other account data are shipped.

On an Apple Silicon Mac with Xcode, XcodeGen, CMake and rustup on PATH:

    rustup target add aarch64-apple-ios-sim aarch64-apple-ios
    # Copy the local macOS artwork to ios/icon.png (opaque square; ignored).
    bash ios/build.sh sim
    export VT_SIM=<booted-simulator-UUID>
    xcrun simctl install "$VT_SIM" target/Xcode-iphonesimulator/Build/Products/Release-iphonesimulator/Veyterm.app
    python3 ios/test.py

This runs an isolated localhost WSS fixture with temporary TLS and synthetic messages.
The fixture path in Swift is compiled out for devices. Use a fresh simulator without
a saved connection. For device builds, install your distribution identity and Ad Hoc profile.
Create the ignored file ios/Signing.local.xcconfig locally with these settings:

    PRODUCT_BUNDLE_IDENTIFIER = <your app identifier>
    DEVELOPMENT_TEAM = <your team ID>
    PROVISIONING_PROFILE_SPECIFIER = <your profile name>

Do not commit signing material. Build the signed app with:

    bash ios/build.sh device

The IPA is under target/Xcode-iphoneos/Build/Products/Release-iphoneos/.
The generated Xcode project uses the release static library built by the script.
Increment CURRENT_PROJECT_VERSION in project.yml for new installs over earlier builds.

Enter a WSS gateway, token and optional leaf fingerprint (64 hex). First use may
require approving the phone's own Ed25519 device on the gateway. This is separate
from Apple registration. No insecure TLS option. The saved login uses Keychain
and the current biometric enrollment. Without biometrics disable saving and use
a session-only login. Backgrounding disconnects and locks the UI. Face ID here
protects local access; this is not remote operation approval or a replacement for
console confirmation. Use + rather than typing local file paths. This port does
not provide macOS multi-window controls or the CLI journal.

For simulator regression coverage (SwiftUI Debug with optimized Rust), set VT_SIM
to the booted simulator UUID and run from the repo root:

    bash ios/build.sh debug
    (cd ios && xcodebuild -scheme Veyterm -configuration Debug -destination "id=$VT_SIM" -derivedDataPath ../target/Xcode-iphonesimulator build-for-testing)
    python3 ios/test.py --ui

This checks inline media placement against a local authenticated endpoint, Verbose,
keyboard dismissal and returning from the model picker in a long conversation.
Check biometric unlock on physical hardware with a saved login. Manual Lock or
cancelling the prompt leaves Unlock available without an automatic retry.

Gallery: tap a photo or movie, swipe right for older and left for newer media
in the current session. Double-tap a photo to zoom. Swipe up or down on videos and unzoomed photos to return to chat. Quick Look opens the original.
The UI test covers both boundaries and skips PDF files. Run it a second time with
VT_MOVIE=/path/to/local-test.mp4 to exercise the video-to-photo transition.
On Homebrew hosts with both Rust formulas, put /opt/homebrew/opt/rustup/bin
first on PATH so cargo uses the toolchain containing the iOS targets.

Voice messages: tap the mic, then Cancel to discard or Send to stop and submit AAC/M4A immediately.
Recording is foreground only, up to 10 minutes. No dictation or calling entitlements.
With VT_AUDIO set to a small 6-second M4A fixture, --ui tests cancellation and one-tap,
byte-for-byte attachment delivery over WSS without using a live mic.
Check actual microphone permission, capture and sound routing on the device.

Verbose is an app-wide preference, restored on every connection. Rerun --ui with VT_EXPECT_VERBOSE=On to verify persistence after relaunch.

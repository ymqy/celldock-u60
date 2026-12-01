#!/bin/zsh
# Build and verify the Universal (arm64 + x86_64) CellDock distribution
# assets into dist-release/: ZIP, DMG, SHA256SUMS.txt, and (when
# CELLDOCK_UPDATE_ED25519_KEY is set) release-manifest.json.
#
# Works both on Xcode CI runners (macos-26) and on CLT-only local macOS
# (SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk).
set -euo pipefail

ROOT="${0:A:h:h}"
cd "$ROOT"

VERSION="${CELLDOCK_VERSION:-$(plutil -extract CFBundleShortVersionString raw "$ROOT/Resources/Info.plist")}"
BUILD_VERSION="${CELLDOCK_BUILD_VERSION:-$(plutil -extract CFBundleVersion raw "$ROOT/Resources/Info.plist")}"
RELEASE_TAG="${CELLDOCK_RELEASE_TAG:-v$VERSION}"
SIGN_IDENTITY="${CELLDOCK_CODESIGN_IDENTITY:--}"
CI_MODE="${CI:-false}"
[[ -n "$VERSION" && "$VERSION" != */* ]] || {
  print -u2 "Invalid CellDock version: $VERSION"
  exit 1
}
[[ "$BUILD_VERSION" == <-> ]] || {
  print -u2 "CellDock build version must be an integer for the release manifest: $BUILD_VERSION"
  exit 1
}

# CLT-only installs ship a newer default SDK; pin the 26.x SDK the same way
# scripts/build_app.sh and scripts/run_tests.sh do.
if [[ -z "${SDKROOT:-}" \
      && ! -d /Applications/Xcode.app \
      && ! -d /Applications/Xcode-beta.app \
      && -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk ]]; then
  export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk"
fi
SDK_BUILD_FLAGS=()
XCRUN_SDK_ARGS=()
if [[ -n "${SDKROOT:-}" ]]; then
  SDK_BUILD_FLAGS=(
    -Xswiftc -sdk -Xswiftc "$SDKROOT"
    -Xcc -isysroot -Xcc "$SDKROOT"
  )
  XCRUN_SDK_ARGS=(--sdk "$SDKROOT")
fi

MACOS_SDK_VERSION="$(xcrun ${XCRUN_SDK_ARGS[@]+"${XCRUN_SDK_ARGS[@]}"} --sdk macosx --show-sdk-version)"
[[ "$MACOS_SDK_VERSION" == <->.<->(|.<->) ]] || {
  print -u2 "Could not determine the installed macOS SDK version: $MACOS_SDK_VERSION"
  exit 1
}
# SwiftPM records the deployment target as the SDK version in LC_BUILD_VERSION,
# which would put the app in compatibility mode; pass both values explicitly.
LINKER_PLATFORM_OPTIONS=(
  -Xlinker -platform_version
  -Xlinker macos
  -Xlinker 14.0
  -Xlinker "$MACOS_SDK_VERSION"
)

mkdir -p "$ROOT/.build/home" "$ROOT/.build/caches/clang" "$ROOT/.build/caches/swiftpm"
REAL_HOME="$HOME"
if [[ "$CI_MODE" != "true" ]]; then
  # Isolate $HOME for the SwiftPM build (restored before codesign so the
  # signing step can reach the login keychain).
  export HOME="$ROOT/.build/home"
fi
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$ROOT/.build/caches}"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$ROOT/.build/caches/clang}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$ROOT/.build/caches/swiftpm}"

swift build --disable-sandbox -Xswiftc -disable-sandbox \
  -c release \
  --arch arm64 --arch x86_64 \
  ${SDK_BUILD_FLAGS[@]+"${SDK_BUILD_FLAGS[@]}"} \
  "${LINKER_PLATFORM_OPTIONS[@]}"
BIN_DIR="$(swift build --disable-sandbox -Xswiftc -disable-sandbox \
  -c release \
  --arch arm64 --arch x86_64 \
  ${SDK_BUILD_FLAGS[@]+"${SDK_BUILD_FLAGS[@]}"} \
  "${LINKER_PLATFORM_OPTIONS[@]}" \
  --show-bin-path)"

# Restore the real $HOME before staging (Go module cache) and codesign.
export HOME="$REAL_HOME"

DIST_DIR="$ROOT/dist-release"
STAGE_DIR="$(mktemp -d /tmp/CellDock-ci-release.XXXXXX)"
STAGE_APP="$STAGE_DIR/CellDock.app"
HELPER_RELATIVE="Contents/Library/PrivilegedHelperTools/CellDockNetworkHelper"
VOWIFI_RUNTIME_RELATIVE="Contents/Library/PrivilegedHelperTools/CellDockVoWiFiRuntime"
PLIST_RELATIVE="Contents/Library/LaunchDaemons/app.celldock.mac.network.helper.plist"
SPARKLE_FRAMEWORK_RELATIVE="Contents/Frameworks/Sparkle.framework"
SPARKLE_FRAMEWORK_SOURCE="$ROOT/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
cleanup() {
  /bin/rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

mkdir -p \
  "$STAGE_APP/Contents/MacOS" \
  "$STAGE_APP/Contents/Frameworks" \
  "$STAGE_APP/Contents/Resources" \
  "$STAGE_APP/Contents/Library/PrivilegedHelperTools" \
  "$STAGE_APP/Contents/Library/LaunchDaemons"
cp "$ROOT/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$STAGE_APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_VERSION" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Resources/CellDock.icns" "$STAGE_APP/Contents/Resources/CellDock.icns"
cp "$ROOT/Resources/sim.svg" "$STAGE_APP/Contents/Resources/sim.svg"
cp "$ROOT/Resources/sim1.svg" "$STAGE_APP/Contents/Resources/sim1.svg"
cp "$ROOT/Resources/celldock-module-vertical.svg" "$STAGE_APP/Contents/Resources/celldock-module-vertical.svg"
cp -R "$ROOT/Resources/Localization/"*.lproj "$STAGE_APP/Contents/Resources/"
# Compile the plain-text tables to binary1 inside the staged bundle only.
find "$STAGE_APP/Contents/Resources" -name '*.strings' -exec /usr/bin/plutil -convert binary1 {} +
mkdir -p "$STAGE_APP/Contents/Resources/Sounds"
cp "$ROOT/Resources/Sounds/"* "$STAGE_APP/Contents/Resources/Sounds/"
if [[ -d "$ROOT/Resources/ModuleVoice" ]]; then
  xcrun ${XCRUN_SDK_ARGS[@]+"${XCRUN_SDK_ARGS[@]}"} swift \
    "$ROOT/scripts/build_module_voice_payload.swift" \
    "$ROOT/Resources/ModuleVoice" \
    "$STAGE_APP/Contents/Resources/ModuleVoice.payload" >/dev/null
fi
cp "$BIN_DIR/CellDock" "$STAGE_APP/Contents/MacOS/CellDock"
cp "$BIN_DIR/CellDockNetworkHelper" "$STAGE_APP/$HELPER_RELATIVE"
cp "$ROOT/Resources/app.celldock.mac.network.helper.plist" "$STAGE_APP/$PLIST_RELATIVE"

VOWIFI_GO_ROOT="$ROOT/ThirdParty/vowifi-go"
if command -v go >/dev/null 2>&1; then
  [[ -f "$VOWIFI_GO_ROOT/go.mod" && -d "$VOWIFI_GO_ROOT/vendor" ]] || {
    print -u2 "Vendored vowifi-go runtime source is missing."
    exit 1
  }
  mkdir -p "$STAGE_DIR/vowifi"
  for GO_ARCH in arm64 amd64; do
    OUTPUT_ARCH="$GO_ARCH"
    [[ "$GO_ARCH" == amd64 ]] && OUTPUT_ARCH="x86_64"
    (
      cd "$VOWIFI_GO_ROOT"
      CGO_ENABLED=0 GOOS=darwin GOARCH="$GO_ARCH" \
        go build -mod=vendor -trimpath -ldflags='-s -w' \
        -o "$STAGE_DIR/vowifi/CellDockVoWiFiRuntime-$OUTPUT_ARCH" \
        ./cmd/celldock-vowifi-runtime
    )
  done
  lipo -create \
    "$STAGE_DIR/vowifi/CellDockVoWiFiRuntime-arm64" \
    "$STAGE_DIR/vowifi/CellDockVoWiFiRuntime-x86_64" \
    -output "$STAGE_APP/$VOWIFI_RUNTIME_RELATIVE"
  chmod 0755 "$STAGE_APP/$VOWIFI_RUNTIME_RELATIVE"
elif [[ "$CI_MODE" == "true" ]]; then
  print -u2 "CI release packaging requires the Go toolchain; refusing to ship a release without the VoWiFi runtime."
  exit 1
else
  print "Go toolchain not found; packaging without CellDockVoWiFiRuntime."
fi

[[ -d "$SPARKLE_FRAMEWORK_SOURCE" ]] || {
  print -u2 "SwiftPM did not resolve the Sparkle framework."
  exit 1
}
ditto "$SPARKLE_FRAMEWORK_SOURCE" "$STAGE_APP/$SPARKLE_FRAMEWORK_RELATIVE"

xattr -cr "$STAGE_APP"
# Hardened runtime only for real certificate identities; ad-hoc "-" builds
# stay Gatekeeper-neutral.
CODESIGN_OPTIONS=()
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  CODESIGN_OPTIONS=(--options runtime --timestamp)
fi
SPARKLE_FRAMEWORK="$STAGE_APP/$SPARKLE_FRAMEWORK_RELATIVE"
SPARKLE_VERSION="$SPARKLE_FRAMEWORK/Versions/B"
if [[ -f "$STAGE_APP/$VOWIFI_RUNTIME_RELATIVE" ]]; then
  codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
    --identifier app.celldock.mac.vowifi.runtime \
    "$STAGE_APP/$VOWIFI_RUNTIME_RELATIVE"
fi
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  "$SPARKLE_VERSION/XPCServices/Installer.xpc"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  --preserve-metadata=entitlements \
  "$SPARKLE_VERSION/XPCServices/Downloader.xpc"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  "$SPARKLE_VERSION/Autoupdate"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  "$SPARKLE_VERSION/Updater.app"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  "$SPARKLE_FRAMEWORK"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  --identifier app.celldock.mac.network.helper \
  "$STAGE_APP/$HELPER_RELATIVE"
codesign --force --sign "$SIGN_IDENTITY" ${CODESIGN_OPTIONS[@]+"${CODESIGN_OPTIONS[@]}"} \
  --identifier app.celldock.mac \
  --entitlements "$ROOT/Resources/CellDock.entitlements" \
  "$STAGE_APP"
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

# Universal architecture checks.
for arch_checked in \
  "$STAGE_APP/Contents/MacOS/CellDock" \
  "$STAGE_APP/$HELPER_RELATIVE" \
  "$STAGE_APP/$VOWIFI_RUNTIME_RELATIVE"; do
  [[ -f "$arch_checked" ]] || continue
  ARCHS=" $(lipo -archs "$arch_checked") "
  [[ "$ARCHS" == *" arm64 "* && "$ARCHS" == *" x86_64 "* ]] || {
    print -u2 "$(basename "$arch_checked") is not Universal 2 (arm64 + x86_64)."
    exit 1
  }
done

# Only system libraries plus the bundled Sparkle framework may be linked.
while IFS= read -r dependency; do
  case "$dependency" in
    /System/Library/*|/usr/lib/*|@rpath/Sparkle.framework/*) ;;
    *)
      print -u2 "Release app contains a non-system dynamic dependency: $dependency"
      exit 1
      ;;
  esac
done < <(otool -L "$STAGE_APP/Contents/MacOS/CellDock" | awk '/^[[:space:]]/ { print $1 }')
while IFS= read -r dependency; do
  case "$dependency" in
    /System/Library/*|/usr/lib/*) ;;
    *)
      print -u2 "Release helper contains a non-system dynamic dependency: $dependency"
      exit 1
      ;;
  esac
done < <(otool -L "$STAGE_APP/$HELPER_RELATIVE" | awk '/^[[:space:]]/ { print $1 }')

plutil -lint "$STAGE_APP/Contents/Info.plist" >/dev/null
find "$STAGE_APP/Contents/Resources" -name '*.strings' -exec plutil -lint {} + >/dev/null

# ---------------------------------------------------------------------------
# Publish dist-release/
# ---------------------------------------------------------------------------
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"
ZIP="$DIST_DIR/CellDock-macOS-universal.zip"
DMG="$DIST_DIR/CellDock-macOS-universal.dmg"
ditto -c -k --sequesterRsrc --keepParent "$STAGE_APP" "$ZIP"

# Re-extract the ZIP and re-verify signature + entitlements from the archive.
VERIFY_DIR="$STAGE_DIR/verify"
mkdir -p "$VERIFY_DIR"
ditto -x -k "$ZIP" "$VERIFY_DIR"
VERIFY_APP="$VERIFY_DIR/CellDock.app"
codesign --verify --deep --strict --verbose=2 "$VERIFY_APP"
for architecture in arm64 x86_64; do
  VERIFY_ENTITLEMENTS="$VERIFY_DIR/CellDock-$architecture.entitlements"
  codesign --display --arch "$architecture" --entitlements - --xml \
    "$VERIFY_APP" > "$VERIFY_ENTITLEMENTS"
  for entitlement in \
    com.apple.security.device.audio-input \
    com.apple.security.personal-information.addressbook; do
    [[ "$(/usr/libexec/PlistBuddy -c "Print :$entitlement" "$VERIFY_ENTITLEMENTS")" == true ]] || {
      print -u2 "Archive is missing required entitlement $entitlement for $architecture."
      exit 1
    }
  done
done

# DMG with an /Applications symlink for drag-install.
mkdir -p "$STAGE_DIR/dmg"
ditto "$STAGE_APP" "$STAGE_DIR/dmg/CellDock.app"
ln -s /Applications "$STAGE_DIR/dmg/Applications"
hdiutil create -volname "CellDock" -srcfolder "$STAGE_DIR/dmg" -ov -format UDZO "$DMG" >/dev/null

(cd "$DIST_DIR" && shasum -a 256 \
  CellDock-macOS-universal.zip \
  CellDock-macOS-universal.dmg > SHA256SUMS.txt)

if [[ -n "${CELLDOCK_UPDATE_ED25519_KEY:-}" ]]; then
  ZIP_SHA256="$(awk '$2 == "CellDock-macOS-universal.zip" { print $1 }' "$DIST_DIR/SHA256SUMS.txt")"
  ZIP_SIGNATURE="$(xcrun ${XCRUN_SDK_ARGS[@]+"${XCRUN_SDK_ARGS[@]}"} swift \
    "$ROOT/scripts/sign_ed25519.swift" "$ZIP")"
  cat > "$DIST_DIR/release-manifest.json" <<JSON
{
  "version": "$VERSION",
  "build": $BUILD_VERSION,
  "tag": "$RELEASE_TAG",
  "zipAsset": "CellDock-macOS-universal.zip",
  "dmgAsset": "CellDock-macOS-universal.dmg",
  "zipSHA256": "$ZIP_SHA256",
  "zipEd25519Signature": "$ZIP_SIGNATURE"
}
JSON
  print "Wrote release-manifest.json (signed with Ed25519)."
else
  print "CELLDOCK_UPDATE_ED25519_KEY not set; skipping release-manifest.json."
fi

print "Verified release assets: $DIST_DIR"

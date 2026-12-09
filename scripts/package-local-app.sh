#!/bin/zsh

set -euo pipefail

SCRIPT_DIR=${0:A:h}
PROJECT_DIR=${SCRIPT_DIR:h}
RESOURCE_BUNDLE="CodexAccountSwitcher_CodexAccountSwitcher.bundle"
APP_ICON="$PROJECT_DIR/assets/AppIcon.icns"
APP_VERSION=${RELEASE_VERSION:-0.2.5}
CODESIGN_IDENTITY=${CODESIGN_IDENTITY:--}

cd "$PROJECT_DIR"
BUILD_ARGUMENTS=(-c release)
if [[ "$(xcode-select -p 2>/dev/null || true)" == "/Library/Developer/CommandLineTools" ]]; then
    BUILD_ARGUMENTS+=(--build-system native)
fi

TARGET_ARCH=${SWIFT_BUILD_ARCH:-}
if [[ "$TARGET_ARCH" == "universal" ]]; then
    swift build "${BUILD_ARGUMENTS[@]}" --arch arm64 --product CodexAccountSwitcher
    swift build "${BUILD_ARGUMENTS[@]}" --arch x86_64 --product CodexAccountSwitcher
    ARM64_BUILD_DIR=$(swift build "${BUILD_ARGUMENTS[@]}" --arch arm64 --show-bin-path)
    X86_64_BUILD_DIR=$(swift build "${BUILD_ARGUMENTS[@]}" --arch x86_64 --show-bin-path)
    ASSET_BUILD_DIR="$ARM64_BUILD_DIR"
    APP_OUTPUT_DIR="$PROJECT_DIR/.build/universal-apple-macosx/release"
elif [[ -z "$TARGET_ARCH" ]]; then
    swift build "${BUILD_ARGUMENTS[@]}" --product CodexAccountSwitcher
    ASSET_BUILD_DIR=$(swift build "${BUILD_ARGUMENTS[@]}" --show-bin-path)
    APP_OUTPUT_DIR="$ASSET_BUILD_DIR"
elif [[ "$TARGET_ARCH" == "arm64" || "$TARGET_ARCH" == "x86_64" ]]; then
    swift build "${BUILD_ARGUMENTS[@]}" --arch "$TARGET_ARCH" --product CodexAccountSwitcher
    ASSET_BUILD_DIR=$(swift build "${BUILD_ARGUMENTS[@]}" --arch "$TARGET_ARCH" --show-bin-path)
    APP_OUTPUT_DIR="$ASSET_BUILD_DIR"
else
    echo "Unsupported SWIFT_BUILD_ARCH: $TARGET_ARCH (expected arm64, x86_64, universal, or empty)" >&2
    exit 1
fi

APP_DIR="$APP_OUTPUT_DIR/Codex Account Switcher.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"

rm -rf "$APP_DIR"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"
ditto "$ASSET_BUILD_DIR/Sparkle.framework" "$FRAMEWORKS_DIR/Sparkle.framework"
if [[ "$TARGET_ARCH" == "universal" ]]; then
    lipo -create \
        "$ARM64_BUILD_DIR/CodexAccountSwitcher" \
        "$X86_64_BUILD_DIR/CodexAccountSwitcher" \
        -output "$MACOS_DIR/CodexAccountSwitcher"
else
    cp "$ASSET_BUILD_DIR/CodexAccountSwitcher" "$MACOS_DIR/CodexAccountSwitcher"
fi
chmod 0755 "$MACOS_DIR/CodexAccountSwitcher"
ditto "$ASSET_BUILD_DIR/$RESOURCE_BUNDLE" "$RESOURCES_DIR/$RESOURCE_BUNDLE"
ditto "$APP_ICON" "$RESOURCES_DIR/AppIcon.icns"
cp "$PROJECT_DIR/LICENSE" "$RESOURCES_DIR/LICENSE.txt"

if [[ "$TARGET_ARCH" == "universal" ]]; then
    for universal_binary in \
        "$MACOS_DIR/CodexAccountSwitcher" \
        "$FRAMEWORKS_DIR/Sparkle.framework/Versions/B/Sparkle"; do
        archs=" $(lipo -archs "$universal_binary") "
        if [[ "$archs" != *" arm64 "* || "$archs" != *" x86_64 "* ]]; then
            echo "Expected universal (arm64 + x86_64) binary at $universal_binary, got:$archs" >&2
            exit 1
        fi
    done
elif [[ -n "$TARGET_ARCH" ]]; then
    archs=$(lipo -archs "$MACOS_DIR/CodexAccountSwitcher")
    if [[ "$archs" != "$TARGET_ARCH" ]]; then
        echo "Expected $TARGET_ARCH binary at $MACOS_DIR/CodexAccountSwitcher, got: $archs" >&2
        exit 1
    fi
fi

/usr/bin/plutil -create xml1 "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleDevelopmentRegion -string en "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleDisplayName -string "Codex Account Switcher" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleExecutable -string CodexAccountSwitcher "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleIdentifier -string com.liuzhao.codex-account-switcher "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleIconFile -string AppIcon "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleName -string "Codex Account Switcher" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundlePackageType -string APPL "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$APP_VERSION" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$APP_VERSION" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert LSMinimumSystemVersion -string 14.0 "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert LSUIElement -bool true "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert NSHighResolutionCapable -bool true "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUFeedURL -string "https://liuzhao1225.github.io/codex-account-switcher/updates/macos/appcast.xml" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUPublicEDKey -string "$(cat "$SCRIPT_DIR/sparkle-public-key.txt")" "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUEnableAutomaticChecks -bool true "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUScheduledCheckInterval -integer 3600 "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUAutomaticallyUpdate -bool false "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUAllowsAutomaticUpdates -bool false "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUEnableSystemProfiling -bool false "$CONTENTS_DIR/Info.plist"
/usr/bin/plutil -insert SUVerifyUpdateBeforeExtraction -bool true "$CONTENTS_DIR/Info.plist"

# Sign nested executable bundles from the inside out before signing the host app.
sparkle_version="$FRAMEWORKS_DIR/Sparkle.framework/Versions/B"
for component in \
    "$sparkle_version/XPCServices/Downloader.xpc" \
    "$sparkle_version/XPCServices/Installer.xpc" \
    "$sparkle_version/Autoupdate" \
    "$sparkle_version/Updater.app" \
    "$FRAMEWORKS_DIR/Sparkle.framework"; do
    if [[ "$CODESIGN_IDENTITY" == "-" ]]; then
        codesign --force --sign - "$component"
    else
        codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$component"
    fi
done

if [[ "$CODESIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - "$APP_DIR"
else
    codesign --force --deep --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"

echo "$APP_DIR"

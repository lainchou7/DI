#!/bin/bash
# Builds DI.app. Needs only the Command Line Tools — no Xcode, no project file.
set -euo pipefail
cd "$(dirname "$0")"

# A plain source checkout must be safe for contributors: use the isolated, offline-friendly
# development flavor unless the maintainer explicitly requests a user release build.
BUILD_FLAVOR="${DI_BUILD_FLAVOR:-development}"
case "$BUILD_FLAVOR" in
    user)
        if [[ "${DI_RELEASE_BUILD:-}" != "1" ]]; then
            echo "The user flavor is reserved for the guarded release script." >&2
            echo "Use ./build-dev.sh for local and contributor builds." >&2
            exit 2
        fi
        APP="DI.app"
        DISPLAY_NAME="DI"
        ICON_FILE="AppIcon"
        UPDATES_PLIST="<true/>"
        TELEMETRY_PLIST="<true/>"
        LOGIN_ITEM_PLIST="<true/>"
        SPARKLE_PLIST='    <key>SUFeedURL</key><string>https://di-6g5.pages.dev/appcast.xml</string>
    <key>SUPublicEDKey</key><string>cqyV5w6BfamZItRAMDbUpKh9dc5laJnUYg/g3JOUWt4=</string>
    <key>SUEnableAutomaticChecks</key><false/>
    <key>SUAllowsAutomaticUpdates</key><true/>
    <key>SUAutomaticallyUpdate</key><true/>'
        ;;
    development)
        APP="Build/Dev/DI.app"
        DISPLAY_NAME="DI Dev"
        ICON_FILE="DevAppIcon"
        UPDATES_PLIST="<false/>"
        TELEMETRY_PLIST="<false/>"
        LOGIN_ITEM_PLIST="<false/>"
        SPARKLE_PLIST='    <key>SUEnableAutomaticChecks</key><false/>
    <key>SUAllowsAutomaticUpdates</key><false/>
    <key>SUAutomaticallyUpdate</key><false/>'
        ;;
    *)
        echo "DI_BUILD_FLAVOR must be 'user' or 'development'." >&2
        exit 2
        ;;
esac
BIN="DI"
BUNDLE_ID="com.lainchou.di"
SPARKLE_ROOT="$PWD/Vendor"
SPARKLE_FRAMEWORK="$SPARKLE_ROOT/Sparkle.framework"
# DI targets the current music-island implementation on macOS 15+.
MIN_MACOS="15.0"
VERSION="${DI_VERSION:-0.1}"
BUILD_NUMBER="${DI_BUILD_NUMBER:-1}"

case "$VERSION" in
    ""|*[!0-9A-Za-z._-]*)
        echo "DI_VERSION may contain only letters, numbers, dots, underscores, and hyphens." >&2
        exit 2
        ;;
esac

case "$BUILD_NUMBER" in
    ""|*[!0-9]*)
        echo "DI_BUILD_NUMBER must contain only digits." >&2
        exit 2
        ;;
esac

if [[ ! -d "$SPARKLE_FRAMEWORK" ]]; then
    echo "Sparkle.framework is missing at $SPARKLE_FRAMEWORK." >&2
    echo "Install the Sparkle distribution into Vendor/Sparkle.framework before building." >&2
    exit 1
fi

mkdir -p "$(dirname "$APP")"
rm -rf "$APP"
mkdir -p "$APP/Contents/Frameworks" "$APP/Contents/MacOS" "$APP/Contents/Resources"

# SwiftUI 宏默认经由独立的 swift-plugin-server 进程展开；某些受限环境（AI 沙箱、CI）
# 会杀掉这个辅助进程，编译就在 @State 一类宏上失败。宏 dylib 以 -load-plugin-library
# 进程内加载后不再依赖外部进程，普通终端里行为不变。找不到 dylib 时照旧走默认路径。
MACRO_LIBRARY_FLAGS=()
for plugin_dir in \
    "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins" \
    "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins"; do
    if [[ -d "$plugin_dir" ]]; then
        for macro_dylib in "$plugin_dir"/lib*.dylib; do
            [[ -e "$macro_dylib" ]] && MACRO_LIBRARY_FLAGS+=(-load-plugin-library "$macro_dylib")
        done
    fi
done

SWIFTC_ARGS=(
    -O -swift-version 5
    -target "$(uname -m)-apple-macos$MIN_MACOS"
    -F "$SPARKLE_ROOT"
    -Xlinker -rpath -Xlinker '@loader_path/../Frameworks'
    -framework WebKit
    -framework Sparkle
)
# Bash 3.2 with `set -u` aborts when an empty array is expanded. Append optional
# macro plugins only when one was found, so CLT-only machines take the normal path.
if [[ "${#MACRO_LIBRARY_FLAGS[@]}" -gt 0 ]]; then
    SWIFTC_ARGS+=("${MACRO_LIBRARY_FLAGS[@]}")
fi
SWIFTC_ARGS+=(-o "$APP/Contents/MacOS/$BIN" Sources/*.swift)
swiftc "${SWIFTC_ARGS[@]}"

ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"

# Both icons are committed assets compiled by icon/build-icon.sh. Development mode uses
# the amber DEV plate while keeping the same App bundle identity and executable.
if [[ "$BUILD_FLAVOR" == "development" ]]; then
    cp icon/DevAppIcon.icns "$APP/Contents/Resources/DevAppIcon.icns"
    cp icon/DevAssets.car "$APP/Contents/Resources/Assets.car"
    cp scripts/restore-user-build.sh "$APP/Contents/Resources/restore-user-build.sh"
    chmod +x "$APP/Contents/Resources/restore-user-build.sh"
else
    cp icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
    cp icon/Assets.car "$APP/Contents/Resources/Assets.car"
fi

# Now-playing adapter (BSD-3-Clause, ungive/mediaremote-adapter). Reading the system
# media session is gated on the caller's signing identifier, so this runs under
# /usr/bin/perl rather than in-process. Kept verbatim, licence included.
cp -R Vendor/MediaRemoteAdapter "$APP/Contents/Resources/MediaRemoteAdapter"

# Folia full-screen lyrics stage (D-086): prebuilt di-stage bundle. The source and
# license boundary are documented in Folia/VENDORED.md. If the bundle is absent,
# Sources/LyricStage.swift uses the native SwiftUI fallback.
if [[ -d Folia/dist-di ]]; then
    cp -R Folia/dist-di "$APP/Contents/Resources/FoliaStage"
    cp Folia/LICENSE "$APP/Contents/Resources/FoliaStage/LICENSE"
    cp Folia/UPSTREAM-NOTICES.md Folia/LICENSE-CONTEXT.md \
        "$APP/Contents/Resources/FoliaStage/"
    cp Folia/VENDORED.md "$APP/Contents/Resources/FoliaStage/VENDORED.md"
    cp Folia/VENDORED.manifest.json "$APP/Contents/Resources/FoliaStage/VENDORED.manifest.json"
    cp Folia/package.json "$APP/Contents/Resources/FoliaStage/package.json"
    cp Folia/package-lock.json "$APP/Contents/Resources/FoliaStage/package-lock.json"
    if [[ -n "${DI_FOLIA_SOURCE_URL:-}" ]]; then
        printf '\n本安装包所带 Folia 舞台的对应源码：\n%s\n' "$DI_FOLIA_SOURCE_URL" \
            >> "$APP/Contents/Resources/FoliaStage/VENDORED.md"
    fi
fi

# Keep the license boundary visible inside the distributed App bundle.
mkdir -p "$APP/Contents/Resources/Licenses"
cp LICENSE "$APP/Contents/Resources/Licenses/GPL-3.0.txt"
cp NOTICE.md "$APP/Contents/Resources/Licenses/DI-NOTICE.md"
cp Vendor/Sparkle-LICENSE.txt "$APP/Contents/Resources/Licenses/Sparkle-LICENSE.txt"
cp Vendor/MediaRemoteAdapter/LICENSE "$APP/Contents/Resources/Licenses/MediaRemoteAdapter-LICENSE.txt"

cat >"$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$DISPLAY_NAME</string>
    <key>CFBundleDisplayName</key><string>$DISPLAY_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleExecutable</key><string>$BIN</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSUIElement</key><true/>
    <key>LSMultipleInstancesProhibited</key><true/>
    <key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.music</string>
    <key>CFBundleIconFile</key><string>$ICON_FILE</string>
    <key>CFBundleIconName</key><string>$ICON_FILE</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSAudioCaptureUsageDescription</key><string>读取 App 的系统音频:驱动 $DISPLAY_NAME 的音乐波纹,并按你的设置调节各个 App 的音量和输出设备。</string>
    <key>NSDownloadsFolderUsageDescription</key><string>托盘会记住你拖进来的文件。允许后,$DISPLAY_NAME 重启后也能继续找到“下载”里的这些文件。</string>
    <key>NSDesktopFolderUsageDescription</key><string>托盘会记住你拖进来的文件。允许后,$DISPLAY_NAME 重启后也能继续找到“桌面”上的这些文件。</string>
    <key>NSDocumentsFolderUsageDescription</key><string>托盘会记住你拖进来的文件。允许后,$DISPLAY_NAME 重启后也能继续找到“文稿”里的这些文件。</string>
    <key>DIAppFlavor</key><string>$BUILD_FLAVOR</string>
    <key>DIUpdatesEnabled</key>$UPDATES_PLIST
    <key>DIUsageTelemetryEnabled</key>$TELEMETRY_PLIST
    <key>DILaunchAtLoginEnabled</key>$LOGIN_ITEM_PLIST
$SPARKLE_PLIST
</dict>
</plist>
PLIST

# A real (if self-signed) identity keeps the system-audio permission attached to the
# same designated requirement across local rebuilds.
# The current machine may have its login keychain unavailable; keep local builds
# usable in that case, while preferring the stable identity whenever it exists.
if security find-identity -v -p codesigning 2>/dev/null \
    | grep -Fq 'Lain Chou Local Codesign'; then
    SIGN_IDENTITY="Lain Chou Local Codesign"
else
    if [[ "$BUILD_FLAVOR" == "user" ]]; then
        echo "Lain Chou Local Codesign is required for user builds." >&2
        exit 1
    fi
    echo "warning: Lain Chou Local Codesign is unavailable; using ad-hoc signing for development"
    SIGN_IDENTITY="-"
fi

SPARKLE_APP="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
for nested in \
    "$SPARKLE_APP/XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
    "$SPARKLE_APP/XPCServices/Installer.xpc/Contents/MacOS/Installer" \
    "$SPARKLE_APP/Updater.app/Contents/MacOS/Updater" \
    "$SPARKLE_APP/XPCServices/Downloader.xpc" \
    "$SPARKLE_APP/XPCServices/Installer.xpc" \
    "$SPARKLE_APP/Updater.app" \
    "$SPARKLE_APP/Autoupdate" \
    "$SPARKLE_APP/Sparkle" \
    "$APP/Contents/Frameworks/Sparkle.framework"; do
    codesign --force --sign "$SIGN_IDENTITY" --options runtime \
        --timestamp=none --preserve-metadata=entitlements "$nested"
done

codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"

echo "built $BUILD_FLAVOR identity at $PWD/$APP"

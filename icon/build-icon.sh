#!/bin/bash
# Regenerates the app icons from code. Needs full Xcode (actool) — unlike the app
# build, which stays Command Line Tools only because the compiled catalogs and .icns
# files are committed. Run after changing makeicon.swift.
#
# Two documents, two catalogs: AppIcon for DI, DevAppIcon (the same icon with an amber
# DEV plate) for DI Dev. build.sh copies each flavor's catalog in as Assets.car and
# names its icon with CFBundleIconName, which is what lets macOS switch appearances.
set -euo pipefail
cd "$(dirname "$0")"

swift makeicon.swift .

compile() {
    local name="$1" catalog="$2"
    local out
    out=$(mktemp -d)
    xcrun actool "$name.icon" --compile "$out" \
        --output-format human-readable-text --notices --warnings --errors \
        --app-icon "$name" --include-all-app-icons \
        --output-partial-info-plist "$out/partial.plist" \
        --platform macosx --minimum-deployment-target 15.0
    cp "$out/Assets.car" "$catalog"
    cp "$out/$name.icns" "$name.icns"
    rm -rf "$out"
}

compile AppIcon Assets.car
compile DevAppIcon DevAssets.car
echo "icons rebuilt: Assets.car + AppIcon.icns, DevAssets.car + DevAppIcon.icns (light/dark/tintable, .icns fallback)"

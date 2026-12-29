#!/bin/bash
# Check the compiled development bundle without launching DI or changing permissions.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $# -gt 1 || ( $# -eq 1 && "$1" != --with-folia ) ]]; then
    printf '%s\n' 'Usage: ./scripts/check-development.sh [--with-folia]' >&2
    exit 2
fi
contents='Build/Dev/DI.app/Contents'
resources="$contents/Resources"
plist="$contents/Info.plist"
check_value() {
    local key="$1" expected="$2" actual
    actual="$(/usr/libexec/PlistBuddy -c "Print :$key" "$plist")"
    if [[ "$actual" != "$expected" ]]; then
        printf 'Unexpected development setting %s\n' "$key" >&2
        exit 1
    fi
}
require_file() {
    [[ -s "$1" ]] || { printf 'Missing or empty file %s\n' "$1" >&2; exit 1; }
}
require_file "$plist"
check_value CFBundleIdentifier com.lainchou.di
check_value CFBundleExecutable DI
check_value DIAppFlavor development
for key in DIUpdatesEnabled DIUsageTelemetryEnabled DILaunchAtLoginEnabled; do
    check_value "$key" false
done
test -x "$contents/MacOS/DI"
test -x "$resources/restore-user-build.sh"
test -x "$resources/MediaRemoteAdapter/mediaremote-adapter.pl"
for file in GPL-3.0.txt DI-NOTICE.md Sparkle-LICENSE.txt MediaRemoteAdapter-LICENSE.txt; do
    require_file "$resources/Licenses/$file"
done
/usr/bin/codesign --verify --deep --strict "Build/Dev/DI.app"
if [[ "${1:-}" == --with-folia || -d "$resources/FoliaStage" || -d Folia/dist-di ]]; then
    stage="$resources/FoliaStage"
    for file in LICENSE LICENSE-CONTEXT.md VENDORED.md VENDORED.manifest.json UPSTREAM-NOTICES.md package.json package-lock.json; do
        require_file "$stage/$file"
        cmp "Folia/$file" "$stage/$file"
    done
    for file in di-stage/index.html licenses/npm-dependencies.md licenses/npm-index.json licenses/nebbiaRaindrop.LICENSE.txt \
        licenses/livingAscii.LICENSE.txt licenses/Metaphor.md licenses/Cappella-avatars.md licenses/Cappella-emoji.md \
        licenses/tune/README.md licenses/tune/ark-pixel-OFL.txt licenses/tune/boutique-bitmap-9x9-OFL.txt \
        licenses/tune/fusion-pixel-OFL.txt licenses/tune/galmuri-OFL.txt; do
        require_file "$stage/$file"
        cmp "Folia/dist-di/$file" "$stage/$file"
    done
    diff -qr Folia/dist-di/assets "$stage/assets"
    diff -qr Folia/dist-di/licenses "$stage/licenses"
    printf '%s\n' 'Folia stage, assets and notices verified.'
fi
printf '%s\n' 'DI development bundle verified.'

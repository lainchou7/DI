#!/bin/bash
# Builds DI.app in development mode without touching the installed /Applications/DI.app.
set -euo pipefail
cd "$(dirname "$0")"

if /usr/bin/pgrep -f "$PWD/Build/Dev/DI.app/Contents/MacOS/DI" >/dev/null 2>&1; then
    echo "The development-mode DI is already running. Quit it before rebuilding." >&2
    exit 3
fi

DI_BUILD_FLAVOR=development ./build.sh

#!/bin/bash
# Daily development entry point. Development mode uses the same DI bundle identity
# with a separate preference and diagnostic domain.
set -euo pipefail
cd "$(dirname "$0")"

./build-dev.sh
/usr/bin/open -n "$PWD/Build/Dev/DI.app" --args --dev

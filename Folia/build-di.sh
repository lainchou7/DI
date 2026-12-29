#!/bin/bash
# Builds the DI stage bundle (Folia/di-stage/) into Folia/dist-di/.
# Uses the Node.js installation on PATH.
set -euo pipefail
cd "$(dirname "$0")"

node node_modules/vite/bin/vite.js build --config vite.di.config.ts "$@"
# Keep notices for images, shaders, fonts and dependencies next to the built stage.
visualizer=src/components/visualizer
mkdir -p dist-di/licenses/tune
cp "$visualizer/nebbia/nebbiaRaindrop.LICENSE.txt" "$visualizer/backgrounds/nomand/ascii/livingAscii.LICENSE.txt" dist-di/licenses/
cp "$visualizer/metaphor/LICENSE.md" dist-di/licenses/Metaphor.md
cp "$visualizer/tune/fonts/README.md" dist-di/licenses/tune/README.md
cp "$visualizer/cappella/avatar/README.md" dist-di/licenses/Cappella-avatars.md
cp "$visualizer/cappella/emo/README.md" dist-di/licenses/Cappella-emoji.md
cp public/licenses/tune/ark-pixel-OFL.txt public/licenses/tune/boutique-bitmap-9x9-OFL.txt \
  public/licenses/tune/fusion-pixel-OFL.txt public/licenses/tune/galmuri-OFL.txt dist-di/licenses/tune/
test -s dist-di/di-stage/index.html
test -s dist-di/licenses/npm-dependencies.md
test -s dist-di/licenses/npm-index.json
# Upstream keeps this editor backup beside the public icon. It is not part of the DI stage.
rm -f dist-di/icon.svg.bak

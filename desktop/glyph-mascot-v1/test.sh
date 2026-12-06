#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VERIFY_DIR="$SCRIPT_DIR/verify-out"
TEST_BIN="$VERIFY_DIR/mascot-unit-tests"
APP_BIN="$SCRIPT_DIR/dist/GlyphMatterMascot.app/Contents/MacOS/GlyphMatterMascot"

mkdir -p "$VERIFY_DIR"

/usr/bin/xcrun --sdk macosx swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -framework AppKit -framework AVFoundation -framework Metal -framework MetalKit -framework CoreText -framework ImageIO -framework UniformTypeIdentifiers -framework ApplicationServices -framework NaturalLanguage \
  "$SCRIPT_DIR/Sources/Matter.swift" \
  "$SCRIPT_DIR/Sources/SurfaceReference.swift" \
  "$SCRIPT_DIR/Sources/WordSurfaceReference.swift" \
  "$SCRIPT_DIR/Sources/CreatureRigReference.swift" \
  "$SCRIPT_DIR/Sources/CameraFraming.swift" \
  "$SCRIPT_DIR/Sources/AmbientWatcher.swift" \
  "$SCRIPT_DIR/Sources/GlobalEnterBridge.swift" \
  "$SCRIPT_DIR/Sources/MascotSound.swift" \
  "$SCRIPT_DIR/Sources/ProceduralSDFModeler.swift" \
  "$SCRIPT_DIR/Sources/VertexModelerClient.swift" \
  "$SCRIPT_DIR/Sources/MascotRenderer.swift" \
  "$SCRIPT_DIR/Tests/MascotTests.swift" \
  -o "$TEST_BIN"

"$TEST_BIN"

if [[ ! -x "$APP_BIN" ]]; then
  bash "$SCRIPT_DIR/build.sh"
fi

"$APP_BIN" --verify-png "$VERIFY_DIR"

for name in jellyfish-transparent.png jellyfish-on-light.png bird-on-dark.png butterfly-on-light.png jellyfish-mincho.png specimen-card.png coffee-cup-sdf.png coffee-cup-outline-on.png cat-sdf.png; do
  path="$VERIFY_DIR/$name"
  if [[ ! -s "$path" ]]; then
    echo "Missing or empty PNG: $path" >&2
    exit 1
  fi
  ls -lh "$path"
done

echo "All Mascot tests and GPU offscreen PNG exports succeeded!"

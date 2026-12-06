#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_OUT="${1:-$SCRIPT_DIR/dist/GlyphMatterMascot.app}"

rm -rf "$APP_OUT"
mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources"

/usr/bin/ditto --noextattr --norsrc "$SCRIPT_DIR/Info.plist" "$APP_OUT/Contents/Info.plist"
/usr/bin/ditto --noextattr --norsrc "$SCRIPT_DIR/Sources/MascotGlyphs.metal" "$APP_OUT/Contents/Resources/MascotGlyphs.metal"
/usr/bin/plutil -lint "$APP_OUT/Contents/Info.plist"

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
  "$SCRIPT_DIR/Sources/main.swift" \
  -o "$APP_OUT/Contents/MacOS/GlyphMatterMascot"

/usr/bin/codesign --force --sign - "$APP_OUT"
/usr/bin/codesign --verify --strict "$APP_OUT"
echo "Built: $APP_OUT"

if [[ -z "${1:-}" ]]; then
  USER_APP="$HOME/Applications/GlyphMatterMascot.app"
  mkdir -p "$HOME/Applications"
  rm -rf "$USER_APP"
  /usr/bin/ditto --noextattr --norsrc "$APP_OUT" "$USER_APP"
  /usr/bin/codesign --force --sign - "$USER_APP"
  /usr/bin/codesign --verify --strict "$USER_APP"
  echo "Installed: $USER_APP"
fi

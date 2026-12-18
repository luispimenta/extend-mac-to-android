#!/bin/bash
# Regenera mac/AppIcon.icns e assets/hero.png a partir dos SVGs. Requer: brew install librsvg
set -euo pipefail
cd "$(dirname "$0")"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
SET="$TMP/AppIcon.iconset"; mkdir "$SET"
for s in 16 32 128 256 512; do
  rsvg-convert -w $s -h $s icon.svg -o "$SET/icon_${s}x${s}.png"
  rsvg-convert -w $((s * 2)) -h $((s * 2)) icon.svg -o "$SET/icon_${s}x${s}@2x.png"
done
iconutil -c icns "$SET" -o ../mac/AppIcon.icns
rsvg-convert -w 1600 hero.svg -o hero.png

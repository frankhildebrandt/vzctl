#!/bin/bash
# Regenerates every logo derivative from the sources in branding/.
# Run after changing a branding/*.svg file and commit the results.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
brand="$root/branding"
mint="#3db89a"

mkdir -p "$root/apps/docs/public" "$root/apps/vzctl-ui/src/assets" "$root/apps/vzctl-macos/AppIcon.icon/Assets"

install -m 644 "$brand/vzctl-favicon.svg" "$root/apps/docs/public/favicon.svg"
install -m 644 "$brand/vzctl-mark.svg" "$root/apps/vzctl-ui/src/assets/vzctl-mark.svg"
sed "s/currentColor/$mint/" "$brand/vzctl-mark.svg" > "$root/apps/vzctl-macos/AppIcon.icon/Assets/mark.svg"

cd "$root/apps/vzctl-ui"
npx --no-install tauri icon "$brand/vzctl-app-icon.svg"

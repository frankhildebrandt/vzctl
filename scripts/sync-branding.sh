#!/bin/bash
# Regenerates every logo derivative from the sources in branding/.
# Run after changing a branding/*.svg file and commit the results.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
brand="$root/branding"
mint="#3db89a"

mkdir -p "$root/apps/docs/public" "$root/apps/vzctl-macos/AppIcon.icon/Assets"

install -m 644 "$brand/vzctl-favicon.svg" "$root/apps/docs/public/favicon.svg"
sed "s/currentColor/$mint/" "$brand/vzctl-mark.svg" > "$root/apps/vzctl-macos/AppIcon.icon/Assets/mark.svg"

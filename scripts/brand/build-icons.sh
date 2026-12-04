#!/bin/sh
# Regenerates every vzctl icon from scripts/brand/render-icon.swift:
# native app (.icns), Tauri compat bundle, docs logo and favicon.
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/vzctl-icons.XXXXXX")
trap 'rm -rf "$work"' EXIT
render() { swift "$root/scripts/brand/render-icon.swift" "$@"; }

render "$work/icon-1024.png" 1024
set=$work/icon.iconset
mkdir "$set"
for px in 16 32 128 256 512; do
    render "$set/icon_${px}x${px}.png" "$px"
    render "$set/icon_${px}x${px}@2x.png" $((px * 2))
done
mkdir -p "$root/apps/vzctl-macos/AppIcon"
iconutil -c icns "$set" -o "$root/apps/vzctl-macos/AppIcon/icon.icns"

tauri=$root/apps/vzctl-ui/src-tauri/icons
cp "$root/apps/vzctl-macos/AppIcon/icon.icns" "$tauri/icon.icns"
cp "$set/icon_32x32.png" "$tauri/32x32.png"
cp "$set/icon_128x128.png" "$tauri/128x128.png"
cp "$set/icon_128x128@2x.png" "$tauri/128x128@2x.png"
cp "$work/icon-1024.png" "$tauri/icon.png"

render "$root/apps/docs/public/icon.png" 256
render "$root/apps/docs/public/favicon.png" 64
echo "icons written"

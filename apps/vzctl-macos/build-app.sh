#!/bin/bash
set -euo pipefail

package=$(cd "$(dirname "$0")" && pwd)
swift build --package-path "$package" -c release --product vzctl-macos -Xswiftc -warnings-as-errors
bin=$(swift build --package-path "$package" -c release --show-bin-path)
app="$package/.build/vzctl Native Beta.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/vzctl-macos" "$app/Contents/MacOS/vzctl-macos"
install -m 644 "$package/Info.plist" "$app/Contents/Info.plist"
install -m 644 "$package/../vzctl-ui/src-tauri/icons/icon.icns" "$app/Contents/Resources/icon.icns"
install -m 644 "$package/.build/checkouts/Yams/LICENSE" "$app/Contents/Resources/Yams-LICENSE.txt"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
echo "$app"

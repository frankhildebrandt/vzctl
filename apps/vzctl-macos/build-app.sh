#!/bin/bash
set -euo pipefail

package=$(cd "$(dirname "$0")" && pwd)
swift build --package-path "$package" -c release --product vzctl-macos -Xswiftc -warnings-as-errors
bin=$(swift build --package-path "$package" -c release --show-bin-path)
destination="$package/.build/vzctl Native Beta.app"
stage=$(mktemp -d "$package/.build/native-bundle.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/vzctl Native Beta.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/vzctl-macos" "$app/Contents/MacOS/vzctl-macos"
install -m 644 "$package/Info.plist" "$app/Contents/Info.plist"
install -m 644 "$package/../vzctl-ui/src-tauri/icons/icon.icns" "$app/Contents/Resources/icon.icns"
mkdir -p "$app/Contents/Resources/Demo"
install -m 644 "$package/../../examples/edge-dmz/hypernetwork.config.yaml" "$app/Contents/Resources/Demo/hypernetwork.config.yaml"
install -m 644 "$package/../../examples/edge-dmz/.vzctl/diagram.json" "$app/Contents/Resources/Demo/diagram.json"
npm --prefix "$package/../vzctl-ui" run build:native-embeds -- --outDir "$app/Contents/Resources/NativeEmbeds"
install -m 644 "$package/.build/checkouts/Yams/LICENSE" "$app/Contents/Resources/Yams-LICENSE.txt"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --strict "$app"
# Both directories are on the same volume. Only publish a complete signed bundle.
swift -e '
import Darwin
let source = CommandLine.arguments[1], destination = CommandLine.arguments[2]
if renamex_np(source, destination, UInt32(RENAME_EXCL)) != 0 {
    guard errno == EEXIST, renamex_np(source, destination, UInt32(RENAME_SWAP)) == 0 else {
        perror("publish native app")
        exit(EXIT_FAILURE)
    }
}
' "$app" "$destination"
echo "$destination"

#!/bin/bash
set -euo pipefail

package=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$package/../.." && pwd)
case "${1:-}" in
    "") product="vzctl Native Beta" ;;
    --production) product=vzctl ;;
    *) echo "usage: $0 [--production]" >&2; exit 2 ;;
esac
swift build --package-path "$package" --only-use-versions-from-resolved-file -c release --product vzctl-macos -Xswiftc -warnings-as-errors
bin=$(swift build --package-path "$package" -c release --show-bin-path)
destination="$package/.build/$product.app"
stage=$(mktemp -d "$package/.build/native-bundle.XXXXXX")
trap 'rm -rf -- "$stage"' EXIT
app="$stage/$product.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
sparkle="$package/.build/artifacts/sparkle/Sparkle"
ditto "$sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
install -m 644 "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
install -m 755 "$bin/vzctl-macos" "$app/Contents/MacOS/vzctl-macos"
install -m 644 "$package/Info.plist" "$app/Contents/Info.plist"
xcrun actool "$package/AppIcon.icon" --compile "$app/Contents/Resources" --app-icon AppIcon \
    --platform macosx --target-device mac --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$stage/icon-info.plist" --output-format human-readable-text >/dev/null
mkdir -p "$app/Contents/Resources/Demo"
install -m 644 "$package/../../examples/edge-dmz/hypernetwork.config.yaml" "$app/Contents/Resources/Demo/hypernetwork.config.yaml"
install -m 644 "$package/../../examples/edge-dmz/.vzctl/diagram.json" "$app/Contents/Resources/Demo/diagram.json"
install -m 644 "$package/.build/checkouts/Yams/LICENSE" "$app/Contents/Resources/Yams-LICENSE.txt"
install -m 644 "$package/Licenses/LibYAML-LICENSE.txt" "$app/Contents/Resources/"
install -m 644 "$package/.build/checkouts/SwiftTerm/LICENSE" "$app/Contents/Resources/SwiftTerm-LICENSE.txt"
install -m 644 "$package/Licenses/Ghostty-LICENSE.txt" "$app/Contents/Resources/"
if [[ "$product" == vzctl ]]; then
    version=$(node -p "require(process.argv[1]).version" "$package/../vzctl-ui/package.json")
    plist="$app/Contents/Info.plist"
    plutil -replace CFBundleIdentifier -string dev.vzctl.ui "$plist"
    plutil -replace CFBundleName -string vzctl "$plist"
    plutil -replace CFBundleShortVersionString -string "$version" "$plist"
    plutil -replace CFBundleVersion -string "$version" "$plist"
    if [[ -n ${SPARKLE_PUBLIC_KEY:-} ]]; then
        python3 "$root/scripts/sparkle_update.py" configure "$plist"
    fi
    install -m 644 "$root/dist/native/THIRD_PARTY_LICENSES" "$app/Contents/Resources/"
    "$root/scripts/sign-macos.sh" app "$app"
else
    APPLE_SIGNING_IDENTITY= "$root/scripts/sign-macos.sh" app "$app"
fi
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

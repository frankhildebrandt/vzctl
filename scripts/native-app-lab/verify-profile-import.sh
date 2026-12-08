#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/apps/vzctl-macos/.build/vzctl Native Beta.app"
codesign --verify --strict "$app"
dir=$(mktemp -d /tmp/vz-import.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
copy="$dir/Profile.app"
ditto "$app" "$copy"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.vzctl.fixture.$(uuidgen)" "$copy/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$copy"
codesign --verify --strict "$copy"
if [[ $# -eq 1 ]]; then
    cp "$1" "$dir/profile.json"
else
    mkdir "$dir/edge-dmz"
    echo 'spec: {}' > "$dir/edge-dmz/hypernetwork.config.yaml"
    echo '{"version":1,"projects":[{"path":"'"$dir"'/edge-dmz","name":"edge-dmz","openedAt":123}],"settings":{"locale":"deDE","theme":"business-gray"}}' > "$dir/profile.json"
fi
swiftc -warnings-as-errors "$root/scripts/native-app-lab/accessibility.swift" \
    "$root/scripts/native-app-lab/owned-app.swift" "$root/scripts/native-app-lab/verify-profile-import.swift" \
    "$root/apps/vzctl-macos/Tests/SupervisorKitTests/WireFixture.swift" -o "$dir/verify"
"$dir/verify" "$copy" "$dir"

#!/bin/bash
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/apps/vzctl-macos/.build/vzctl Native Beta.app"
codesign --verify --strict "$app"
dir=$(mktemp -d /tmp/vz-diagnostics.XXXXXXXX)
trap 'rm -rf "$dir"' EXIT
copy="$dir/Diagnostics.app"
ditto "$app" "$copy"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.vzctl.fixture.$(uuidgen)" "$copy/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$copy"
codesign --verify --strict "$copy"
swiftc -warnings-as-errors "$root/scripts/native-app-lab/accessibility.swift" "$root/scripts/native-app-lab/owned-app.swift" "$root/scripts/native-app-lab/verify-diagnostics.swift" \
    "$root/daemon/Sources/VzSupervisor/ScopedFiles.swift" "$root/scripts/native-app-lab/diagnostics-fixture.swift" "$root/apps/vzctl-macos/Tests/SupervisorKitTests/WireFixture.swift" -o "$dir/verify"
"$dir/verify" "$copy" "$dir"

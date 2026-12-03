#!/bin/bash
set -euo pipefail

mode=${1:-diagnostics}
if [[ $# != 0 && ( $# != 1 || ( $mode != settings-restart && $mode != --probe-settings ) ) ]]; then
    echo "usage: $0 [settings-restart|--probe-settings]" >&2; exit 2
fi
if [[ $mode == settings-restart ]]; then
    [[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS &&
       $(sw_vers -productVersion) == 26.* ]] || { echo 'Settings window restarts require GitHub-hosted macOS 26.' >&2; exit 2; }
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
app="$root/apps/vzctl-macos/.build/vzctl Native Beta.app"
dir=$(mktemp -d /tmp/vz-diagnostics.XXXXXXXX)
domain="dev.vzctl.fixture.$(uuidgen)"
trap 'rm -rf "$dir"' EXIT
copy="$dir/Diagnostics.app"
if [[ $mode == --probe-settings ]]; then
    trap '/usr/bin/defaults delete "$domain" >/dev/null 2>&1 || true; rm -rf "$dir"' EXIT
    mkdir -p "$copy/Contents/MacOS"
    cp "$root/apps/vzctl-macos/Info.plist" "$copy/Contents/Info.plist"
    binary="$copy/Contents/MacOS/vzctl-macos"
    swiftc -warnings-as-errors "$root/apps/vzctl-macos/Sources/SupervisorKit/NativePreferences.swift" \
        "$root/scripts/native-app-lab/probe-settings.swift" -o "$binary"
else
    codesign --verify --strict "$app"
    ditto "$app" "$copy"
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $domain" "$copy/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$copy"
codesign --verify --strict "$copy"
if [[ $mode == --probe-settings ]]; then
    "$binary" -AppleLanguages '(de)' choose
    "$binary" -AppleLanguages '(de)' restore
    "$binary" -AppleLanguages '(en)' follow
    exit
fi
swiftc -warnings-as-errors "$root/scripts/native-app-lab/accessibility.swift" "$root/scripts/native-app-lab/owned-app.swift" "$root/scripts/native-app-lab/verify-diagnostics.swift" \
    "$root/scripts/native-app-lab/verify-settings-restart.swift" "$root/daemon/Sources/VzSupervisor/ScopedFiles.swift" \
    "$root/scripts/native-app-lab/diagnostics-fixture.swift" "$root/apps/vzctl-macos/Tests/SupervisorKitTests/WireFixture.swift" -o "$dir/verify"
"$dir/verify" "$copy" "$dir" "$@"

#!/bin/bash
# Real signed-window round trip against one disposable M0 supervisor. No installed application is opened.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
[[ $# == 2 ]] || { echo "usage: $0 'vzctl Native Beta.app' 'vzctl Switchtest.app'" >&2; exit 2; }
native=$1
tauri=$2
export VZCTL_LAB_SUPERVISOR_BIN=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
validator=${VZCTL_LAB_CLI_BIN:-$repo/target/release/vzctl}
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$native/Contents/Info.plist") == dev.vzctl.ui.native-beta &&
   $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$tauri/Contents/Info.plist") == dev.vzctl.ui.switchtest ]] ||
    { echo "Expected the native beta and a separately built Tauri switchtest bundle." >&2; exit 2; }
codesign --verify --deep --strict "$native"
codesign --verify --deep --strict "$tauri"
[[ -x "$validator" ]] || { echo "Build the vzctl CLI or set VZCTL_LAB_CLI_BIN." >&2; exit 2; }
lab=$("$here/lab.sh" create)
trap '"$here/lab.sh" destroy "$lab"' EXIT
copy="$lab/Switch Native.app"
ditto "$native" "$copy"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.vzctl.fixture.switch.$(uuidgen)" "$copy/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$copy"
codesign --verify --deep --strict "$copy"
export VZCTL_LAB_CLI_BIN="$lab/operations-worker"
swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/operations-worker.swift" \
    "$repo/daemon/Sources/VzDaemonKit/SocketIO.swift" -o "$VZCTL_LAB_CLI_BIN"
swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/accessibility.swift" \
    "$here/owned-app.swift" "$here/check-client-switch.swift" -o "$lab/check-client-switch"
"$here/lab.sh" start "$lab"
"$lab/check-client-switch" "$copy" "$tauri" "$lab"
VZCTL_STATE_DIR="$lab/state" VZCTL_API_LISTEN="unix:$lab/state/api.sock" "$validator" validate -C "$lab/project/edge-dmz" --format json

#!/bin/bash
# Installs only in the macos-26 GitHub-hosted package acceptance job.
set -euo pipefail
fail() { echo "Package smoke: $*" >&2; exit 1; }
[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   ${GITHUB_JOB:-} == package-smoke && $(sw_vers -productVersion) == 26.* ]] || {
    echo 'Requires the disposable macos-26 GitHub Actions package-smoke job.' >&2; exit 2;
}
[[ $(stat -f%Su /dev/console) == "$(id -un)" ]] || { echo "missing runner GUI login" >&2; exit 1; }
[[ ! -e /Applications/vzctl.app && ! -e "$HOME/Applications/vzctl.app" ]]
work=$(mktemp -d "$RUNNER_TEMP/package-smoke.XXXXXX")
cd "$(dirname "$0")/.."
native=dist/vzctl-dev-darwin-arm64-native
compat=dist/vzctl-dev-darwin-arm64-tauri-compat
cp -R examples/edge-dmz "$work/project"
manifest="$work/project/hypernetwork.config.yaml"
original=$(shasum -a 256 "$manifest")
version=$(node -p "require('./apps/vzctl-ui/package.json').version")
echo "$(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m), $(git rev-parse HEAD)"

# Launch the exact mounted bundle and terminate only the instance opened here.
mount="$work/mount"
mkdir "$mount"
hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$native.dmg"
trap 'hdiutil detach "$mount"' EXIT
cmp "$native.pkg" "$mount/Install vzctl.pkg"
diff -qr "$(PACKAGE_UI=native scripts/package-macos.sh --app-path)" "$mount/vzctl.app"
codesign --verify --deep --strict "$mount/vzctl.app"
swift - "$mount/vzctl.app" <<'SWIFT'
import AppKit
import Foundation

let url = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
let configuration = NSWorkspace.OpenConfiguration()
configuration.createsNewApplicationInstance = true
let app: NSRunningApplication = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
guard app.bundleURL?.resolvingSymlinksInPath() == url, app.bundleIdentifier == "dev.vzctl.ui"
else { exit(1) }
for _ in 0..<100 where !app.isFinishedLaunching && !app.isTerminated {
    try await Task.sleep(for: .milliseconds(100))
}
guard app.isFinishedLaunching, !app.isTerminated, app.terminate() else { exit(1) }
for _ in 0..<100 where !app.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
guard app.isTerminated else { exit(1) }
SWIFT
hdiutil detach "$mount"
trap - EXIT

install_and_check() {
    local pkg=$1 variant=$2 executable=$3
    local project="${manifest%/*}"
    sudo -n /usr/sbin/installer -pkg "$pkg" -target /
    for app in /Applications/vzctl.app "$HOME/Applications/vzctl.app"; do
        [[ $(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist") == "$executable" ]]
        [[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "$version" ]]
        codesign --verify --deep --strict "$app"
    done
    jq -e --arg variant "$variant" '.package_ui == $variant' /usr/local/share/vzctl/VERSION.json >/dev/null ||
        fail "cannot verify installed package variant $variant"
    [[ $(/usr/local/bin/vzctl version --format human) == "vzctl $version" ]] ||
        fail "the installed CLI should report version $version"
    /usr/local/bin/vzctl validate -C "$project" --format json
    for service in net edge supervisor; do
        launchctl print "gui/$(id -u)/com.vzctl.$service" >/dev/null
    done
    local socket="$HOME/Library/Application Support/vzctl/api.sock"
    curl -qfsS --noproxy '*' --unix-socket "$socket" --max-time 10 http://localhost/v1/version |
        jq -e --arg v "$version" '. == $v'
    /usr/local/bin/vzctl vm list --format json
    [[ $(shasum -a 256 "$manifest") == "$original" ]]
    echo "Installed $variant $version; CLI, supervisor and project verified."
}
install_and_check "$native.pkg" native vzctl-macos
install_and_check "$compat.pkg" tauri-compat vzctl-ui
install_and_check "$native.pkg" native vzctl-macos

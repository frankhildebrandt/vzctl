#!/bin/bash
# Both installation paths require a fresh GitHub-hosted macOS runner.
set -euo pipefail
fail() { echo "Package smoke: $*" >&2; exit 1; }

# macOS keeps a volume busy for a moment after an app from it has quit.
eject() {
    for _ in {1..15}; do
        hdiutil detach "$1" && return
        sleep 2
    done
    fail "cannot eject $1"
}

[[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted &&
   $(sw_vers -productVersion) == 26.* ]] || {
    echo 'Requires a disposable macOS 26 package acceptance runner.' >&2; exit 2;
}
case ${GITHUB_JOB:-} in
    package-smoke) [[ $# == 0 ]] || exit 2 ;;
    package-upgrade) [[ $# == 3 && $1 == --upgrade-from && -f $2 && -d $3 ]] || exit 2 ;;
    *) exit 2 ;;
esac
[[ $(stat -f%Su /dev/console) == "$(id -un)" ]] || { echo "missing runner GUI login" >&2; exit 1; }
[[ ! -e /Applications/vzctl.app && ! -e "$HOME/Applications/vzctl.app" ]] || fail "expected a clean runner"
work=$(mktemp -d "$RUNNER_TEMP/package-smoke.XXXXXX")
cd "$(dirname "$0")/.."
native=dist/vzctl-dev-darwin-arm64-native
socket="$HOME/Library/Application Support/vzctl/api.sock"
version=$(python3 scripts/package-metadata.py --source-version .)
echo "$(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m), $(git rev-parse HEAD)"

if [[ $GITHUB_JOB == package-smoke ]]; then
    project="$work/project"
    cp -R examples/edge-dmz "$project"
else
    baseline=$2
    fixture=$3
    project="$work/registry/primary"
    mkdir "$work/registry"
    for name in primary standby; do
        folder="$work/registry/$name"
        cp -R "$fixture" "$folder"
        printf '\n# Package upgrade fixture %s\n' "$name" >> "$folder/hypernetwork.config.yaml"
    done
    printf '\n' >> "$work/registry/standby/.vzctl/diagram.json"
    sudo -n /usr/sbin/installer -pkg "$baseline" -target /
    [[ $(plutil -extract CFBundleExecutable raw /Applications/vzctl.app/Contents/Info.plist) == vzctl-ui ]] ||
        fail "the published installer did not install the Tauri app"
    # Older installers return as soon as the supervisor has been started.
    curl -qfsS --noproxy '*' --unix-socket "$socket" --retry 20 --retry-delay 1 \
        --retry-all-errors --max-time 2 http://localhost/v1/stacks >/dev/null
    /usr/local/bin/vzctl validate -C "$project" --format json
    bash scripts/check-package-projects.sh register "$socket" "$work/registry"
fi
manifest="$project/hypernetwork.config.yaml"
original=$(shasum -a 256 "$manifest")

check_clean_dmg_launch() {
    # Launch the exact mounted bundle and terminate only the instance opened here.
    mount="$work/mount"
    mkdir "$mount"
    hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$native.dmg"
    trap 'eject "$mount"' EXIT
    cmp "$native.pkg" "$mount/Install vzctl.pkg"
    diff -qr "$(scripts/package-macos.sh --app-path)" "$mount/vzctl.app"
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
    trap - EXIT
    eject "$mount"
}

install_and_check() {
    sudo -n /usr/sbin/installer -pkg "$native.pkg" -target /
    for app in /Applications/vzctl.app "$HOME/Applications/vzctl.app"; do
        [[ $(plutil -extract CFBundleExecutable raw "$app/Contents/Info.plist") == vzctl-macos ]] ||
            fail "$app should contain vzctl-macos"
        [[ $(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist") == "$version" ]] ||
            fail "$app should report version $version"
        codesign --verify --deep --strict "$app"
    done
    jq -e '.package_ui == "native"' /usr/local/share/vzctl/VERSION.json >/dev/null ||
        fail "cannot verify the installed native package"
    [[ $(/usr/local/bin/vzctl version --format human) == "vzctl $version" ]] ||
        fail "the installed CLI should report version $version"
    /usr/local/bin/vzctl validate -C "$project" --format json
    for service in net edge supervisor; do
        launchctl print "gui/$(id -u)/com.vzctl.$service" >/dev/null
    done
    curl -qfsS --noproxy '*' --unix-socket "$socket" --max-time 10 http://localhost/v1/version |
        jq -e --arg v "$version" '. == $v'
    /usr/local/bin/vzctl vm list --format json
    [[ $(shasum -a 256 "$manifest") == "$original" ]] || fail "$manifest changed during installation"
    if [[ $GITHUB_JOB == package-upgrade ]]; then
        bash scripts/check-package-projects.sh verify "$socket" "$work/registry"
    fi
    echo "Installed native $version; CLI, supervisor and project verified."
}
if [[ $GITHUB_JOB == package-smoke ]]; then
    check_clean_dmg_launch
fi
install_and_check

#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
app=${1:-"$repo/apps/vzctl-macos/.build/vzctl Native Beta.app"}
suite=${2:-all}
case "$suite" in all|dashboard|vm-management|standalone-vm|running-replacement) ;; *) echo "Unknown workspace suite: $suite" >&2; exit 2 ;; esac
if [[ $app != --probe ]]; then
    [[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS &&
       $(sw_vers -productVersion) == 26.* ]] || { echo 'Workspace window acceptance requires GitHub-hosted macOS 26. Use --probe locally.' >&2; exit 2; }
fi
if [[ $app != --probe && ${VZCTL_LAB_OPEN_INGRESS:-} == 1 ]]; then
    [[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS ]] || {
        echo 'Ingress browser acceptance requires an explicitly opted-in GitHub-hosted macOS runner.' >&2
        exit 2
    }
fi
export VZCTL_LAB_SUPERVISOR_BIN=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
export VZCTL_LAB_CLI_BIN=${VZCTL_LAB_CLI_BIN:-$repo/target/release/vzctl}
[[ -x $VZCTL_LAB_SUPERVISOR_BIN && -x $VZCTL_LAB_CLI_BIN ]] || { echo 'Build the supervisor and CLI or set VZCTL_LAB_SUPERVISOR_BIN and VZCTL_LAB_CLI_BIN.' >&2; exit 2; }
if [[ $app != --probe ]]; then codesign --verify --deep --strict "$app"; fi
lab=$("$here/lab.sh" create)
/bin/sleep 600 &
standin=$!
python3 "$here/check-workspace-fixture.py" "$lab" dataplane &
dataplane=$!
events=
cleanup() {
    if [[ $? != 0 && -f "$lab/supervisor.log" ]]; then tail -n 25 "$lab/supervisor.log" >&2; fi
    for pid in "$events" "$standin" "$dataplane"; do
        [[ -n $pid ]] || continue
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    done
    "$here/lab.sh" destroy "$lab"
}
trap cleanup EXIT
printf '%s\n' "$standin" > "$lab/stand-in.pid"
for ((i=0; i<100; i++)); do
    [[ -S "$lab/state/net.sock" && -S "$lab/state/edge.sock" ]] && break
    sleep 0.05
done
[[ -S "$lab/state/net.sock" && -S "$lab/state/edge.sock" ]] || { echo 'Missing fixture sockets.' >&2; exit 1; }
# Same file and UDS restrictions as M0. The CLI queries APFS via stat/mount
# and creates its disposable NoCloud ISO using hdiutil makehybrid.
cp "$here/lab.sh" "$lab/lab.sh"
cp "$here/supervisor.sb" "$lab/supervisor.sb"
cat >> "$lab/supervisor.sb" <<'PROFILE'
(allow process-exec* (literal "/usr/bin/stat") (literal "/sbin/mount") (literal "/usr/bin/hdiutil"))
PROFILE
# vm.start always launches the helper beside the supervisor executable.
# Put only the process fixture there, inside this lab's sandbox.
cp "$VZCTL_LAB_SUPERVISOR_BIN" "$lab/vz-supervisor"
export VZCTL_LAB_SUPERVISOR_BIN="$lab/vz-supervisor"
swiftc -module-cache-path "$lab/module-cache" -warnings-as-errors "$here/standalone-vm-helper.swift" \
    "$repo/daemon/Sources/VzDaemonKit/SocketIO.swift" "$repo/daemon/Sources/VzDaemonKit/StateFileName.swift" -o "$lab/vz-helper"
echo '(allow process-exec* (literal (string-append (param "LAB") "/vz-helper")))' >> "$lab/supervisor.sb"
"$lab/lab.sh" start "$lab"
/usr/bin/curl -qfsSN --noproxy '*' --unix-socket "$lab/state/api.sock" -D "$lab/events.headers" \
    'http://localhost/v1/events?filter=vm.state' > "$lab/vm-state.sse" &
events=$!
for ((i=0; i<100; i++)); do
    if grep -qi 'text/event-stream' "$lab/events.headers" 2>/dev/null; then break; fi
    sleep 0.05
done
grep -qi 'text/event-stream' "$lab/events.headers" || { echo 'Missing VM event stream.' >&2; exit 1; }
python3 "$here/check-workspace-fixture.py" "$lab" empty
if [[ $app == --probe || ${VZCTL_LAB_OPEN_INGRESS:-} == 1 ]]; then
    swiftc -module-cache-path "$lab/module-cache" -warnings-as-errors \
        "$here/accessibility.swift" "$here/owned-app.swift" "$here/check-ingress-browser.swift" \
        "$repo/apps/vzctl-macos/Tests/SupervisorKitTests/WireFixture.swift" -o "$lab/check-ingress"
fi
if [[ $app == --probe ]]; then
    python3 "$here/check-workspace-fixture.py" "$lab" populate
    python3 "$here/check-workspace-fixture.py" "$lab" probe
    "$lab/check-ingress" --probe
    exit 0
fi
copy="$lab/Workspace.app"
ditto "$app" "$copy"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier dev.vzctl.fixture.workspace.$(uuidgen)" "$copy/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$copy"
codesign --verify --deep --strict "$copy"
browser_status=0
if [[ ${VZCTL_LAB_OPEN_INGRESS:-} == 1 ]]; then
    "$lab/check-ingress" --browser "$copy" || browser_status=$?
fi
swiftc -module-cache-path "$lab/module-cache" -warnings-as-errors "$here/accessibility.swift" "$here/owned-app.swift" "$here/check-workspace.swift" -o "$lab/check"
"$lab/check" "$copy" "$lab" "$here/check-workspace-fixture.py" "$suite"
exit "$browser_status"

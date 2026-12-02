#!/bin/bash
set -euo pipefail
[[ $# == 1 || $# == 2 ]] || { echo "usage: $0 'vzctl Native Beta.app' [runs|operations|management|units|logs]" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
m0=${VZCTL_M0_LAB_DIR:-$here}
[[ -x "$m0/lab.sh" ]] || { echo "Set VZCTL_M0_LAB_DIR to the M0 lab scripts." >&2; exit 2; }
export VZCTL_LAB_SUPERVISOR_BIN=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
export VZCTL_LAB_CLI_BIN=${VZCTL_LAB_CLI_BIN:-$repo/target/release/vzctl}
lab=$("$m0/lab.sh" create)
primary=
second=
cleanup() {
    for pid in "$second" "$primary"; do
        if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    done
    "$m0/lab.sh" destroy "$lab"
}
trap cleanup EXIT
# With M0 extracted below .build, git archive resolves its working-directory
# prefix there. Supply the original repository fixture if that archive was empty.
if [[ ! -f "$lab/project/edge-dmz/hypernetwork.config.yaml" ]]; then
    git -C "$repo" archive HEAD:examples/edge-dmz | tar -xf - -C "$lab/project/edge-dmz"
fi
swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/owned-app.swift" "$here/measure-native.swift" -o "$lab/measure"
if [[ ${2:-} == operations ]]; then
    validator=$VZCTL_LAB_CLI_BIN
    [[ -x "$validator" ]] || { echo "Build the CLI for scaffold validation: $validator" >&2; exit 2; }
    export VZCTL_LAB_CLI_BIN="$lab/operations-worker"
    swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/operations-worker.swift" \
        "$repo/daemon/Sources/VzDaemonKit/SocketIO.swift" -o "$VZCTL_LAB_CLI_BIN"
    "$m0/lab.sh" start "$lab"
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" operations
    VZCTL_STATE_DIR="$lab/state" "$validator" validate -C "$lab/project/native-created" --format json
    exit 0
fi
"$m0/lab.sh" start "$lab"
fixture() { python3 "$here/measure-native-fixture.py" "$1" "$lab" "$m0"; }
wait_for_source() {
    for ((i=0; i<100; i++)); do
        if /usr/bin/curl -q -fsS --noproxy '*' --unix-socket "$lab/state/api.sock" --max-time 1 \
           "http://localhost/v1/vms/$1%2Fhost/guest-services" 2>/dev/null | /usr/bin/grep -q "$2"; then return; fi
        sleep 0.1
    done
    echo "Missing fixture: $1/$2" >&2; return 1
}
python3 "$here/measure-native-fixture.py" primary "$lab" "$m0" >"$lab/primary.log" 2>&1 &
primary=$!
wait_for_source edge-dmz native-app-lab
if [[ ${2:-} == units ]]; then
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" units
    exit 0
fi
if [[ ${2:-} != management && ${2:-} != logs ]]; then
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" "${2:-5}"
fi
# Add the second project and stopped VM only after the performance comparison.
fixture stopped
if [[ ${2:-} != management && ${2:-} != logs ]]; then
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" recovery
fi
python3 "$here/measure-native-fixture.py" second "$lab" "$m0" >"$lab/second.log" 2>&1 &
second=$!
wait_for_source edge-alt native-app-alt
if [[ ${2:-} == logs ]]; then
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" logs
elif [[ ${2:-} == management ]]; then
    VZCTL_STATE_DIR="$lab/state" "$VZCTL_LAB_CLI_BIN" stack volume add lab-share . -C "$lab/project/edge-dmz"
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" management
fi
"$lab/measure" "$1" "$lab" "$m0/lab.sh" windows

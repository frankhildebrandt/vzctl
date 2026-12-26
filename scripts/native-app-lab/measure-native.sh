#!/bin/bash
set -euo pipefail
[[ $# == 1 || $# == 2 ]] || { echo "usage: $0 'vzctl Native Beta.app' [runs|operations|lifecycle|management|units|logs|log-pause] | --probe {operations|lifecycle}" >&2; exit 2; }
if [[ ${2:-} == lifecycle && $1 != --probe && ( ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || ${RUNNER_OS:-} != macOS ) ]]; then
    echo "Lifecycle window acceptance runs on the hosted macOS runner. Use --probe lifecycle locally." >&2; exit 2
fi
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
swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/owned-app.swift" "$here/measure-native.swift" "$here/measure-lifecycle.swift" -o "$lab/measure"
if [[ ${2:-} == operations || ${2:-} == lifecycle ]]; then
    validator=$VZCTL_LAB_CLI_BIN
    [[ -x "$validator" ]] || { echo "Build the CLI for scaffold validation: $validator" >&2; exit 2; }
    export VZCTL_LAB_CLI_BIN="$lab/operations-worker"
    swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$here/operations-worker.swift" \
        "$repo/daemon/Sources/VzDaemonKit/SocketIO.swift" -o "$VZCTL_LAB_CLI_BIN"
    if [[ $2 == lifecycle ]]; then
        # Run the real CLI under the existing lab-only file and socket policy.
        cp "$validator" "$lab/lifecycle-cli"
        cp "$m0/lab.sh" "$m0/supervisor.sb" "$lab/"
        echo '(allow process-exec* (literal (string-append (param "LAB") "/lifecycle-cli")))' >> "$lab/supervisor.sb"
        touch "$lab/lifecycle-argv.jsonl"
        mkdir "$lab/project/cycle"
        cp "$here/lifecycle.config.yaml" "$lab/project/cycle/hypernetwork.config.yaml"
        # Existing writer lock is part of the before/after project snapshot.
        touch "$lab/project/cycle/.hypernetwork.config.yaml.lock"
        VZCTL_STATE_DIR="$lab/state" "$validator" validate -C "$lab/project/cycle" --format json
        for id in cycle/web edge-dmz/web cycle/unmanaged; do
            bundle="$lab/state/vms/$id"
            mkdir -p "$bundle"
            owner=vzctl
            [[ $id != cycle/unmanaged ]] || owner=manual
            printf '{"vm_id":"%s","managed-by":"%s","identity":{"instance_id":"lab-%s"}}\n' "$id" "$owner" "$id" > "$bundle/vm.json"
            printf 'lab disk %s %s\n' "$id" "$(uuidgen)" > "$bundle/disk.raw"
        done
        python3 "$here/check-workspace-fixture.py" "$lab" dataplane &
        primary=$!
        for ((i=0; i<100; i++)); do
            [[ -S "$lab/state/edge.sock" ]] && break
            sleep 0.05
        done
        [[ -S "$lab/state/edge.sock" ]] || { echo "Missing private dataplane socket" >&2; exit 1; }
        "$lab/lab.sh" start "$lab"
        /usr/bin/curl -q -fsS --noproxy '*' --unix-socket "$lab/state/api.sock" --max-time 3 \
            -H 'Content-Type: application/json' --data "{\"id\":\"cycle\",\"name\":\"cycle\",\"path\":\"$lab/project/cycle\"}" \
            http://localhost/v1/stacks >/dev/null
        "$lab/measure" "$1" "$lab" "$m0/lab.sh" lifecycle
        exit 0
    fi
    "$m0/lab.sh" start "$lab"
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" operations
    [[ $1 != --probe ]] || exit 0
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
if [[ ${2:-} == units || ${2:-} == log-pause ]]; then
    "$lab/measure" "$1" "$lab" "$m0/lab.sh" "$2"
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

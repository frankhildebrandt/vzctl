#!/bin/bash
# Run the production Tauri UI against the isolated M0 lab.
set -euo pipefail
[[ $# == 1 || $# == 2 ]] || { echo "usage: $0 measurement.app [runs]" >&2; exit 2; }
dir=$(cd "$(dirname "$0")" && pwd)
app=$1
runs=${2:-5}
lab=$("$dir/lab.sh" create)
fixture=
cleanup() {
    if [[ -n "$fixture" ]]; then kill "$fixture" 2>/dev/null || true; wait "$fixture" || true; fi
    "$dir/lab.sh" destroy "$lab"
}
trap cleanup EXIT
swiftc -warnings-as-errors -module-cache-path "$lab/module-cache" "$dir/owned-app.swift" "$dir/measure.swift" -o "$lab/measure"
"$dir/lab.sh" start "$lab"
python3 "$dir/log-fixture.py" "$lab" >"$lab/fixture.log" 2>&1 &
fixture=$!
for ((i=0; i<100; i++)); do
    if /usr/bin/curl -q -fsS --noproxy '*' --unix-socket "$lab/state/api.sock" --max-time 1 \
        'http://localhost/v1/vms/edge-dmz%2Fhost/guest-services' 2>/dev/null | /usr/bin/grep -q 'native-app-lab'; then
        "$lab/measure" "$app" "$lab" "$runs"
        exit 0
    fi
    kill -0 "$fixture" 2>/dev/null || break
    sleep 0.1
done
cat "$lab/fixture.log" >&2
echo 'The lab guest log source did not register.' >&2
exit 1

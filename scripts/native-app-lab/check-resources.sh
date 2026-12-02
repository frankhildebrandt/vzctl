#!/bin/bash
set -euo pipefail
[[ $# == 1 ]] || { echo "usage: $0 'vzctl Native Beta.app' | --probe" >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
m0=${VZCTL_M0_LAB_DIR:-$here}
[[ -x "$m0/lab.sh" ]] || { echo "Set VZCTL_M0_LAB_DIR to the M0 lab scripts." >&2; exit 2; }
export VZCTL_LAB_SUPERVISOR_BIN=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
lab=$("$m0/lab.sh" create)
trap '"$m0/lab.sh" destroy "$lab"' EXIT
export VZCTL_LAB_CLI_BIN="$lab/resource-worker"
swiftc -warnings-as-errors -module-cache-path "$lab/modules" "$here/check-resources-worker.swift" -o "$VZCTL_LAB_CLI_BIN"
if [[ $1 != --probe ]]; then
    codesign --verify --deep --strict "$1"
    swiftc -warnings-as-errors -module-cache-path "$lab/modules" "$here/owned-app.swift" "$here/check-resources.swift" -o "$lab/check"
fi
mkdir "$lab/project/edge-alt"
for project in edge-dmz edge-alt; do
    cat > "$lab/project/$project/hypernetwork.config.yaml" <<YAML
apiVersion: hypernetwork/v1
kind: Environment
metadata:
  name: $project
spec:
  project: $project
  vms: {}
YAML
done
printf %s fixture-old > "$lab/sealed.fixture"
"$m0/lab.sh" start "$lab"
rest() {
    local path=$1
    shift
    /usr/bin/curl -q --fail-with-body -sS --noproxy '*' --unix-socket "$lab/state/api.sock" --max-time 5 \
        -o "$lab/result" "http://localhost/v1/$path" "$@" || { cat "$lab/result" >&2; return 1; }
    cat "$lab/result"
}
post() { rest "$1" -H 'Content-Type: application/json' --data "$2"; }
post stacks "{\"id\":\"edge-alt\",\"name\":\"edge-alt\",\"path\":\"$lab/project/edge-alt\"}" >/dev/null
for entry in edge-dmz:71 edge-alt:72; do
    project=${entry%:*}
    subnet=${entry#*:}
    post nets "{\"name\":\"lan\",\"cidr\":\"10.$subnet.0.0/24\",\"project\":\"$project\",\"backend\":\"docker\",\"nat_egress\":false}" >/dev/null
done
rest nets | python3 -c 'import json,sys; assert {n["id"] for n in json.load(sys.stdin)["networks"]} == {"edge-dmz/lan", "edge-alt/lan"}'
for project in edge-dmz edge-alt; do
    rest "stacks/$project/status" | python3 -c 'import json,sys; assert json.load(sys.stdin)["sections"]["stack"]["data"]["project"] == sys.argv[1]' "$project"
    rest "projects/$project/containers" | python3 -c 'import json,sys; assert json.load(sys.stdin)["summary"]["containers"][0]["names"] == sys.argv[1] + "-app"' "$project"
done
rest images | python3 -c 'import json,sys; assert json.load(sys.stdin)["images"][0]["tags"][0]["sealed"] is True'
if [[ $1 == --probe ]]; then
    echo 'REST setup verified: 2 projects, 2 network IDs, 2 distinct Docker fixtures, 1 sealed fixture.'
else
    "$lab/check" "$1" "$lab"
fi

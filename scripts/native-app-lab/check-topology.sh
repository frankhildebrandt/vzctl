#!/bin/bash
# Signed-window acceptance with an isolated supervisor and disposable project copies.
set -euo pipefail
umask 077
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
app="$repo/apps/vzctl-macos/.build/vzctl Native Beta.app"
supervisor=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
worker=${VZCTL_LAB_CLI_BIN:-$repo/target/release/vzctl}
codesign --verify --strict "$app"
[[ -x "$supervisor" && -x "$worker" ]] || { echo "Build the supervisor and vzctl CLI first." >&2; exit 1; }
lab=$(mktemp -d /tmp/vzn-XXXXXX)
pid=""
cleanup() {
    if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    rm -rf -- "$lab"
}
trap cleanup EXIT
mkdir "$lab/state" "$lab/project" "$lab/logs" "$lab/resolver" "$lab/docker"
printf '%s\n' "$lab" > "$lab/.vzctl-native-app-lab"
swiftc -warnings-as-errors "$here/owned-app.swift" "$here/check-topology.swift" -o "$lab/check-topology"
# Foundation stages atomic PUTs in its own TemporaryItems directory before renaming.
cat > "$lab/supervisor.sb" <<'PROFILE'
(version 1)
(allow default)
(deny file-write*)
(allow file-write* (subpath (param "LAB")) (literal "/dev/null"))
(allow file-write* (require-all (subpath (param "REPLACEMENTS")) (regex #"/NSIRD_vz-supervisor_[A-Za-z0-9]+(/|$)")))
(deny network-outbound network-bind network-inbound)
(allow network-outbound network-bind network-inbound (subpath (param "LAB")))
(deny process-exec*)
(allow process-exec* (literal (param "SUPERVISOR")) (literal (param "CLI")) (literal "/usr/bin/sw_vers")
                     (literal "/usr/sbin/netstat") (literal "/sbin/route"))
PROFILE
socket="$lab/state/api.sock"
/usr/bin/env -i PATH="$PATH" VZCTL_STATE_DIR="$lab/state" VZCTL_BIN="$worker" VZCTL_LOGS_DIR="$lab/logs" \
    VZCTL_RESOLVER_DIR="$lab/resolver" VZCTL_DNS_BIND_SOCK="$lab/state/dns-bind.sock" DOCKER_CONFIG="$lab/docker" \
    DOCKER_HOST="unix://$lab/state/docker.sock" /usr/bin/sandbox-exec -f "$lab/supervisor.sb" \
    -D "LAB=$(realpath "$lab")" -D "CLI=$(realpath "$worker")" -D "SUPERVISOR=$(realpath "$supervisor")" \
    -D "REPLACEMENTS=$(realpath "$(getconf DARWIN_USER_TEMP_DIR)")/TemporaryItems" \
    "$supervisor" serve --api-listen "unix:$socket" > "$lab/supervisor.log" 2>&1 &
pid=$!
for ((i=0; i<100; i++)); do
    if /usr/bin/curl -qfsS --noproxy '*' --unix-socket "$socket" http://localhost/v1/version >/dev/null 2>&1; then
        "$lab/check-topology" "$app" "$lab" "$repo"
        exit 0
    fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.1
done
cat "$lab/supervisor.log" >&2
exit 1

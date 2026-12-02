#!/bin/bash
# Standalone NativeApp reference supervisor. Never use a launchd service label.
set -euo pipefail
umask 077

fail() { echo "lab: $*" >&2; exit 1; }
usage() { fail "usage: $0 create | {start|restart|stop|destroy} /tmp/vzn-XXXXXX"; }
script_dir=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$script_dir/../.." && pwd)

if [[ ${1:-} == create && $# == 1 ]]; then
    lab=$(mktemp -d /tmp/vzn-XXXXXX)
    trap 'rm -rf -- "$lab"' EXIT
    mkdir -p "$lab/state" "$lab/project/edge-dmz" "$lab/logs" "$lab/resolver" "$lab/docker"
    git -C "$repo" archive HEAD:examples/edge-dmz | tar -xf - -C "$lab/project/edge-dmz"
    printf '%s\n' "$lab" > "$lab/.vzctl-native-app-lab"
    trap - EXIT
    printf '%s\n' "$lab"
    exit 0
fi

locked=false
if [[ ${1:-} == --locked ]]; then locked=true; shift; fi
[[ $# == 2 ]] || usage
action=$1
case "$action" in start|restart|stop|destroy) ;; *) usage ;; esac
lab=${2#/private}
[[ $lab =~ ^/tmp/vzn-[a-zA-Z0-9]{6}$ ]] || fail "invalid lab path"
marker="$lab/.vzctl-native-app-lab"
[[ -d $lab && ! -L $lab && -O $lab && $(stat -f '%Lp' "$lab") == 700 &&
   -f $marker && ! -L $marker && $(cat "$marker") == "$lab" ]] || fail "unrecognized lab: $lab"
if ! $locked; then
    exec /usr/bin/lockf -kt 15 "$lab/lifecycle.lock" "$script_dir/lab.sh" --locked "$@"
fi

state="$lab/state"
socket="$state/api.sock"
listen="unix:$socket"
pidfile="$lab/supervisor.pid"
[[ -d $state && ! -L $state ]] || fail "invalid state directory"

rest() {
    /usr/bin/curl -q --noproxy '*' --unix-socket "$socket" --max-time 2 -fsS "$@"
}

# Verify the unique socket argument as well as the PID before signalling. The
# installed production supervisor may use the very same executable.
running() {
    [[ -f $pidfile ]] || return 1
    pid=$(cat "$pidfile")
    [[ $pid =~ ^[1-9][0-9]*$ ]] || fail "invalid supervisor.pid"
    if kill -0 "$pid" 2>/dev/null; then
        local command
        command=$(/bin/ps -ww -p "$pid" -o command=) || fail "cannot identify PID $pid"
        [[ $command == *" serve --api-listen $listen" ]] || fail "PID $pid does not belong to this lab"
        return 0
    fi
    return 1
}

stop() {
    if running; then
        kill -TERM "$pid"
        for ((i=0; i<100; i++)); do
            if ! kill -0 "$pid" 2>/dev/null; then break; fi
            sleep 0.1
        done
        if kill -0 "$pid" 2>/dev/null; then fail "supervisor $pid is still stopping"; fi
    elif rest http://localhost/v1/version >/dev/null 2>&1; then
        fail "socket has a listener without a matching PID"
    fi
    rm -f -- "$pidfile"
}

start() {
    if running; then
        rest http://localhost/v1/version >/dev/null || fail "supervisor $pid is unresponsive"
        return
    fi
    if rest http://localhost/v1/version >/dev/null 2>&1; then fail "socket is in use"; fi
    local supervisor worker
    supervisor=${VZCTL_LAB_SUPERVISOR_BIN:-$repo/daemon/.build/release/vz-supervisor}
    worker=${VZCTL_LAB_CLI_BIN:-$repo/target/release/vzctl}
    [[ $supervisor = /* && -x $supervisor ]] || fail "build the reference supervisor: $supervisor"
    [[ $worker = /* && -x $worker ]] || fail "build the reference CLI: $worker"
    # Do not inherit settings for an existing API, resolver, worker or Docker
    # context. A fresh supervisor only knows helpers registered on its own UDS.
    /usr/bin/nohup /usr/bin/env -i PATH="$PATH" VZCTL_STATE_DIR="$state" \
        VZCTL_BIN="$worker" VZCTL_LOGS_DIR="$lab/logs" VZCTL_RESOLVER_DIR="$lab/resolver" \
        VZCTL_DNS_BIND_SOCK="$state/dns-bind.sock" DOCKER_CONFIG="$lab/docker" \
        DOCKER_HOST="unix://$state/docker.sock" \
        /usr/bin/sandbox-exec -D "LAB=$(realpath "$lab")" -D "CLI=$(realpath "$worker")" \
        -D "REPLACEMENTS=$(realpath "$(getconf DARWIN_USER_TEMP_DIR)")/TemporaryItems" \
        -D "SUPERVISOR=$(realpath "$supervisor")" -f "$script_dir/supervisor.sb" \
        "$supervisor" serve --api-listen "$listen" </dev/null >>"$lab/supervisor.log" 2>&1 &
    pid=$!
    printf '%s\n' "$pid" > "$pidfile"
    for ((i=0; i<100; i++)); do
        if rest http://localhost/v1/version >/dev/null 2>&1; then
            # The lab path comes from mktemp and is validated above.
            if rest -H 'Content-Type: application/json' --data \
                "{\"id\":\"edge-dmz\",\"name\":\"edge-dmz\",\"path\":\"$lab/project/edge-dmz\"}" \
                http://localhost/v1/stacks >/dev/null; then return; fi
            break
        fi
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
    done
    tail -n 8 "$lab/supervisor.log" >&2
    stop
    fail "supervisor startup or project registration failed"
}

case "$action" in
    start) start ;;
    restart) stop; start ;;
    stop) stop ;;
    destroy) stop; rm -rf -- "$lab" ;;
esac

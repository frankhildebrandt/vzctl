#!/bin/bash
# Register once on the published release. All subsequent install checks are reads.
set -euo pipefail

fail() { echo "Package project check: $*" >&2; exit 1; }
[[ $# == 3 && ( $1 == register || $1 == verify ) ]] || fail "usage: $0 register|verify SOCKET FIXTURE_DIRECTORY"
mode=$1
socket=$2
fixture=$(cd "$3" && pwd -P)
expected="$fixture/expected"
[[ -S "$socket" ]] || fail "missing supervisor socket $socket"
umask 077

api() {
    local route=$1
    shift
    curl -qfsS --noproxy '*' --unix-socket "$socket" --max-time 10 "$@" "http://localhost/v1/stacks$route"
}

if [[ $mode == register ]]; then
    [[ ! -e $expected ]] || fail "fixture was already registered"
    api '' | jq -e '.stacks == []' >/dev/null || fail "expected an empty registry before registration"
    for name in primary standby; do
        [[ -s "$fixture/$name/hypernetwork.config.yaml" && -s "$fixture/$name/.vzctl/diagram.json" ]] ||
            fail "missing files in $name"
    done
    mkdir "$expected"
    for name in primary standby; do
        path="$fixture/$name"
        cp "$path/hypernetwork.config.yaml" "$expected/$name.config"
        cp "$path/.vzctl/diagram.json" "$expected/$name.diagram"
        status=$(jq -n --arg name "$name" --arg path "$path" '{name:$name,path:$path}' |
            api '' -H 'Content-Type: application/json' --data-binary @- -o "$expected/$name.json" -w '%{http_code}')
        [[ $status == 201 ]] || fail "registration of $name returned HTTP $status"
        jq -e --arg name "$name" --arg path "$path" '
            .name == $name and .path == $path and
            (.id | type == "string" and length > 0) and
            (.openedAt | type == "string" and length > 0)
        ' "$expected/$name.json" >/dev/null || fail "unexpected registration record for $name"
    done
fi

api '' | jq -e --slurpfile primary "$expected/primary.json" --slurpfile standby "$expected/standby.json" '
    def fields: {id,path,name,openedAt};
    ($primary[0].id != $standby[0].id) and
    ((.stacks | map(fields) | sort_by(.id)) == ([$primary[0], $standby[0]] | map(fields) | sort_by(.id)))
' >/dev/null || fail "the registered projects or their metadata changed"

for name in primary standby; do
    id=$(jq -er '.id | @uri' "$expected/$name.json")
    for kind in config diagram; do
        local_file="$fixture/$name/hypernetwork.config.yaml"
        if [[ $kind == diagram ]]; then local_file="$fixture/$name/.vzctl/diagram.json"; fi
        cmp -s "$local_file" "$expected/$name.$kind" || fail "$name: local $kind changed"
        api "/$id/$kind" | cmp -s "$expected/$name.$kind" - || fail "$name: supervisor $kind differs"
    done
done
echo "Verified both registry entries, opening times, YAML and diagrams."

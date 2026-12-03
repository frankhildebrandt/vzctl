#!/bin/sh
# Shared installer routines. Commands use PATH so isolated tests can provide fakes.
fail() { echo "vzctl installer: $*" >&2; exit 5; }

replace_app_bundle() (
  set -eu
  source_app=$1
  apps=$2
  # postinstall supplies user_run for every write, including rollback and cleanup.
  run=${3:-command}
  stage=$("$run" mktemp -d "$apps/.vzctl-app.XXXXXX")
  previous="$stage/previous/vzctl.app"
  cleanup() {
    status=$?
    if [ "$status" -ne 0 ] && { [ -e "$previous" ] || [ -L "$previous" ]; }; then
      if ! "$run" mv "$previous" "$apps/"; then
        echo "vzctl installer: previous app retained at $previous" >&2
        return
      fi
    fi
    "$run" rm -rf "$stage"
  }
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM

  # ditto merges existing trees. Copy into a fresh sibling on the destination volume.
  "$run" ditto "$source_app" "$stage/vzctl.app"
  if [ -e "$apps/vzctl.app" ] || [ -L "$apps/vzctl.app" ]; then
    "$run" mkdir "$stage/previous"
    "$run" mv "$apps/vzctl.app" "$stage/previous/"
  fi
  "$run" mv "$stage/vzctl.app" "$apps/" || fail "cannot publish $apps/vzctl.app"
)

resolve_console_user() {
  console_user=$(stat -f%Su /dev/console)
  console_home=
  console_uid=
  case "$console_user" in
    ''|root|loginwindow|_mbsetupuser) console_user=; return ;;
  esac
  console_home=$(dscl . -read "/Users/$console_user" NFSHomeDirectory |
    sed 's/^NFSHomeDirectory: //')
  [ -n "$console_home" ] && [ -d "$console_home" ] ||
    fail "cannot resolve home for $console_user"
  console_uid=$(id -u "$console_user")
  case "$console_uid" in ''|*[!0-9]*) fail "invalid console uid" ;; esac
  domain="gui/$console_uid"
}

wait_sock() {
  socket_path=$1
  attempts=0
  while [ "$attempts" -lt 100 ]; do
    [ ! -S "$socket_path" ] || return 0
    sleep 0.1
    attempts=$((attempts + 1))
  done
  fail "$socket_path not ready"
}

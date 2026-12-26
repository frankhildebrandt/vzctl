#!/bin/sh
# Shared installer routines. Commands use PATH so isolated tests can provide fakes.
fail() { echo "vzctl installer: $*" >&2; exit 5; }

# A staged install cannot change launchd overrides. Keep the initial opt-out
# in the plist until the first active install or an explicit user choice.
mcp_default_disabled() {
  [ ! -f "$1" ] || [ "$("${2:-command}" plutil -extract Disabled raw -o - "$1" 2>/dev/null)" = true ]
}

# Read the preference before replacing the old plist. An explicit launchd
# override wins over the staged default. Print 1 for enabled or 0 for disabled.
prepare_mcp_agent() {
  if [ -f "$2" ]; then
    overrides=$(launchctl print-disabled "$1") || fail "cannot read MCP login preference"
    case "$(printf '%s\n' "$overrides" | awk '$1 == "\"com.vzctl.mcp\"" && $2 == "=>" {print $3}')" in
      disabled) echo 0; return ;;
      enabled) echo 1; return ;;
    esac
    if ! mcp_default_disabled "$2" "${3:-command}"; then
      echo 1
      return
    fi
  fi
  launchctl disable "$1/com.vzctl.mcp" >&2 || fail "cannot disable the new MCP agent"
  echo 0
}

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

# Never perform per-user writes or probes with Installer's root privileges.
user_run() { sudo -u "$console_user" -- "$@"; }

# Check as the daemon user. Darwin can refuse a STREAM connection even on a
# live listener with a full queue. As in UnixSocketFile, a DGRAM probe instead
# gets EPROTOTYPE on a bound stream and ECONNREFUSED only on a stale entry.
# System Perl includes Socket, so a package install needs no developer tools.
probe_socket() {
  "${3:-command}" perl -MSocket -e '
    my ($path, $state) = @ARGV;
    exit 1 if length($path) >= 104;
    $SIG{ALRM} = sub { exit 1 };
    alarm 10;
    if ($state eq "unused") {
      lstat($path) or exit($!{ENOENT} ? 0 : 1);
      -S _ && -o _ or exit 1;
      socket(my $probe, AF_UNIX, SOCK_DGRAM, 0) or exit 1;
      connect($probe, sockaddr_un($path)) and exit 1;
      exit($!{ECONNREFUSED} || $!{ENOENT} ? 0 : 1);
    }
    while (1) {
      if (lstat($path)) {
        -S _ && -o _ or exit 1;
        socket(my $probe, AF_UNIX, SOCK_STREAM, 0) or exit 1;
        connect($probe, sockaddr_un($path)) and exit 0;
        $!{ECONNREFUSED} || $!{ENOENT} or exit 1;
      } else {
        $!{ENOENT} or exit 1;
      }
      select undef, undef, undef, 0.1;
    }
  ' -- "$1" "$2"
}

require_control_sockets_unused() {
  for socket in net.sock edge.sock vz.sock api.sock; do
    probe_socket "$1/$socket" unused user_run || fail "$1/$socket in use or cannot be checked"
  done
}

wait_sock() {
  probe_socket "$1" listening user_run || fail "$1 not ready"
}

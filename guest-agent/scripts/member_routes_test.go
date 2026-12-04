package scripts

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// memberFakeTools emulates ip, systemctl and rc-update on a state directory.
const memberFakeTools = `#!/bin/sh
set -eu
root=$VZ_MEMBER_FIXTURE_DIR
routes=$root/state/routes
touch "$routes"
name=$(basename "$0")
echo "$name $*" >>"$root/calls"
case "$name" in
  ip)
    [ "$1" = route ] || exit 9
    case "$2" in
      show) grep "^$3 " "$routes" | sed 's/$/ dev enp0s1 /' || true ;;
      replace)
        [ -z "${FAIL_IP:-}" ] || exit 1
        grep -v "^$3 " "$routes" >"$routes.new" || true
        echo "$3 via $5" >>"$routes.new"
        mv "$routes.new" "$routes" ;;
      del)
        grep -vx "$3 via $5" "$routes" >"$routes.new" || true
        mv "$routes.new" "$routes" ;;
      *) exit 9 ;;
    esac ;;
  systemctl)
    case "$1" in
      daemon-reload) ;;
      is-enabled) [ -e "$root/state/enabled" ] && echo enabled || { echo disabled; exit 1; } ;;
      enable) touch "$root/state/enabled" ;;
      disable) rm -f "$root/state/enabled" ;;
      *) exit 9 ;;
    esac ;;
  rc-update)
    link=$root/etc/runlevels/default/vzctl-member-routes
    case "$1" in
      add) mkdir -p "$(dirname "$link")"; touch "$link" ;;
      del) rm -f "$link" ;;
      *) exit 9 ;;
    esac ;;
  *) exit 9 ;;
esac
`

type memberFixture struct {
	t            *testing.T
	root, script string
	env          []string
}

func newMemberFixture(t *testing.T, init string) *memberFixture {
	t.Helper()
	root := t.TempDir()
	for _, path := range []string{"etc/systemd/system", "etc/init.d", "state", "tools"} {
		if err := os.MkdirAll(filepath.Join(root, path), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	switch init {
	case "systemd":
		if err := os.MkdirAll(filepath.Join(root, "run/systemd/system"), 0o755); err != nil {
			t.Fatal(err)
		}
	case "openrc":
		if err := os.MkdirAll(filepath.Join(root, "sbin"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, "sbin/openrc-run"), []byte("#!/bin/sh\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	content, err := os.ReadFile("member-routes")
	if err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(root, "member-routes")
	text := strings.NewReplacer(
		"/etc/", root+"/etc/",
		"/run/", root+"/run/",
		"/sbin/openrc-run", root+"/sbin/openrc-run",
		"/usr/local/lib/vzctl/member-routes", script,
	).Replace(string(content))
	if err := os.WriteFile(script, []byte(text), 0o755); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"ip", "systemctl", "rc-update"} {
		if err := os.WriteFile(filepath.Join(root, "tools", name), []byte(memberFakeTools), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	return &memberFixture{t: t, root: root, script: script}
}

// apply runs the script with stdin; arg "" means the default apply mode.
func (f *memberFixture) apply(arg, stdin string, success bool) string {
	f.t.Helper()
	args := []string{f.script}
	if arg != "" {
		args = append(args, arg)
	}
	cmd := exec.Command("sh", args...)
	cmd.Env = append(os.Environ(),
		"VZ_MEMBER_FIXTURE_DIR="+f.root,
		"PATH="+filepath.Join(f.root, "tools")+":"+os.Getenv("PATH"))
	cmd.Env = append(cmd.Env, f.env...)
	cmd.Stdin = strings.NewReader(stdin)
	out, err := cmd.CombinedOutput()
	if success && err != nil {
		f.t.Fatalf("member-routes %q failed: %v: %s", arg, err, out)
	}
	if !success && err == nil {
		f.t.Fatalf("member-routes %q: expected failure, got %s", arg, out)
	}
	return string(out)
}

func (f *memberFixture) exists(path string) bool {
	_, err := os.Lstat(filepath.Join(f.root, path))
	return err == nil
}

func (f *memberFixture) routes() string {
	f.t.Helper()
	value, err := os.ReadFile(filepath.Join(f.root, "state/routes"))
	if os.IsNotExist(err) {
		return ""
	}
	if err != nil {
		f.t.Fatal(err)
	}
	return string(value)
}

const twoRoutes = "10.91.0.0/24 10.90.0.2\n10.92.0.0/24 10.90.0.3\n"

func TestMemberRoutesApplyIsIdempotentAndPersistent(t *testing.T) {
	f := newMemberFixture(t, "systemd")
	if out := f.apply("", twoRoutes, true); !strings.Contains(out, "changed=true") {
		t.Fatalf("first apply must change: %s", out)
	}
	if f.routes() != "10.91.0.0/24 via 10.90.0.2\n10.92.0.0/24 via 10.90.0.3\n" {
		t.Fatalf("routes not installed: %q", f.routes())
	}
	unit, err := os.ReadFile(filepath.Join(f.root, "etc/systemd/system/vzctl-member-routes.service"))
	if err != nil || !strings.Contains(string(unit), "member-routes --restore") || !f.exists("state/enabled") {
		t.Fatalf("boot service not installed and enabled: %v %s", err, unit)
	}
	if out := f.apply("", twoRoutes, true); !strings.Contains(out, "changed=false") {
		t.Fatalf("second apply must be a no-op: %s", out)
	}
}

func TestMemberRoutesRestoreReinstallsAfterReboot(t *testing.T) {
	f := newMemberFixture(t, "systemd")
	f.apply("", twoRoutes, true)
	if err := os.Remove(filepath.Join(f.root, "state/routes")); err != nil {
		t.Fatal(err)
	}
	f.apply("--restore", "", true)
	if f.routes() != "10.91.0.0/24 via 10.90.0.2\n10.92.0.0/24 via 10.90.0.3\n" {
		t.Fatalf("restore did not reinstall routes: %q", f.routes())
	}
}

func TestMemberRoutesRemovesStaleAndEmptySetCleansUp(t *testing.T) {
	f := newMemberFixture(t, "systemd")
	f.apply("", twoRoutes, true)
	f.apply("", "10.91.0.0/24 10.90.0.2\n", true)
	if f.routes() != "10.91.0.0/24 via 10.90.0.2\n" {
		t.Fatalf("stale route not removed: %q", f.routes())
	}
	if out := f.apply("", "", true); !strings.Contains(out, "changed=true") {
		t.Fatalf("empty set must change: %s", out)
	}
	if f.routes() != "" || f.exists("etc/vzctl/member-routes") ||
		f.exists("etc/systemd/system/vzctl-member-routes.service") || f.exists("state/enabled") {
		t.Fatal("empty set must remove routes, saved set and boot service")
	}
	if out := f.apply("", "", true); !strings.Contains(out, "changed=false") {
		t.Fatalf("empty set on clean guest must be a no-op: %s", out)
	}
}

func TestMemberRoutesRejectsInvalidInputWithoutMutation(t *testing.T) {
	for _, input := range []string{"10.91.0.0/24 10.90.0.2; reboot\n", "default 10.90.0.2\n", "10.91.0.0/24\n"} {
		f := newMemberFixture(t, "systemd")
		f.apply("", input, false)
		if f.exists("state/calls") {
			t.Fatalf("invalid input %q must not call tools", input)
		}
	}
}

func TestMemberRoutesFailedInstallFailsApply(t *testing.T) {
	f := newMemberFixture(t, "systemd")
	f.env = []string{"FAIL_IP=1"}
	f.apply("", twoRoutes, false)
	if f.exists("etc/vzctl/member-routes") {
		t.Fatal("failed apply must not persist the set")
	}
}

func TestMemberRoutesOpenRCServiceAndUnmanagedUnitRefusal(t *testing.T) {
	f := newMemberFixture(t, "openrc")
	f.apply("", twoRoutes, true)
	unit, err := os.ReadFile(filepath.Join(f.root, "etc/init.d/vzctl-member-routes"))
	if err != nil || !strings.Contains(string(unit), "member-routes --restore") ||
		!f.exists("etc/runlevels/default/vzctl-member-routes") {
		t.Fatalf("OpenRC service not installed: %v %s", err, unit)
	}

	g := newMemberFixture(t, "systemd")
	unmanaged := filepath.Join(g.root, "etc/systemd/system/vzctl-member-routes.service")
	if err := os.WriteFile(unmanaged, []byte("[Unit]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	g.apply("", twoRoutes, false)
}

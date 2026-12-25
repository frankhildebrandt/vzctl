package scripts

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// fakeInstallTool records its argv; `id` succeeds only when state/user exists.
const fakeInstallTool = `#!/bin/sh
name=$(basename "$0")
echo "$name $*" >> "$INSTALL_FIXTURE/calls"
case $name in
  chroot) shift; exec "$@" ;;
  id) [ -f "$INSTALL_FIXTURE/state/user" ] ;;
  useradd|adduser) touch "$INSTALL_FIXTURE/state/user" ;;
esac
`

var payloadFiles = []string{
	"vzctl-agent", "vzctl-agent.service", "vzctl-agent.path",
	"vzctl-agent-tmpfiles.conf", "vzctl-agent.openrc", "image-metadata.json",
}

type installFixture struct {
	t                        *testing.T
	dir, root, payload, path string
}

func newInstallFixture(t *testing.T, init string) *installFixture {
	t.Helper()
	dir := t.TempDir()
	f := &installFixture{t: t, dir: dir, root: filepath.Join(dir, "root"), payload: filepath.Join(dir, "payload"), path: os.Getenv("PATH")}
	for _, path := range []string{"root", "payload", "tools", "state"} {
		f.mkdir(path)
	}
	switch init {
	case "systemd":
		f.mkdir("root/etc/systemd/system")
	case "openrc":
		f.mkdir("root/etc/init.d")
		f.mkdir("root/etc/runlevels/default")
	}
	for _, name := range payloadFiles {
		f.write("payload/"+name, name)
	}
	for _, name := range []string{"chroot", "id", "useradd", "addgroup", "adduser", "systemctl", "rc-update"} {
		if err := os.WriteFile(filepath.Join(dir, "tools", name), []byte(fakeInstallTool), 0755); err != nil {
			t.Fatal(err)
		}
	}
	return f
}

func (f *installFixture) mkdir(path string) {
	f.t.Helper()
	if err := os.MkdirAll(filepath.Join(f.dir, path), 0755); err != nil {
		f.t.Fatal(err)
	}
}

func (f *installFixture) write(path, value string) {
	f.t.Helper()
	if err := os.WriteFile(filepath.Join(f.dir, path), []byte(value), 0644); err != nil {
		f.t.Fatal(err)
	}
}

func (f *installFixture) run(success bool, extra ...string) string {
	f.t.Helper()
	args := append([]string{"install-agent", "--src", f.payload, "--root", f.root}, extra...)
	cmd := exec.Command("sh", args...)
	cmd.Env = append(os.Environ(), "INSTALL_FIXTURE="+f.dir, "PATH="+filepath.Join(f.dir, "tools")+":"+f.path)
	out, err := cmd.CombinedOutput()
	if success && err != nil {
		f.t.Fatalf("install-agent failed: %v: %s", err, out)
	}
	if !success && err == nil {
		f.t.Fatalf("expected failure, got %s", out)
	}
	return string(out)
}

func (f *installFixture) calls() string {
	data, err := os.ReadFile(filepath.Join(f.dir, "calls"))
	if err != nil {
		return ""
	}
	return string(data)
}

func (f *installFixture) assertMode(path string, want os.FileMode) {
	f.t.Helper()
	info, err := os.Stat(filepath.Join(f.root, path))
	if err != nil {
		f.t.Fatal(err)
	}
	if got := info.Mode().Perm(); got != want {
		f.t.Fatalf("%s mode = %v, want %v", path, got, want)
	}
}

func TestInstallAgentSystemd(t *testing.T) {
	f := newInstallFixture(t, "systemd")
	f.run(true)
	f.assertMode("usr/local/sbin/vzctl-agent", 0755)
	f.assertMode("etc/systemd/system/vzctl-agent.service", 0644)
	f.assertMode("etc/systemd/system/vzctl-agent.path", 0644)
	f.assertMode("usr/lib/tmpfiles.d/vzctl-agent-tmpfiles.conf", 0644)
	f.assertMode("usr/lib/vzctl-agent/image-metadata.json", 0644)
	calls := f.calls()
	if !strings.Contains(calls, "useradd --system --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin vzctl-agent") {
		t.Fatalf("missing useradd: %s", calls)
	}
	if !strings.Contains(calls, "systemctl enable --root="+f.root+" vzctl-agent.service vzctl-agent.path") {
		t.Fatalf("missing offline enable: %s", calls)
	}
	if _, err := os.Stat(filepath.Join(f.root, "usr/local/bin/iwatch")); !os.IsNotExist(err) {
		t.Fatal("iwatch must stay optional")
	}
}

func TestInstallAgentOpenRC(t *testing.T) {
	f := newInstallFixture(t, "openrc")
	f.write("payload/iwatch", "iwatch")
	f.run(true)
	f.assertMode("etc/init.d/vzctl-agent", 0755)
	f.assertMode("usr/local/bin/iwatch", 0755)
	link, err := os.Readlink(filepath.Join(f.root, "etc/runlevels/default/vzctl-agent"))
	if err != nil || link != "/etc/init.d/vzctl-agent" {
		t.Fatalf("runlevel link = %q, %v", link, err)
	}
	if strings.Contains(f.calls(), "systemctl") {
		t.Fatalf("OpenRC guest must not call systemctl: %s", f.calls())
	}
}

func TestInstallAgentCreatesMatchingGroupWithoutUseradd(t *testing.T) {
	f := newInstallFixture(t, "openrc")
	f.path = "/usr/bin:/bin"
	if err := os.Remove(filepath.Join(f.dir, "tools/useradd")); err != nil {
		t.Fatal(err)
	}
	f.run(true)
	calls := f.calls()
	group := strings.Index(calls, "addgroup -S vzctl-agent")
	user := strings.Index(calls, "adduser -S -D -H -s /sbin/nologin -G vzctl-agent vzctl-agent")
	if group < 0 || user < group {
		t.Fatalf("group and user must be created together: %s", calls)
	}
}

func TestInstallAgentIsIdempotentUnlessForced(t *testing.T) {
	f := newInstallFixture(t, "systemd")
	f.run(true)
	if err := os.Remove(filepath.Join(f.dir, "calls")); err != nil {
		t.Fatal(err)
	}
	if out := f.run(true); !strings.Contains(out, "already installed") || f.calls() != "" {
		t.Fatalf("second run must be a no-op: %s / %s", out, f.calls())
	}
	f.run(true, "--force")
	calls := f.calls()
	if !strings.Contains(calls, "systemctl enable") || strings.Contains(calls, "useradd") {
		t.Fatalf("forced run must reinstall without recreating the user: %s", calls)
	}
}

func TestInstallAgentRejectsUnknownInit(t *testing.T) {
	f := newInstallFixture(t, "none")
	if out := f.run(false); !strings.Contains(out, "neither systemd nor OpenRC") {
		t.Fatalf("unexpected output: %s", out)
	}
	if _, err := os.Stat(filepath.Join(f.root, "usr/lib/vzctl-agent/image-metadata.json")); !os.IsNotExist(err) {
		t.Fatal("failed install must not write the completion marker")
	}
}

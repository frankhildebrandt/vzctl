package scripts

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// hostGatewayFakeTools emulates ip and resolvectl on a state directory.
const hostGatewayFakeTools = `#!/bin/sh
set -eu
root=$VZ_HOST_GATEWAY_FIXTURE_DIR
name=$(basename "$0")
echo "$name $*" >>"$root/calls"
case "$name $1 ${2:-}" in
  "ip -4 route") cat "$root/route" ;;
  "ip route replace") shift 2; echo "$*" >"$root/route" ;;
  "resolvectl dns ") cat "$root/dns" ;;
  "resolvectl dns "*) echo "Link 2 ($2): $3" >"$root/dns" ;;
  "netplan generate "|"networkctl reload "|"nmcli connection reload") ;;
  *) exit 9 ;;
esac
`

func TestHostGatewayMovesEveryConfigFormatOnce(t *testing.T) {
	root := t.TempDir()
	content, err := os.ReadFile("host-gateway")
	if err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(root, "host-gateway")
	write := func(path, text string) {
		t.Helper()
		path = filepath.Join(root, path)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	read := func(path string) string {
		t.Helper()
		value, err := os.ReadFile(filepath.Join(root, path))
		if err != nil {
			t.Fatal(err)
		}
		return string(value)
	}
	// Leave "/etc/" inside the sed patterns alone; only the file list uses it.
	write("host-gateway", strings.ReplaceAll(string(content), "/etc/", root+"/etc/"))
	for _, name := range []string{"ip", "resolvectl", "netplan", "networkctl", "nmcli"} {
		write("tools/"+name, hostGatewayFakeTools)
		if err := os.Chmod(filepath.Join(root, "tools", name), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	files := map[string][2]string{
		"etc/netplan/50-cloud-init.yaml": {
			"addresses: [10.90.0.10/24]\nroutes:\n- to: 10.90.0.0/24\n  via: 10.90.0.2\n- to: default\n  via: 10.90.0.0\nnameservers: [\"10.90.0.0\"]\n",
			"addresses: [10.90.0.10/24]\nroutes:\n- to: 10.90.0.0/24\n  via: 10.90.0.2\n- to: default\n  via: 10.90.0.254\nnameservers: [\"10.90.0.254\"]\n",
		},
		"etc/network/interfaces": {
			"  network 10.90.0.0\n  gateway 10.90.0.0\n  dns-nameservers 10.90.0.0\n  up route add 110.90.0.0 gw 10.90.0.0.1\n",
			"  network 10.90.0.0\n  gateway 10.90.0.254\n  dns-nameservers 10.90.0.254\n  up route add 110.90.0.0 gw 10.90.0.0.1\n",
		},
		"etc/NetworkManager/system-connections/cloud-init-enp0s1.nmconnection": {
			"route1=0.0.0.0/0,10.90.0.0\ndns=10.90.0.0;\n",
			"route1=0.0.0.0/0,10.90.0.254\ndns=10.90.0.254;\n",
		},
		"etc/sysconfig/network-scripts/ifcfg-enp0s1": {
			"NETWORK=10.90.0.0\nGATEWAY=10.90.0.0\nDNS1=10.90.0.0\n",
			"NETWORK=10.90.0.0\nGATEWAY=10.90.0.254\nDNS1=10.90.0.254\n",
		},
		"etc/resolv.conf": {"nameserver 10.90.0.0\n", "nameserver 10.90.0.254\n"},
	}
	for path, pair := range files {
		write(path, pair[0])
	}
	write("route", "default via 10.90.0.0 dev enp0s1 proto static metric 100 onlink\n")
	write("dns", "Link 2 (enp0s1): 10.90.0.0\n")

	run := func(args ...string) (string, error) {
		cmd := exec.Command("sh", append([]string{script}, args...)...)
		cmd.Env = append(os.Environ(),
			"VZ_HOST_GATEWAY_FIXTURE_DIR="+root,
			"PATH="+filepath.Join(root, "tools")+":"+os.Getenv("PATH"))
		out, err := cmd.CombinedOutput()
		return string(out), err
	}
	out, err := run("10.90.0.0", "10.90.0.254")
	if err != nil || !strings.Contains(out, "changed") {
		t.Fatalf("migration failed: %v: %s", err, out)
	}
	for path, pair := range files {
		if got := read(path); got != pair[1] {
			t.Errorf("%s:\n%s\nwant:\n%s", path, got, pair[1])
		}
	}
	if got := read("route"); got != "default via 10.90.0.254 dev enp0s1 metric 100 onlink\n" {
		t.Errorf("live route = %q", got)
	}
	if got := read("dns"); got != "Link 2 (enp0s1): 10.90.0.254\n" {
		t.Errorf("live DNS = %q", got)
	}
	if out, err := run("10.90.0.0", "10.90.0.254"); err != nil || out != "" {
		t.Errorf("second run is not a no-op: %v: %q", err, out)
	}
	for _, args := range [][]string{{}, {"10.90.0.0"}, {"10.90.0.0", "x; reboot"}, {".*", "10.90.0.254"}} {
		if out, err := run(args...); err == nil {
			t.Errorf("args %q accepted: %s", args, out)
		}
	}
}

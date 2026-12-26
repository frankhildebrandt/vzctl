"""Exercise both HTTP protocol generations against two private stack fixtures."""

import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlparse

from read_scope import post


STACK = "team/one?test#"
BASE = "/v1/stacks/team%2Fone%3Ftest%23"
PROJECT = "lab"
VM = "lab/web"
JOB = {"jobId": "my/job", "projectId": STACK, "registrationId": "one",
       "kind": "stack.apply", "operation": "apply", "status": "failed"}
FOREIGN = {**JOB, "jobId": "OTHER-job", "projectId": "second", "registrationId": "two"}
OLD = {**JOB, "jobId": "OTHER-previous", "registrationId": "previous"}
SHARED = {"id": VM, "state": "running", "bundle": "HOST", "roles": ["docker"]}
VMS = [SHARED, {"id": "staging/web"}, {"id": "lab/undeclared"}, {"id": "default/docker"},
       {"id": "web"}, {"id": "labx/web"}, {"id": VM, "vm_id": "staging/web"}]
EVENTS = [
    ("vm.state", {"vm_id": "staging/web", "state": "OTHER"}),
    ("vm.state", {"vm_id": VM, "state": "running", "bundle": "HOST"}),
    ("vm.state", {"vm_id": VM, "project": "staging", "state": "OTHER"}),
    ("vm.state", {"vm_id": "lab/undeclared", "state": "OTHER"}),
    ("apply.finished", {"stack_id": "staging:app", "mode": "OTHER"}),
    ("apply.started", {"stack_id": "lab:app", "mode": "apply"}),
    ("apply.failed", {"stack_id": "lab:wrong", "error": "OTHER"}),
    ("apply.step", {"invocation_id": "OTHER"}),
    ("stack.sources.update_finished", {"stackId": STACK, "jobId": JOB["jobId"], "reason": "HOST"}),
    ("stack.sources.update_finished", {"stackId": STACK, "jobId": "OTHER-job"}),
    ("stack.registry.changed", {"stackId": STACK, "registrationId": "previous", "change": "OTHER"}),
    ("stack.registry.changed", {"stackId": "second", "change": "OTHER"}),
    ("dns.reloaded", {"project": "lab", "reason": "HOST"}),
    ("host.wake", {"vm_id": VM}),
    ("future.event", {"vm_id": VM}),
]


def responses():
    return {
        "/v1/vms": {"command": "vm.list", "summary": {"vms": 777, "message": "OTHER"},
                    "vms": VMS, "warnings": ["HOST"], "events": ["OTHER"]},
        "/v1/vms/lab%2Fweb": {"vm": SHARED, "summary": {"vm_id": VM}, "warnings": ["HOST"],
                              "identity": {"instance_id": "mine", "mounts": ["HOST"]}},
        "/v1/vms/lab%2Fweb/stats": {"cpu": 7, "warnings": ["HOST"], "events": ["OTHER"]},
        "/v1/vms/lab%2Fweb/systemd": {"available": True},
        "/v1/vms/lab%2Fweb/systemd/units": {"units": ["web.service"]},
        "/v1/vms/lab%2Fweb/guest-services": {"services": ["guest"]},
        BASE + "/jobs": {"jobs": [FOREIGN, OLD, JOB, {"jobId": "OTHER-no-scope"},
                                  {**JOB, "jobId": "OTHER-path", "projectPath": "/unrelated"}]},
        "/v1/jobs/my%2Fjob": {**JOB, "log": ["my log", "token=PRIVATE"],
                             "result": {"exit_code": 24, "raw": "HOST"}, "private": "HOST"},
        BASE + "/validate": {"status": "ok", "config": {"project": PROJECT, "name": "app"}},
        BASE + "/diff": {"status": "ok", "stack_id": "lab:app", "actions": [],
                         "journal": {"id": "current", "error": "HOST", "payload": "PRIVATE"},
                         "summary": {"changed": False, "resource_budget": {"other": "HOST"}}},
        BASE + "/status": {
            "activeJob": FOREIGN,
            "sections": {
                "dns": {"data": "HOST"}, "certs": {"data": "HOST"}, "oidc": {"data": "HOST"},
                "stack": {"ok": True, "data": {"phase": "running", "stack_id": "lab:app",
                          "project": PROJECT, "items": VMS[:3], "vms": {"desired": 777}}},
                "health": {"ok": False, "stderr": "HOST", "data": {
                    "stack": {"project": PROJECT}, "summary": {"health": "degraded", "message": "HOST"},
                    "warnings": [{"vm_id": VM, "code": "probe"}, {"vm_id": "staging/web", "code": "OTHER"}]}},
                "apply": {"ok": True, "data": {"stack_id": "lab:app", "lease": None,
                          "journal": {"id": "current", "payload": "HOST", "error": "HOST"}}},
            }},
        "/v1/projects/lab/containers": docker({"containers": [{"name": "site"}]}),
        "/v1/projects/lab/containers/site": docker({"id": "site", "inspect": {
            "Name": "site", "Config": "HOST", "State": {"Running": True, "Health": {"Log": "PRIVATE"}}}}),
        "/v1/projects/lab/containers/site/logs?tail=500": docker({"logs": "ok\ntoken=PRIVATE"}),
        "/v1/projects/lab/images": docker({"images": []}),
        "/v1/projects/lab/volumes": docker({"volumes": []}),
    }


def docker(summary):
    return {"exit_code": 0, "summary": {"project": PROJECT, **summary}, "extension": "HOST"}


class Supervisor(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.calls.append(self.path)
        if self.path == "/v1/stacks":
            data = {"stacks": self.server.registry}
        elif self.path.startswith("/v1/events?"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for kind, fields in EVENTS:
                event = {"v": 1, "ts": "2026-12-26T14:00:00Z", "type": kind, "data": fields}
                self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
            self.wfile.write(b"data: {incomplete")
            self.server.stream_started.set()
            self.server.release.wait(timeout=3)
            return
        elif self.path in self.server.data:
            data = self.server.data[self.path]
        else:
            self.send_error(404, "HOST")
            return
        body = json.dumps(data).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        assert self.path == BASE + "/validate"
        self.rfile.read(int(self.headers["Content-Length"]))
        self.do_GET()

    def log_message(self, *_):
        pass


def stack(root, folder, project, registry_id, registration):
    path = (root / folder).resolve()
    path.mkdir()
    config = path / "hypernetwork.config.yaml"
    config.write_text(f"""apiVersion: hypernetwork/v1
kind: Environment
metadata: {{name: app}}
spec:
  project: '{project}'
  vms:
    web: {{roles: [docker]}}
""")
    return {"id": registry_id, "registrationId": registration, "name": "display", "path": str(path),
            "openedAt": "2026-12-26T12:00:00Z"}


def worker(root):
    path = root / "fixture-cli"
    path.write_text("""#!/bin/sh
set -eu
case "$*" in
  'vm logs lab/web --format json --tail 200')
    echo '{"command":"vm.logs","summary":{"vm_id":"lab/web"},"lines":["mine","secret=PRIVATE"],"log":{"path":"HOST"}}' ;;
  'vm logs lab/web --format json --list-sources')
    echo '{"command":"vm.logs","summary":{"vm_id":"lab/web"},"sources":[{"name":"web","kind":"iwatch"}]}' ;;
  'vm exec lab/web --format json --timeout-ms 5000 -- /bin/df -Pk / /tmp /var')
    printf '%s' '{"command":"vm.exec","summary":{"vm_id":"lab/web"},"exec":{"exit":0,"stdout":"Header\\ns 3 2 1 66% /\\ns 3 2 1 66% /tmp\\ns 3 2 1 66% /var\\n"}}' ;;
  "controller status -C $ALLOWED_PATH --format json")
    echo '{"command":"controller.status","data":{"project":"lab","claims":[],"supervisor":{"state":"HOST"}}}' ;;
  "kubernetes status -C $ALLOWED_PATH --format json")
    echo '{"command":"kubernetes.status","data":{"project":"lab","clusters":[]}}' ;;
  *) echo 'HOST' >&2; exit 1 ;;
esac
""")
    path.chmod(0o700)
    return path


def check_tools(api, url, key):
    def call(name, **args):
        reply = post(url, key, name, **args)
        assert not any(word in str(reply) for word in ("PRIVATE", "HOST", "OTHER", "staging/web", "lab/undeclared")), name
        assert reply["result"].get("isError") is not True, (name, reply)
        return json.loads(reply["result"]["content"][0]["text"])

    def denied(name, **args):
        before = len(api.calls)
        reply = post(url, key, name, **args)
        assert reply.get("error", {}).get("code") == -32600, (name, reply)
        assert set(api.calls[before:]) <= {"/v1/stacks", BASE + "/jobs"}, (name, api.calls[before:])

    allowed = {"stack_list", "stack_status", "stack_debug", "stack_validate", "stack_diff", "stack_events",
               "vm_list", "vm_inspect", "vm_stats", "vm_logs", "vm_disk_usage", "vm_log_sources",
               "guest_services_list", "systemd_status", "systemd_list_units", "job_list", "job_status",
               "job_logs", "controller_status", "kubernetes_status", "docker_ps", "container_inspect",
               "container_logs", "docker_image_list", "docker_volume_list"}
    catalog = post(url, key)["result"]
    assert {tool["name"] for tool in catalog["tools"]} == allowed
    assert all(tool["annotations"]["readOnlyHint"] for tool in catalog["tools"])
    for name in ("app_session_errors", "service_logs", "net_list", "port_list", "image_list",
                 "diagnose", "doctor", "docker_default_status", "health", "services_status",
                 "debug_postgres_query", "debug_nats_subscribe", "vm_start", "stack_apply",
                 "stack_purge", "job_cancel", "vm_exec", "vzctl_run"):
        denied(name)
    first, second = api.registry
    assert call("stack_list")["stacks"] == [{k: v for k, v in first.items() if k != "registrationId"} | {"project": PROJECT}]
    for name in ("stack_status", "stack_debug", "stack_events", "stack_diff", "stack_validate"):
        for bad in (PROJECT, second["id"], "lab:app", first["path"]):
            denied(name, stack_id=bad)
    assert call("stack_validate", stack_id=STACK)["config"]["project"] == PROJECT
    assert not call("stack_diff", stack_id=STACK)["summary"]["changed"]
    bundle = call("stack_status", stack_id=STACK)
    assert bundle["activeJob"] is None
    assert set(bundle["sections"]) == {"stack", "health", "apply"}
    assert bundle["sections"]["stack"]["data"]["vms"]["desired"] == 1
    assert bundle["sections"]["stack"]["data"]["items"][0]["id"] == VM
    debug = call("stack_debug", stack_id=STACK)
    assert debug["stack"]["vms"]["running"] == 1
    assert debug["lastFailedJob"]["lines"] == ["my log", "[redacted]"]
    assert debug["apply"]["journal"] == {"id": "current"}
    assert debug["warnings"] == [{"code": "probe"}]
    inventory = call("vm_list")
    assert inventory["summary"] == {"vms": 1, "running": 1}
    assert [row["id"] for row in inventory["vms"]] == [VM]
    previous = api.data["/v1/vms"]
    api.data["/v1/vms"] = [{"vm_id": VM}, {"vm_id": "staging/web"}, {"vm_id": "standalone"}]
    assert call("vm_list") == [{"vm_id": VM}]
    api.data["/v1/vms"] = previous
    assert call("vm_inspect", vm_id=VM)["vm"]["id"] == VM
    assert call("vm_stats", vm_id=VM)["cpu"] == 7
    assert call("vm_logs", vm_id=VM)["lines"] == ["mine", "[redacted]"]
    assert call("vm_log_sources", vm_id=VM)["sources"][0]["name"] == "web"
    assert call("vm_disk_usage", vm_id=VM)["paths"]["/"]["used_percent"] == 66
    assert call("guest_services_list", vm_id=VM)["services"] == ["guest"]
    assert call("systemd_status", vm_id=VM)["available"]
    assert call("systemd_list_units", vm_id=VM)["units"] == ["web.service"]
    for name in ("vm_inspect", "vm_stats", "vm_logs", "vm_log_sources", "vm_disk_usage",
                 "guest_services_list", "systemd_status", "systemd_list_units"):
        denied(name, vm_id="staging/web")
    for vm_id in ("web", "labx/web", "lab/new", "lab/web/extra", "lab%2Fweb",
                  "default/docker", STACK + "/web", "lab/../staging/web", "lab/web?other"):
        denied("vm_logs", vm_id=vm_id)
    denied("vm_list", project="staging")
    denied("vm_inspect", vm_id=VM, stack_path=second["path"])
    for name in ("controller_status", "kubernetes_status"):
        assert call(name, stack_path=first["path"])["data"]["project"] == PROJECT
        for path in (second["path"], first["path"] + "/../second", ".", STACK):
            denied(name, stack_path=path)
    assert call("docker_ps", project=PROJECT)["summary"]["containers"][0]["name"] == "site"
    assert call("container_inspect", project=PROJECT, container="site")["summary"]["inspect"] == {
        "Name": "site", "State": {"Running": True}}
    assert call("container_logs", project=PROJECT, container="site")["summary"]["logs"] == "ok\n[redacted]"
    assert call("docker_image_list", project=PROJECT)["summary"]["images"] == []
    assert call("docker_volume_list", project=PROJECT)["summary"]["volumes"] == []
    for project in ("staging", STACK, "default", first["path"], "lab/other"):
        denied("docker_ps", project=project)
        denied("container_logs", project=project, container="site")
    assert [job["jobId"] for job in call("job_list")["jobs"]] == [JOB["jobId"]]
    assert call("job_list", status="running", stack_id=STACK)["jobs"] == []
    denied("job_list", stack_id=second["id"])
    denied("job_list", stackId=STACK)
    assert call("job_logs", job_id=JOB["jobId"])["lines"] == ["my log", "[redacted]"]
    assert call("job_status", job_id=JOB["jobId"])["result"] == {"exit_code": 24}
    for name in ("job_logs", "job_status"):
        for job in ("OTHER-job", "OTHER-previous", "OTHER-path", "OTHER-no-scope", "missing", "my%2Fjob"):
            denied(name, job_id=job)
    for path, replacement, name, args in [
        (BASE + "/validate", {"status": "ok", "config": {"project": PROJECT, "name": "OTHER"}},
         "stack_validate", {"stack_id": STACK}),
        ("/v1/vms/lab%2Fweb/stats", {"vm_id": "staging/web", "cpu": "OTHER"}, "vm_stats", {"vm_id": VM}),
        ("/v1/vms/lab%2Fweb/systemd", {"available": True, "project": "staging"}, "systemd_status", {"vm_id": VM}),
        ("/v1/jobs/my%2Fjob", {**JOB, "registrationId": "two", "log": ["OTHER"]}, "job_logs", {"job_id": JOB["jobId"]}),
        ("/v1/vms/lab%2Fweb", {"vm": {"id": "staging/web"}}, "vm_inspect", {"vm_id": VM}),
        ("/v1/projects/lab/containers", docker({"project": "staging", "containers": ["OTHER"]}), "docker_ps", {"project": PROJECT}),
        (BASE + "/status", {"sections": {"stack": {"data": {"project": "staging"}}}}, "stack_status", {"stack_id": STACK}),
    ]:
        original = api.data[path]
        api.data[path] = replacement
        result = post(url, key, name, **args)["result"]
        assert result["isError"] and "OTHER" not in str(result) and "staging" not in str(result)
        api.data[path] = original
    events = call("stack_events", stack_id=STACK, timeout_ms=1000)["events"]
    assert [event["type"] for event in events] == ["vm.state", "apply.started", "stack.sources.update_finished"]
    assert events[0]["data"] == {"vm_id": VM, "state": "running"}
    for timeout in (0, 5001):
        reply = post(url, key, "stack_events", stack_id=STACK, timeout_ms=timeout)
        assert reply["result"]["isError"]


def check_inflight(api, url, key, change):
    """Prevent release of a buffered response if a grant changes mid-request."""
    api.stream_started.clear()
    api.release.clear()
    result = []
    thread = threading.Thread(target=lambda: result.append(post(
        url, key, "stack_events", stack_id="second", timeout_ms=3000)))
    thread.start()
    try:
        assert api.stream_started.wait(timeout=3)
        change()
    finally:
        api.release.set()
        thread.join(timeout=5)
    assert result[0]["error"]["code"] == -32600 and "events" not in str(result[0])


def legacy(url, key, message=None, session=None, method="POST"):
    headers = {"Accept": "application/json, text/event-stream", "Content-Type": "application/json",
               "Authorization": "Bearer " + key, "MCP-Protocol-Version": "2025-11-25"}
    if session:
        headers["Mcp-Session-Id"] = session
    if method == "GET":
        headers["Last-Event-ID"] = "0/1"
    client = http.client.HTTPConnection(url.hostname, url.port, timeout=5)
    try:
        body = json.dumps({"jsonrpc": "2.0", **message}) if message else None
        client.request(method, url.path, body, headers)
        response = client.getresponse()
        if response.status != 200:
            return response.status
        if not session:
            return response.getheader("Mcp-Session-Id")
        for line in response:
            if line.startswith(b"data:") and line[5:].strip():
                return json.loads(line[5:])
        raise AssertionError("MCP response missing")
    finally:
        client.close()


def check_session(api, url, key, other, revoke):
    session = legacy(url, key, {"id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}})
    assert isinstance(session, str) and session
    assert legacy(url, key, {"method": "notifications/initialized"}, session) == 202
    listing = {"id": 2, "method": "tools/list", "params": {}}
    tools = legacy(url, key, listing, session)["result"]["tools"]
    assert "service_logs" not in {tool["name"] for tool in tools}
    result = legacy(url, key, {"id": 3, "method": "tools/call",
                             "params": {"name": "vm_list", "arguments": {}}}, session)
    assert VM in str(result) and "staging" not in str(result)
    for method in ("POST", "GET", "DELETE"):
        assert legacy(url, other, listing if method == "POST" else None, session, method) == 401
    first = api.registry.pop(0)
    assert legacy(url, key, listing, session) == 401
    api.registry.insert(0, first)
    revoke()
    for method in ("POST", "GET", "DELETE"):
        assert legacy(url, key, listing if method == "POST" else None, session, method) == 401


def check_registry(api, url, key, reject_create):
    first, second = api.registry
    for replacement in [
        [second], [first, first], [first, {**second, "path": first["path"]}],
        [{**first, "registrationId": "successor"}, second],
        [{**first, "path": second["path"]}], [{**first, "path": "/not-a-stack"}],
        [{k: v for k, v in first.items() if k != "registrationId"}],
    ]:
        api.registry = replacement
        assert post(url, key) == 401
    api.registry = [first, second]
    for row, initial, changed in [(second, "staging", PROJECT), (first, PROJECT, "renamed"), (first, PROJECT, "default")]:
        config = Path(row["path"]) / "hypernetwork.config.yaml"
        previous = config.read_text()
        config.write_text(previous.replace(f"project: '{initial}'", f"project: '{changed}'"))
        assert post(url, key) == 401
        if changed != "renamed":
            reject_create("--stack-id", STACK)
        config.write_text(previous)
    folder = Path(first["path"])
    config = folder / "hypernetwork.config.yaml"
    previous = config.read_text()
    for invalid in [previous.replace("Environment", "Other"), previous.replace("hypernetwork/v1", "unknown"),
                    previous.replace("project: 'lab'", "project: lab\n  project: staging"), "[]"]:
        config.write_text(invalid)
        assert post(url, key) == 401
        reject_create("--stack-id", STACK)
    config.unlink()
    copy = config.with_name("copy.yaml")
    copy.write_text(previous)
    config.symlink_to(copy)
    assert post(url, key) == 401
    config.unlink()
    os.mkfifo(config)
    assert post(url, key) == 401
    config.unlink()
    config.write_text(previous.replace("web:", "new:"))
    assert post(url, key, "vm_logs", vm_id=VM)["error"]["code"] == -32600
    config.write_text(previous)
    first["openedAt"] = "2026-12-26T14:00:00Z"
    assert post(url, key)["result"]["tools"]
    original = folder.with_name("moved")
    folder.rename(original)
    folder.mkdir()
    config.write_text(previous)
    assert post(url, key) == 401
    config.unlink()
    config.symlink_to(original / config.name)
    assert post(url, key) == 401
    config.unlink()
    folder.rmdir()
    original.rename(folder)
    assert post(url, key)["result"]["tools"]


def main(mcp, cli):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="vz339-") as temp, \
            ThreadingHTTPServer(("127.0.0.1", 0), Supervisor) as api:
        root = Path(temp)
        first = stack(root, "first", PROJECT, STACK, "one")
        second = stack(root, "second", "staging", "second", "two")
        api.registry = [first, second]
        api.data = responses()
        api.calls = []
        api.stream_started = threading.Event()
        api.release = threading.Event()
        api.release.set()
        threading.Thread(target=api.serve_forever, daemon=True).start()
        state = root / "state"
        env = {**os.environ, "HOME": str(root), "VZCTL_STATE_DIR": str(state), "VZCTL_BIN": str(worker(root)),
               "VZCTL_API_LISTEN": f"tcp:127.0.0.1:{api.server_port}", "ALLOWED_PATH": first["path"]}

        def token(*args):
            data = subprocess.check_output([cli, "mcp", "token", *args, "--format", "json"], env=env)
            assert b"sha256" not in data
            return json.loads(data)

        def reject(*args):
            result = subprocess.run([cli, "mcp", "token", "create", "--name", "bad", *args, "--format", "json"],
                                    env=env, capture_output=True)
            assert result.returncode in (2, 3) and b"vzmcp_" not in result.stdout + result.stderr, args

        help_text = subprocess.check_output([cli, "help", "mcp"], env=env)
        assert b"--stack-id" in help_text and b"--ttl-seconds" in help_text
        for args in [("--ttl-seconds", value) for value in ("0", "-1", "4294967296", "1.5", "1h")] + [
            ("--stack-id", ""), ("--stack-id", PROJECT), ("--stack-id", "missing"),
            ("--stack-id", STACK, "--scope", "admin"), ("--scope", "control", "--ttl-seconds", "1"),
            ("--stack-id", STACK, "--stack-id", "second"), ("--ttl-seconds", "1", "--ttl-seconds", "2"),
        ]:
            reject(*args)
        assert token("list")["tokens"] == []
        issued = token("create", "--name", "one", "--stack-id", STACK, "--ttl-seconds", "3600")["token"]
        key = issued.pop("secret")
        assert issued["expires_unix"] == issued["created_unix"] + 3600
        assert issued["stack_id"] == STACK and issued["stack_path"] == first["path"] and issued["project"] == PROJECT
        assert token("list")["tokens"] == [issued]
        assert key not in (state / "mcp/tokens.json").read_text()
        human = subprocess.check_output([cli, "mcp", "token", "list"], text=True, env=env)
        assert key not in human and STACK in human and PROJECT in human and str(issued["expires_unix"]) in human
        ttl = token("create", "--name", "time", "--ttl-seconds", "300")["token"]
        bound = token("create", "--name", "two", "--stack-id", "second")["token"]
        assert "expires_unix" not in bound and "stack_id" not in ttl
        with subprocess.Popen([mcp, "http", "--listen", "127.0.0.1:0"], env=env,
                              stderr=subprocess.PIPE, text=True) as server:
            try:
                url = urlparse(server.stderr.readline().strip().split()[-1])
                assert "service_logs" in {t["name"] for t in post(url, ttl["secret"])["result"]["tools"]}
                other_list = post(url, bound["secret"], "vm_list")["result"]["content"][0]["text"]
                assert [v["id"] for v in json.loads(other_list)["vms"]] == ["staging/web"]
                assert post(url, bound["secret"], "vm_inspect", vm_id=VM)["error"]["code"] == -32600
                check_tools(api, url, key)
                check_registry(api, url, key, reject)
                check_session(api, url, key, bound["secret"], lambda: token("revoke", issued["id"]))
                assert post(url, key) == 401

                check_inflight(api, url, bound["secret"], lambda: second.update(registrationId="successor"))
                assert post(url, bound["secret"]) == 401
                second["registrationId"] = "two"
                check_inflight(api, url, bound["secret"], lambda: token("revoke", bound["id"]))
                assert post(url, bound["secret"]) == 401
            finally:
                api.release.set()
                server.terminate()
                server.wait(timeout=5)
                api.shutdown()
            diagnostics = server.stderr.read()
            assert all(secret not in diagnostics for secret in (key, ttl["secret"], bound["secret"]))
    print("MCP project scope, both HTTP protocols and in-flight revocation passed.")


if __name__ == "__main__":
    signal.alarm(90)
    main(*sys.argv[1:])

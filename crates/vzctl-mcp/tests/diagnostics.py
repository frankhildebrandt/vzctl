"""Use the real MCP process with an isolated, read-only supervisor fixture."""

import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

from mcp_client import Client
from read_scope import check_read_scope


def fixture_cli(directory):
    """Only allow the exact read-only VM diagnostics commands."""
    cli = directory / "vzctl"
    cli.write_text("""#!/bin/sh
set -eu
case "$*" in
    'vm logs lab/web --format json --list-sources')
        echo '{"command":"vm.logs","sources":[{"name":"web","kind":"iwatch","url":"PRIVATE"},{"name":"nginx.service","kind":"journald"}]}'
        ;;
    'vm logs lab/web --format json --tail 200')
        echo '{"command":"vm.logs","summary":{"source":"serial","lines":2},"log":{"source":"serial"},"lines":["started","password=PRIVATE"]}'
        ;;
    'vm logs lab/web --format json --tail 3 --source nginx.service')
        echo '{"command":"vm.logs","source":"nginx.service","lines":[{"text":"ok"},{"text":"secret=PRIVATE"},{"ts":"10:03","level":"error","text":"I/O error","fields":{"ENV":"PRIVATE"}}]}'
        ;;
    'vm exec lab/web --format json --timeout-ms 5000 -- /bin/df -Pk / /tmp /var')
        cat <<'JSON'
{"command":"vm.exec","status":"ok","exec":{"exit":0,"stderr":"PRIVATE","stdout":"Filesystem 1024-blocks Used Available Capacity Mounted on\\n/dev/vda1 11096 11079 0 100% /\\n/dev/vda1 11096 11079 0 100% /\\ntmpfs 1000 50 950 5% /var\\n"}}
JSON
        ;;
    *) echo '{"status":"fail","error":"PRIVATE"}'; exit 18 ;;
esac
""")
    cli.chmod(0o700)
    return cli


STACK = "/v1/stacks/group%2Fone%3Ftest%23"
UPDATE = {"jobId": "update", "kind": "stack.sources.update", "status": "failed",
          "projectId": "group/one?test#", "operation": "sources.update"}
IMAGE = {"jobId": "image", "kind": "image.pull", "status": "running"}
TIMEOUT = "timed out waiting for Docker on default/docker"
HOOK = "hook preApply self failed (exit 2): make vzctl-agent-build"
DNS = "network lab/core egress offline: phase=dns, error=timeout"
ROUTES = "member routes on lab/web failed: member-routes: 180: printf: I/O error"
RESPONSES = {
    "/v1/jobs": {"jobs": [IMAGE, UPDATE]},
    STACK + "/jobs": {"jobs": [UPDATE]},
    "/v1/jobs/update": {**UPDATE, "error": HOOK, "result": {"exit_code": 24, "stdout": "PRIVATE",
                        "summary": {"message": HOOK}, "credentials": {"password": "PRIVATE"}},
                        "log": ["older", "Authorization: Bearer PRIVATE", TIMEOUT, HOOK]},
    STACK + "/status": {
        "observed_at": "2026-12-18T15:00:00Z", "activeJob": None,
        "sections": {
            "stack": {"ok": True, "data": {"phase": "running", "project": "lab",
                                          "vms": {"desired": 3, "running": 3}}},
            "health": {"ok": False, "exit_code": 24, "stderr": "PRIVATE", "data": {
                "summary": {"health": "degraded"}, "warnings": [{"message": DNS}]}},
            "apply": {"ok": True, "data": {"stack_id": "lab",
                "journal": {"id": "journal", "step": "apply_routes_policies",
                            "status": "failed", "error": ROUTES, "payload": "PRIVATE"},
                "lease": {"expires_at": "2026-12-18T13:53:43Z"}}},
            "diff": {"data": "PRIVATE"},
        },
    },
    STACK + "/sources": {"pending": {"result": "failed", "reason": HOOK}, "hooks": {"cmd": "PRIVATE"}},
    "/v1/stacks/offline/status": {"sections": {"apply": {"ok": False, "data": None}}},
    "/v1/docker/default": {"summary": {"vmId": "default/docker", "state": "stopped",
                                      "controller": {"lastStatus": {"state": "Idle"}}}},
}


class Supervisor(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in RESPONSES:
            self.send_error(404, "PRIVATE")
            return
        body = json.dumps(RESPONSES[self.path]).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def check_diagnostics(client, logs):
    assert client.call("job_list", {})["jobs"] == [IMAGE, UPDATE]
    assert client.call("job_list", {"stack_id": UPDATE["projectId"]})["jobs"] == [UPDATE]
    assert client.call("job_list", {"status": "failed"})["jobs"] == [UPDATE]
    job = client.call("job_logs", {"job_id": "update", "tail": 3})
    assert job["lines"] == ["[redacted]", TIMEOUT, HOOK], job
    assert job["truncated"] and job["redacted"] == 1
    assert job["status"] == "failed" and job["exit_code"] == 24 and job["error"] == HOOK
    assert "PRIVATE" not in json.dumps(job)
    assert client.call("job_logs", {"job_id": "update", "query": "DOCKER"})["lines"] == [TIMEOUT]
    assert client.call("job_logs", {"job_id": "update", "query": "PRIVATE"})["lines"] == []
    status = client.call("job_status", {"job_id": "update"})
    assert status["result"]["summary"]["message"] == HOOK and "PRIVATE" not in str(status)
    missing = client.request("tools/call", {"name": "job_logs", "arguments": {"job_id": "missing"}})
    assert missing["isError"] and "404" in str(missing) and "PRIVATE" not in str(missing)

    (logs / "supervisor.log").write_text("one\ntwo\nthree\n")
    (logs / "supervisor.error.log").write_text(
        "old\n" * 80000 + "token=PRIVATE\npostgres://user:PRIVATE@host/db\n" + TIMEOUT + "\n")
    result = client.call("service_logs", {"service": "supervisor"})
    assert result["lines"][-3:] == ["[redacted]", "[redacted]", TIMEOUT]
    assert result["truncated"] and len(result["lines"]) == 100 and "PRIVATE" not in str(result)
    lines = client.call("service_logs", {"service": "supervisor", "stream": "stdout", "tail": 2})
    assert lines["lines"] == ["two", "three"]
    (logs / "edge.error.log").symlink_to(logs / "supervisor.log")
    error = client.request("tools/call", {"name": "service_logs", "arguments": {"service": "edge"}})
    assert error["isError"] and "three" not in str(error), error
    (logs / "net.error.log").write_text(
        "before\n-----BEGIN OPENSSH PRIVATE KEY-----\nPRIVATE\n-----END OPENSSH PRIVATE KEY-----\nafter\n")
    key = client.call("service_logs", {"service": "net"})
    assert key["redacted"] == 3 and "PRIVATE" not in str(key), key
    (logs / "net.log").write_text(("ä" * 3000 + "\n") * 50 + "latest\n")
    large = client.call("service_logs", {"service": "net", "stream": "stdout"})
    assert large["truncated"] and large["lines"][-1] == "latest"
    assert len("\n".join(large["lines"]).encode()) <= 64 * 1024
    for opts in ({"tail": 0}, {"tail": 501}, {"query": "a" * 513},
                 {"path": "supervisor.log"}, {"service": "../supervisor"}):
        error = client.request("tools/call", {"name": "service_logs", "arguments": {"service": "net", **opts}})
        assert error["isError"] and "PRIVATE" not in str(error), error

    debug = client.call("stack_debug", {"stack_id": UPDATE["projectId"]})
    assert debug["stack"]["phase"] == "running" and debug["stack"]["vms"]["running"] == 3
    assert debug["health"]["health"] == "degraded" and debug["warnings"] == [{"message": DNS}]
    assert debug["apply"]["journal"]["error"] == ROUTES
    assert debug["apply"]["lease"]["expires_at"] == "2026-12-18T13:53:43Z"
    assert debug["sources"]["pending"]["reason"] == HOOK
    assert debug["lastFailedJob"]["jobId"] == "update" and TIMEOUT in debug["lastFailedJob"]["lines"]
    assert "PRIVATE" not in json.dumps(debug)
    partial = client.call("stack_debug", {"stack_id": "offline"})
    assert partial["apply"] is None and partial["health"] is None
    assert partial["recentJobs"] is None and partial["sources"] is None
    docker = client.call("docker_default_status", {})["summary"]
    assert docker["state"] == "stopped" and docker["controller"]["lastStatus"]["state"] == "Idle"
    disk = client.call("vm_disk_usage", {"vm_id": "lab/web"})
    assert disk["paths"]["/tmp"]["available_kib"] == 0 and disk["paths"]["/"]["used_percent"] == 100
    assert disk["paths"]["/var"]["available_kib"] == 950 and "PRIVATE" not in str(disk)
    for args in ({"vm_id": "lab/stopped"}, {"vm_id": "lab/web", "command": ["whoami"]}):
        error = client.request("tools/call", {"name": "vm_disk_usage", "arguments": args})
        assert error["isError"] and "PRIVATE" not in str(error), error
    sources = client.call("vm_log_sources", {"vm_id": "lab/web"})
    assert sources["sources"] == [{"name": "web", "kind": "iwatch"},
                                  {"name": "nginx.service", "kind": "journald"}], sources
    serial = client.call("vm_logs", {"vm_id": "lab/web"})
    assert serial["log"]["source"] == "serial" and serial["lines"] == ["started", "[redacted]"]
    guest = client.call("vm_logs", {"vm_id": "lab/web", "source": "nginx.service", "tail": 3})
    assert guest["lines"] == ["ok", "[redacted]", "10:03 error I/O error"] and "PRIVATE" not in str(guest)
    logs = client.call("vm_logs", {"vm_id": "lab/web", "source": "nginx.service", "tail": 3, "query": "i/o"})
    assert logs["lines"] == ["10:03 error I/O error"]
    for opts in ({"source": "--restart"}, {"restart": True}, {"source": "../logs"}, {"tail": 0}):
        error = client.request("tools/call", {"name": "vm_logs", "arguments": {"vm_id": "lab/web", **opts}})
        assert error["isError"] and "PRIVATE" not in str(error), error


def check_session(client, state):
    unavailable = client.request("tools/call", {"name": "app_session_errors", "arguments": {}})
    assert unavailable["isError"] and "Settings" in str(unavailable)
    reports = ["2026-12-18T14:30:51Z · inspection · cli_failed · HTTP 500 · CLI 24"]
    directory = state / "mcp/session"
    directory.mkdir(mode=0o700, parents=True)
    with socket.socket(socket.AF_UNIX) as publisher:
        publisher.bind(str(directory / "errors.sock"))
        publisher.listen()

        def publish():
            with publisher.accept()[0] as connection:
                connection.sendall(json.dumps(reports).encode())

        thread = threading.Thread(target=publish, daemon=True)
        thread.start()
        assert client.call("app_session_errors", {})["entries"] == reports
        thread.join(timeout=3)
        directory.chmod(0o755)
        denied = client.request("tools/call", {"name": "app_session_errors", "arguments": {}})
        assert denied["isError"] and "HTTP 500" not in str(denied)
        assert not select.select([publisher], [], [], 0)[0], "connected to a non-private socket"


def main(mcp, cli):
    with tempfile.TemporaryDirectory() as temp, HTTPServer(("127.0.0.1", 0), Supervisor) as api:
        logs = Path(temp) / "logs"
        logs.mkdir()
        env = {**os.environ, "VZCTL_BIN": str(fixture_cli(Path(temp))), "VZCTL_LOGS_DIR": str(logs),
               "VZCTL_STATE_DIR": str(Path(temp) / "state"),
               "VZCTL_API_LISTEN": f"tcp:127.0.0.1:{api.server_port}"}
        threading.Thread(target=api.serve_forever, daemon=True).start()
        with subprocess.Popen([mcp, "stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True, env=env) as process:
            try:
                client = Client(process)
                check_diagnostics(client, logs)
                check_session(client, Path(env["VZCTL_STATE_DIR"]))
                check_read_scope(mcp, cli, env)
            finally:
                process.stdin.close()
                api.shutdown()
        assert process.returncode == 0
    print("MCP read-only diagnostics passed.")


if __name__ == "__main__":
    signal.alarm(60)
    main(*sys.argv[1:])

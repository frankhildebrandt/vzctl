"""Verify the shipped HTTP transport and token lifecycle in a private test state."""

import http.client
import json
import subprocess
from urllib.parse import urlparse


VERSION = "2026-07-28"


def post(url, secret, name=None, **arguments):
    method = "tools/call" if name else "tools/list"
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "Authorization": "Bearer " + secret,
        "MCP-Protocol-Version": VERSION,
        "Mcp-Method": method,
    }
    params = {"_meta": {
        "io.modelcontextprotocol/protocolVersion": VERSION,
        "io.modelcontextprotocol/clientInfo": {"name": "test", "version": "1"},
        "io.modelcontextprotocol/clientCapabilities": {},
    }}
    if name:
        headers["Mcp-Name"] = name
        params.update(name=name, arguments=arguments)
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params})
    client = http.client.HTTPConnection(url.hostname, url.port, timeout=5)
    try:
        client.request("POST", url.path, body, headers)
        response = client.getresponse()
        if response.status == 401:
            return 401
        assert response.status == 200, response.status
        if response.headers.get_content_type() == "application/json":
            return json.load(response)
        for line in response:
            if line.startswith(b"data:") and line[5:].strip():
                return json.loads(line[5:])
        raise AssertionError("MCP response missing")
    finally:
        client.close()


def check_read_scope(mcp, cli, env):
    def token(*args):
        output = subprocess.check_output([cli, "mcp", "token", *args, "--format", "json"], env=env)
        return json.loads(output)["token"]

    issued = token("create", "--name", "test", "--scope", "read")
    secret = issued["secret"]
    with subprocess.Popen([mcp, "http", "--listen", "127.0.0.1:0"], env=env,
                          stderr=subprocess.PIPE, text=True) as server:
        try:
            url = urlparse(server.stderr.readline().strip().split()[-1])
            assert url.hostname == "127.0.0.1" and url.port and url.path == "/mcp", url
            names = {tool["name"] for tool in post(url, secret)["result"]["tools"]}
            assert {"stack_debug", "job_list", "job_logs", "service_logs", "docker_default_status",
                    "app_session_errors", "vm_disk_usage", "vm_logs", "vm_log_sources"} <= names
            assert names.isdisjoint({"job_cancel", "vm_exec", "vzctl_run", "services_start"})
            result = post(url, secret, "job_logs", job_id="update")["result"]
            assert "timed out waiting for Docker" in str(result) and "PRIVATE" not in str(result)
            assert post(url, secret, "vm_exec", vm_id="lab/web", command=["id"])["error"]["code"] == -32600
            token("revoke", issued["id"])
            assert post(url, secret, "job_logs", job_id="update") == 401
        finally:
            server.terminate()
            server.wait(timeout=5)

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
            for scope in ("control", "admin"):
                key = token("create", "--name", scope, "--scope", scope)["secret"]
                tools = {item["name"]: item for item in post(url, key)["result"]["tools"]}
                apply = tools["stack_apply"]
                fields = apply["inputSchema"]["properties"]
                assert apply["annotations"]["destructiveHint"] == (scope == "admin")
                for flag in ("force", "resume"):
                    assert (flag in fields) == (scope == "admin")
                    response = post(url, key, "stack_apply", stack_id="demo", **{flag: True})
                    if scope == "control":
                        assert response["error"]["code"] == -32600, response
                    else:
                        assert json.loads(response["result"]["content"][0]["text"])["args"][flag] is True
                ordinary = post(url, key, "stack_apply", stack_id="demo", force=False)["result"]
                submitted = json.loads(ordinary["content"][0]["text"])
                assert submitted["jobId"] == "fixture" and "journalId" not in submitted["args"]
                assert submitted["route"] == "/v1/stacks/demo/apply"
                action = "abort" if scope == "control" else "resume"
                pinned = post(url, key, "stack_apply", stack_id="demo", journal_id="first", **{action: True})
                guarded = json.loads(pinned["result"]["content"][0]["text"])
                assert guarded["route"] == "/v1/stacks/demo/recover"
                args = guarded["args"]
                assert args["journalId"] == "first" and args[action] is True, args
                legacy = post(url, key, "stack_apply", stack_id="legacy", journal_id="first", **{action: True})
                assert legacy["result"]["isError"], "no fallback to /apply if /recover is missing"
                invalid = post(url, key, "stack_apply", stack_id="demo", journal_id="first")
                assert invalid["result"]["isError"]
                typo = post(url, key, "stack_apply", stack_id="demo", journalId="first", **{action: True})
                assert typo.get("error", {}).get("code") == -32602 or typo.get("result", {}).get("isError"), typo
        finally:
            server.terminate()
            server.wait(timeout=5)

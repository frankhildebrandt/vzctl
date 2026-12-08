"""Exercise the stdio MCP server and real CLI on an isolated Docker stack."""

import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer


FIXTURES = Path(__file__).resolve().parents[2] / "vzctl/tests/fixtures/validate"
ROWS = [
    {"source": "stack", "builtFrom": "build/api"},
    {"source": "compose", "composeProject": "docker-demo", "service": "web"},
    {"source": "manual"},
]


class ContainersRoute(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/v1/projects/demo/containers":
            self.send_error(404)
            return
        body = json.dumps({"summary": {"containers": ROWS}}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Client:
    def __init__(self, process):
        self.process = process
        self.request_id = 0
        self.request("initialize", {
            "protocolVersion": "2025-11-25",
            "capabilities": {},
            "clientInfo": {"name": "stack-workloads-test", "version": "1"},
        })
        self.send({"method": "notifications/initialized"})

    def send(self, message):
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", **message}) + "\n")
        self.process.stdin.flush()

    def request(self, method, params):
        self.request_id += 1
        self.send({"id": self.request_id, "method": method, "params": params})
        for line in self.process.stdout:
            message = json.loads(line)
            if message.get("id") == self.request_id:
                assert "result" in message, message
                return message["result"]
        raise AssertionError(f"MCP server closed stdout during {method}")

    def call(self, tool, arguments, *, expect_error=False):
        result = self.request("tools/call", {"name": tool, "arguments": arguments})
        assert result.get("isError", False) == expect_error, result
        return json.loads(result["content"][0]["text"])


def check_workloads(client, stack):
    tools = {tool["name"]: tool for tool in client.request("tools/list", {})["tools"]}
    for kind, key in [("container", "name"), ("compose", "file")]:
        for action in ["add", "remove"]:
            schema = tools[f"stack_{kind}_{action}"]["inputSchema"]
            assert {"stack_path", "vm", key} <= set(schema["required"]), schema
    config = stack / "hypernetwork.config.yaml"
    marker = "# preserve this stack comment\n"
    config.write_text(marker + (stack / "valid-docker-containers.yaml").read_text())
    target = {"stack_path": str(stack), "vm": "docker"}
    api = {**target, "name": "api"}
    build = {"context": "build/api", "dockerfile": "Dockerfile", "target": "run",
             "args": {"GREETING": "hello world"}}
    spec = {"build": build, "ports": ["8080:80"], "volumes": ["./data:/data"],
            "env": {"TEXT": "a=b c"}, "restart": "on-failure"}
    added = client.call("stack_container_add", {**api, **spec})
    assert all(added["spec"][k] == v for k, v in spec.items()), added
    assert "context: build/api" in config.read_text()

    before = config.read_bytes()
    for fields, code in [({"name": "redis", "image": "redis:8"}, 3),
                         ({"name": "both", "image": "redis:8", "build": build}, 2),
                         ({"name": "missing", "build": {"context": "absent"}}, 3)]:
        failure = client.call("stack_container_add", {**target, **fields}, expect_error=True)
        assert failure["exit_code"] == code, failure
        assert config.read_bytes() == before

    image = {**target, "name": "cache"}
    client.call("stack_container_add", {**image, "image": "redis:8"})
    assert "image: redis:8" in config.read_text()
    client.call("stack_container_remove", image)
    client.call("stack_container_remove", api)
    assert "context: build/api" not in config.read_text()

    file = "-compose dev.yaml"
    shutil.copy(stack / "compose.yaml", stack / file)
    entry = {**target, "file": file}
    options = {"profiles": ["dev", "test"], "env_files": ["build/dev.env"], "build": "never"}
    added = client.call("stack_compose_add", {**entry, **options})
    assert added["composeFile"] == {"file": file, "profiles": ["dev", "test"],
                                    "envFiles": ["build/dev.env"], "build": "never"}
    assert file in config.read_text()
    client.call("stack_compose_remove", entry)
    assert client.call("stack_compose_add", entry)["composeFile"] == file
    client.call("stack_compose_remove", entry)
    written = config.read_text()
    assert file not in written and "redis:7-alpine" in written and written.startswith(marker)
    assert client.call("docker_ps", {"project": "demo"})["summary"]["containers"] == ROWS


def main(mcp, cli):
    with tempfile.TemporaryDirectory() as temp, HTTPServer(("127.0.0.1", 0), ContainersRoute) as api:
        stack = Path(temp) / "stack with spaces"
        shutil.copytree(FIXTURES, stack)
        env = {**os.environ, "VZCTL_BIN": str(Path(cli).resolve()),
               "VZCTL_STATE_DIR": str(Path(temp) / "state"),
               "VZCTL_API_LISTEN": f"tcp:127.0.0.1:{api.server_port}"}
        threading.Thread(target=api.handle_request, daemon=True).start()
        with subprocess.Popen([mcp, "stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True, env=env) as process:
            try:
                check_workloads(Client(process), stack)
            finally:
                process.stdin.close()
        assert process.returncode == 0
        subprocess.run([cli, "validate", "-C", str(stack)], env=env, check=True)
    print("MCP Docker stack edits and container origins passed.")


if __name__ == "__main__":
    signal.alarm(60)
    main(*sys.argv[1:])

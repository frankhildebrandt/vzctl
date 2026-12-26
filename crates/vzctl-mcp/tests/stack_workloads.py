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

from mcp_client import Client


FIXTURES = Path(__file__).resolve().parents[2] / "vzctl/tests/fixtures/validate"
ROWS = [
    {"source": "stack", "builtFrom": "build/api"},
    {"source": "compose", "composeProject": "docker-demo", "service": "web"},
    {"source": "manual"},
]


class ContainersRoute(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/v1/vms/demo%2Fmissing":
            self.reply({"command": "vm.inspect", "status": "fail", "exit_code": 3})
            return
        if self.path != "/v1/projects/demo/containers":
            self.send_error(404)
            return
        self.reply({"summary": {"containers": ROWS}})

    def do_DELETE(self):
        if self.path.endswith("/running"):
            self.reply({"command": "docker.rm", "status": "fail", "exit_code": 18,
                        "summary": {"message": "container is running"}})
            return
        self.reply({"request": self.path})

    def reply(self, result):
        body = json.dumps(result).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def check_workloads(client, stack):
    tools = {tool["name"]: tool for tool in client.request("tools/list", {})["tools"]}
    schema = tools["container_remove"]["inputSchema"]
    assert set(schema["required"]) == {"project", "container"}, schema
    assert schema["properties"]["force"]["default"] is False, schema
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
    client.call("vm_inspect", {"vm_id": "demo/missing"}, expect_error=True)
    assert client.call("vm_delete", {"vm_id": "demo/web"})["request"] == "/v1/vms/demo%2Fweb?force=false"
    pinned = client.call("vm_delete", {"vm_id": "demo/web", "instance_id": "first&force=true"})
    assert pinned["request"] == "/v1/vms/demo%2Fweb/instance?instance_id=first%26force%3Dtrue&force=false", pinned
    invalid = client.request("tools/call", {"name": "vm_delete", "arguments": {
        "vm_id": "demo/web", "instance_id": ""}})
    assert invalid["isError"] and "instance_id" in invalid["content"][0]["text"], invalid
    target = {"project": "demo", "container": "web"}
    path = "/v1/projects/demo/containers/web"
    for options in [{}, {"force": False}, {"force": True}]:
        removed = client.call("container_remove", {**target, **options})
        expected = path + ("?force=true" if options.get("force") else "")
        assert removed["request"] == expected, (options, removed)
    refused = client.call("container_remove", {**target, "container": "running"}, expect_error=True)
    assert refused["exit_code"] == 18, refused


def main(mcp, cli):
    with tempfile.TemporaryDirectory() as temp, HTTPServer(("127.0.0.1", 0), ContainersRoute) as api:
        stack = Path(temp) / "stack with spaces"
        shutil.copytree(FIXTURES, stack)
        env = {**os.environ, "VZCTL_BIN": str(Path(cli).resolve()),
               "VZCTL_STATE_DIR": str(Path(temp) / "state"),
               "VZCTL_API_LISTEN": f"tcp:127.0.0.1:{api.server_port}"}
        threading.Thread(target=api.serve_forever, daemon=True).start()
        with subprocess.Popen([mcp, "stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True, env=env) as process:
            try:
                check_workloads(Client(process), stack)
            finally:
                process.stdin.close()
                api.shutdown()
        assert process.returncode == 0
        subprocess.run([cli, "validate", "-C", str(stack)], env=env, check=True)
    print("MCP Docker stack edits and container origins passed.")


if __name__ == "__main__":
    signal.alarm(60)
    main(*sys.argv[1:])

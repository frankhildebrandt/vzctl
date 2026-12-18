"""Minimal MCP client for exercising the real stdio binary."""

import json


class Client:
    def __init__(self, process):
        self.process = process
        self.request_id = 0
        self.request("initialize", {
            "protocolVersion": "2025-11-25",
            "capabilities": {},
            "clientInfo": {"name": "vzctl-test", "version": "1"},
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

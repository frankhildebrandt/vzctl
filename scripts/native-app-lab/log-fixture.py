#!/usr/bin/env python3
"""Serve one synthetic guest through the real supervisor in a NativeApp lab."""

import argparse
import asyncio
import base64
import json
import os
from pathlib import Path
import signal
import time
from urllib.parse import urlsplit


VM = "edge-dmz/host"
SOURCE = "native-app-lab"
RATE = 20
WINDOW = 400


def helper_socket_name():
    # Same FNV-1a as VzDaemonKit.StateFileName.socketComponent.
    value = 0xCBF29CE484222325
    for byte in VM.encode():
        value = ((value ^ byte) * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return f"{value:x}.sock"


def line(index):
    return {
        "index": index,
        "session": 1,
        "source": SOURCE,
        "level": "info",
        "text": f"native-app-log {index:06d}",
    }


def encode(value):
    return json.dumps(value, separators=(",", ":")).encode()


class LogSource:
    def __init__(self, stream_path):
        self.started = time.monotonic()
        self.stream_path = stream_path

    def latest(self):
        return WINDOW + int((time.monotonic() - self.started) * RATE)

    async def stream(self, reader, writer):
        current = self.latest()
        try:
            while not reader.at_eof():
                await asyncio.sleep(1 / RATE)
                latest = self.latest()
                for index in range(current + 1, latest + 1):
                    writer.write(b"event: line\ndata: " + encode(line(index)) + b"\n\n")
                await writer.drain()
                current = latest
        except ConnectionError:
            pass
        finally:
            writer.close()

    def reply(self, method, params):
        if method == "agent.health":
            return {"status": "ok"}
        if method == "agent.version":
            return {"agent_version": "lab", "capabilities": []}
        if method == "agent.report_ip":
            return {"interfaces": []}
        if method == "agent.stats":
            return {}
        if method == "agent.services.list":
            return {"services": [{"name": SOURCE, "kind": "iwatch"}]}
        if params.get("name") != SOURCE or params.get("method") != "GET":
            raise ValueError("fixture supports reading its log source only")
        path = urlsplit(params["path"]).path
        if method == "agent.services.stream" and path == "/api/logs/sse":
            return {"socket": str(self.stream_path), "status": 200, "content_type": "text/event-stream"}
        if method == "agent.services.http" and path in ("/api/status", "/api/logs"):
            latest = self.latest()
            if path == "/api/status":
                body = {"process": "running", "bufferLen": WINDOW, "bufferCap": WINDOW}
            else:
                body = {"lines": [line(i) for i in range(latest - WINDOW + 1, latest + 1)]}
            return {
                "status": 200,
                "headers": {"Content-Type": "application/json"},
                "body_b64": base64.b64encode(encode(body)).decode(),
            }
        raise ValueError(f"unsupported fixture call {method} {path}")

    async def rpc(self, reader, writer):
        request = {}
        try:
            request = json.loads(await reader.readline())
            result = self.reply(request["method"], request.get("params", {}))
            response = {"result": result}
        except (KeyError, ValueError) as error:
            response = {"error": {"code": -32602, "message": str(error)}}
        try:
            writer.write(encode({"jsonrpc": "2.0", "id": request.get("id"), **response}) + b"\n")
            await writer.drain()
        finally:
            writer.close()


async def announce(rpc_path, bundle, state):
    reader, writer = await asyncio.open_unix_connection(str(rpc_path))
    try:
        params = {"vm_id": VM, "bundle": str(bundle), "pid": os.getpid(), "state": state}
        writer.write(encode({"jsonrpc": "2.0", "id": 1, "method": "helper.hello",
                             "params": params}) + b"\n")
        await writer.drain()
        result = json.loads(await reader.readline())
        if result.get("result", {}).get("ok") is not True:
            raise RuntimeError(f"lab supervisor rejected fixture: {result}")
    finally:
        writer.close()


async def run(lab):
    state = lab / "state"
    bundle = state / "vms" / VM
    helpers = state / "helpers"
    for path in (state, bundle, helpers, state / "vz.sock"):
        if path.resolve() != path:
            raise ValueError(f"unexpected symlink in {path}")
    helpers.mkdir(exist_ok=True)
    control = helpers / helper_socket_name()
    stream = helpers / "native-app-log.sock"
    if any(path.exists() or path.is_symlink() for path in (control, stream)):
        raise ValueError("fixture sockets already exist; use a fresh lab")
    bundle.mkdir(parents=True, exist_ok=False)
    manifest = bundle / "vm.json"
    manifest.write_bytes(encode({"vm_id": VM, "managed-by": "native-app-lab", "roles": []}))
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    source = LogSource(stream)
    rpc_path = state / "vz.sock"
    registered = None
    try:
        async with await asyncio.start_unix_server(source.rpc, str(control)), \
                await asyncio.start_unix_server(source.stream, str(stream)):
            while not stop.is_set():
                try:
                    stat = rpc_path.stat()
                    generation = (stat.st_ino, stat.st_ctime_ns)
                    if registered != generation:
                        await asyncio.wait_for(announce(rpc_path, bundle, "running"), 2)
                        registered = generation
                        print(f"{VM} ready · {SOURCE} · {RATE} lines/s", flush=True)
                except (OSError, asyncio.TimeoutError, json.JSONDecodeError):
                    registered = None
                try:
                    await asyncio.wait_for(stop.wait(), 0.25)
                except asyncio.TimeoutError:
                    pass
    finally:
        if registered is not None:
            try:
                await asyncio.wait_for(announce(rpc_path, bundle, "stopped"), 2)
            except (OSError, asyncio.TimeoutError, json.JSONDecodeError):
                pass
        for path in (stream, control, manifest):
            path.unlink(missing_ok=True)
        bundle.rmdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lab", type=Path)
    lab = parser.parse_args().lab.resolve()
    marker = lab / ".vzctl-native-app-lab"
    if (lab.parent != Path("/tmp").resolve() or not lab.name.startswith("vzn-")
            or lab.stat().st_uid != os.getuid() or lab.stat().st_mode & 0o077
            or marker.is_symlink() or not marker.is_file()
            or Path(marker.read_text().strip()).resolve() != lab):
        parser.error("pass the directory printed by lab.sh create")
    asyncio.run(run(lab))


if __name__ == "__main__":
    main()

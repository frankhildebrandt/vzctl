#!/usr/bin/env python3
"""Reuse the M0 guest simulator and expose per-guest SSE counts to the native UI test."""

import argparse
import asyncio
import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time
from urllib.parse import parse_qs, urlsplit


class FixtureUnits:
    def __init__(self, audit):
        self.audit = audit
        self.audit.write_text("")
        self.rows = {
            "lab.service": {"active": "active", "sub": "running", "description": "Labordienst Messprobe"},
            "other.service": {"active": "active", "sub": "running", "description": "Hintergrunddienst"},
            "completed.service": {"active": "active", "sub": "exited", "description": "Abgeschlossener Einmaldienst"},
            "interval.timer": {"active": "active", "sub": "waiting", "description": "Labortimer"},
            "paused.timer": {"active": "inactive", "sub": "dead", "description": "Angehaltener Timer"},
            "listen.socket": {"active": "active", "sub": "listening", "description": "Laborsocket"},
        }

    def reply(self, method, params):
        if method == "agent.systemd.status":
            return {"available": True, "version": "lab"}
        if method == "agent.systemd.list":
            return {"units": [dict(name=name, **row) for name, row in self.rows.items()
                              if params.get("type") in (None, name.rsplit(".", 1)[1])]}
        name = params.get("unit")
        if name not in self.rows:
            raise ValueError("unknown fixture unit")
        row = self.rows[name]
        if method == "agent.systemd.show":
            return {"unit": dict(name=name, **row)}
        action = params.get("action")
        if method != "agent.systemd.control" or action not in ("start", "restart", "stop"):
            raise ValueError("unknown fixture unit action")
        if action == "stop":
            row.update(active="inactive", sub="dead")
        else:
            kind = name.rsplit(".", 1)[1]
            sub = {"socket": "listening", "timer": "waiting", "service": "running"}[kind]
            row.update(active="active", sub="exited" if name == "completed.service" else sub)
        with self.audit.open("a") as out:
            out.write(f"{action} {name}\n")
        return {"ok": True}


def register_second(lab):
    project = lab / "project" / "edge-alt"
    shutil.copytree(lab / "project" / "edge-dmz", project)
    original = lab / "project" / "edge-dmz" / "hypernetwork.config.yaml"
    (project / "hypernetwork.config.yaml").write_text(original.read_text().replace("edge-dmz", "edge-alt"))
    subprocess.run([
        "/usr/bin/curl", "-q", "--noproxy", "*", "--unix-socket", str(lab / "state/api.sock"),
        "-fsS", "--max-time", "3", "-H", "Content-Type: application/json", "--data",
        json.dumps({"id": "edge-alt", "name": "edge-alt", "path": str(project)}),
        "http://localhost/v1/stacks",
    ], check=True, stdout=subprocess.DEVNULL)


async def second(lab, fixture):
    fixture.VM = "edge-alt/host"
    fixture.SOURCE = "native-app-alt"
    original_line = fixture.line

    def alternate_line(n):
        return {**original_line(n), "text": f"second-app-log {n:06d}"}

    fixture.line = alternate_line
    register_second(lab)
    state = lab / "state"
    bundle = state / "vms" / fixture.VM
    bundle.mkdir(parents=True)
    (bundle / "vm.json").write_text(json.dumps({"vm_id": fixture.VM, "managed-by": "native-app-lab"}))
    stream = state / "helpers/second-log.sock"
    source = fixture.LogSource(stream)
    closed = asyncio.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(sig, closed.set)
    control = state / "helpers" / fixture.helper_socket_name()
    async with await asyncio.start_unix_server(source.rpc, str(control)), \
            await asyncio.start_unix_server(source.stream, str(stream)):
        await fixture.announce(state / "vz.sock", bundle, "running")
        await closed.wait()


async def add_stopped(lab, fixture):
    fixture.VM = "edge-dmz/web"
    bundle = lab / "state/vms" / fixture.VM
    bundle.mkdir(parents=True)
    (bundle / "vm.json").write_text(json.dumps({"vm_id": fixture.VM, "managed-by": "native-app-lab"}))
    await fixture.announce(lab / "state/vz.sock", bundle, "stopped")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=("primary", "second", "stopped"))
    parser.add_argument("lab", type=Path)
    parser.add_argument("m0", type=Path)
    args = parser.parse_args()
    lab = args.lab.resolve()
    marker = lab / ".vzctl-native-app-lab"
    if (lab.parent != Path("/tmp").resolve() or not lab.name.startswith("vzn-")
            or lab.stat().st_uid != os.getuid() or lab.stat().st_mode & 0o077
            or marker.is_symlink() or not marker.is_file() or Path(marker.read_text().strip()).resolve() != lab):
        parser.error("pass the private directory generated by lab.sh create")
    spec = importlib.util.spec_from_file_location("m0_guest", args.m0 / "log-fixture.py")
    sys.dont_write_bytecode = True
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)

    class CountedSource(fixture.LogSource):
        def __init__(self, stream_path):
            super().__init__(stream_path)
            self.units = FixtureUnits(lab / (args.role + ".unit-actions"))
            self.active = 0
            self.opened_streams = 0
            self.save_count("streams", self.active)
            self.save_count("stream-opens", self.opened_streams)
            self.hold_log = lab / (args.role + ".hold-log")
            self.log_held_since = None

        def latest(self):
            now = time.monotonic()
            if self.hold_log.exists():
                if self.log_held_since is None:
                    self.log_held_since = now
                now = self.log_held_since
            elif self.log_held_since is not None:
                # Resume on the same connection without a burst of synthetic lines.
                self.started += now - self.log_held_since
                self.log_held_since = None
            return fixture.WINDOW + int((now - self.started) * fixture.RATE)

        def reply(self, method, params):
            if method == "agent.version":
                return {"agent_version": "lab", "capabilities": ["guest_publish", "stats", "systemd"]}
            if method == "agent.stats":
                return {"cpu": {"percent": 2}, "memory": {"used_mib": 100, "total_mib": 2048}}
            if method.startswith("agent.systemd."):
                return self.units.reply(method, params)
            if method == "agent.services.http" and params.get("name") == fixture.SOURCE and params.get("method") == "GET":
                url = urlsplit(params["path"])
                query = parse_qs(url.query)
                if url.path == "/api/logs" and "before" in query:
                    before = int(query["before"][0])
                    limit = int(query["limit"][0])
                    rows = [fixture.line(i) for i in range(max(0, before - limit), before)]
                    if rows:
                        (lab / (args.role + ".older")).write_text(rows[0]["text"])
                    return {"status": 200, "headers": {"Content-Type": "application/json"},
                            "body_b64": base64.b64encode(fixture.encode({"lines": rows})).decode()}
            return super().reply(method, params)

        async def stream(self, reader, writer):
            self.opened_streams += 1
            self.save_count("stream-opens", self.opened_streams)
            self.active += 1
            self.save_count("streams", self.active)
            # The native client requests a tail on the same connection that
            # delivers live lines. Start at the beginning of that backlog.
            current = max(0, self.latest() - fixture.WINDOW)
            try:
                while not reader.at_eof():
                    latest = self.latest()
                    for index in range(current + 1, latest + 1):
                        writer.write(b"event: line\ndata: " + fixture.encode(fixture.line(index)) + b"\n\n")
                    await writer.drain()
                    current = latest
                    await asyncio.sleep(1 / fixture.RATE)
            except ConnectionError:
                pass
            finally:
                writer.close()
                self.active -= 1
                self.save_count("streams", self.active)

        def save_count(self, name, count):
            path = lab / f"{args.role}.{name}"
            tmp = path.with_suffix(path.suffix + ".new")
            tmp.write_text(str(count))
            tmp.replace(path)

    fixture.LogSource = CountedSource
    if args.role == "primary":
        asyncio.run(fixture.run(lab))
    elif args.role == "stopped":
        asyncio.run(add_stopped(lab, fixture))
    else:
        asyncio.run(second(lab, fixture))


if __name__ == "__main__":
    main()

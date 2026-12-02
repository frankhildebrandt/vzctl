#!/usr/bin/env python3
"""Verify the synthetic guest through a fresh lab supervisor, including a restart."""

import json
from pathlib import Path
import subprocess
import sys
import time


HERE = Path(__file__).resolve().parent
LAB = HERE / "lab.sh"
VM = "/v1/vms/edge-dmz%2Fhost"
SOURCE = "native-app-lab"
API = f"{VM}/guest-services/{SOURCE}/api"
SAMPLE_SECONDS = 4


def get(lab, path, *, stream=False):
    duration = SAMPLE_SECONDS if stream else 3
    result = subprocess.run(
        ["/usr/bin/curl", "-q", "--noproxy", "*", "--unix-socket", str(lab / "state/api.sock"),
         "--max-time", str(duration), "--no-buffer", "--fail-with-body", "-sS", "http://localhost" + path],
        capture_output=True, text=True,
    )
    # A healthy live stream is still open when curl reaches the sample cutoff.
    expected = 28 if stream else 0
    if result.returncode != expected:
        raise RuntimeError(f"GET {path}: curl {result.returncode} {result.stderr.strip()} {result.stdout[:512]}")
    return result.stdout if stream else json.loads(result.stdout)


def check_lines(lines):
    if not lines:
        raise ValueError("the fixture returned no log lines")
    first = lines[0]["index"]
    for index, row in enumerate(lines, start=first):
        if (row["index"], row["text"], row["source"], row["level"], row["session"]) != (
            index, f"native-app-log {index:06d}", SOURCE, "info", 1
        ):
            raise ValueError(f"unexpected log record at {index}: {row}")
    return first, lines[-1]["index"]


def check(lab, fixture):
    until = time.monotonic() + 8
    while True:
        if fixture.poll() is not None:
            raise RuntimeError(f"log fixture exited with {fixture.returncode}")
        try:
            rows = get(lab, VM + "/guest-services")["services"]
            if any(row["name"] == SOURCE and row["kind"] == "iwatch" for row in rows):
                break
            detail = f"guest services: {rows}"
        except RuntimeError as err:
            detail = str(err)  # The fixture registers asynchronously against the new socket.
        if time.monotonic() >= until:
            raise RuntimeError(f"{SOURCE} did not register: {detail}")
        time.sleep(0.1)
    vm = get(lab, VM)["vm"]
    if (vm["id"], vm["state"]) != ("edge-dmz/host", "running"):
        raise ValueError(f"unexpected vm.inspect: {vm}")
    snapshot = get(lab, API + "/logs")["lines"]
    if len(snapshot) != 400:
        raise ValueError(f"snapshot has {len(snapshot)} records")
    _, last_snapshot = check_lines(snapshot)
    sample = get(lab, API + "/logs/sse", stream=True)
    events = []
    for event in sample.split("\n\n")[:-1]:
        fields = event.splitlines()
        if len(fields) != 2 or fields[0] != "event: line" or not fields[1].startswith("data: "):
            raise ValueError(f"unexpected SSE event: {event}")
        events.append(json.loads(fields[1][6:]))
    first, last = check_lines(events)
    rate = len(events) / SAMPLE_SECONDS
    if first <= last_snapshot or not 18 <= rate <= 22:
        raise ValueError(f"unexpected stream after index {last_snapshot}: {first}..{last}, {rate}/s")
    print(f"VM running, {SOURCE}, 400 snapshot lines, SSE {first}..{last} ({rate:.2f}/s)", flush=True)
    return last


def main():
    lab = Path(subprocess.check_output([LAB, "create"], text=True).strip())
    try:
        subprocess.run([LAB, "start", lab], check=True)
        with subprocess.Popen([sys.executable, HERE / "log-fixture.py", lab]) as fixture:
            try:
                before = check(lab, fixture)
                subprocess.run([LAB, "restart", lab], check=True)
                after = check(lab, fixture)
                if after <= before:
                    raise ValueError("log sequence did not advance across supervisor restart")
            finally:
                fixture.terminate()
                try:
                    fixture.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    fixture.kill()
    finally:
        subprocess.run([LAB, "destroy", lab], check=True)


if __name__ == "__main__":
    main()

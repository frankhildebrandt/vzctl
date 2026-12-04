#!/usr/bin/env python3
"""Keep a cached SwiftPM .build valid after a fresh checkout.

SwiftPM decides by timestamp what to rebuild, and a checkout touches every file.
Each cached .build carries a manifest of the sources it was built from. Files
whose git blob is unchanged get their recorded timestamp back; changed and new
files keep the checkout time and are rebuilt.
"""
import json
import os
import pathlib
import subprocess
import sys


def sources(package):
    listing = subprocess.run(["git", "ls-files", "-sz", "--", package], check=True,
                             text=True, stdout=subprocess.PIPE).stdout
    for entry in filter(None, listing.split("\0")):
        meta, path = entry.split("\t", 1)
        mode, blob, _stage = meta.split()
        if mode.startswith("100"):
            yield path, blob


for package in sys.argv[1:]:
    manifest = pathlib.Path(package, ".build", "ci-mtimes.json")
    recorded = json.loads(manifest.read_text()) if manifest.exists() else {}
    current, restored = {}, 0
    for path, blob in sources(package):
        blob_then, mtime = recorded.get(path, (None, None))
        if blob_then == blob:
            os.utime(path, ns=(mtime, mtime))
            restored += 1
        current[path] = (blob, os.stat(path).st_mtime_ns)
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text(json.dumps(current))
    print(f"{package}: {restored} of {len(current)} files unchanged since the cached build")

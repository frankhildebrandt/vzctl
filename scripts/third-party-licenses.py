#!/usr/bin/env python3
"""Generate or check THIRD_PARTY_LICENSES for everything vzctl ships.

Covers the Rust workspace and the Tauri app (normal + build dependencies for
aarch64-apple-darwin, from `cargo metadata --locked`), the UI's npm production
dependencies (package-lock.json + node_modules), the guest agent's Go modules
(`go list -deps`, GOOS=linux) and points at the license bundles of the vendored
binaries (Caddy, Dex, qemu-img).

  third-party-licenses.py [--root DIR] --output FILE   write the notice file
  third-party-licenses.py [--root DIR] --check         validate only

--check fails when a dependency has no license metadata or uses a license
outside ALLOWED. Missing license *texts* are listed in the output with an SPDX
reference and reported as warnings (some crates do not ship their text).
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys

ALLOWED = {
    "0BSD", "Apache-2.0", "Apache-2.0 WITH LLVM-exception", "BSD-2-Clause", "BSD-3-Clause",
    "BSL-1.0", "BlueOak-1.0.0", "CC0-1.0", "CDLA-Permissive-2.0", "ISC", "MIT", "MIT-0",
    "MPL-2.0", "Unicode-3.0", "Unicode-DFS-2016", "Unlicense", "Zlib",
}
LICENSE_FILE = re.compile(r"^(LICEN[CS]E|COPYING|NOTICE|UNLICENSE|COPYRIGHT)([-._].*)?$", re.I)
RUST_TARGET = "aarch64-apple-darwin"
OWN_PACKAGES = {"vzctl", "vzctl-mcp", "vzctl-oidc-simple", "vzctl-ui"}


def run(argv, cwd=None, env=None):
    return subprocess.run(argv, cwd=cwd, env=env, check=True, text=True,
                          capture_output=True, timeout=600).stdout


def license_texts(directory):
    if not directory or not directory.is_dir():
        return []
    files = sorted(p for p in directory.iterdir() if p.is_file() and LICENSE_FILE.match(p.name))
    texts = []
    for path in files:
        try:
            texts.append((path.name, path.read_text(errors="replace").strip()))
        except OSError:
            continue
    return texts


def tokens(expression):
    return re.findall(r"\(|\)|[A-Za-z0-9.+-]+(?:\s+WITH\s+[A-Za-z0-9.+-]+)?", expression)


def allowed(expression):
    """Evaluate an SPDX expression (also legacy `A/B`) against ALLOWED."""
    expression = expression.replace("/", " OR ")
    items = tokens(expression)
    position = 0

    def term():
        nonlocal position
        if position >= len(items):
            raise ValueError(expression)
        item = items[position]
        position += 1
        if item == "(":
            value = disjunction()
            if position >= len(items) or items[position] != ")":
                raise ValueError(expression)
            position += 1
            return value
        return re.sub(r"\s+", " ", item).removesuffix("+") in ALLOWED

    def conjunction():
        nonlocal position
        value = term()
        while position < len(items) and items[position].upper() == "AND":
            position += 1
            value = term() and value
        return value

    def disjunction():
        nonlocal position
        value = conjunction()
        while position < len(items) and items[position].upper() == "OR":
            position += 1
            value = conjunction() or value
        return value

    result = disjunction()
    if position != len(items):
        raise ValueError(expression)
    return result


def rust_packages(manifest):
    metadata = json.loads(run(["cargo", "metadata", "--locked", "--format-version", "1",
                               "--filter-platform", RUST_TARGET, "--manifest-path", str(manifest)]))
    packages = {package["id"]: package for package in metadata["packages"]}
    nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
    pending = list(metadata["workspace_members"])
    seen = set()
    while pending:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        for dependency in nodes[current]["deps"]:
            kinds = {kind.get("kind") for kind in dependency["dep_kinds"]}
            if kinds - {"dev"}:
                pending.append(dependency["pkg"])
    result = []
    for package_id in seen:
        package = packages[package_id]
        if package["name"] in OWN_PACKAGES or package.get("source") is None:
            continue
        directory = pathlib.Path(package["manifest_path"]).parent
        expression = package.get("license")
        texts = license_texts(directory)
        if package.get("license_file"):
            path = directory / package["license_file"]
            if path.is_file() and all(name != path.name for name, _ in texts):
                texts.append((path.name, path.read_text(errors="replace").strip()))
            expression = expression or f"LicenseRef-file:{package['license_file']}"
        result.append({"name": package["name"], "version": package["version"],
                       "license": expression, "texts": texts,
                       "url": package.get("repository") or f"https://crates.io/crates/{package['name']}"})
    return result


def npm_packages(app):
    lock = json.loads((app / "package-lock.json").read_text())
    result = []
    for key, entry in sorted(lock.get("packages", {}).items()):
        if not key or entry.get("dev") or entry.get("devOptional") or entry.get("link"):
            continue
        directory = app / key
        manifest = directory / "package.json"
        if not manifest.is_file():
            # Optional platform packages that are not installed on this host.
            if entry.get("optional"):
                continue
            raise FileNotFoundError(f"{manifest} missing; run npm ci in {app}")
        data = json.loads(manifest.read_text())
        expression = data.get("license") or entry.get("license")
        if isinstance(expression, dict):
            expression = expression.get("type")
        name = key.split("node_modules/")[-1]
        result.append({"name": name, "version": data.get("version", entry.get("version")),
                       "license": expression, "texts": license_texts(directory),
                       "url": f"https://www.npmjs.com/package/{name}"})
    return result


def go_packages(module):
    env = dict(os.environ, GOOS="linux", GOARCH="arm64", GOFLAGS="-mod=readonly")
    output = run(["go", "list", "-deps", "-f",
                  "{{with .Module}}{{if not .Main}}{{.Path}}\t{{.Version}}\t{{.Dir}}{{end}}{{end}}",
                  "./..."], cwd=module, env=env)
    modules = sorted(set(line for line in output.splitlines() if line.strip()))
    result = []
    for line in modules:
        path, version, directory = line.split("\t")
        texts = license_texts(pathlib.Path(directory))
        result.append({"name": path, "version": version, "license": spdx_guess(texts),
                       "texts": texts, "url": f"https://pkg.go.dev/{path}@{version}"})
    return result


def spdx_guess(texts):
    """Go modules carry no license metadata; classify the shipped text."""
    body = "\n".join(text for _, text in texts)
    checks = [
        ("Apache-2.0", r"Apache License\s+Version 2\.0"),
        ("BSD-3-Clause", r"Neither the name of .* nor the names of its\s+contributors"),
        ("BSD-2-Clause", r"Redistributions in binary form must reproduce"),
        ("MIT", r"Permission is hereby granted, free of charge"),
        ("ISC", r"Permission to use, copy, modify, and(/or)? distribute this software"),
        ("MPL-2.0", r"Mozilla Public License,? (Version|v\.) 2\.0"),
    ]
    for spdx, pattern in checks:
        if re.search(pattern, body):
            return spdx
    return None


def render(root, sections):
    lines = [
        "THIRD-PARTY SOFTWARE NOTICES AND LICENSES",
        "=========================================",
        "",
        "vzctl is licensed under the vzctl Public License v1 (see LICENSE). It",
        "includes or links the third-party components listed below, each under its",
        "own license. This file is generated by scripts/third-party-licenses.py.",
        "",
        "Vendored binaries ship their own license bundles next to the binary:",
        "  libexec/caddy/LICENSE          Caddy (Apache-2.0), SOURCE",
        "  libexec/dex/LICENSE            Dex (Apache-2.0), SOURCE",
        "  libexec/qemu-img/LICENSE       qemu-img (GPL-2.0-only, full text)",
        "  libexec/qemu-img/licenses/     QEMU LGPL-2.1 and bundled dylib licenses",
        "  libexec/qemu-img/SOURCES       sources of qemu-img and its dylibs; the",
        "                                 corresponding source is published with each",
        "                                 release as vzctl-<tag>-corresponding-source.tar.gz",
        "",
    ]
    texts = {}
    for title, packages in sections:
        lines += [title, "-" * len(title), ""]
        for package in sorted(packages, key=lambda item: (item["name"], item["version"])):
            refs = []
            for name, text in package["texts"]:
                digest = hashlib.sha256(text.encode()).hexdigest()[:12]
                texts.setdefault(digest, (name, text, []))[2].append(f"{package['name']} {package['version']}")
                refs.append(f"[{digest}]")
            if not refs:
                ids = sorted(set(re.findall(r"[A-Za-z0-9.+-]+", package["license"])) - {"AND", "OR", "WITH"})
                refs = ["(no text shipped; standard text: "
                        + ", ".join(f"https://spdx.org/licenses/{spdx}.html" for spdx in ids) + ")"]
            lines.append(f"{package['name']} {package['version']} — {package['license']} — "
                         f"{package['url']} {' '.join(refs)}")
        lines.append("")
    lines += ["LICENSE TEXTS", "=============", ""]
    for digest, (name, text, users) in sorted(texts.items(), key=lambda item: item[1][2][0]):
        lines += [f"[{digest}] {name}", f"Used by: {', '.join(users)}", "", text, "", "-" * 78, ""]
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=pathlib.Path(__file__).resolve().parent.parent, type=pathlib.Path)
    parser.add_argument("--output", type=pathlib.Path)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--native", action="store_true", help="include the pinned native Swift dependencies")
    args = parser.parse_args()
    if not args.output and not args.check:
        parser.error("--output or --check required")
    root = args.root
    sections = [
        ("Rust crates (vzctl, vzctl-mcp, vzctl-oidc-simple)", rust_packages(root / "Cargo.toml")),
        ("npm production dependencies (vzctl.app UI bundle)", npm_packages(root / "apps/vzctl-ui")),
        ("Go modules (guest agent vzctl-agent)", go_packages(root / "guest-agent")),
    ]
    if args.native:
        native = root / "apps/vzctl-macos"
        pins = {pin["identity"]: pin for pin in json.loads((native / "Package.resolved").read_text())["pins"]}
        # swift-argument-parser belongs to SwiftTerm's termcast tool and is not linked into the app.
        if set(pins) != {"yams", "sparkle", "swiftterm", "swift-argument-parser"}:
            raise ValueError("update native license coverage for the SwiftPM pins")
        for identity, name in (("yams", "Yams"), ("swiftterm", "SwiftTerm")):
            checkout = native / ".build/checkouts" / name
            if run(["git", "rev-parse", "HEAD"], cwd=checkout).strip() != pins[identity]["state"]["revision"]:
                raise ValueError(f"{name} checkout differs from Package.resolved")
        pin = pins["yams"]
        license_file = native / ".build/checkouts/Yams/LICENSE"
        libyaml_license = native / "Licenses/LibYAML-LICENSE.txt"
        swiftterm = pins["swiftterm"]
        swiftterm_license = native / ".build/checkouts/SwiftTerm/LICENSE"
        ghostty_license = native / "Licenses/Ghostty-LICENSE.txt"
        sparkle = pins["sparkle"]
        sparkle_license = native / ".build/artifacts/sparkle/Sparkle/LICENSE"
        sections.append(("Swift packages and bundled libraries (native vzctl.app)", [{
            "name": "Yams", "version": pin["state"]["version"], "url": pin["location"],
            "license": "MIT", "texts": [(license_file.name, license_file.read_text().strip())],
        }, {
            "name": "LibYAML", "version": f"(CYaml in Yams {pin['state']['version']})",
            "url": f"https://github.com/jpsim/Yams/tree/{pin['state']['revision']}/Sources/CYaml",
            "license": "MIT", "texts": [(libyaml_license.name, libyaml_license.read_text().strip())],
        }, {
            "name": "Sparkle", "version": sparkle["state"]["version"], "url": sparkle["location"],
            "license": "MIT", "texts": [(sparkle_license.name, sparkle_license.read_text().strip())],
        }, {
            "name": "SwiftTerm", "version": swiftterm["state"]["version"], "url": swiftterm["location"],
            "license": "MIT", "texts": [(swiftterm_license.name, swiftterm_license.read_text().strip())],
        }, {
            "name": "Ghostty", "version": f"(link policy in SwiftTerm {swiftterm['state']['version']})",
            "url": "https://github.com/ghostty-org/ghostty/commit/77537c8065f3055d214144caab7d137543a6e133",
            "license": "MIT", "texts": [(ghostty_license.name, ghostty_license.read_text().strip())],
        }]))
    else:
        sections.insert(1, ("Rust crates (vzctl.app / Tauri)", rust_packages(root / "apps/vzctl-ui/src-tauri/Cargo.toml")))
    errors, warnings = [], []
    for title, packages in sections:
        for package in packages:
            label = f"{title}: {package['name']} {package['version']}"
            expression = package["license"]
            if not expression:
                errors.append(f"{label}: no license metadata")
                continue
            try:
                if not expression.startswith("LicenseRef-file:") and not allowed(expression):
                    errors.append(f"{label}: license {expression!r} not in allowlist")
            except ValueError:
                errors.append(f"{label}: unparsable license {expression!r}")
            if not package["texts"]:
                warnings.append(f"{label}: ships no license text ({expression})")
    for warning in warnings:
        print(f"warning: {warning}", file=sys.stderr)
    for error in errors:
        print(f"error: {error}", file=sys.stderr)
    if errors:
        return 1
    if args.output:
        args.output.write_text(render(root, sections))
        count = sum(len(packages) for _, packages in sections)
        print(f"third-party-licenses: wrote {args.output} ({count} components)", file=sys.stderr)
    else:
        print(f"third-party-licenses: ok ({sum(len(p) for _, p in sections)} components, "
              f"{len(warnings)} without bundled text)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())

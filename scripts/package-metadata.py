#!/usr/bin/env python3
"""Fail packaging on mismatched versions or non-relocatable qemu-img dependencies."""
import json
import os
import pathlib
import plistlib
import re
import subprocess
import sys

from sparkle_update import build_version as sparkle_build_version


def run(argv):
    return subprocess.run(argv, check=True, text=True, capture_output=True, timeout=10).stdout.strip()


def check_native_notices(root, resources):
    notices = (resources / "THIRD_PARTY_LICENSES").read_text()
    for component in ("Yams", "LibYAML", "Sparkle", "@antv/x6", "@xterm/xterm", "@xterm/addon-fit"):
        if not re.search(rf"^{re.escape(component)} [^\r\n]+ — MIT — ", notices, re.MULTILINE):
            raise ValueError(f"missing {component} notice in {resources}")
    filename = "LibYAML-LICENSE.txt"
    original = (root / "apps/vzctl-macos/Licenses" / filename).read_bytes()
    bundled = resources / filename
    if bundled.is_symlink() or not bundled.is_file() or bundled.read_bytes() != original:
        raise ValueError(f"missing or incorrect {filename} in {resources}")
    license_text = original.decode("utf-8").strip()
    if not license_text or license_text not in notices:
        raise ValueError(f"missing LibYAML license text in {resources}/THIRD_PARTY_LICENSES")
    sparkle_notice = (resources / "Sparkle-LICENSE.txt").read_text().strip()
    if not sparkle_notice or sparkle_notice not in notices:
        raise ValueError(f"missing Sparkle license text in {resources}/THIRD_PARTY_LICENSES")


def source_versions(root, tag):
    def cargo(path):
        text = (root / path).read_text()
        match = re.search(r'(?m)^version\s*=\s*"([^"]+)"', text)
        if not match:
            raise ValueError(f"missing package version in {path}")
        return match.group(1)

    versions = {
        name: cargo(path)
        for name, path in {
            "cli": "crates/vzctl/Cargo.toml",
            "mcp": "crates/vzctl-mcp/Cargo.toml",
            "oidc_simple": "crates/vzctl-oidc-simple/Cargo.toml",
            "tauri_rust": "apps/vzctl-ui/src-tauri/Cargo.toml",
        }.items()
    }
    for name, path in {
        "tauri": "apps/vzctl-ui/src-tauri/tauri.conf.json",
        "ui": "apps/vzctl-ui/package.json",
    }.items():
        versions[name] = json.loads((root / path).read_text())["version"]
    swift = (root / "daemon/Sources/VzDaemonKit/Types.swift").read_text()
    versions["swift"] = re.search(r'static let version = "([^"]+)"', swift).group(1)
    version = versions["cli"]
    if any(value != version for value in versions.values()):
        raise ValueError(f"source version mismatch: {versions}")
    if not re.fullmatch(r"\d+\.\d+\.\d+(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?(?:\+[A-Za-z0-9.-]+)?", version):
        raise ValueError(f"unsupported source version {version!r}")
    if tag != "dev" and tag.removeprefix("v") != version:
        raise ValueError(f"release tag {tag!r} does not match source version {version!r}; choose the release version explicitly")
    return versions


def validate(root, tag, app, variant):
    versions = source_versions(root, tag)
    version = versions["cli"]
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    executable = "vzctl-macos" if variant == "native" else "vzctl-ui"
    expected = {"CFBundleName": "vzctl", "CFBundleIdentifier": "dev.vzctl.ui",
                "CFBundlePackageType": "APPL", "CFBundleExecutable": executable,
                "LSMinimumSystemVersion": "26.0"}
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f"{app.name}: expected {key}={value!r}, got {info.get(key)!r}")
    binary = app / "Contents/MacOS" / executable
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise ValueError(f"missing executable in {app.name}: {executable}")
    versions["app_bundle"] = info["CFBundleShortVersionString"]
    versions["app_build"] = info["CFBundleVersion"]
    expected_build = sparkle_build_version(version) if variant == "native" and "SUFeedURL" in info else version
    if versions["app_bundle"] != version or versions["app_build"] != expected_build:
        raise ValueError(f"{app.name}: version mismatch; expected {version}, got "
                         f"CFBundleShortVersionString={versions['app_bundle']}, CFBundleVersion={versions['app_build']}")
    if variant == "native":
        resources = app / "Contents/Resources"
        check_native_notices(root, resources)
        if not (app / "Contents/Frameworks/Sparkle.framework/Sparkle").is_file():
            raise ValueError(f"{app.name}: missing Sparkle framework")
        for tool in ("graph", "terminal", "topology"):
            for extension in ("html", "js", "css"):
                if (resources / f"NativeEmbeds/{tool}.{extension}").stat().st_size == 0:
                    raise ValueError(f"empty native asset {tool}.{extension}")
    binaries = {
        "vzctl": ("target/release/vzctl", ["version", "--format", "human"]),
        "vzctl-mcp": ("target/release/vzctl-mcp", ["--version"]),
        "vzctl-oidc-simple": ("target/release/vzctl-oidc-simple", ["--version"]),
    }
    for name in ["vz-net", "vz-edge", "vz-supervisor", "vz-helper", "vz-dns-bind"]:
        binaries[name] = (f"daemon/.build/release/{name}", ["version"])
    for name, (path, args) in binaries.items():
        output = run([str(root / path), *args]).splitlines()[0].split()
        if output[:2] != [name, version]:
            raise ValueError(f"stale binary version for {name}; rebuild release binaries")

    qemu = root / "daemon/Vendor/qemu-img"
    for binary in [qemu / "qemu-img", *sorted((qemu / "lib").glob("*.dylib"))]:
        for line in run(["otool", "-L", str(binary)]).splitlines()[1:]:
            # Universal Mach-O emits another unindented header per architecture.
            # Check dependencies from every slice, not just the host architecture.
            if re.fullmatch(re.escape(str(binary)) + r" \(architecture [^)]+\):", line):
                continue
            dependency = line.strip().split(" (", 1)[0]
            if dependency.startswith(("/usr/lib/", "/System/")):
                continue
            if dependency.startswith("@rpath/"):
                resolved = qemu / "lib" / dependency.removeprefix("@rpath/")
            elif dependency.startswith("@loader_path/"):
                resolved = binary.parent / dependency.removeprefix("@loader_path/")
            elif dependency.startswith("@executable_path/"):
                resolved = qemu / dependency.removeprefix("@executable_path/")
            else:
                raise ValueError(f"qemu-img has non-relocatable dependency {dependency!r}")
            if not resolved.is_file() or not resolved.resolve().is_relative_to(qemu.resolve()):
                raise ValueError(f"qemu-img bundled dependency is missing or escapes bundle: {dependency!r}")
    try:
        commit = run(["git", "-C", str(root), "rev-parse", "HEAD"])
        dirty = bool(run(["git", "-C", str(root), "status", "--porcelain", "--untracked-files=no"]))
    except subprocess.CalledProcessError:
        commit, dirty = "unknown", True
    return {
        "version": version, "pkg_version": version.split("-", 1)[0].split("+", 1)[0],
        "tag": tag, "git_commit": commit, "dirty": dirty, "component_versions": versions,
        "package_ui": variant, "app_identifier": info["CFBundleIdentifier"], "app_executable": executable,
        "vendor_versions": {name: (root / f"daemon/Vendor/{name}/VERSION").read_text().strip()
                            for name in ["caddy", "dex", "qemu-img"]},
    }


if __name__ == "__main__":
    try:
        if sys.argv[1:2] == ["--check-native-notices"]:
            root, resources = map(pathlib.Path, sys.argv[2:])
            check_native_notices(root, resources)
        elif sys.argv[1:2] == ["--check-source-versions"]:
            root, tag = sys.argv[2:]
            versions = source_versions(pathlib.Path(root), tag)
            print(f"{tag}: all source versions are {versions['cli']}")
        else:
            root, tag, app, variant = sys.argv[1:]
            print(json.dumps(validate(pathlib.Path(root), tag, pathlib.Path(app), variant), indent=2))
    except (ValueError, OSError, KeyError, AttributeError, IndexError, subprocess.SubprocessError) as error:
        print(f"package-macos: {error}", file=sys.stderr)
        sys.exit(1)

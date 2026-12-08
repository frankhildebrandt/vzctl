#!/usr/bin/env python3
"""Configure Sparkle and publish signed appcasts for the native installer."""

import argparse
import base64
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
from urllib.parse import quote, unquote
import xml.etree.ElementTree as ET

FEED_URL = "https://frankhildebrandt.github.io/vzctl/appcast.xml"
PREVIEW_URL = "https://frankhildebrandt.github.io/vzctl/appcast-preview.xml"
NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NAMESPACE)


def build_version(version):
    # Sparkle ignores everything after a dash in CFBundleVersion.
    # Put the prerelease stage and sequence in the third numeric component.
    match = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-(alpha|beta|rc)\.?([0-9]*))?(?:\+[A-Za-z0-9.-]+)?", version)
    if not match:
        raise ValueError(f"unsupported Sparkle release version {version!r}")
    major, minor, patch = (int(value) for value in match.group(1, 2, 3))
    stage, sequence = match.group(4, 5)
    ordinal = int(sequence or 0)
    if ordinal >= 20000:
        raise ValueError("Sparkle prerelease sequence must be less than 20000")
    offset = {"alpha": 0, "beta": 20000, "rc": 40000, None: 99999}[stage]
    return f"{major}.{minor}.{patch * 100000 + offset + ordinal}"


def configure(plist, public_key):
    if len(base64.b64decode(public_key, validate=True)) != 32:
        raise ValueError("SPARKLE_PUBLIC_KEY must contain a base64-encoded 32-byte EdDSA key")
    info = plistlib.loads(plist.read_bytes())
    version = info["CFBundleShortVersionString"]
    info.update(
        CFBundleVersion=build_version(version),
        SUFeedURL=PREVIEW_URL if "-" in version.split("+", 1)[0] else FEED_URL,
        SUPublicEDKey=public_key,
        SUEnableAutomaticChecks=True,
        SUScheduledCheckInterval=86400,
        SUAllowsAutomaticUpdates=False,
        SUVerifyUpdateBeforeExtraction=True,
        SURequireSignedFeed=True,
    )
    plist.write_bytes(plistlib.dumps(info))


def sign(tool, secret, *args):
    command = [tool, "--ed-key-file", "-", *map(str, args)]
    # The signing tool can print an invalid input key in its error output.
    result = subprocess.run(command, input=secret + "\n", text=True, capture_output=True)
    if result.returncode:
        raise ValueError("Sparkle signing or verification failed")
    return result.stdout.strip()


def verify_package(package, signature, public_key):
    with tempfile.TemporaryDirectory() as directory:
        public = Path(directory) / "public.der"
        signed = Path(directory) / "signature"
        # SubjectPublicKeyInfo for an Ed25519 public key, followed by its 32 bytes.
        public.write_bytes(bytes.fromhex("302a300506032b6570032100") + public_key)
        signed.write_bytes(signature)
        result = subprocess.run(
            [os.environ.get("VZCTL_TEST_OPENSSL", "openssl"), "pkeyutl", "-verify", "-rawin",
             "-pubin", "-keyform", "DER", "-inkey", public, "-sigfile", signed, "-in", package],
            capture_output=True,
        )
        if result.returncode:
            raise ValueError("the Sparkle installer signature does not verify with the public key in the app")


def publish(tool, plist, package, output, repository, tag):
    info = plistlib.loads(plist.read_bytes())
    version = tag.removeprefix("v")
    if (info["CFBundleShortVersionString"] != version
            or info["CFBundleVersion"] != build_version(version)
            or package.name != f"vzctl-{tag}-darwin-arm64-native.pkg"):
        raise ValueError("the Sparkle update must match the native release bundle and tag")
    secret = os.environ.get("SPARKLE_PRIVATE_KEY", "").strip()
    try:
        key = base64.b64decode(secret, validate=True)
    except ValueError:
        raise ValueError("SPARKLE_PRIVATE_KEY is not a valid Sparkle key export") from None
    if len(key) not in (32, 96):
        raise ValueError("SPARKLE_PRIVATE_KEY is not a valid Sparkle key export")

    signature = sign(tool, secret, "-p", package)
    signature_bytes = base64.b64decode(signature, validate=True)
    if len(signature_bytes) != 64:
        raise ValueError("invalid Sparkle package signature")
    verify_package(package, signature_bytes, base64.b64decode(info["SUPublicEDKey"], validate=True))

    project = f"https://github.com/{repository}"
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "vzctl macOS"
    ET.SubElement(channel, "link").text = info["SUFeedURL"]
    ET.SubElement(channel, "description").text = "vzctl updates for Apple Silicon Macs"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"vzctl {version}"
    ET.SubElement(item, f"{{{NAMESPACE}}}version").text = info["CFBundleVersion"]
    ET.SubElement(item, f"{{{NAMESPACE}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{NAMESPACE}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "description").text = (
        "Finish running jobs and shut down guests before installing. "
        "The installer updates the app, the CLI and the local host services."
    )
    ET.SubElement(item, "enclosure", {
        "url": f"{project}/releases/download/{quote(tag, safe='')}/{quote(package.name)}",
        "length": str(package.stat().st_size),
        "type": "application/octet-stream",
        f"{{{NAMESPACE}}}installationType": "package",
        f"{{{NAMESPACE}}}edSignature": signature,
    })
    ET.indent(rss)
    ET.ElementTree(rss).write(output, encoding="utf-8", xml_declaration=True)
    sign(tool, secret, output)
    sign(tool, secret, "--verify", output)


def latest_feed(releases, repository, *, stable_only=False):
    feeds = []
    for page in releases:
        for release in page:
            if release["draft"] or (stable_only and (release["prerelease"] or "-" in release["tag_name"].split("+", 1)[0])):
                continue
            try:
                version = tuple(map(int, build_version(release["tag_name"].removeprefix("v")).split(".")))
            except ValueError:
                continue
            for asset in release["assets"]:
                if asset["name"] == "appcast.xml":
                    url = asset["browser_download_url"]
                    expected = f"https://github.com/{repository}/releases/download/{quote(release['tag_name'], safe='')}/appcast.xml"
                    if unquote(url) == unquote(expected):
                        feeds.append((version, release["published_at"], expected))
    return max(feeds)[2] if feeds else ""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    configuration = commands.add_parser("configure")
    configuration.add_argument("plist", type=Path)
    publishing = commands.add_parser("publish")
    publishing.add_argument("tool", type=Path)
    publishing.add_argument("plist", type=Path)
    publishing.add_argument("package", type=Path)
    publishing.add_argument("output", type=Path)
    publishing.add_argument("repository")
    publishing.add_argument("tag")
    feed = commands.add_parser("latest-feed")
    feed.add_argument("repository")
    feed.add_argument("--stable", action="store_true")
    args = parser.parse_args()
    if args.command == "configure":
        configure(args.plist, os.environ["SPARKLE_PUBLIC_KEY"])
    elif args.command == "publish":
        publish(args.tool, args.plist, args.package, args.output, args.repository, args.tag)
    else:
        print(latest_feed(json.load(sys.stdin), args.repository, stable_only=args.stable))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError) as error:
        sys.exit(f"sparkle-update: {error}")

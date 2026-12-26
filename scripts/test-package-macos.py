#!/usr/bin/env python3
"""Package/installer contract tests using fake binaries, services and package tools."""
import base64
import contextlib
import hashlib
import json
import os
import pathlib
import plistlib
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from sparkle_update import build_version, configure, latest_feed

ROOT = pathlib.Path(__file__).resolve().parent.parent
LIBYAML_NOTICE = (
    "LibYAML (CYaml in Yams 6.2.2) — MIT — "
    "https://github.com/jpsim/Yams/tree/a27b21e0c81c5bf42049b897a62aaf387e80f279/Sources/CYaml"
)
RUST_BINARIES = ["vzctl", "vzctl-mcp", "vzctl-oidc-simple"]
RUST_LIBRARIES = ["vzctl-mcp-auth", "vzctl-skills"]
SWIFT_BINARIES = ["vz-net", "vz-edge", "vz-supervisor", "vz-helper", "vz-dns-bind"]

FAKE_TOOL = r'''
import json, os, pathlib, shutil, socket, sys
tool = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ["PACKAGE_TEST_ROOT"])
capture = root
log = root / "calls"
def record():
    with log.open("a") as stream:
        stream.write(json.dumps([tool, *args]) + "\n")
if tool == "stat":
    if args[:2] == ["-f", "%Lp"]:
        print(format(pathlib.Path(args[2]).stat().st_mode & 0o7777, "o"))
    else:
        print(os.environ.get("CONSOLE_USER", "installer-test"))
elif tool == "dscl":
    print("NFSHomeDirectory: " + str(root / "home with spaces"))
elif tool == "id":
    print("501")
elif tool == "sudo":
    os.execvp(args[3],args[3:])
elif tool in ("chown", "sleep"):
    pass
elif tool == "pgrep":
    sys.exit(int(os.environ.get("PGREP_RESULT", "1")))
elif tool in ("helper-stop", "stop-vz-helpers.sh"):
    record()
    sys.exit(int(os.environ.get("HELPER_RESULT", "0")))
elif tool == "launchctl":
    state = root / "loaded.json"
    loaded = json.loads(state.read_text()) if state.exists() else []
    label = args[-1].split("/")[-1].removesuffix(".plist")
    if args[0] == "getenv":
        assert args[1] == "VZCTL_API_LISTEN"
        sys.exit(0)
    if args[0] == "print":
        sys.exit(0 if label in loaded else 1)
    if args[0] == "print-disabled":
        print('disabled services = {')
        if (root / "mcp-disabled").exists():
            print('  "com.vzctl.mcp" => disabled')
        elif (root / "mcp-enabled").exists():
            print('  "com.vzctl.mcp" => enabled')
        print('}')
        sys.exit(0)
    record()
    if args[0] == "disable":
        assert label == "com.vzctl.mcp"
        (root / "mcp-disabled").touch()
    elif args[0] == "bootout":
        if os.environ.get("STOP_FAILURE") != label:
            loaded = [item for item in loaded if item != label]
    elif args[0] == "bootstrap":
        if os.environ.get("START_FAILURE") == label:
            sys.exit(7)
        loaded.append(label)
        directory = root / "home with spaces/Library/Application Support/vzctl"
        directory.mkdir(parents=True, exist_ok=True)
        names = {"com.vzctl.net":["net.sock"],"com.vzctl.edge":["edge.sock"],
                 "com.vzctl.supervisor":["vz.sock","api.sock"],"com.vzctl.mcp":[]}[label]
        for name in names:
            if name == "net.sock" and os.environ.get("FAKE_NET_SOCKET") == "stale":
                continue
            if os.environ.get("PACKAGE_LISTENERS"):
                (root / ("prepared-" + name)).replace(directory / name)
                continue
            stream=socket.socket(socket.AF_UNIX)
            stream.bind(str(directory / name))
            stream.close()
    state.write_text(json.dumps(loaded))
elif tool == "ditto":
    source, target = map(pathlib.Path, args)
    if source.is_dir(): shutil.copytree(source, target, dirs_exist_ok=True)
    else:
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source,target)
elif tool == "otool":
    print(args[-1]+":")
    if os.environ.get("UNIVERSAL_QEMU"):
        print("\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)")
        print(args[-1]+" (architecture arm64):")
    if os.environ.get("BAD_QEMU"):
        print("\t/opt/homebrew/lib/unbundled.dylib (compatibility version 1.0.0)")
elif tool in ("make", "sign-macos.sh", "check-package-macos.sh"):
    record()
elif tool == "pkgbuild":
    if "--sign" in args:
        (root/"pkg-sign").write_text(args[args.index("--sign")+1])
    source=pathlib.Path(args[args.index("--root")+1])
    scripts=pathlib.Path(args[args.index("--scripts")+1])
    shutil.copytree(source,capture/"captured-payload")
    shutil.copytree(scripts,capture/"captured-scripts")
    (root/"pkg-version").write_text(args[args.index("--version")+1])
    shutil.copy2(args[args.index("--component-plist")+1], root/"components.plist")
    pathlib.Path(args[-1]).write_bytes(b"TEST-PKG")
elif tool == "codesign":
    if "--entitlements" in args and "-d" in args:
        keys = json.loads((root/"entitlements.json").read_text()).get(pathlib.Path(args[-1]).name, [])
        if keys:
            import plistlib
            sys.stdout.buffer.write(plistlib.dumps({key: True for key in keys}))
    elif "--verify" in args:
        pass
    elif args[args.index("--sign")+1] in os.environ.get("UNUSABLE_IDENTITIES", "").split():
        sys.exit(1)
    else:
        record()
elif tool == "security":
    print(os.environ.get("KEYCHAIN_IDENTITIES", "     0 valid identities found"))
elif tool == "hdiutil":
    if args[0] == "attach":
        assert all(flag in args for flag in ("-readonly", "-nobrowse", "-noautoopen"))
        mount = pathlib.Path(args[args.index("-mountpoint") + 1])
        assert not any(mount.iterdir())
        shutil.copytree(capture / "image-contents", mount, dirs_exist_ok=True, symlinks=True)
        record()
    elif args[0] == "detach":
        mount = pathlib.Path(args[1])
        assert mount.parent.parent.resolve() == (root / "scratch").resolve()
        shutil.rmtree(mount)
        record()
    elif args[0] != "verify":
        if args[0] == "create" and os.environ.get("CAPTURE_IMAGE"):
            shutil.copytree(args[args.index("-srcfolder") + 1], capture / "image-contents", symlinks=True)
        output = args[args.index("-o")+1] if "-o" in args else args[-1]
        pathlib.Path(output).write_bytes(b"TEST-DMG")
elif tool == "pkgutil":
    if args[0] == "--check-signature":
        print("    1. " + os.environ.get("INSTALLER_CERTIFICATE", "Developer ID Installer: Fixture"))
        sys.exit(0)
    operation, package, output = args
    directory = pathlib.Path(output)
    directory.mkdir()
    if operation == "--expand-full":
        shutil.copytree(capture / "captured-payload", directory / "Payload")
        shutil.copytree(capture / "captured-scripts", directory / "Scripts")
        (directory / "PackageInfo").write_text('<pkg-info identifier="dev.vzctl.installer" version="0.0.1" install-location="/"/>')
    elif operation == "--expand":
        # A simulated ticket changes only the envelope, not the installer contents.
        (directory / "Payload").write_bytes(pathlib.Path(package).read_bytes().removesuffix(b":ticket"))
    else:
        raise ValueError(operation)
elif tool in ("syspolicy_check", "spctl"):
    if tool == "spctl" and args == ["--status"]:
        record()
        print(os.environ.get("GATEKEEPER_STATUS", "assessments enabled"))
        sys.exit(0)
    assert pathlib.Path(args[-1]).exists()
    record()
    if os.environ.get("REJECT_PATH") and args[-1].endswith(os.environ["REJECT_PATH"]):
        sys.exit(3)
else:
    raise RuntimeError("unexpected fake tool "+tool)
'''


class PackagingTests(unittest.TestCase):
    def setUp(self):
        # Short path keeps fake Unix sockets below the macOS sockaddr_un limit.
        self.temporary = tempfile.TemporaryDirectory(prefix="vzpk-", dir="/tmp")
        self.root = pathlib.Path(self.temporary.name)
        self.project = self.root / "project"
        self.tools = self.root / "tools"
        self.tools.mkdir()
        (self.root / "home with spaces").mkdir()
        for name in ["stat", "dscl", "id", "sudo", "chown", "sleep", "pgrep", "helper-stop",
                     "launchctl", "ditto", "otool", "pkgbuild", "hdiutil", "codesign", "security",
                     "pkgutil", "syspolicy_check", "spctl"]:
            self.executable(self.tools / name, f"#!{sys.executable}\n{FAKE_TOOL}")
        self.install_env = dict(os.environ, CARGO_TARGET_DIR="target")
        for key in ("MAKEFLAGS", "MAKEOVERRIDES", "MFLAGS"):
            self.install_env.pop(key, None)
        self.env = dict(self.install_env, PACKAGE_TEST_ROOT=str(self.root),
                        VZCTL_LOCAL_SIGNING_IDENTITY="", APPLE_SIGNING_IDENTITY="", APPLE_INSTALLER_SIGNING_IDENTITY="",
                        PATH=f"{self.tools}:{os.environ['PATH']}", RELEASE_TAG="dev")
        for path in ["scripts/package-macos.sh", "scripts/package-metadata.py", "scripts/sparkle_update.py",
                     "packaging/macos/preinstall", "packaging/macos/postinstall",
                     "packaging/macos/installer-common.sh", "daemon/scripts/stop-vz-helpers.sh",
                     "scripts/sign-macos.sh", "scripts/package-release-macos.sh",
                     "packaging/macos/vzctl.entitlements", "apps/vzctl-macos/Licenses/LibYAML-LICENSE.txt",
                     "apps/vzctl-macos/Licenses/Ghostty-LICENSE.txt"]:
            target = self.project / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / path, target)
        self.populate("0.0.1")

    def tearDown(self):
        self.temporary.cleanup()

    @staticmethod
    def executable(path, contents):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        path.chmod(0o755)

    def populate(self, version):
        for name in RUST_BINARIES:
            path = self.project / f"crates/{name}/Cargo.toml"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f'[package]\nname="{name}"\nversion="{version}"\n')
            self.executable(self.project / f"target/release/{name}", f"#!/bin/sh\necho '{name} {version}'\n")
        for name in RUST_LIBRARIES:
            path = self.project / f"crates/{name}/Cargo.toml"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f'[package]\nname="{name}"\nversion="{version}"\n')
        for name in SWIFT_BINARIES:
            self.executable(self.project / f"daemon/.build/release/{name}", f"#!/bin/sh\necho '{name} {version}'\n")
        swift = self.project / "daemon/Sources/VzDaemonKit/Types.swift"
        swift.parent.mkdir(parents=True, exist_ok=True)
        swift.write_text(f'public static let version = "{version}"\n')
        app = self.project / "apps/vzctl-macos/.build/vzctl.app/Contents"
        self.executable(app / "MacOS/vzctl-macos", "#!/bin/sh\nexit 0\n")
        (app / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleName": "vzctl", "CFBundleShortVersionString": version,
            "CFBundleVersion": version, "CFBundleIdentifier": "dev.vzctl.ui",
            "CFBundleExecutable": "vzctl-macos", "LSMinimumSystemVersion": "26.0",
            "CFBundlePackageType": "APPL",
        }))
        resources = app / "Resources"
        resources.mkdir(exist_ok=True)
        body = "fixture third-party notices\n"
        for component in ("Yams", "Sparkle", "SwiftTerm", "Ghostty"):
            body += f"{component} 1.0 — MIT — fixture\n"
        for component in ("Sparkle", "SwiftTerm"):
            (resources / f"{component}-LICENSE.txt").write_text(f"fixture {component} license\n")
            body += f"fixture {component} license\n"
        self.executable(app / "Frameworks/Sparkle.framework/Sparkle", "#!/bin/sh\nexit 0\n")
        libyaml = self.project / "apps/vzctl-macos/Licenses/LibYAML-LICENSE.txt"
        shutil.copyfile(libyaml, resources / libyaml.name)
        body += LIBYAML_NOTICE + "\n" + libyaml.read_text()
        ghostty = libyaml.with_name("Ghostty-LICENSE.txt")
        shutil.copyfile(ghostty, resources / ghostty.name)
        body += ghostty.read_text()
        (resources / "THIRD_PARTY_LICENSES").write_text(body)
        notices = self.project / "dist/native/THIRD_PARTY_LICENSES"
        notices.parent.mkdir(parents=True, exist_ok=True)
        notices.write_text(body)
        for name in ["caddy", "dex", "qemu-img"]:
            directory = self.project / f"daemon/Vendor/{name}"
            self.executable(directory / name, "#!/bin/sh\nexit 0\n")
            (directory / "VERSION").write_text("1.2.3\n")
            (directory / "LICENSE").write_text("fixture vendor license\n")
        qemu = self.project / "daemon/Vendor/qemu-img"
        (qemu / "BUILD").write_text("source\n")
        (qemu / "SOURCES").write_text("qemu\t1.2.3\tGPL-2.0-only\thttps://example.invalid/q.tar.xz\t" + "0" * 64 + "\tqemu-img\n")
        (qemu / "licenses").mkdir(exist_ok=True)
        (qemu / "licenses/qemu-COPYING.GPL-2.0").write_text("fixture gpl\n")
        (self.project / "LICENSE").write_text("fixture project license\n")
        (self.project / "README.md").write_text("fixture readme\n")

    def package(self, **extra):
        return subprocess.run(["sh", str(self.project / "scripts/package-macos.sh")],
                              env=dict(self.env, **extra), text=True, capture_output=True, timeout=30)

    def calls(self):
        path = self.root / "calls"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_make_install_propagates_failed_runtime_copy(self):
        shutil.copy2(ROOT / "Makefile", self.project)
        self.executable(self.project / "daemon/scripts/install.sh", "#!/bin/sh\nexit 0\n")
        self.applications = self.root / "applications"
        mocks = self.root / "mock-install"
        self.executable(mocks / "install", """#!/bin/sh
case "$4" in
    */"$FAIL_INSTALL") echo "copy failed: $FAIL_INSTALL" >&2; exit 42 ;;
esac
exec /usr/bin/install "$@"
""")
        for name in ("vzctl-oidc-simple", "caddy", "dex"):
            with self.subTest(name=name):
                result = self.make_install(PATH=f"{mocks}:{os.environ['PATH']}", FAIL_INSTALL=name)
                self.assertIn(f"copy failed: {name}", result.stderr)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn(f"installed: {self.root}/state/bin/{name}\n", result.stdout)

    def test_source_install_requires_opt_in_from_temporary_checkout(self):
        installer = self.root / ".t3/worktrees/vzctl/fixture/daemon/scripts/install.sh"
        installer.parent.mkdir(parents=True)
        shutil.copy2(ROOT / "daemon/scripts/install.sh", installer)
        args = [installer, *(["missing-binary"] * 5)]
        blocked = subprocess.run(args, cwd=self.root, env=dict(self.env, ALLOW_EPHEMERAL="0"),
                                 text=True, capture_output=True)
        self.assertEqual(blocked.returncode, 3)
        self.assertIn(str(installer.resolve().parents[2]), blocked.stderr)
        self.assertIn("ALLOW_EPHEMERAL=1", blocked.stderr)
        allowed = subprocess.run(args, cwd=self.root, env=dict(self.env, ALLOW_EPHEMERAL="1"),
                                 text=True, capture_output=True)
        self.assertIn("missing executable: missing-binary", allowed.stderr)
        self.assertEqual(self.calls(), [])

    @unittest.skipUnless(os.environ.get("VZCTL_TEST_RELOCATION") == "1",
                         "set VZCTL_TEST_RELOCATION=1 to build the real release CLI")
    def test_installed_cli_survives_checkout_removal(self):
        for name in ["crates", "guest-agent", "daemon/launchd"]:
            shutil.copytree(ROOT / name, self.project / name, dirs_exist_ok=True, symlinks=True,
                            ignore=shutil.ignore_patterns("bin", "target", "__pycache__"))
        for name in ["Cargo.toml", "Cargo.lock", "rust-toolchain.toml", "Makefile",
                     "daemon/Package.swift", "daemon/scripts/install.sh"]:
            shutil.copy2(ROOT / name, self.project / name)
        target = self.root / "cargo target"
        build_env = dict(os.environ, CARGO_TARGET_DIR=str(target))
        subprocess.run(["cargo", "build", "--locked", "--release", "-p", "vzctl", "--bin", "vzctl"],
                       cwd=self.project, env=build_env, check=True)
        for name in ["vzctl-mcp", "vzctl-oidc-simple"]:
            (self.project / "target/release" / name).rename(target / "release" / name)
        # No real VM or launch agent can be affected by this install.
        self.executable(self.project / "daemon/scripts/stop-vz-helpers.sh", "#!/bin/sh\nexit 0\n")
        home = self.root / "home with spaces"
        state = self.root / "state"
        env = dict(self.env, HOME=str(home), VZCTL_STATE_DIR=str(state),
                   CARGO_TARGET_DIR=str(target), ALLOW_EPHEMERAL="1")
        subprocess.run(["make", "-o", "release", "-o", "package-ui", "install", "ACTIVATE=0",
                        f"PREFIX={home}/.local", f"STATE_DIR={state}", f"APPLICATIONS_DIR={home}/Applications"],
                       cwd=self.project, env=env, check=True, stdout=subprocess.DEVNULL)
        cli = home / ".local/bin/vzctl"
        self.assertEqual(cli.with_name("vzctl-mcp").read_bytes(),
                         (target / "release/vzctl-mcp").read_bytes())
        self.assertEqual((state / "bin/vzctl-oidc-simple").read_bytes(),
                         (target / "release/vzctl-oidc-simple").read_bytes())
        expected = str(self.project.resolve())
        version = subprocess.check_output([cli, "--version", "--format", "json"], env=env)
        self.assertEqual(json.loads(version)["version"]["source_root"], expected)

        def source_check():
            report = subprocess.run([cli, "doctor", "--format", "json"], env=env,
                                    capture_output=True, timeout=30)
            return next(c for c in json.loads(report.stdout)["checks"] if c["id"] == "build.source_root")

        self.assertEqual(source_check()["status"], "ok")
        shutil.rmtree(self.project)
        failed = source_check()
        self.assertEqual(failed["status"], "fail")
        self.assertIn(expected, failed["message"])
        self.assertIn("make install", failed["message"])
        subprocess.run(["cargo", "test", "--locked", "-p", "vzctl", "--test", "installed_guest_utils"],
                       cwd=ROOT, env=dict(os.environ, VZCTL_TEST_INSTALLED_CLI=str(cli)), check=True)

    def sign_app(self, app):
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True, capture_output=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)

    def signed_install_fixtures(self):
        # Exercise the install recipe with fake binaries and no agent management.
        shutil.copy2(ROOT / "Makefile", self.project)
        self.executable(self.project / "daemon/scripts/install.sh", "#!/bin/sh\nexit 0\n")
        native = self.project / "apps/vzctl-macos/.build/vzctl.app"
        # The packaging fixture uses a shell stub for the framework. App replacement uses signed fixtures.
        shutil.rmtree(native / "Contents/Frameworks")
        shutil.copyfile("/usr/bin/true", native / "Contents/MacOS/vzctl-macos")
        self.sign_app(native)
        self.applications = self.root / "home with spaces/Applications"
        self.applications.mkdir()
        return native, self.applications / "vzctl.app"

    def make_install(self, **env):
        # `-o package-ui` keeps the prebuilt fixture app; no swift build runs.
        return subprocess.run([
            "make", "-o", "release", "-o", "package-ui", "install",
            f"APPLICATIONS_DIR={self.applications}", f"PREFIX={self.root}/prefix",
            f"STATE_DIR={self.root}/state", "ACTIVATE=0",
        ], cwd=self.project, env=dict(self.install_env, **env), capture_output=True, text=True, timeout=30)

    def assert_installed_app(self, source, installed):
        diff = subprocess.run(["diff", "-qr", source, installed], capture_output=True, text=True)
        signature = subprocess.run(["codesign", "--verify", "--deep", "--strict", installed],
                                   capture_output=True, text=True)
        self.assertEqual((diff.returncode, signature.returncode), (0, 0), diff.stdout + signature.stderr)
        self.assertEqual(list(self.applications.iterdir()), [installed])

    @unittest.skipUnless(sys.platform == "darwin", "requires plutil")
    def test_external_target_is_signed_installed_and_packaged_with_stale_local_binaries(self):
        relative = "../cargo cache"
        target = (self.project / relative).resolve()
        fresh = self.root / "build inputs"
        shutil.copytree(self.project / "target/release", fresh)
        for name in RUST_BINARIES:
            self.executable(self.project / "target/release" / name, "#!/bin/sh\necho stale\n")
        self.executable(self.tools / "cargo", """#!/bin/sh
set -eu
mkdir -p "$CARGO_TARGET_DIR/release"
cp "$BUILD_INPUTS/"* "$CARGO_TARGET_DIR/release/"
""")
        shutil.copy2(ROOT / "Makefile", self.project)
        shutil.copy2(ROOT / "daemon/scripts/install.sh", self.project / "daemon/scripts")
        self.executable(self.project / "daemon/scripts/stop-vz-helpers.sh", "#!/bin/sh\nexit 0\n")
        home = self.root / "home with spaces"
        state = self.root / "state"
        env = dict(self.env, HOME=str(home), BUILD_INPUTS=str(fresh), ALLOW_EPHEMERAL="1",
                   VZCTL_STATE_DIR=str(state))
        install = subprocess.run(["make", "-o", "package-ui", "install", f"CARGO_TARGET_DIR={relative}",
                                  "SWIFT=true", "ACTIVATE=0", f"STATE_DIR={state}"],
                                 cwd=self.project, env=env, text=True, capture_output=True, timeout=90)
        self.assertEqual(install.returncode, 0, install.stderr)
        signed = {pathlib.Path(call[-1]).resolve() for call in self.calls() if call[0] == "codesign"}
        package = self.package(CARGO_TARGET_DIR=str(target))
        self.assertEqual(package.returncode, 0, package.stderr)
        for name in RUST_BINARIES:
            self.assertIn(target / "release" / name, signed)
            bindir = state / "bin" if name == "vzctl-oidc-simple" else home / ".local/bin"
            self.assertEqual((bindir / name).read_bytes(), (fresh / name).read_bytes())
            payload = self.root / "captured-payload/usr/local/bin" / name
            self.assertEqual(payload.read_bytes(), (fresh / name).read_bytes())

    @unittest.skipUnless(sys.platform == "darwin", "requires ditto and codesign")
    def test_make_install_drops_obsolete_resource_on_update(self):
        native, installed = self.signed_install_fixtures()
        obsolete = native / "Contents/Resources/obsolete.css"
        obsolete.write_text("old resource")
        self.sign_app(native)
        first = self.make_install()
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assert_installed_app(native, installed)
        obsolete.unlink()
        self.sign_app(native)
        update = self.make_install()
        self.assertEqual(update.returncode, 0, update.stderr)
        self.assert_installed_app(native, installed)

    @unittest.skipUnless(sys.platform == "darwin", "requires ditto and codesign")
    def test_make_install_preserves_signed_app_on_partial_copy_failure(self):
        native, installed = self.signed_install_fixtures()
        subprocess.run(["ditto", native, installed], check=True)
        failing_tools = self.root / "failing-tools"
        self.executable(failing_tools / "ditto", """#!/bin/sh
case "$1" in
    *.app) mkdir -p "$2/Contents/Resources"
           touch "$2/Contents/Resources/incomplete-copy"
           echo 'simulated partial app copy' >&2
           exit 42 ;;
esac
exec /usr/bin/ditto "$@"
""")
        result = self.make_install(PATH=f"{failing_tools}:{os.environ['PATH']}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("simulated partial app copy", result.stderr)
        self.assert_installed_app(native, installed)

    @unittest.skipUnless(sys.platform == "darwin", "requires ditto and codesign")
    def test_make_install_restores_signed_app_on_publish_failure(self):
        native, installed = self.signed_install_fixtures()
        subprocess.run(["ditto", native, installed], check=True)
        failing_tools = self.root / "failing-tools"
        self.executable(failing_tools / "mv", """#!/bin/sh
if [ "$2" = "$APPLICATIONS_DIR/" ] && [ ! -e "$APPLICATIONS_DIR/vzctl.app" ] && [ ! -e "$0.failed" ]; then
    touch "$0.failed"
    echo 'simulated publish failure' >&2
    exit 42
fi
exec /bin/mv "$@"
""")
        result = self.make_install(PATH=f"{failing_tools}:{os.environ['PATH']}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("simulated publish failure", result.stderr)
        self.assert_installed_app(native, installed)

    def test_payload_contains_all_required_binaries_licenses_and_hooks(self):
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = self.root / "captured-payload/usr/local"
        self.assertEqual(stat.S_IMODE((payload / "share/vzctl/VERSION.json").stat().st_mode), 0o644)
        for name in RUST_BINARIES + SWIFT_BINARIES:
            self.assertTrue((payload / f"bin/{name}").is_file(), name)
        for name in ["caddy", "dex", "qemu-img"]:
            for file in [name, "LICENSE", "VERSION"]:
                self.assertTrue((payload / f"libexec/vzctl/{name}/{file}").is_file())
        for hook in ["preinstall", "postinstall", "installer-common.sh", "stop-vz-helpers.sh"]:
            self.assertTrue(os.access(self.root / "captured-scripts" / hook, os.X_OK))
        archive = next((self.project / "dist").glob("*.tar.gz"))
        with tarfile.open(archive) as tar:
            files = [member.name for member in tar]
            self.assertTrue(any(name.endswith("/vzctl-mcp") for name in files))
            self.assertTrue(any(name.endswith("/libexec/caddy/LICENSE") for name in files))
            version_entry = tar.getmember(f"{archive.name.removesuffix('.tar.gz')}/VERSION.json")
            self.assertEqual(version_entry.mode, 0o644)
        for checksum in (self.project / "dist").glob("*.sha256"):
            artifact = pathlib.Path(str(checksum).removesuffix(".sha256"))
            self.assertEqual(checksum.read_text().split()[0], hashlib.sha256(artifact.read_bytes()).hexdigest())
            self.assertEqual(checksum.read_text().split()[1], artifact.name)
        self.assertEqual((self.root / "pkg-version").read_text(), "0.0.1")
        components = plistlib.loads((self.root / "components.plist").read_bytes())
        self.assertEqual(components[0]["RootRelativeBundlePath"], "Applications/vzctl.app")
        self.assertIs(components[0]["BundleIsRelocatable"], False)
        self.assertIs(components[0]["BundleIsVersionChecked"], True)
        self.assertEqual(components[0]["BundleOverwriteAction"], "upgrade")
        self.assertTrue(next((self.project / "dist").glob("*.pkg")).name.endswith("-native.pkg"))

    def test_make_package_builds_the_native_app(self):
        env = self.env
        shutil.copy2(ROOT / "Makefile", self.project)
        make = ["make", "-o", "release", "-o", "vendor", "package"]
        result = subprocess.run([*make, "-n"], cwd=self.project, env=env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("third-party-licenses.py --native", result.stdout)
        self.assertIn("build-app.sh --production", result.stdout)

        # The fixture already contains the app. Run the package recipe and inspect its metadata.
        self.executable(self.project / "scripts/sign-macos.sh", f"#!{sys.executable}\n{FAKE_TOOL}")
        result = subprocess.run([*make, "-o", "package-ui"], cwd=self.project, env=env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        metadata = self.root / "captured-payload/usr/local/share/vzctl/VERSION.json"
        self.assertEqual(json.loads(metadata.read_text())["package_ui"], "native")

    def test_dmg_checker_rejects_swapped_app_and_pkg_and_detaches(self):
        checker = self.project / "scripts/check-package-macos.sh"
        shutil.copy2(ROOT / "scripts/check-package-macos.sh", checker)
        self.executable(self.tools / "git", '#!/bin/sh\ncase "$*" in *"rev-parse HEAD") echo 0123456;; esac\n')
        result = self.package(CAPTURE_IMAGE="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        pkg, = (self.project / "dist").glob("*.pkg")
        self.assertTrue(pkg.name.endswith("-native.pkg"), pkg)
        scratch = self.root / "scratch"
        scratch.mkdir()
        env = dict(self.env, TMPDIR=str(scratch), APPLE_SIGNING_IDENTITY="",
                   APPLE_INSTALLER_SIGNING_IDENTITY="")

        def verify(passes):
            result = subprocess.run([checker, pkg], env=env, text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)
            self.assertEqual(list(scratch.iterdir()), [])
            self.assertEqual(self.calls()[-1][:2], ["hdiutil", "detach"])

        verify(True)
        image = self.root / "image-contents"
        # Matching bundle copies must still contain the original upstream notice.
        bundle_copies = (self.project / "apps/vzctl-macos/.build/vzctl.app",
                         self.root / "captured-payload/Applications/vzctl.app", image / "vzctl.app")
        filename = pathlib.Path("Contents/Resources/LibYAML-LICENSE.txt")
        original = (bundle_copies[0] / filename).read_bytes()
        for bundle in bundle_copies:
            (bundle / filename).write_text("Yams license only")
        inspection = subprocess.run([checker, pkg], env=env, text=True, capture_output=True, timeout=30)
        self.assertNotEqual(inspection.returncode, 0)
        self.assertIn("missing or incorrect LibYAML-LICENSE.txt", inspection.stderr)
        self.assertEqual(list(scratch.iterdir()), [])
        for bundle in bundle_copies:
            (bundle / filename).write_bytes(original)

        embedded = image / "Install vzctl.pkg"
        # A different envelope with the same installation contents is valid.
        embedded.write_bytes(pkg.read_bytes() + b":ticket")
        verify(True)
        embedded.write_bytes(b"other package")
        verify(False)
        embedded.write_bytes(pkg.read_bytes())
        (image / "vzctl.app/Contents/Resources/swapped").write_text("other build")
        verify(False)

    def test_source_versions_can_be_checked_before_building_either_app(self):
        version = "1.2.3-beta.1+build.2"
        self.populate(version)
        shutil.rmtree(self.project / "target")
        shutil.rmtree(self.project / "apps/vzctl-macos/.build")

        def preflight(tag):
            return subprocess.run([sys.executable, "scripts/package-metadata.py", "--check-source-versions", ".", tag],
                                  cwd=self.project, env=self.env, text=True, capture_output=True, timeout=10)

        for tag in [f"v{version}", "dev"]:
            with self.subTest(tag=tag):
                result = preflight(tag)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(version, result.stdout)
        result = preflight("v1.2.3-beta.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match source version", result.stderr)

        source = subprocess.run([sys.executable, "scripts/package-metadata.py", "--source-version", "."],
                                cwd=self.project, env=self.env, text=True, capture_output=True, timeout=10)
        self.assertEqual((source.returncode, source.stdout), (0, version + "\n"), source.stderr)

        (self.project / "crates/vzctl-mcp/Cargo.toml").write_text('[package]\nversion="1.0.0"\n')
        for command in (["--check-source-versions", ".", f"v{version}"], ["--source-version", "."]):
            with self.subTest(command=command[0]):
                result = subprocess.run([sys.executable, "scripts/package-metadata.py", *command],
                                        cwd=self.project, env=self.env, text=True, capture_output=True, timeout=10)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("source version mismatch", result.stderr)
                self.assertIn("mcp", result.stderr)

    def test_missing_dependency_and_mismatched_version_fail_before_packaging(self):
        binary = self.project / "target/release/vzctl-mcp"
        binary.unlink()
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("vzctl-mcp", result.stderr)
        self.assertFalse((self.root / "captured-payload").exists())
        self.populate("0.0.1")
        (self.project / "daemon/Vendor/caddy/caddy").unlink()
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("run make vendor", result.stderr)
        self.populate("0.0.1")
        result = self.package(RELEASE_TAG="v0.2.0-alpha3")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match source version", result.stderr)
        (self.project / "daemon/Sources/VzDaemonKit/Types.swift").write_text('static let version = "0.0.2"')
        self.assertIn("version mismatch", self.package().stderr)

    def test_release_stages_build_notarize_and_check_the_native_package(self):
        project = self.project.resolve()
        for tool in [self.tools / "make", project / "scripts/sign-macos.sh",
                     project / "scripts/check-package-macos.sh"]:
            self.executable(tool, f"#!{sys.executable}\n{FAKE_TOOL}")
        env = dict(self.env, RELEASE_TAG="v0.0.1", APPLE_SIGNING_IDENTITY="", APPLE_INSTALLER_SIGNING_IDENTITY="")
        for stage in ["build-apps", "notarize-apps", "package"]:
            result = subprocess.run([project / "scripts/package-release-macos.sh", stage],
                                    env=env, text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
        dist = project / "dist"
        machine = os.uname().machine
        arch = {"x86_64": "amd64", "aarch64": "arm64"}.get(machine, machine)
        app = str(project / "apps/vzctl-macos/.build/vzctl.app")
        name = f"vzctl-v0.0.1-darwin-{arch}-native"
        payload = self.root / "captured-payload"
        metadata = json.loads((payload / "usr/local/share/vzctl/VERSION.json").read_text())
        self.assertEqual(metadata["tag"], "v0.0.1")
        self.assertEqual(metadata["package_ui"], "native")
        self.assertEqual(metadata["app_identifier"], "dev.vzctl.ui")
        self.assertEqual(metadata["app_executable"], "vzctl-macos")
        self.assertTrue((payload / "Applications/vzctl.app/Contents/MacOS/vzctl-macos").is_file())
        self.assertEqual((payload / "usr/local/share/vzctl/THIRD_PARTY_LICENSES").read_bytes(),
                         (dist / "native/THIRD_PARTY_LICENSES").read_bytes())
        expected_assets = set()
        for ext in [".tar.gz", ".pkg", ".dmg"]:
            asset = name + ext
            digest = hashlib.sha256((dist / asset).read_bytes()).hexdigest()
            self.assertEqual((dist / (asset + ".sha256")).read_text().split(), [digest, asset])
            expected_assets.update([asset, asset + ".sha256"])
        self.assertEqual({p.name for p in dist.iterdir() if p.suffix in {".gz", ".pkg", ".dmg", ".sha256"}},
                         expected_assets)
        self.assertEqual(self.calls(), [
            ["make", "package-ui"], ["sign-macos.sh", "verify", app], ["sign-macos.sh", "notarize", app],
            ["check-package-macos.sh", str(dist / (name + ".pkg"))]])

    def build_assessment_fixtures(self, **profile):
        checker = self.project / "scripts/check-package-macos.sh"
        shutil.copy2(ROOT / "scripts/check-package-macos.sh", checker)
        self.executable(self.tools / "git", '#!/bin/sh\ncase "$*" in *"rev-parse HEAD") echo 0123456;; esac\n')
        (self.root / "scratch").mkdir()
        self.env.update(TMPDIR=str(self.root / "scratch"), CAPTURE_IMAGE="1",
                        GITHUB_OUTPUT=str(self.root / "outputs"), **profile)
        result = self.release_stage("build-packages")
        self.assertEqual(result.returncode, 0, result.stderr)

    def release_stage(self, *args, **env):
        return subprocess.run([self.project / "scripts/package-release-macos.sh", *args],
                              env=dict(self.env, **env), text=True, capture_output=True, timeout=30)

    def test_gatekeeper_checks_final_artifacts_and_propagates_each_denial(self):
        self.build_assessment_fixtures(APPLE_SIGNING_IDENTITY="Fixture App",
                                       APPLE_INSTALLER_SIGNING_IDENTITY="Fixture Installer")
        result = self.release_stage("assess", "true", "true")
        self.assertEqual(result.returncode, 0, result.stderr)
        outputs = self.root / "outputs"
        self.assertEqual(outputs.read_text().splitlines(), [
            "app_signing=developer-id", "installer_signing=developer-id", "gatekeeper=accepted"])
        self.assertIn(["spctl", "--status"], self.calls())
        assessments = [c for c in self.calls() if c[0] in ("spctl", "syspolicy_check") and c[1] != "--status"]
        pkg, = (self.project / "dist").glob("*-native.pkg")
        expected = [
            (["spctl", "--assess", "--type", "install", "-vvv"], f"/dist/{pkg.name}"),
            (["spctl", "--assess", "--type", "open", "--context", "context:primary-signature", "-vvv"],
             f"/dist/{pkg.stem}.dmg"),
            (["syspolicy_check", "distribution"], "/pkg/Payload/Applications/vzctl.app"),
            (["syspolicy_check", "distribution"], "/image/vzctl.app"),
            (["spctl", "--assess", "--type", "install", "-vvv"], "/image/Install vzctl.pkg"),
        ]
        self.assertEqual(len(assessments), len(expected))
        for call, (command, path) in zip(assessments, expected):
            self.assertEqual(call[:-1], command)
            self.assertTrue(call[-1].endswith(path), call)

        outputs.unlink()
        result = self.release_stage("assess", "true", "true", GATEKEEPER_STATUS="assessments disabled")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(outputs.exists())
        for path in ["-native.pkg", "-native.dmg", "/pkg/Payload/Applications/vzctl.app",
                     "/image/vzctl.app", "/image/Install vzctl.pkg"]:
            with self.subTest(path=path):
                result = self.release_stage("assess", "true", "true", REJECT_PATH=path)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(outputs.exists())
                self.assertEqual(list((self.root / "scratch").iterdir()), [])

    def check_unsigned_installer(self, app_identity, app_ticket, expected):
        self.build_assessment_fixtures(APPLE_SIGNING_IDENTITY=app_identity)
        self.assertFalse((self.root / "pkg-sign").exists())
        result = self.release_stage("assess", app_ticket, "false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "outputs").read_text().splitlines(), [
            f"app_signing={expected}", "installer_signing=unsigned", "gatekeeper=not assessed"])
        self.assertFalse(any(c[0] in ("spctl", "syspolicy_check") for c in self.calls()))

    def test_adhoc_release_reports_gatekeeper_not_assessed(self):
        self.check_unsigned_installer("", "false", "adhoc")

    def test_app_only_signature_reports_unsigned_installer(self):
        self.check_unsigned_installer("Fixture App", "true", "developer-id")

    def test_signed_release_without_tickets_checks_installer_signature(self):
        self.build_assessment_fixtures(APPLE_SIGNING_IDENTITY="Fixture App",
                                       APPLE_INSTALLER_SIGNING_IDENTITY="Fixture Installer")
        result = self.release_stage("assess", "false", "false")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("gatekeeper=not assessed", (self.root / "outputs").read_text())
        self.assertFalse(any(c[0] in ("spctl", "syspolicy_check") for c in self.calls()))
        result = self.release_stage("assess", "false", "false", INSTALLER_CERTIFICATE="Other: Fixture")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("lacks a Developer ID Installer signature", result.stderr)
        self.assertNotEqual(self.release_stage("assess", "", "").returncode, 0)

    def test_native_rejects_beta_id_stale_build_and_missing_notices(self):
        contents = self.project / "apps/vzctl-macos/.build/vzctl.app/Contents"
        plist = contents / "Info.plist"
        for key, wrong in [("CFBundleIdentifier", "dev.vzctl.ui.native-beta"),
                           ("CFBundleVersion", "1"), ("CFBundleExecutable", "vzctl-other")]:
            info = plistlib.loads(plist.read_bytes())
            plist.write_bytes(plistlib.dumps(dict(info, **{key: wrong})))
            self.assertNotEqual(self.package().returncode, 0, key)
            plist.write_bytes(plistlib.dumps(info))
        for notice in [contents / "Resources/THIRD_PARTY_LICENSES", self.project / "dist/native/THIRD_PARTY_LICENSES"]:
            notice.write_text("missing Yams\n")
        self.assertIn("missing Yams", self.package().stderr)

    def test_sparkle_uses_numeric_build_versions_for_prerelease_updates(self):
        releases = ["0.3.0-alpha5", "0.3.0-alpha6", "0.3.0-beta.1", "0.3.0-rc1", "0.3.0", "0.3.1-alpha1"]
        build_numbers = [tuple(map(int, build_version(version).split("."))) for version in releases]
        self.assertEqual(build_numbers, sorted(set(build_numbers)))

        self.populate("0.3.0-alpha5")
        plist = self.project / "apps/vzctl-macos/.build/vzctl.app/Contents/Info.plist"
        configure(plist, base64.b64encode(bytes(32)).decode())
        info = plistlib.loads(plist.read_bytes())
        self.assertEqual(info["CFBundleShortVersionString"], "0.3.0-alpha5")
        self.assertEqual(info["CFBundleVersion"], "0.3.5")
        self.assertTrue(info["SUEnableAutomaticChecks"])
        self.assertEqual(info["SUScheduledCheckInterval"], 86400)
        self.assertFalse(info["SUAllowsAutomaticUpdates"])
        self.assertTrue(info["SURequireSignedFeed"])
        result = self.package()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_pages_chooses_highest_published_sparkle_feed(self):
        repository = "example/vzctl"

        def release(tag, draft=False, signed=True):
            url = f"https://github.com/{repository}/releases/download/{tag}/appcast.xml"
            return {"tag_name": tag, "draft": draft, "prerelease": "-" in tag, "published_at": "2026-12-03T00:00:00Z",
                    "assets": [{"name": "appcast.xml", "browser_download_url": url}] if signed else []}

        releases = [[release("v0.2.0"), release("v0.3.0-alpha5"), release("v0.3.0-alpha9", draft=True)],
                    [release("v0.3.0-alpha6"), release("v0.3.0", signed=False)]]
        self.assertEqual(latest_feed(releases, repository),
                         "https://github.com/example/vzctl/releases/download/v0.3.0-alpha6/appcast.xml")
        self.assertEqual(latest_feed(releases, repository, stable_only=True),
                         "https://github.com/example/vzctl/releases/download/v0.2.0/appcast.xml")

    def test_native_requires_swiftterm_license_in_bundle_and_notices(self):
        resources = self.project / "apps/vzctl-macos/.build/vzctl.app/Contents/Resources"
        for filename, message in [("SwiftTerm-LICENSE.txt", "missing SwiftTerm license text"),
                                  ("Ghostty-LICENSE.txt", "missing or incorrect Ghostty-LICENSE.txt")]:
            with self.subTest(filename=filename):
                bundled = resources / filename
                original = bundled.read_bytes()
                bundled.unlink()
                result = self.package()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)
                bundled.write_bytes(original)

    def test_native_requires_libyaml_notice_and_original_license(self):
        resources = self.project / "apps/vzctl-macos/.build/vzctl.app/Contents/Resources"
        bundled = resources / "LibYAML-LICENSE.txt"
        aggregate = resources / "THIRD_PARTY_LICENSES"
        complete = aggregate.read_text()
        license_text = bundled.read_text()
        for missing, contents in [
            ("missing LibYAML notice", complete.replace(LIBYAML_NOTICE, "")),
            ("missing LibYAML license text", complete.replace(license_text, "")),
        ]:
            with self.subTest(missing=missing):
                aggregate.write_text(contents)
                (self.project / "dist/native/THIRD_PARTY_LICENSES").write_text(contents)
                result = self.package()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(missing, result.stderr)
        aggregate.write_text(complete)
        (self.project / "dist/native/THIRD_PARTY_LICENSES").write_text(complete)
        bundled.write_text("Yams license only")
        for present in (True, False):
            with self.subTest(bundled_license_present=present):
                if not present:
                    bundled.unlink()
                result = self.package()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("missing or incorrect LibYAML-LICENSE.txt", result.stderr)

    def test_prerelease_tag_uses_numeric_pkg_version_and_qemu_must_be_relocatable(self):
        self.populate("0.1.2-alpha.3")
        result = self.package(RELEASE_TAG="v0.1.2-alpha.3", BAD_QEMU="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("non-relocatable", result.stderr)
        result = self.package(RELEASE_TAG="v0.1.2-alpha.3")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "pkg-version").read_text(), "0.1.2")

    def test_universal_qemu_checks_dependencies_in_each_architecture(self):
        result = self.package(UNIVERSAL_QEMU="1", BAD_QEMU="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("non-relocatable", result.stderr)
        result = self.package(UNIVERSAL_QEMU="1")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_release_requires_qemu_source_build_and_ships_third_party_notices(self):
        result = self.package(APPLE_INSTALLER_SIGNING_IDENTITY="Developer ID Installer: Test (TEAM123)")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "pkg-sign").read_text(), "Developer ID Installer: Test (TEAM123)")
        payload = self.root / "captured-payload/usr/local"
        self.assertTrue((payload / "share/vzctl/THIRD_PARTY_LICENSES").is_file())
        self.assertTrue((payload / "libexec/vzctl/qemu-img/SOURCES").is_file())
        self.assertTrue((payload / "libexec/vzctl/qemu-img/licenses/qemu-COPYING.GPL-2.0").is_file())
        with tarfile.open(next((self.project / "dist").glob("*.tar.gz"))) as tar:
            self.assertTrue(any(member.name.endswith("/THIRD_PARTY_LICENSES") for member in tar))

        (self.project / "daemon/Vendor/qemu-img/BUILD").write_text("prebuilt\n")
        shutil.rmtree(self.root / "captured-payload")
        shutil.rmtree(self.root / "captured-scripts")
        result = self.package(RELEASE_TAG="v0.0.1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("pinned qemu-img source build", result.stderr)
        self.assertFalse((self.root / "captured-payload").exists())
        self.assertEqual(self.package().returncode, 0)

        self.populate("0.0.1")
        (self.project / "dist/native/THIRD_PARTY_LICENSES").unlink()
        result = self.package()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("third-party-licenses", result.stderr)

    def test_local_signing_keeps_one_certificate_and_falls_back_to_adhoc(self):
        developer_id, older, newer = "D" * 40, "A" * 40, "B" * 40
        development = [f'  1) {newer} "Apple Development: X (1)"', f'  2) {older} "Apple Development: Y (2)"',
                       f'  3) {"0" * 40} "Apple Distribution: X (T)"']

        def identities(**env):
            """Identities that signed vz-supervisor and whether release options were used."""
            (self.root / "calls").unlink(missing_ok=True)
            result = subprocess.run(["bash", str(self.project / "scripts/sign-macos.sh"), "binaries"],
                                    env=dict(self.env, **env), text=True, capture_output=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = [call for call in self.calls() if call[-1].endswith("/vz-supervisor")]
            return [(call[call.index("--sign") + 1], "runtime" in call) for call in calls]

        auto = dict(VZCTL_LOCAL_SIGNING_IDENTITY="auto")
        keychain = "\n".join(development)
        self.assertEqual(identities(**auto), [("-", False)])
        self.assertEqual(identities(**auto, KEYCHAIN_IDENTITIES=keychain), [(older, False)])
        self.assertEqual(identities(**auto, KEYCHAIN_IDENTITIES=keychain, UNUSABLE_IDENTITIES=older), [("-", False)])
        both = f'{keychain}\n  4) {developer_id} "Developer ID Application: X (T)"'
        self.assertEqual(identities(**auto, KEYCHAIN_IDENTITIES=both), [(developer_id, False)])
        self.assertEqual(identities(VZCTL_LOCAL_SIGNING_IDENTITY="-", KEYCHAIN_IDENTITIES=both), [("-", False)])
        self.assertEqual(identities(KEYCHAIN_IDENTITIES=both), [("-", False)])
        self.assertEqual(identities(**auto, KEYCHAIN_IDENTITIES=both, APPLE_SIGNING_IDENTITY="Release"),
                         [("Release", True)])

    def test_sign_verify_enforces_virtualization_only_entitlements(self):
        def verify(entitlements):
            (self.root / "entitlements.json").write_text(json.dumps(entitlements))
            return subprocess.run(["bash", str(self.project / "scripts/sign-macos.sh"), "verify"],
                                  env=dict(self.env, APPLE_SIGNING_IDENTITY=""),
                                  text=True, capture_output=True, timeout=30)
        virt = ["com.apple.security.virtualization"]
        good = {name: virt for name in ["vz-helper", "vz-supervisor", "vz-net"]}
        result = verify(good)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = verify(dict(good, **{"vz-helper": virt + ["com.apple.security.get-task-allow"]}))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("exactly com.apple.security.virtualization", result.stderr)
        result = verify(dict(good, **{"vz-edge": virt}))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must not carry entitlements", result.stderr)
        result = verify({"vz-helper": virt, "vz-supervisor": virt})
        self.assertNotEqual(result.returncode, 0)

    def install_hooks(self):
        directory = self.root / "hooks"
        shutil.copytree(self.project / "packaging/macos", directory)
        shutil.copy2(self.tools / "helper-stop", directory / "stop-vz-helpers.sh")
        # Preserve the hook logic, redirect only its compiled-in payload locations.
        post = directory / "postinstall"
        post.write_text(post.read_text()
                        .replace("bindir=/usr/local/bin", f'bindir="{self.root}/payload/bin"')
                        .replace("libexec=/usr/local/libexec/vzctl", f'libexec="{self.root}/payload/libexec"')
                        .replace("/Applications/vzctl.app", f'"{self.root}/payload/vzctl.app"'))
        for name in RUST_BINARIES + SWIFT_BINARIES:
            self.executable(self.root / f"payload/bin/{name}", "#!/bin/sh\nexit 0\n")
        for name in ["caddy", "dex", "qemu-img"]:
            self.executable(self.root / f"payload/libexec/{name}/{name}", "#!/bin/sh\nexit 0\n")
        (self.root / "payload/vzctl.app").mkdir()
        old = self.root / "home with spaces/Applications/vzctl.app/Contents/MacOS"
        self.executable(old / "previous-client", "#!/bin/sh\n")
        (self.root / "loaded.json").write_text(json.dumps(["com.vzctl.mcp", "com.vzctl.supervisor", "com.vzctl.edge", "com.vzctl.net"]))
        return directory

    @contextlib.contextmanager
    def prepared_listeners(self, bound_only=None):
        # The fake launchctl publishes each listening socket at bootstrap.
        with contextlib.ExitStack() as listeners:
            for entry in ("net.sock", "edge.sock", "vz.sock", "api.sock"):
                prepared = self.root / ("prepared-" + entry)
                prepared.unlink(missing_ok=True)
                listener = listeners.enter_context(socket.socket(socket.AF_UNIX))
                listener.bind(str(prepared))
                if entry != bound_only:
                    listener.listen()
            yield {"PACKAGE_LISTENERS": "1"}

    def run_hook(self, directory, name, **extra):
        with (self.prepared_listeners() if name == "postinstall" else contextlib.nullcontext({})) as prepared:
            return subprocess.run(["sh", str(directory / name)], env=dict(self.env, **extra, **prepared),
                                  capture_output=True, text=True, timeout=30)

    def test_shared_socket_probe_rejects_files_links_and_denied_access(self):
        common = self.project / "packaging/macos/installer-common.sh"
        def unused(path):
            probe = subprocess.run(["sh", "-ec", '. "$1"; probe_socket "$2" unused', "sh",
                                    str(common), str(path)], env=self.env, timeout=3)
            return probe.returncode == 0

        path = self.root / "net.sock"
        link = self.root / "edge.sock"
        link.symlink_to(path)
        self.assertTrue(unused(path))
        self.assertFalse(unused(link))
        path.write_text("keep")
        self.assertFalse(unused(path))
        self.assertEqual(path.read_text(), "keep")
        path.unlink()
        with socket.socket(socket.AF_UNIX) as stale:
            stale.bind(str(path))
        self.assertTrue(unused(path))
        self.assertFalse(unused(link))
        self.assertTrue(link.is_symlink())
        if os.geteuid() != 0:
            path.chmod(0)
            self.assertFalse(unused(path))

    def test_package_refuses_unrelated_or_restarted_socket_owners(self):
        hooks = self.install_hooks()
        state = self.root / "home with spaces/Library/Application Support/vzctl"
        state.mkdir(parents=True)
        path = state / "net.sock"
        with socket.socket(socket.AF_UNIX) as owner:
            owner.bind(str(path))
            inode = path.stat().st_ino
            # A bound socket is in use even before the listener calls listen().
            blocked = self.run_hook(hooks, "preinstall")
            self.assertEqual(blocked.returncode, 5, blocked.stderr)
            self.assertIn(str(path), blocked.stderr)
            self.assertEqual(path.stat().st_ino, inode)
        self.assertEqual(self.run_hook(hooks, "preinstall").returncode, 0)
        self.assertEqual(path.stat().st_ino, inode)
        for entry in ("net.sock", "edge.sock", "vz.sock", "api.sock"):
            with self.subTest(entry=entry), socket.socket(socket.AF_UNIX) as owner:
                path = state / entry
                path.unlink(missing_ok=True)
                owner.bind(str(path))
                owner.listen()
                inode = path.stat().st_ino
                blocked = self.run_hook(hooks, "postinstall")
                self.assertEqual(blocked.returncode, 5, blocked.stderr)
                self.assertIn(str(path), blocked.stderr)
                self.assertEqual(path.stat().st_ino, inode)
                self.assertEqual(json.loads((self.root / "loaded.json").read_text()), [])
        # All entries are now stale. The fake services reclaim them at bootstrap.
        started = self.run_hook(hooks, "postinstall")
        self.assertEqual(started.returncode, 0, started.stderr)

    def test_package_waits_for_a_listener_before_starting_dependents(self):
        hooks = self.install_hooks()
        path = self.root / "home with spaces/Library/Application Support/vzctl/net.sock"
        path.parent.mkdir(parents=True)
        with socket.socket(socket.AF_UNIX) as stale:
            stale.bind(str(path))
        inode = path.stat().st_ino
        self.assertEqual(self.run_hook(hooks, "preinstall").returncode, 0)
        failed = self.run_hook(hooks, "postinstall", FAKE_NET_SOCKET="stale")
        self.assertEqual(failed.returncode, 5, failed.stderr)
        self.assertIn("net.sock not ready", failed.stderr)
        self.assertEqual(path.stat().st_ino, inode)
        self.assertEqual(json.loads((self.root / "loaded.json").read_text()), ["com.vzctl.net"])

    def test_install_order_is_stop_then_replace_then_start(self):
        hooks = self.install_hooks()
        previous = self.root / "home with spaces/Library/LaunchAgents/com.vzctl.mcp.plist"
        previous.parent.mkdir(parents=True)
        previous.write_bytes(plistlib.dumps({"Label": "com.vzctl.mcp"}))
        before = self.run_hook(hooks, "preinstall")
        self.assertEqual(before.returncode, 0, before.stderr)
        with (self.root / "calls").open("a") as stream:
            stream.write('["payload-replacement"]\n')
        after = self.run_hook(hooks, "postinstall")
        self.assertEqual(after.returncode, 0, after.stderr)
        calls = self.calls()
        meaningful = [call for call in calls if call[0] != "launchctl" or call[1] in ("bootout", "bootstrap")]
        self.assertEqual([call[:2] for call in meaningful], [
            ["stop-vz-helpers.sh", "501"],
            ["launchctl", "bootout"], ["launchctl", "bootout"], ["launchctl", "bootout"], ["launchctl", "bootout"],
            ["payload-replacement"],
            ["launchctl", "bootstrap"], ["launchctl", "bootstrap"], ["launchctl", "bootstrap"], ["launchctl", "bootstrap"],
        ])
        stops = [call[-1] for call in calls if call[:2] == ["launchctl", "bootout"]]
        starts = [pathlib.Path(call[-1]).name for call in calls if call[:2] == ["launchctl", "bootstrap"]]
        self.assertEqual(stops, ["gui/501/com.vzctl.mcp", "gui/501/com.vzctl.supervisor", "gui/501/com.vzctl.edge", "gui/501/com.vzctl.net"])
        self.assertEqual(starts, ["com.vzctl.net.plist", "com.vzctl.edge.plist", "com.vzctl.supervisor.plist", "com.vzctl.mcp.plist"])
        mcp = plistlib.loads((self.root / "home with spaces/Library/LaunchAgents/com.vzctl.mcp.plist").read_bytes())
        self.assertEqual(mcp["ProgramArguments"][1:], ["http"])
        self.assertTrue(mcp["ProgramArguments"][0].endswith("/vzctl-mcp"))
        self.assertFalse(any("-k" in call or "-KILL" in call for call in calls))
        plist = self.root / "home with spaces/Library/LaunchAgents/com.vzctl.net.plist"
        self.assertIn("/opt/homebrew/bin", plistlib.loads(plist.read_bytes())["EnvironmentVariables"]["PATH"])
        self.assertTrue((self.root / "home with spaces/Library/Application Support/vzctl/bin/caddy").is_file())
        self.assertFalse((self.root / "home with spaces/Applications/vzctl.app/Contents/MacOS/previous-client").exists())

    def test_new_and_disabled_installations_leave_mcp_off(self):
        hooks = self.install_hooks()
        (self.root / "loaded.json").write_text("[]")
        for install in ["new", "update"]:
            self.assertEqual(self.run_hook(hooks, "preinstall").returncode, 0)
            after = self.run_hook(hooks, "postinstall")
            self.assertEqual(after.returncode, 0, after.stderr)
            loaded = json.loads((self.root / "loaded.json").read_text())
            self.assertEqual(loaded, ["com.vzctl.net", "com.vzctl.edge", "com.vzctl.supervisor"], install)
            self.assertTrue((self.root / "mcp-disabled").exists())
            self.assertTrue((self.root / "home with spaces/Library/LaunchAgents/com.vzctl.mcp.plist").is_file())

    def source_installer(self):
        installer = self.project / "daemon/scripts/install.sh"
        shutil.copy2(ROOT / "daemon/scripts/install.sh", installer)
        shutil.copy2(self.tools / "helper-stop", installer.with_name("stop-vz-helpers.sh"))
        self.executable(self.tools / "sleep", "#!/bin/sh\nexit 0\n")
        # Keep retries fast and reject process checks outside the fixture UID.
        self.executable(self.tools / "pgrep", """#!/bin/sh
[ "$*" = "-U 501 -x vz-net" ] || exit 2
exit "${PGREP_RESULT:-1}"
""")
        home = self.root / "home with spaces"
        binaries = self.project / "target/release"
        swift = self.project / "daemon/.build/release"
        args = [installer, binaries / "vzctl", *(swift / service for service in SWIFT_BINARIES)]
        env = dict(PATH=f"{self.tools}:/usr/bin:/bin", PACKAGE_TEST_ROOT=str(self.root),
                   HOME=str(home), ALLOW_EPHEMERAL="1", MCP_SOURCE=str(binaries / "vzctl-mcp"),
                   VZCTL_STATE_DIR=str(home / "Library/Application Support/vzctl"))
        return args, env

    @unittest.skipUnless(sys.platform == "darwin", "requires plutil and launchd fixtures")
    def test_source_install_preserves_live_net_socket_and_binaries(self):
        args, env = self.source_installer()
        net = pathlib.Path(env["HOME"]) / ".local/bin/vz-net"
        self.executable(net, "#!/bin/sh\necho previous\n")
        path = pathlib.Path(env["VZCTL_STATE_DIR"]) / "net.sock"
        path.parent.mkdir(parents=True)
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(path))
            listener.listen()
            inode = path.stat().st_ino
            for loaded in (False, True):
                for status, message in (("0", "still running"), ("3", "cannot verify"), ("1", "in use")):
                    with self.subTest(loaded=loaded, pgrep=status):
                        (self.root / "calls").write_text("")
                        labels = ["com.vzctl.net"] if loaded else []
                        (self.root / "loaded.json").write_text(json.dumps(labels))
                        result = subprocess.run(args, env=dict(env, ACTIVATE="0", PGREP_RESULT=status),
                                                text=True, capture_output=True, timeout=30)
                        self.assertEqual(result.returncode, 5, result.stderr)
                        self.assertIn(message, result.stderr)
                        self.assertEqual(path.stat().st_ino, inode)
                        self.assertIn("previous", net.read_text())
                        self.assertEqual(self.calls(), [
                            ["stop-vz-helpers.sh", "501"],
                            ["launchctl", "bootout", "gui/501/com.vzctl.net"],
                        ] if loaded else [])

            self.executable(self.tools / "perl", "#!/bin/sh\nexit 1\n")
            (self.root / "calls").write_text("")
            failed = subprocess.run(args, env=dict(env, ACTIVATE="1"), text=True,
                                    capture_output=True, timeout=30)
            self.assertEqual(failed.returncode, 5, failed.stderr)
            self.assertIn("cannot be checked", failed.stderr)
            self.assertEqual(path.stat().st_ino, inode)
            self.assertIn("previous", net.read_text())
            self.assertEqual(self.calls(), [])

    @unittest.skipUnless(sys.platform == "darwin", "requires plutil and launchd fixtures")
    def test_source_install_leaves_stale_net_socket_for_server_and_waits_for_listener(self):
        args, env = self.source_installer()
        path = pathlib.Path(env["VZCTL_STATE_DIR"]) / "net.sock"
        path.parent.mkdir(parents=True)
        with socket.socket(socket.AF_UNIX) as stale:
            stale.bind(str(path))
        inode = path.stat().st_ino
        staged = subprocess.run(args, env=dict(env, ACTIVATE="0"), text=True, capture_output=True, timeout=30)
        self.assertEqual(staged.returncode, 0, staged.stderr)
        self.assertEqual(path.stat().st_ino, inode)
        failed = subprocess.run(args, env=dict(env, ACTIVATE="1", FAKE_NET_SOCKET="stale"),
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(failed.returncode, 5, failed.stderr)
        self.assertIn("net.sock not ready", failed.stderr)
        self.assertEqual(path.stat().st_ino, inode)
        self.assertEqual(json.loads((self.root / "loaded.json").read_text()), ["com.vzctl.net"])
        with self.prepared_listeners() as prepared:
            started = subprocess.run(args, env=dict(env, ACTIVATE="1", **prepared),
                                     text=True, capture_output=True, timeout=30)
            self.assertEqual(started.returncode, 0, started.stderr)
            self.assertEqual(json.loads((self.root / "loaded.json").read_text()),
                             ["com.vzctl.net", "com.vzctl.edge", "com.vzctl.supervisor"])

    @unittest.skipUnless(sys.platform == "darwin", "requires plutil and launchd fixtures")
    def test_source_install_waits_for_a_fresh_edge_listener_before_starting_supervisor(self):
        args, env = self.source_installer()
        with self.prepared_listeners(bound_only="edge.sock") as prepared:
            result = subprocess.run(args, env=dict(env, ACTIVATE="1", **prepared),
                                    text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 5, result.stderr)
        self.assertIn("edge.sock not ready", result.stderr)
        self.assertEqual(json.loads((self.root / "loaded.json").read_text()),
                         ["com.vzctl.net", "com.vzctl.edge"])

    @unittest.skipUnless(sys.platform == "darwin", "requires plutil and launchd fixtures")
    def test_source_install_preserves_mcp_opt_in_after_staging(self):
        args, env = self.source_installer()
        plist = pathlib.Path(env["HOME"]) / "Library/LaunchAgents/com.vzctl.mcp.plist"
        for _ in range(2):
            subprocess.run(args, env=dict(env, ACTIVATE="0"), check=True, capture_output=True, timeout=30)
            self.assertTrue(plistlib.loads(plist.read_bytes()).get("Disabled"))
        self.assertFalse(any(call[0] == "launchctl" for call in self.calls()))
        with self.prepared_listeners() as prepared:
            subprocess.run(args, env=dict(env, ACTIVATE="1", **prepared), check=True, capture_output=True, timeout=30)
        self.assertNotIn("com.vzctl.mcp", json.loads((self.root / "loaded.json").read_text()))
        self.assertTrue((self.root / "mcp-disabled").exists())

    def test_package_upgrade_honors_explicit_enable_after_staging(self):
        hooks = self.install_hooks()
        previous = self.root / "home with spaces/Library/LaunchAgents/com.vzctl.mcp.plist"
        previous.parent.mkdir(parents=True)
        previous.write_bytes(plistlib.dumps({"Label": "com.vzctl.mcp", "Disabled": True}))
        (self.root / "mcp-enabled").touch()
        self.assertEqual(self.run_hook(hooks, "preinstall").returncode, 0)
        after = self.run_hook(hooks, "postinstall")
        self.assertEqual(after.returncode, 0, after.stderr)
        self.assertIn("com.vzctl.mcp", json.loads((self.root / "loaded.json").read_text()))

    def test_stop_and_start_failures_are_not_reported_as_success(self):
        hooks = self.install_hooks()
        blocked = self.run_hook(hooks, "preinstall", HELPER_RESULT="5")
        self.assertEqual(blocked.returncode, 5)
        self.assertFalse(any(call[:2] == ["launchctl", "bootout"] for call in self.calls()))
        blocked = self.run_hook(hooks, "preinstall", STOP_FAILURE="com.vzctl.supervisor")
        self.assertEqual(blocked.returncode, 5)
        self.assertIn("payload replacement refused", blocked.stderr)
        self.assertFalse(any(call[-1] == "gui/501/com.vzctl.net" for call in self.calls()))
        self.assertEqual(self.run_hook(hooks, "preinstall").returncode, 0)
        failed = self.run_hook(hooks, "postinstall", START_FAILURE="com.vzctl.edge")
        self.assertNotEqual(failed.returncode, 0)
        self.assertFalse(any(call[1:2] == ["bootstrap"] and call[-1].endswith("supervisor.plist") for call in self.calls()))

    def test_other_sessions_or_external_volume_are_rejected_without_stops(self):
        hooks = self.install_hooks()
        blocked = self.run_hook(hooks, "preinstall", CONSOLE_USER="root", PGREP_RESULT="0")
        self.assertEqual(blocked.returncode, 5)
        self.assertIn("still running", blocked.stderr)
        self.assertEqual(self.calls(), [])
        blocked = subprocess.run(["sh", str(hooks / "preinstall"), "package", "/", "/Volumes/Other"],
                                 env=self.env, capture_output=True, text=True, timeout=3)
        self.assertEqual(blocked.returncode, 5)
        self.assertIn("startup volume", blocked.stderr)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()

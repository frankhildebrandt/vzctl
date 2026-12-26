"""Verify that stdio and CLI installations expose exactly the bundled skills."""

import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from mcp_client import Client


def files(root):
    return {"skill://" + file.relative_to(root).as_posix(): file.read_bytes()
            for file in root.rglob("*") if file.is_file() and not file.name.startswith(".")}


def check_catalog(client, expected):
    entries = {uri for uri in expected if uri.endswith("/SKILL.md")}
    skills = client.request("skills/list", {})["skills"]
    assert {skill["uri"] for skill in skills} == entries, [s["uri"] for s in skills]
    listed = client.request("resources/list", {})["resources"]
    assert {item["uri"] for item in listed} == entries, listed
    for skill in skills:
        uri = skill["uri"]
        folder = uri.rsplit("/", 1)[0]
        assert skill["frontmatter"]["name"] == folder.removeprefix("skill://")
        assert skill["frontmatter"]["description"].strip()
        assert client.request("skills/get", {"uri": uri})["skill"] == skill, uri
        manifest = {item["uri"] for item in skill["resources"]}
        assert manifest == {path for path in expected if path.startswith(folder + "/")}, manifest
        directory = client.request("resources/directory/read", {"uri": folder})
        assert {item["uri"] for item in directory["resources"]} == {
            folder + "/" + path[len(folder) + 1:].split("/")[0] for path in manifest
        }
        for path in manifest:
            response = client.request("resources/read", {"uri": path})
            assert response["contents"][0]["text"].encode() == expected[path], path


def main(mcp, cli):
    expected = files(Path(__file__).resolve().parents[2] / "vzctl-skills/skills")
    guide = expected["skill://vzctl/mcp.md"].decode()
    assert "--scope read --stack-id lab --ttl-seconds 3600" in guide
    assert "stack_events" in guide and "stack_events" in expected["skill://vzctl-vm-debug/SKILL.md"].decode()
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        state = root / "state"
        # A previous release may have left skills or attachments in the state directory.
        old = state / "mcp/skills/obsolete/SKILL.md"
        old.parent.mkdir(parents=True)
        old.write_text("---\nname: obsolete\ndescription: Old version\n---\n")
        previous = files(state / "mcp/skills")
        env = {**os.environ, "VZCTL_STATE_DIR": str(state), "HOME": str(root / "home")}
        for option, where in [("--install-local", root), ("--install-global", root / "home")]:
            install = [Path(cli).resolve(), "skill", option]
            destination = where / ".agents/skills"
            subprocess.run(install, cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
            assert files(destination) == expected, option
            skill = destination / "vzctl/SKILL.md"
            os.utime(skill, (1, 1))
            subprocess.run(install, cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
            assert skill.stat().st_mtime == 1, "identical skill rewritten"
            attachment = destination / "vzctl/cli.md"
            previous_copy = destination / "previous"
            attachment.write_text("old version")
            os.link(attachment, previous_copy)
            subprocess.run(install, cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
            assert previous_copy.read_text() == "old version", "previous inode was truncated"
            assert attachment.read_bytes() == expected["skill://vzctl/cli.md"]
            attachment.unlink()
            attachment.symlink_to(previous_copy)
            denied = subprocess.run(install, cwd=root, env=env, capture_output=True)
            assert denied.returncode == 3 and attachment.is_symlink() and previous_copy.read_text() == "old version"
            attachment.unlink()
            previous_copy.unlink()
            subprocess.run(install, cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
            assert files(destination) == expected
        # Run the published CLI quick start verbatim against a private state directory.
        for args in ["stack init ./lab --name lab --cidr 10.90.0.0/24 --no-register",
                     "stack vm add web -C ./lab --from ubuntu-base --network lan --disk 8G",
                     "validate -C ./lab --format json"]:
            assert f"vzctl {args}\n" in expected["skill://vzctl/cli.md"].decode(), args
            subprocess.run([Path(cli).resolve(), *args.split()], cwd=root, env=env,
                           check=True, stdout=subprocess.DEVNULL)
        subprocess.run([Path(cli).resolve(), "validate", "-C", root / ".agents/skills/vzctl/example.yaml"],
                       cwd=root, env=env, check=True, stdout=subprocess.DEVNULL)
        with subprocess.Popen([mcp, "stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              text=True, env=env) as process:
            try:
                check_catalog(Client(process), expected)
            finally:
                process.stdin.close()
        assert process.returncode == 0
        assert files(state / "mcp/skills") == previous, "leave earlier installations untouched"
    print("MCP skills match the CLI bundle.")


if __name__ == "__main__":
    signal.alarm(30)
    main(*sys.argv[1:])

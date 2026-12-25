---
name: vzctl
description: >-
  Create and operate vzctl hypercontainers (macOS Virtualization stacks)
  using the vzctl CLI, MCP server (vzctl-mcp), and hypernetwork.config.yaml.
  Use when the user wants a new vzctl stack, hypercontainer, hypernetwork,
  VM lab, agent/MCP integration, or help with vzctl commands, flags, or YAML.
---

# vzctl hypercontainer

A **hypercontainer** is a vzctl stack: one directory with
`hypernetwork.config.yaml` that declares images, networks, and VMs on Apple
Virtualization (macOS 26+, Apple Silicon). That YAML is the source of truth.
Do not invent sidecar formats.

## Discover CLI usage

Do not guess flags. Ask the binary:

```bash
vzctl help                  # command list
vzctl help exit-codes       # stable exit codes
vzctl <command> help        # namespace help (also: vzctl help <command>)
```

Examples: `vzctl net help`, `vzctl vm help`, `vzctl stack help`,
`vzctl image help`, `vzctl apply help`. stdout is data, stderr is diagnostics.
`--format json` uses envelope `apiVersion: vzctl.dev/v1`. Bundled cheat sheet:
[cli.md](cli.md). YAML fields: [yaml.md](yaml.md). Minimal file:
[example.yaml](example.yaml).

## Workflow

Copy this checklist and keep it updated:

```
- [ ] Confirm macOS host + `vzctl doctor` is healthy
- [ ] Scaffold or write `hypernetwork.config.yaml`
- [ ] `vzctl validate -C <dir>` until it passes
- [ ] Pull the base image if missing (`vzctl image pull <alias>`)
- [ ] `vzctl up` or `vzctl apply -C <dir>`
```

1. Ask only for missing intent: project name, VMs, networks, Docker/router,
   ports, mounts, ingress/OIDC. Default to a single `lan` net and one VM.
2. Prefer writing `hypernetwork.config.yaml` directly. Use `vzctl stack …`
   only as a bootstrap (`stack init`) or small mutation.
3. Always `vzctl validate -C <dir>` before apply. Unknown YAML keys fail.
4. Apply bakes/seals the pinned image tag when it is not sealed yet. Pull
   the alias first. Do not skip validate.
5. Use imperative `vzctl vm|net|…` for one-offs and debugging, not as the
   stack source of truth.
6. Guest systemd units: `vzctl vm services <id>` (list/status/start/stop/restart;
   `--type service|timer|socket`). Requires systemd guest + `vm agent upgrade`.
   Unit changes: `vzctl events subscribe --filter 'vm.systemd.*'`.

## MCP server (`vzctl-mcp`)

Everything vzctl can do is reachable over MCP (protocol `2026-07-28`, older
revisions negotiated). Two transports:

- **stdio** — client starts `vzctl-mcp`; runs as the local user, full access.
- **Streamable HTTP** — LaunchAgent `com.vzctl.mcp` on
  `http://127.0.0.1:7319/mcp`, `Authorization: Bearer <token>`. Tokens come
  from `vzctl mcp token create` or the app (Settings → MCP), never from MCP.

Scopes filter the tool list: `read` (status/logs) < `control` (lifecycle,
apply, exec) < `admin` (host services, delete/purge, `vzctl_run`). Setup,
client config and the full tool catalog: [mcp.md](mcp.md).

Related skills (also served as `skill://<name>/SKILL.md`):
`vzctl-services` (host services), `vzctl-stacks` (declarative lifecycle),
`vzctl-vm-debug` (guest debugging), `vzctl-images` (pull/bake/seal).

MCP tools do **not** replace YAML authoring — still write and validate
`hypernetwork.config.yaml` as the source of truth.

## Hard rules

- **IPs:** network/broadcast, `.1`, and the Mac addresses at the end of the
  network (`.254` gateway/DNS, `.253` ingress in a /24) are reserved. Router/docker-backend
  owners use `.2`. Guests start at `.10`.
- **DNS:** guest nameserver is bridge `.254:53`. Host resolver is
  `127.0.0.1:15353`. Domain must end with `.vz.test`.
  FQDN: `{vm}.{net}.{project}.vz.test`.
- **Images:** ARM64 cloud disks only. Pin `spec.images.*.tag`. Workflow is
  `pull → bake --tag → seal --tag`. Config `from` is a pull alias; VM `from`
  is an image key.
- **Roles:** only `router` and `docker`. No default passwords. Optional
  `cloudInit` is a path relative to the YAML; system NoCloud wins on scalar
  conflicts.
- **Docker-backend nets:** `backend: docker`, `natEgress: false`, exactly one
  VM with `roles: [docker, router]` at `.2`, plus at least one vmnet NIC.
- **Ports:** Alpha binds `127.0.0.1` only. `0.0.0.0` is invalid.
- **Destructive:** `down --purge` SIGKILLs VMs and deletes managed resources.
  Normal `down` is graceful.
- **Multi-router:** set `policies.*.via` when more than one router could apply.
- **Project `default`:** reserved for the host's default Docker VM
  `default/docker`; stacks must not use it. Without a stack, `vzctl docker`
  uses that VM, so a stack needs no Docker VM just to run a few containers.

## Output

Write valid YAML. Then run validate. Fix errors (they include a JSON path)
instead of explaining around them. Do not commit secrets; OIDC secrets live
in host files, never inline `clientSecret`.

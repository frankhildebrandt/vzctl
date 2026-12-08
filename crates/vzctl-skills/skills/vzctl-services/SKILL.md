---
name: vzctl-services
description: >-
  Check, start, stop and restart the vzctl host system services (vz-net,
  vz-edge, vz-supervisor, MCP agent) via MCP or `vzctl services`. Use when
  vzctl health/doctor fails, sockets are missing, the supervisor REST is
  unreachable, DNS/ports/ingress are down, or the user asks to (re)start
  vzctl services.
---

# vzctl host services

vzctl runs as user LaunchAgents:

| Service | Label | Owns | Socket |
|---|---|---|---|
| `net` | `com.vzctl.net` | vmnet refs, host bridges | `net.sock` |
| `edge` | `com.vzctl.edge` | DNS, port forwards, ingress, OIDC | `edge.sock` |
| `supervisor` | `com.vzctl.supervisor` | control plane, REST, VM helpers | `vz.sock`, `api.sock` |
| `mcp` | `com.vzctl.mcp` | MCP HTTP endpoint (127.0.0.1:7319) | — |

Order matters: start net → edge → supervisor (→ mcp); stop in reverse.

## Diagnose first

```
- [ ] services_status (works even when the supervisor is down)
- [ ] health / doctor if the supervisor is up
- [ ] Decide the smallest target to restart
```

- Supervisor unreachable (REST errors on every tool) → `services_start`
  with `service: supervisor`; if net/edge are not loaded, use `all`.
- DNS, port forwards or ingress broken but VMs fine → restart `edge` only.
  This does not touch running VMs.
- Supervisor misbehaves → restart `supervisor` only; edge keeps serving.
- Network attachments broken → restart `net`. **This stops every running
  VM first** (graceful). Ask the user before doing it.

## Tools (MCP)

| Tool | Scope | Notes |
|---|---|---|
| `services_status` | read | loaded + socket readiness per service |
| `services_start` | admin | idempotent; `service`: all \| net \| edge \| supervisor |
| `services_stop` | admin | graceful; net/all stops VMs first |
| `services_restart` | admin | net/all stops VMs; edge/supervisor do not |

`all` over MCP means net, edge and supervisor. The MCP agent never stops
itself; restart it from a shell: `vzctl services restart mcp`.

CLI equivalent: `vzctl services status|start|stop|restart [all|core|net|edge|supervisor|mcp] --format json`.

## Rules

- Never force-kill `vz-net` (`kill -9`, `kickstart -k`): it orphans CIDRs
  until reboot. The tools only use graceful `launchctl bootout`.
- Stopped VMs are a normal state. Do not start user-stopped VMs as a side
  effect of a service restart.
- `dns-bind` (port 53, root LaunchDaemon) is not a service here; it needs
  `sudo vzctl dns install-bind-helper` by the user.
- Missing plist (`launch agent … is not installed`) → the user must run
  `make install` or the `.pkg`; do not write plists by hand.
- After a start/restart, confirm with `services_status` and `health`.

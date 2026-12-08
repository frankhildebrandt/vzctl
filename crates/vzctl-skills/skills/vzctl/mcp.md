# vzctl MCP reference

Spec: repo `docs/specs/vzctl-mcp-v1.md`. Server binary: `vzctl-mcp`.

## Connect

### Streamable HTTP (token)

1. Check the service: `vzctl mcp status` (or MCP tool `services_status`).
   Start it with `vzctl services start mcp` if it is not loaded.
2. Create a token — CLI or app (Settings → MCP). The secret is shown once:

   ```bash
   vzctl mcp token create --name claude-code --scope control
   ```

3. Configure the client:

   ```bash
   claude mcp add --transport http vzctl http://127.0.0.1:7319/mcp \
     --header "Authorization: Bearer vzmcp_…"
   ```

   ```json
   {
     "mcpServers": {
       "vzctl": {
         "type": "http",
         "url": "http://127.0.0.1:7319/mcp",
         "headers": { "Authorization": "Bearer vzmcp_…" }
       }
     }
   }
   ```

Revoke with `vzctl mcp token revoke <id>`; it applies to the next request.
The listener is loopback-only and rejects browser `Origin` headers.

### stdio (local, no token)

```json
{
  "mcpServers": {
    "vzctl": {
      "command": "/Users/you/.local/bin/vzctl-mcp",
      "env": { "VZCTL_BIN": "/Users/you/.local/bin/vzctl" }
    }
  }
}
```

stdio runs with the local user's rights, so it has `admin` scope.

## Scopes

| Scope | Allows |
|---|---|
| `read` | status, inspect, logs, list, diff, validate, read-only debug queries |
| `control` | + VM/stack/container/unit lifecycle, `stack_apply`, `vm_create`, `vm_exec`, image pull/bake/seal, job cancel |
| `admin` | + `services_*` mutations, `vm_delete`, `stack_purge`, `vzctl_run` |

A tool above the token scope is hidden from `tools/list` and rejected on call.
Pick the smallest scope that does the job.

## Tool catalog

- **Host services:** `services_status`, `services_start`, `services_stop`,
  `services_restart` (`service`: all|net|edge|supervisor; all = core three)
- **Host:** `doctor`, `health`, `version`, `dns_status`, `port_list`,
  `net_list`, `oidc_status`, `diagnose`, `controller_status`,
  `kubernetes_status`
- **VMs:** `vm_list`, `vm_inspect`, `vm_stats`, `vm_create`, `vm_start`,
  `vm_stop`, `vm_restart`, `vm_delete`
- **Guest:** `vm_exec` (argv, no shell), `vm_logs`, `guest_services_list`,
  `guest_service_request`, `systemd_status`, `systemd_list_units`,
  `systemd_start_unit`, `systemd_stop_unit`, `systemd_restart_unit`
- **Stacks:** `stack_list`, `stack_status`, `stack_validate`, `stack_diff`,
  `stack_register`, `stack_apply`, `stack_down`, `stack_purge`
- **Stack Docker declarations:** `stack_container_add`, `stack_compose_add`
  (control), `stack_container_remove`, `stack_compose_remove` (admin).
  These take `stack_path` and the short VM key. See the `vzctl-stacks` skill.
- **Jobs:** `job_status`, `job_cancel`
- **Images:** `image_list`, `image_pull`, `image_bake`, `image_seal`
- **Docker:** `docker_ps`, `container_inspect`, `container_start`,
  `container_stop`, `container_restart`
- **Debug sources:** `debug_sources_list`, `debug_doctor`,
  `debug_postgres_query`, `debug_mysql_query`, `debug_nats_*`
- **Everything else:** `vzctl_run` (`args` after `vzctl`, add
  `--format json`; no TTY/attach; timeout ≤ 900 s)

## Conventions

- VM ids: `{project}/{vm}`; pass literally.
- Job tools return `jobId` → poll `job_status` until `succeeded`/`failed`.
- Tool output is pretty JSON text; failures set `isError` and keep the CLI
  envelope so `exit_code` and `summary.message` stay readable.
- Each call is independent; there is no server-side "current VM".

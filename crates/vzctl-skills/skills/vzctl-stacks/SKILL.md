---
name: vzctl-stacks
description: >-
  Operate declarative vzctl stacks (hypernetwork.config.yaml) through MCP or
  the CLI, including Dockerfile containers and Compose environments. Use
  when the user wants to edit Docker declarations, bring a stack up, reconcile
  changes, check desired vs actual state, stop or tear down a stack.
---

# vzctl stacks

The YAML in the stack directory is the source of truth. Edit the file, then
reconcile — never patch runtime state to "fix" a stack. Authoring rules and
fields: skill `vzctl` (`yaml.md`).

## Lifecycle

```
- [ ] stack_list — is the directory registered? else stack_register(path)
      (`vzctl stack init`, `up`, `apply` and `down` register it on their own)
- [ ] stack_validate — fix errors (they include a JSON path)
- [ ] stack_diff — show the user what will change
- [ ] stack_apply → jobId
- [ ] job_status until succeeded/failed; read the log lines on failure
- [ ] stack_status — health, probes, OIDC/ingress sections
```

- `stack_apply` with `resume: true` / `abort: true` handles an incomplete
  journal (exit 5 in the CLI). Use `force: true` only when asked.
- Apply bakes/seals the pinned image tag if missing; pull the alias first
  (skill `vzctl-images`) when apply reports a missing image.

## Docker containers and Compose

Use the stack directory on the MCP host (`path` from `stack_list`) as
`stack_path` and the short Docker VM key as `vm`. Both add tools require
`control`. For example, on a stack in `/work/demo`:

```text
stack_container_add({"stack_path":"/work/demo","vm":"docker","name":"api","build":{"context":"apps/api","target":"runtime"}})
stack_compose_add({"stack_path":"/work/demo","vm":"docker","file":"apps/web/compose.yaml","profiles":["dev"],"env_files":["apps/web/dev.env"],"build":"always"})
```

For a prebuilt image, supply `image` in place of `build`. To remove an entry,
use `stack_container_remove` with its `name`, or `stack_compose_remove` with its
original `file` path. Both require `admin`. These tools validate and save the
YAML. Use the registry ID for `stack_diff` and `stack_apply` to reconcile it.

`docker_ps` takes the project name. Each row has a `source` of `stack`,
`compose` or `manual`. Compose rows carry `composeProject` and `service`,
and Dockerfile containers can carry their build context in `builtFrom`.

## Stop vs remove

| Intent | Tool | Scope | Effect |
|---|---|---|---|
| Pause | `stack_down` | control | graceful stop, disks kept |
| Remove | `stack_purge` | admin | hard stop + delete VMs and disks |

`stack_purge` is irreversible data loss. Confirm with the user explicitly,
naming the stack, before calling it.

## Jobs

Job-starting tools return `jobId`. Poll `job_status` every few seconds; stop
polling on `succeeded` or `failed`. `job_cancel` requests cancellation of a
running job.

## Tips

- Runtime VM ids are `{project}/{vm}`; config keys stay short.
- `controller_status` / `kubernetes_status` take the stack **path**, not id.
- Without a typed tool (e.g. `vzctl stack vm add`), use `vzctl_run` with
  `--format json` (admin) — or edit the YAML directly.

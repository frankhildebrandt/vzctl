---
name: vzctl-stacks
description: >-
  Edit Docker and Compose declarations, compare a vzctl stack to its runtime,
  deploy it, recover interrupted changes, or stop and remove a stack.
---

# vzctl stack operations

Keep desired state in `hypernetwork.config.yaml`. For authoring, see the
`vzctl` skill's `yaml.md`. A request to review or edit the file can end
after validation without changing running VMs.

## Resolve the target

- Look up the directory with `stack_list`. Use the registry ID as `stack_id`
  for `stack_validate`, `stack_diff`, `stack_status` and lifecycle tools.
  Register an unlisted directory only if appropriate using `stack_register`
  with its absolute `path` (control). Offline CLI validation needs no registration.
- Use the absolute directory on the MCP host as `stack_path` for Docker
  declarations, `controller_status` and `kubernetes_status`.
- Use `spec.project` as `project` for Docker commands. A VM key such as
  `web` becomes `project/web` in runtime calls.

## Deploy and recover

Validate and inspect the diff before deployment. Review changes that may
delete a VM disk, such as a changed base or cloud-init. Use `stack_apply`
(control) for authorized reconciliation. Only pass `force: true` (admin) with
approval for the specific destructive changes. Check `stack_status` afterwards.

Job starters return `jobId`. Pass it as `job_id` to `job_status` while
queued or running, checking every few seconds. On failure inspect `job_logs`.
If the job disappears or the response is lost, check `stack_debug` and
`job_list` before retrying. Cancellation does not roll back applied steps.

For an incomplete journal (CLI exit 5), check the job and lease with
`stack_debug`. Inspect `journal.id`, `mode`, `purge` and `resumable` in
`stack_diff`. Only resume an identified, authorized operation with unchanged
inputs. Supply that ID as `journal_id` for both resume and abort so a new
journal cannot replace the confirmed one. Use `stack_apply` with
`resume: true` (admin). A resumed purge deletes
VM disks. If `mode` is `down` and the purge flag is missing, verify the
original intent first. An authorized `abort: true` closes the journal and
leaves completed changes in place. Check the diff again. If another operation
holds the lease (exit 6), wait for it.

## Docker and Compose

Use the short Docker VM key as `vm`. These control tools validate and save
the declaration. For example, with a Docker VM named `docker`:

```text
stack_container_add({"stack_path":"/work/demo","vm":"docker","name":"api","build":{"context":"apps/api","target":"runtime"}})
stack_compose_add({"stack_path":"/work/demo","vm":"docker","file":"apps/web/compose.yaml","profiles":["dev"],"env_files":["apps/web/dev.env"],"build":"always"})
```

Supply exactly one of `image` and `build`. To remove a declaration, use
`stack_container_remove` with `name` or `stack_compose_remove` with the
original `file` (admin). The next apply reconciles the workloads.
`docker_ps` shows their origin in `source`. A runtime-only `container_remove`
can be undone by apply. It requires explicit `force: true` for running containers.

## Stop and remove

`stack_down` (control) stops VMs gracefully and keeps disks. `stack_purge`
(admin) hard-stops VMs and deletes managed resources including disks.
For a reviewed deletion use the CLI from the stack directory:

1. Run `vzctl down -C <dir> --purge --dry-run --format json`. Check the
   envelope and `executable`. Inspect `actions[]` for `delete`, `keep` and
   `unresolved`. Show the owner, full VM and instance IDs, disk paths,
   networks and retained host volumes and read-only bases. A disconnected
   external disk stays on its volume even if the local bundle is removed.
2. Stop on any unresolved resource. Ask the user to confirm the listed
   hard stops and permanent data loss. Cancellation needs no further command.
3. Only after approval run `vzctl down -C <dir> --purge --plan-id <plan_id>`
   with the exact ID returned by that preview. The MCP `stack_purge` tool
   cannot carry this ID. If anything changes, review a fresh preview and ask
   again. Never drop the ID or retry with force.

If purge reports a previously managed VM missing from the YAML, inspect its
full runtime ID and instance ID. Keep the inventory intact until the user
has confirmed whether to restore the declaration or delete that instance.

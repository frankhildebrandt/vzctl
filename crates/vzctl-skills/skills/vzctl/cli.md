# vzctl CLI

Use `vzctl help`, `vzctl help <command>` and `vzctl help exit-codes` for the
installed version. Most commands accept `--format json`. Stdout carries
data and stderr carries diagnostics. Check the exit code and envelope.
Most envelopes use `vzctl.dev/v1`, while `vm.create` uses `vzctl.dev/v2`.
`stack watch` and `events subscribe` stream NDJSON.

## Author a stack

These commands create a new project with one VM declaration. They do not
start it. Choose an unused directory, project name and nonoverlapping CIDR.

```bash
vzctl stack init ./lab --name lab --cidr 10.90.0.0/24 --no-register
vzctl stack vm add web -C ./lab --from ubuntu-base --network lan --disk 8G
vzctl validate -C ./lab --format json
```

`-C` accepts a directory or YAML file. For a minimal direct-clone example,
see [example.yaml](example.yaml). `stack init` creates a tagged Ubuntu
base and an empty VM map. Omit `--no-register` to announce the directory
to a reachable supervisor. Use `vzctl stack help` for atomic edits to VMs,
networks, volumes, mounts, containers, Compose files and Git sources.
Use `vzctl validate --schema` without other options to list the fields.

## Review and deploy

| Command with `-C <dir>` | Effect |
|---|---|
| `validate` | Offline schema and reference checks. Invalid input exits 3. |
| `plan` or `diff` | Read desired and actual state through the supervisor. |
| `up` | Create missing resources and start stopped VMs. |
| `apply` | Reconcile changes. Review disk replacements before confirming. |
| `stack status` | Health and probes. Exit 0 healthy, 1 degraded, 2 critical. |
| `down` | Gracefully stop VMs and retain disks. |
| `down --purge --dry-run --format json` | Read the exact removal plan, including external disks and retained resources. |
| `down --purge --plan-id <plan_id>` | Recheck the approved plan, hard-stop VMs and delete managed disks. |
| `adopt` | Report stale helper locks without reclaiming them. |

Review `actions[]` with the user before confirming data loss. Check the
owner, VM and instance IDs, paths and retained volumes. Stop on
`executable: false` or any `unresolved` item, even with exit 0.
If the plan changes, obtain a new preview and confirmation. Never omit
`--plan-id` to retry. If purge exits 3 with VM IDs missing from the current YAML, inspect each
one with `vzctl vm inspect <project/vm> --format json`. A disk or runtime
record still exists. Confirm ownership and intent before any cleanup.

Exit 5 signals an incomplete journal. Inspect `plan --format json` for
`journal.id`, `mode`, `purge` and `resumable`. Pass the reviewed ID to
`apply --resume --journal-id ID` or `apply --abort --journal-id ID`.
Resuming a purge deletes disks.
An abort drops the journal without undoing completed steps.
Exit 6 signals a held lease. Do not
retry a failed operation with `--force` unless the user approved its effects.
`up`, `apply` and `down` accept `--progress plain|ui|off`.

## Images and VM diagnostics

`vzctl image list --format json` reports `catalog[].clone_safe`.
Apply pulls missing images, directly clones eligible untagged bases and
prepares missing tagged artifacts. See the `vzctl-images` skill for details.

```bash
vzctl vm list --format json
vzctl vm inspect lab/web --format json
vzctl vm logs lab/web --tail 100
vzctl vm logs lab/web --list-sources
vzctl vm services lab/web
vzctl vm probe lab/web --target db.lan.lab.vz.test:5432 --via both
```

Only target running guests for agent calls. `vm services` needs the
`systemd` capability. Interactive `vzctl vm exec lab/web -it -- /bin/sh`
needs `exec_tty`. Detach with Ctrl-P Ctrl-Q. `vm display` uses a VM with
graphics enabled. `vm transfer` supports up to 256 KiB. For larger trees
use a declared volume and virtiofs mount.

For an explicitly approved VM deletion, confirm the full VM ID and the
`identity.instance_id` from `vm inspect`. Pass both to
`vzctl vm delete <vm_id> --instance-id <instance_id>`. A mismatch cancels
the deletion, even with `--force`. Never retry by name alone.

For unavailable external storage, check `vzctl storage status`. A VM with
`storage.state: missing` needs its APFS volume reconnected (exit 27).
Storage moves stop running VMs and start them again.

## Host and Docker

```bash
vzctl services status --format json
vzctl doctor
vzctl dns status
vzctl port list
vzctl docker default status
vzctl docker --project lab --no-start --format json ps --all
```

Without `--project`, Docker uses the current stack's `spec.project` or the
default VM `default/docker`. A regular Docker command may create or start
that VM. Use `--no-start` for queries. Host services, guest workloads and
Docker containers have separate lifecycles.

The default host resolver is `127.0.0.1:15353`. Resolver and bind-helper
installation need privileges. For MCP setup and permissions see [mcp.md](mcp.md).

## Agent files

`vzctl skill` prints all skills and attachments. `--install-local` writes
them below `./.agents/skills/` and `--install-global` below
`~/.agents/skills/`. Both update existing bundled files.

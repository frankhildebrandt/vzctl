---
name: vzctl-images
description: >-
  Choose a vzctl base image, resolve missing VM images, or prepare a tagged
  base for linked clones with the CLI or MCP.
---

# vzctl base images

Use ARM64 cloud/server disks. Check `image_list` or
`vzctl image list --format json` for the alias, its `clone_safe` flag and
local artifacts. Installer ISOs cannot serve as cloud disks.

## Choose the base

| Stack declaration | Behavior on apply |
|---|---|
| `from: ubuntu-latest`, `role: base`, no `tag` | For a `clone_safe` alias, pull if missing and clone directly. The first boot installs the agent via NoCloud. |
| Same fields plus `tag: v1` | Reuse the registered sealed tag. If missing, pull as needed, bake and seal it. Required for aliases without clone support, such as `arch-latest`. |

VM `from` names the image key in `spec.images`. Keep existing pins unless
asked to change them. Review `stack_diff` before applying an image change
because it can replace the VM and its disk. A guest utility update only
needs `vzctl vm agent upgrade <id>` or the regular apply step.

## Prepare images separately

For an explicit pull use `image_pull` with `alias`. To prepare a sealed
base manually, follow with `image_bake` and `image_seal`, passing the same
`alias` and `tag` to both. The CLI equivalents are `vzctl image pull <alias>`,
`vzctl image bake <alias> --tag <tag>` and `vzctl image seal <alias> --tag <tag>`.

MCP image changes require `control`. Pass each returned `jobId` as `job_id`
to `job_status`. Wait for `succeeded` before starting the next step. On
`failed`, inspect `job_logs`. Rebuild an existing tag only when requested.
Never open a shared base writable.

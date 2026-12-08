---
name: vzctl-images
description: >-
  Prepare vzctl base images: list, pull ARM64 cloud images, bake and seal
  tagged artefacts used for linked-clone VMs. Use when apply or vm create
  reports a missing image, when the user wants a new distro, or a new
  image tag for a stack.
---

# vzctl base images

Pipeline: **pull → bake `tag` → seal `tag`**. VMs clone the sealed artefact
(`sealed/<alias>@<tag>.raw`); the base is never opened writable.

```
- [ ] image_list — what exists already (pulled / baked / sealed tags)
- [ ] image_pull(alias) → jobId → job_status
- [ ] image_bake(alias, tag) → jobId → job_status
- [ ] image_seal(alias, tag) → jobId → job_status
- [ ] Pin the tag in hypernetwork.config.yaml: spec.images.<key>.tag
```

- Aliases: `ubuntu`, `debian`, `alpine`, `arch`, `fedora`, `rocky`, `alma`,
  `opensuse`, `coreos`, `flatcar`, `photon`, `opensuse-microos`,
  `talos-latest`. ARM64 cloud/server disks only — no installer ISOs.
- `stack_apply` bakes and seals a pinned tag automatically when it is not
  sealed yet; manual bake/seal is for new tags or standalone VMs.
- `force: true` rebuilds an existing tag. Only when the user asks — running
  VMs keep their clone, new VMs get the new base.
- Bake/seal take minutes. Poll `job_status` calmly; on failure read the job
  log lines before retrying.
- Guest utils (agent, helpers) update live via apply or
  `vzctl vm agent upgrade`; re-bake only for a new base image.

All image mutations need scope `control`; `image_list` needs `read`.

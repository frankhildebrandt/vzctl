Vendor binaries are fetched via scripts/fetch-caddy.sh, scripts/fetch-dex.sh
and scripts/fetch-qemu-img.sh. All three are pinned: Caddy by the SHA-256 of
the release tarball, Dex by the commit SHA of its tag (`-mod=readonly` build),
QEMU by the SHA-256 of its source tarball.

`make vendor` only writes this repository directory. It never updates a running
user installation. Use the explicit `make install-vendor` step to copy these
artifacts into Application Support.

Packaging requires all three executable bundles, each with `VERSION` and
`LICENSE` (Caddy/Dex also write `SOURCE`). qemu-img must include every
non-system dylib through relative loader paths. Release packages require
`QEMU_IMG_BUILD=source`: the bundle then carries `BUILD=source`, the full
GPL-2.0 text, `licenses/` and `SOURCES`, and `sources/` keeps the verified QEMU
tarball for scripts/corresponding-source.sh (not packaged). Local
`QEMU_IMG_BUILD=auto` bundles of a prebuilt qemu-img are development-only.

#!/usr/bin/env bash
# Build the ARM64 Linux builder appliance used by `vzctl image seal|bake`
# when local virt-customize is unavailable (macOS).
#
# Requires ARM64 Linux with: curl, sha256sum, qemu-img, virt-customize (libguestfs-tools),
# cloud-init tooling optional (we bake packages into a Debian cloud image).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$REPO_ROOT/artifacts}"
WORK_DIR="${WORK_DIR:-$ARTIFACTS_DIR/work-builder}"
OUTPUT_IMAGE="${OUTPUT_IMAGE:-$ARTIFACTS_DIR/vzctl-builder.raw}"
# Pinned Debian 13 cloud snapshot (never "latest"): a dated directory plus its
# SHA-512 from that directory's SHA512SUMS. Bump all three together. Debian prunes
# old snapshots eventually; then pick the newest dated directory under
# https://cloud.debian.org/images/cloud/trixie/ and update the digest.
DEBIAN_SNAPSHOT="${DEBIAN_SNAPSHOT:-20261123-2671}"
IMAGE_NAME="${IMAGE_NAME:-debian-13-generic-arm64-${DEBIAN_SNAPSHOT}.qcow2}"
IMAGE_SHA512="${IMAGE_SHA512:-bf83391b5a7b0c6bb33312befe7b092286b719544dd25d62f4acda627841ad192ab252c32d4e756419c276f8ec6e72dae53c917234475bcc687fc7d6fa919e99}"
IMAGE_URL="${IMAGE_URL:-https://cloud.debian.org/images/cloud/trixie/${DEBIAN_SNAPSHOT}/$IMAGE_NAME}"
CHECKSUM_URL="${CHECKSUM_URL:-https://cloud.debian.org/images/cloud/trixie/${DEBIAN_SNAPSHOT}/SHA512SUMS}"
SOURCE_IMAGE="$WORK_DIR/$IMAGE_NAME"
CUSTOM_IMAGE="$WORK_DIR/vzctl-builder.qcow2"
BUILDER_VERSION="${BUILDER_VERSION:-1}"
BUILDER_DNS="${BUILDER_DNS:-1.1.1.1}"
BUILDER_DISK_SIZE="${BUILDER_DISK_SIZE:-12G}"

for tool in curl sha256sum qemu-img virt-customize virt-resize; do
  command -v "$tool" >/dev/null || {
    echo "missing required tool: $tool (run on ARM64 Linux)" >&2
    exit 1
  }
done

mkdir -p "$WORK_DIR" "$ARTIFACTS_DIR"

if [[ ! -f "$SOURCE_IMAGE" ]]; then
  curl --fail --location --progress-bar --output "$SOURCE_IMAGE" "$IMAGE_URL"
fi

# The pinned digest is authoritative. The upstream SHA512SUMS is only
# cross-checked so a typo in the pin fails loudly instead of silently.
EXPECTED="$IMAGE_SHA512"
if [[ ! "$EXPECTED" =~ ^[0-9a-fA-F]{128}$ ]]; then
  echo "IMAGE_SHA512 must be a SHA-512 hex digest for $IMAGE_NAME" >&2
  exit 1
fi
CHECKSUMS_FILE="$WORK_DIR/SHA512SUMS"
if curl --fail --location --output "$CHECKSUMS_FILE" "$CHECKSUM_URL"; then
  UPSTREAM="$(awk -v image="$IMAGE_NAME" '$2 == image || $2 == "*" image {print $1; exit}' "$CHECKSUMS_FILE")"
  if [[ -n "$UPSTREAM" && "$UPSTREAM" != "$EXPECTED" ]]; then
    echo "pinned SHA-512 differs from upstream SHA512SUMS for $IMAGE_NAME" >&2
    exit 1
  fi
fi
printf '%s  %s\n' "$EXPECTED" "$SOURCE_IMAGE" | sha512sum --check -

rm -f "$CUSTOM_IMAGE"
qemu-img create -f qcow2 "$CUSTOM_IMAGE" "$BUILDER_DISK_SIZE"
virt-resize --expand /dev/sda1 "$SOURCE_IMAGE" "$CUSTOM_IMAGE"
virt-customize -a "$CUSTOM_IMAGE" \
  --delete /etc/resolv.conf \
  --write "/etc/resolv.conf:nameserver $BUILDER_DNS" \
  --install libguestfs-tools,qemu-utils,cloud-init \
  --delete /etc/resolv.conf \
  --run-command 'cloud-init clean --logs --machine-id' \
  --run-command 'truncate -s 0 /etc/machine-id' \
  --run-command 'rm -f /var/lib/dbus/machine-id /etc/ssh/ssh_host_* /var/lib/systemd/random-seed' \
  --run-command 'printf "vzctl-builder %s\n" "'"$BUILDER_VERSION"'" > /etc/vzctl-builder-release' \
  --run-command 'sync'

qemu-img convert -p -f qcow2 -O raw "$CUSTOM_IMAGE" "$OUTPUT_IMAGE"
DIGEST="$(sha256sum "$OUTPUT_IMAGE" | awk '{print $1}')"
qemu-img info "$OUTPUT_IMAGE"
echo "builder appliance: $OUTPUT_IMAGE"
echo "sha256: $DIGEST"
echo "Install for local macOS use:"
echo "  mkdir -p \"\${VZCTL_IMAGES_DIR:-\$HOME/Library/Application Support/vzctl/images}/builder\""
echo "  cp \"$OUTPUT_IMAGE\" \"\${VZCTL_IMAGES_DIR:-\$HOME/Library/Application Support/vzctl/images}/builder/vzctl-builder.raw\""
echo "  printf '%s\\n' \"$DIGEST\" > \"\${VZCTL_IMAGES_DIR:-\$HOME/Library/Application Support/vzctl/images}/builder/vzctl-builder.sha256\""
echo "Or: export VZCTL_BUILDER_IMAGE=$OUTPUT_IMAGE"

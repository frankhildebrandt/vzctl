#!/usr/bin/env bash
# Fetch a pinned Caddy binary into daemon/Vendor/caddy/; never change a running installation.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# GitHub assets use "mac", not "darwin" (e.g. caddy_2.11.4_mac_arm64.tar.gz).
# Pins: bump version and both SHA-256 digests together (digests of the release
# tarballs; cross-checked against upstream caddy_<v>_checksums.txt SHA-512).
PINNED_VERSION="2.11.4"
PINNED_SHA256_arm64="9efb0af2d6cf09cfb5053c0e51721b9b3d4956d346234f39368d943d25a3c9a7"
PINNED_SHA256_amd64="34bc9e5cceee8d67844ef51da624f5b79e8d070f27236e050c3f0066a2dba534"
VERSION="${CADDY_VERSION:-$PINNED_VERSION}"
DEST_DIR="$ROOT/daemon/Vendor/caddy"
mkdir -p "$DEST_DIR"
ARCH="$(uname -m)"
case "$ARCH" in
  arm64|aarch64) CADDY_ARCH="arm64" ;;
  x86_64) CADDY_ARCH="amd64" ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 1 ;;
esac
if [ -n "${CADDY_SHA256:-}" ]; then
  EXPECTED_SHA256="$CADDY_SHA256"
elif [ "$VERSION" = "$PINNED_VERSION" ]; then
  eval "EXPECTED_SHA256=\$PINNED_SHA256_${CADDY_ARCH}"
else
  echo "CADDY_VERSION=$VERSION is not pinned; set CADDY_SHA256 for the ${CADDY_ARCH} tarball" >&2
  exit 1
fi
URL="https://github.com/caddyserver/caddy/releases/download/v${VERSION}/caddy_${VERSION}_mac_${CADDY_ARCH}.tar.gz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "downloading $URL"
curl -fsSL "$URL" -o "$TMP/caddy.tgz"
ACTUAL_SHA256="$(shasum -a 256 "$TMP/caddy.tgz" | awk '{print $1}')"
if [ "$ACTUAL_SHA256" != "$EXPECTED_SHA256" ]; then
  echo "caddy tarball sha256 mismatch: $ACTUAL_SHA256 (expected $EXPECTED_SHA256)" >&2
  exit 1
fi
tar -xzf "$TMP/caddy.tgz" -C "$TMP"
BIN="$(find "$TMP" -type f -name caddy | head -1)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "caddy binary missing in archive" >&2
  exit 1
fi
install -m 755 "$BIN" "$DEST_DIR/caddy"
echo "$VERSION" > "$DEST_DIR/VERSION"
printf '%s sha256=%s\nsource: https://github.com/caddyserver/caddy/tree/v%s\n' "$URL" "$ACTUAL_SHA256" "$VERSION" > "$DEST_DIR/SOURCE"
if [ -f "$TMP/LICENSE" ]; then
  cp "$TMP/LICENSE" "$DEST_DIR/LICENSE"
else
  curl -fsSL "https://raw.githubusercontent.com/caddyserver/caddy/v${VERSION}/LICENSE" -o "$DEST_DIR/LICENSE"
fi
echo "installed $DEST_DIR/caddy ($VERSION)"
"$DEST_DIR/caddy" version

#!/usr/bin/env bash
# Build a pinned Dex binary into daemon/Vendor/dex/; never change a running installation.
#
# Dex tags as v2.x but go.mod still says `module github.com/dexidp/dex` (no /v2),
# so `go install …@v2.x` fails. We clone the tag and `go build` locally instead.
# Prebuilt GitHub release assets are no longer published.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Pins: tag and the commit it must resolve to. Bump both together
# (git ls-remote https://github.com/dexidp/dex 'refs/tags/v<version>*').
PINNED_VERSION="2.45.1"
PINNED_COMMIT="11d2eeb52b42e1980e14cb91e69dd9e3faab2076"
VERSION="${DEX_VERSION:-$PINNED_VERSION}"
if [ -n "${DEX_COMMIT:-}" ]; then
  COMMIT="$DEX_COMMIT"
elif [ "$VERSION" = "$PINNED_VERSION" ]; then
  COMMIT="$PINNED_COMMIT"
else
  echo "DEX_VERSION=$VERSION is not pinned; set DEX_COMMIT to the full commit SHA of v$VERSION" >&2
  exit 1
fi
case "$COMMIT" in
  *[!0-9a-f]*|'') echo "DEX_COMMIT must be a full lowercase commit SHA" >&2; exit 1 ;;
esac
[ "${#COMMIT}" -eq 40 ] || { echo "DEX_COMMIT must be a full 40-character commit SHA" >&2; exit 1; }
DEST_DIR="$ROOT/daemon/Vendor/dex"
mkdir -p "$DEST_DIR"
if ! command -v go >/dev/null 2>&1; then
  echo "go is required to build dex" >&2
  exit 1
fi
if ! command -v git >/dev/null 2>&1; then
  echo "git is required to build dex" >&2
  exit 1
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "fetching dex v${VERSION} at ${COMMIT}"
git init -q "$TMP/dex"
git -C "$TMP/dex" fetch -q --depth 1 https://github.com/dexidp/dex.git "$COMMIT"
git -C "$TMP/dex" -c advice.detachedHead=false checkout -q FETCH_HEAD
ACTUAL_COMMIT="$(git -C "$TMP/dex" rev-parse HEAD)"
if [ "$ACTUAL_COMMIT" != "$COMMIT" ]; then
  echo "dex checkout mismatch: $ACTUAL_COMMIT (expected $COMMIT)" >&2
  exit 1
fi
echo "building ./cmd/dex (CGO required for sqlite3 storage)"
(
  cd "$TMP/dex"
  # Dex sqlite3 storage needs modernc/mattn sqlite via CGO. Pure-Go builds
  # fail at runtime with "binary compiled without CGO support".
  # -mod=readonly: build exactly the go.sum-verified module graph of the pin.
  CGO_ENABLED=1 go build -mod=readonly -trimpath -ldflags "-s -w -X main.version=v${VERSION}" -o "$DEST_DIR/dex" ./cmd/dex
)
if [ ! -x "$DEST_DIR/dex" ]; then
  echo "dex binary missing after build" >&2
  exit 1
fi
echo "$VERSION" > "$DEST_DIR/VERSION"
printf 'https://github.com/dexidp/dex/tree/%s (v%s)\n' "$COMMIT" "$VERSION" > "$DEST_DIR/SOURCE"
cp "$TMP/dex/LICENSE" "$DEST_DIR/LICENSE"
echo "installed $DEST_DIR/dex ($VERSION)"
"$DEST_DIR/dex" version 2>/dev/null || true

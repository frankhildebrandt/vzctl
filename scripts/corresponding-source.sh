#!/usr/bin/env bash
# Assemble the GPL/LGPL "corresponding source" release asset for the bundled
# qemu-img and its copyleft dylibs from daemon/Vendor/qemu-img/SOURCES.
#
# Usage: scripts/corresponding-source.sh <tag>
# Output: dist/vzctl-<tag>-corresponding-source.tar.gz (+ .sha256)
#
# Every source archive is verified against the SHA-256 recorded in SOURCES.
# A bundle that was not built from source (BUILD != source) or a component
# without a verifiable source URL fails the run: releases must be complete.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:-${RELEASE_TAG:-}}"
case "$TAG" in
  ''|*[!A-Za-z0-9._+-]*) echo "corresponding-source: invalid or missing tag" >&2; exit 1 ;;
esac
BUNDLE="${QEMU_IMG_BUNDLE:-$ROOT/daemon/Vendor/qemu-img}"
CACHE="${SOURCE_CACHE:-$ROOT/daemon/Vendor/sources}"
DIST="${DIST_DIR:-$ROOT/dist}"
NAME="vzctl-${TAG}-corresponding-source"

die() {
  echo "corresponding-source: $*" >&2
  exit 1
}

[ -f "$BUNDLE/SOURCES" ] || die "missing $BUNDLE/SOURCES (run QEMU_IMG_BUILD=source make vendor-qemu-img)"
[ "$(cat "$BUNDLE/BUILD" 2>/dev/null)" = source ] || die "qemu-img bundle is not a pinned source build"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STAGE="$TMP/$NAME"
mkdir -p "$STAGE/sources" "$STAGE/licenses" "$STAGE/build" "$DIST"

seen="|"
while IFS="$(printf '\t')" read -r component version license url sha bundled; do
  case "$component" in
    ''|'#'*) continue ;;
  esac
  key="$component-$version"
  if [ -z "${seen##*|"$key"|*}" ]; then
    continue
  fi
  seen="${seen}${key}|"
  case "$url" in
    https://*) ;;
    *) die "$component $version ($bundled) has no verifiable source URL: $url" ;;
  esac
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "$component $version has no SHA-256"
  file="$(basename "${url%%\?*}")"
  target="$STAGE/sources/$file"
  if [ -f "$CACHE/$file" ]; then
    cp "$CACHE/$file" "$target"
  else
    echo "downloading $url"
    curl -fsSL "$url" -o "$target"
  fi
  actual="$(shasum -a 256 "$target" | awk '{print $1}')"
  [ "$actual" = "$sha" ] || die "$file sha256 mismatch: $actual (expected $sha)"
  if [ "$component" != qemu ] && command -v brew >/dev/null 2>&1; then
    # Homebrew build recipe (configure flags and any patches) of the dylib.
    brew cat "$component" >"$STAGE/build/homebrew-$component.rb" 2>/dev/null || true
  fi
  printf '%s %s (%s): sources/%s sha256=%s\n' "$component" "$version" "$license" "$file" "$sha" >>"$TMP/index"
done <"$BUNDLE/SOURCES"

[ -s "$TMP/index" ] || die "SOURCES lists no components"
# Not "SOURCES": collides with sources/ on case-insensitive APFS.
cp "$BUNDLE/SOURCES" "$STAGE/SOURCES.tsv"
cp -R "$BUNDLE/licenses/." "$STAGE/licenses/"
cp "$ROOT/scripts/fetch-qemu-img.sh" "$STAGE/build/fetch-qemu-img.sh"

cat >"$STAGE/README.txt" <<EOF
Corresponding source for the third-party copyleft components shipped in
vzctl ${TAG} (libexec/qemu-img and libexec/qemu-img/lib).

$(cat "$TMP/index")

qemu-img was built from the unmodified QEMU tarball above with
build/fetch-qemu-img.sh (QEMU_IMG_BUILD=source); configure flags are in that
script. The bundled libraries are the unmodified Homebrew builds of the listed
upstream sources; their build recipes are in build/homebrew-*.rb. You may
relink qemu-img against modified versions of these libraries: the binary
resolves them through @rpath from libexec/qemu-img/lib.

License texts: licenses/. vzctl itself is licensed separately (LICENSE in
the release packages).
EOF

tar -C "$TMP" -czf "$DIST/$NAME.tar.gz" "$NAME"
(cd "$DIST" && shasum -a 256 "$NAME.tar.gz" >"$NAME.tar.gz.sha256")
echo "corresponding-source: wrote $DIST/$NAME.tar.gz"

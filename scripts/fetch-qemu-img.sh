#!/usr/bin/env bash
# Bundle a relocatable qemu-img (+ dylibs) into daemon/Vendor/qemu-img/.
#
# QEMU_IMG_BUILD selects the origin:
#   source  pinned QEMU source build (SHA-256 verified). Mandatory for releases;
#           package-macos.sh refuses any other bundle for a release tag.
#   auto    (default, local development only) first match of
#             1. QEMU_IMG_SRC (existing qemu-img binary)
#             2. qemu-img on PATH
#             3. Multipass helper at /Library/Application Support/com.canonical.multipass
#             4. pinned QEMU source build (needs meson/ninja/pkg-config/glib)
#
# Every bundle carries LICENSE (full GPL-2.0 text for source builds), licenses/
# (license texts of QEMU and of each bundled dylib), SOURCES (component, version,
# license, source URL and SHA-256; input for scripts/corresponding-source.sh)
# and BUILD (source|prebuilt).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST_DIR="$ROOT/daemon/Vendor/qemu-img"
QEMU_VERSION="${QEMU_VERSION:-11.1.0}"
QEMU_SHA256="${QEMU_SHA256:-6ee1d1a61f68212476b27108c26da5f449dc09b626d42f8279ba0dc2e08fa858}"
QEMU_URL="https://download.qemu.org/qemu-${QEMU_VERSION}.tar.xz"
QEMU_IMG_BUILD="${QEMU_IMG_BUILD:-auto}"
case "$QEMU_IMG_BUILD" in
  auto|source) ;;
  *) echo "QEMU_IMG_BUILD must be auto or source" >&2; exit 1 ;;
esac
MULTIPASS_BIN="/Library/Application Support/com.canonical.multipass/bin/qemu-img"
MULTIPASS_LIB="/Library/Application Support/com.canonical.multipass/lib"

ARCH="$(uname -m)"
case "$ARCH" in
  arm64|aarch64) OTOOL_ARCH=arm64 ;;
  x86_64) OTOOL_ARCH=x86_64 ;;
  *)
    echo "unsupported arch: $ARCH" >&2
    exit 1
    ;;
esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

is_system_lib() {
  case "$1" in
    /usr/lib/*|/System/*) return 0 ;;
    *) return 1 ;;
  esac
}

list_load_dylibs() {
  otool -arch "$OTOOL_ARCH" -L "$1" | awk '
    NR == 1 { next }
    {
      sub(/^[ \t]+/, "")
      split($0, parts, " ")
      if (parts[1] != "") print parts[1]
    }
  '
}

resolve_dylib() {
  local spec=$1
  local base dir candidate
  case "$spec" in
    @rpath/*|@executable_path/*|@loader_path/*)
      base="${spec##*/}"
      for dir in "${SEARCH_DIRS[@]}"; do
        candidate="$dir/$base"
        if [ -f "$candidate" ]; then
          printf '%s\n' "$candidate"
          return 0
        fi
      done
      ;;
    /*)
      if [ -f "$spec" ]; then
        printf '%s\n' "$spec"
        return 0
      fi
      base="$(basename "$spec")"
      for dir in "${SEARCH_DIRS[@]}"; do
        candidate="$dir/$base"
        if [ -f "$candidate" ]; then
          printf '%s\n' "$candidate"
          return 0
        fi
      done
      ;;
  esac
  return 1
}

ensure_rpath() {
  local macho=$1
  local rpath=$2
  if grep -q "path $rpath " <<<"$(otool -arch "$OTOOL_ARCH" -l "$macho")"; then
    return 0
  fi
  install_name_tool -add_rpath "$rpath" "$macho"
}

bundle_qemu_img() {
  local source=$1
  local version_label=$2
  local build_kind=$3
  local qemu_src=${4:-}
  local libdir="$DEST_DIR/lib"
  rm -rf "$DEST_DIR"
  mkdir -p "$libdir"
  : >"$TMP/dylib-origins"
  install -m 755 "$source" "$DEST_DIR/qemu-img"
  codesign --remove-signature "$DEST_DIR/qemu-img" >/dev/null 2>&1 || true

  SEARCH_DIRS=("$libdir")
  SEARCH_DIRS+=("$(dirname "$source")")
  SEARCH_DIRS+=("$(cd "$(dirname "$source")/.." && pwd)/lib")
  SEARCH_DIRS+=("$MULTIPASS_LIB")
  if command -v brew >/dev/null 2>&1; then
    SEARCH_DIRS+=("$(brew --prefix)/lib")
    local opt
    for opt in glib gettext pcre2 zstd pixman; do
      if [ -d "$(brew --prefix "$opt" 2>/dev/null)/lib" ]; then
        SEARCH_DIRS+=("$(brew --prefix "$opt")/lib")
      fi
    done
  fi

  local pending=("$DEST_DIR/qemu-img")
  local seen="|"
  local macho spec resolved base destlib
  while [ "${#pending[@]}" -gt 0 ]; do
    macho="${pending[0]}"
    pending=("${pending[@]:1}")
    while IFS= read -r spec; do
      [ -n "$spec" ] || continue
      if is_system_lib "$spec"; then
        continue
      fi
      if [ "$spec" = "$macho" ]; then
        continue
      fi
      resolved="$(resolve_dylib "$spec" || true)"
      if [ -z "$resolved" ]; then
        echo "cannot resolve dylib $spec (needed by $macho)" >&2
        exit 1
      fi
      base="$(basename "$resolved")"
      destlib="$libdir/$base"
      if [ -z "${seen##*|"$base"|*}" ]; then
        if [ "$spec" != "@rpath/$base" ]; then
          install_name_tool -change "$spec" "@rpath/$base" "$macho"
        fi
        continue
      fi
      seen="${seen}${base}|"
      printf '%s\t%s\n' "$base" "$resolved" >>"$TMP/dylib-origins"
      install -m 644 "$resolved" "$destlib"
      codesign --remove-signature "$destlib" >/dev/null 2>&1 || true
      install_name_tool -id "@rpath/$base" "$destlib"
      pending+=("$destlib")
      if [ "$spec" != "@rpath/$base" ]; then
        install_name_tool -change "$spec" "@rpath/$base" "$macho"
      fi
    done < <(list_load_dylibs "$macho")
  done

  ensure_rpath "$DEST_DIR/qemu-img" "@executable_path/lib"
  install_name_tool -delete_rpath "@executable_path/../lib" "$DEST_DIR/qemu-img" >/dev/null 2>&1 || true
  for destlib in "$libdir"/*; do
    [ -f "$destlib" ] || continue
    ensure_rpath "$destlib" "@loader_path"
    ensure_rpath "$destlib" "@executable_path/lib"
    codesign --force --sign - --timestamp=none "$destlib" >/dev/null
  done
  codesign --force --sign - --timestamp=none "$DEST_DIR/qemu-img" >/dev/null

  printf '%s\n' "$version_label" >"$DEST_DIR/VERSION"
  printf '%s\n' "$build_kind" >"$DEST_DIR/BUILD"
  write_license_bundle "$version_label" "$build_kind" "$qemu_src"
}

# Prints the Cellar keg (<cellar>/<formula>/<version>) of a Homebrew dylib.
homebrew_keg() {
  local real cellar rest
  command -v brew >/dev/null 2>&1 || return 1
  real="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
  cellar="$(cd "$(brew --cellar)" && pwd -P)"
  case "$real" in
    "$cellar"/*) rest="${real#"$cellar"/}" ;;
    *) return 1 ;;
  esac
  printf '%s/%s\n' "$cellar" "$(printf '%s' "$rest" | cut -d/ -f1-2)"
}

# Source URL + SHA-256 of a keg from Homebrew's SBOM (the formula's own entry).
keg_source() {
  local keg=$1 formula=$2
  if [ ! -f "$keg/sbom.spdx.json" ]; then
    echo "- -"
    return 0
  fi
  python3 -I -c '
import json, sys
for package in json.load(open(sys.argv[1])).get("packages", []):
    if package.get("name") == sys.argv[2]:
        sums = [c["checksumValue"] for c in package.get("checksums", []) if c.get("algorithm") == "SHA256"]
        print(package.get("downloadLocation") or "-", sums[0] if sums else "-")
        break
else:
    print("- -")
' "$keg/sbom.spdx.json" "$formula"
}

formula_license() {
  brew info --json=v2 "$1" 2>/dev/null | python3 -I -c '
import json, sys
license = json.load(sys.stdin)["formulae"][0].get("license")
print(license if isinstance(license, str) else json.dumps(license) if license else "UNKNOWN")
' 2>/dev/null || echo UNKNOWN
}

write_license_bundle() {
  local version_label=$1
  local build_kind=$2
  local qemu_src=$3
  local licenses="$DEST_DIR/licenses"
  local sources="$DEST_DIR/SOURCES"
  mkdir -p "$licenses"
  printf '# component\tversion\tlicense\tsource_url\tsha256\tbundled_file\n' >"$sources"
  if [ "$build_kind" = source ]; then
    install -m 644 "$qemu_src/COPYING" "$licenses/qemu-COPYING.GPL-2.0"
    install -m 644 "$qemu_src/COPYING.LIB" "$licenses/qemu-COPYING.LIB.LGPL-2.1"
    {
      printf 'qemu-img %s is part of QEMU and licensed under GPL-2.0-only;\n' "$version_label"
      printf 'parts are LGPL-2.1-or-later (see licenses/). Built from the unmodified\n'
      printf 'source tarball %s\n(sha256 %s).\n' "$QEMU_URL" "$QEMU_SHA256"
      printf 'The complete corresponding source of qemu-img and of the bundled\n'
      printf 'libraries in lib/ is published with each vzctl release as\n'
      printf 'vzctl-<tag>-corresponding-source.tar.gz (see SOURCES).\n\n'
      cat "$qemu_src/COPYING"
    } >"$DEST_DIR/LICENSE"
    printf 'qemu\t%s\tGPL-2.0-only\t%s\t%s\tqemu-img\n' \
      "$version_label" "$QEMU_URL" "$QEMU_SHA256" >>"$sources"
  else
    cat >"$DEST_DIR/LICENSE" <<EOF
qemu-img ($version_label) is part of QEMU and licensed under GPL-2.0-only.
DEVELOPMENT BUNDLE of a prebuilt binary - not for redistribution.
Release packages are built with QEMU_IMG_BUILD=source.
See https://www.qemu.org/ and https://gitlab.com/qemu-project/qemu
EOF
    printf 'qemu\t%s\tGPL-2.0-only\tunknown-prebuilt\t-\tqemu-img\n' "$version_label" >>"$sources"
  fi

  local base origin keg formula version url sha file seen_kegs="|"
  while IFS="$(printf '\t')" read -r base origin; do
    [ -n "$base" ] || continue
    if ! keg="$(homebrew_keg "$origin")"; then
      printf 'unknown\t-\tUNKNOWN\t%s\t-\tlib/%s\n' "$origin" "$base" >>"$sources"
      continue
    fi
    formula="$(basename "$(dirname "$keg")")"
    version="$(basename "$keg")"
    read -r url sha <<<"$(keg_source "$keg" "$formula")"
    printf '%s\t%s\t%s\t%s\t%s\tlib/%s\n' \
      "$formula" "$version" "$(formula_license "$formula")" "$url" "$sha" "$base" >>"$sources"
    if [ -n "${seen_kegs##*|"$formula"|*}" ]; then
      seen_kegs="${seen_kegs}${formula}|"
      for file in "$keg"/COPYING* "$keg"/LICENSE* "$keg"/LICENCE* "$keg"/*GPL*.txt; do
        [ -f "$file" ] || continue
        install -m 644 "$file" "$licenses/$formula-$(basename "$file")"
      done
    fi
  done <"$TMP/dylib-origins"
}

build_from_source() {
  for tool in meson ninja pkg-config; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "source build needs $tool (brew install meson ninja pkg-config glib)" >&2
      return 1
    fi
  done
  if ! pkg-config --exists glib-2.0; then
    echo "source build needs glib-2.0 (brew install glib)" >&2
    return 1
  fi
  local tarball="$TMP/qemu.tar.xz"
  local url="$QEMU_URL"
  if [ -n "${QEMU_TARBALL:-}" ]; then
    echo "using local $QEMU_TARBALL"
    cp "$QEMU_TARBALL" "$tarball"
  else
    echo "downloading $url"
    curl -fsSL "$url" -o "$tarball"
  fi
  local actual
  actual="$(shasum -a 256 "$tarball" | awk '{print $1}')"
  if [ "$actual" != "$QEMU_SHA256" ]; then
    echo "qemu tarball sha256 mismatch: $actual (expected $QEMU_SHA256)" >&2
    return 1
  fi
  # Keep the verified tarball for scripts/corresponding-source.sh (not packaged).
  mkdir -p "$ROOT/daemon/Vendor/sources"
  cp "$tarball" "$ROOT/daemon/Vendor/sources/qemu-${QEMU_VERSION}.tar.xz"
  tar -xJf "$tarball" -C "$TMP"
  local src="$TMP/qemu-${QEMU_VERSION}"
  echo "configuring qemu-img ${QEMU_VERSION}"
  (
    cd "$src"
    # --without-default-features: no auto-detected optional libraries, so the
    # bundle only links glib (+ its deps) and system zlib. Keeps the license
    # surface and the corresponding source small and deterministic.
    ./configure \
      --without-default-features \
      --target-list= \
      --disable-system \
      --disable-user \
      --disable-docs \
      --disable-guest-agent \
      --disable-slirp \
      --disable-capstone \
      --disable-fdt \
      --enable-tools
    ninja -C build qemu-img
  )
  bundle_qemu_img "$src/build/qemu-img" "$QEMU_VERSION" source "$src"
}

find_source_binary() {
  if [ -n "${QEMU_IMG_SRC:-}" ]; then
    if [ ! -x "$QEMU_IMG_SRC" ]; then
      echo "QEMU_IMG_SRC is not executable: $QEMU_IMG_SRC" >&2
      exit 1
    fi
    printf '%s\n' "$QEMU_IMG_SRC"
    return 0
  fi
  if command -v qemu-img >/dev/null 2>&1; then
    command -v qemu-img
    return 0
  fi
  if [ -x "$MULTIPASS_BIN" ]; then
    printf '%s\n' "$MULTIPASS_BIN"
    return 0
  fi
  return 1
}

SOURCE=""
if [ "$QEMU_IMG_BUILD" = auto ]; then
  SOURCE="$(find_source_binary || true)"
fi
if [ -n "$SOURCE" ]; then
  VERSION_LABEL="$("$SOURCE" --version 2>/dev/null | awk 'NR==1 {print $3; exit}')"
  VERSION_LABEL="${VERSION_LABEL:-bundled}"
  echo "bundling $SOURCE ($VERSION_LABEL) - development bundle, not for releases"
  bundle_qemu_img "$SOURCE" "$VERSION_LABEL" prebuilt
else
  echo "building pinned qemu-img ${QEMU_VERSION} from source"
  build_from_source
fi

if [ ! -x "$DEST_DIR/qemu-img" ]; then
  echo "qemu-img missing after vendor" >&2
  exit 1
fi
"$DEST_DIR/qemu-img" --version

echo "installed $DEST_DIR/qemu-img"

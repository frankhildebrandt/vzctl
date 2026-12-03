#!/bin/bash
# Non-installing inspection of the three artefacts from this checkout.
set -euo pipefail
if [[ $# != 1 && ! ( $# == 2 && ${2:-} == --gatekeeper ) ]]; then
    echo "usage: PACKAGE_UI=... $0 dist/<name>.pkg [--gatekeeper]" >&2
    exit 2
fi
export PACKAGE_UI=${PACKAGE_UI:-native}
root=$(cd "$(dirname "$0")/.." && pwd)
pkg=$1
stem=${pkg%.pkg}
name=$(basename "$stem")
app=$("$root/scripts/package-macos.sh" --app-path)
work=$(mktemp -d "${TMPDIR:-/tmp}/vzctl-check-package.XXXXXXXX")
mountpoint="$work/image"
cleanup() {
    local status=$?
    # An empty, unused mountpoint can be removed after a failed attach. A
    # mounted filesystem cannot be rmdir'd, even if it is empty.
    if [[ -d "$mountpoint" ]] && ! rmdir "$mountpoint" 2>/dev/null; then
        hdiutil detach "$mountpoint" >/dev/null || { echo "Could not detach $mountpoint" >&2; exit 1; }
        [[ ! -d "$mountpoint" ]] || rmdir "$mountpoint" || exit 1
    fi
    rm -rf "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
(umask 022 && pkgutil --expand-full "$pkg" "$work/pkg")
payload="$work/pkg/Payload"
(cd "$(dirname "$pkg")" && shasum -a 256 -c "$name.pkg.sha256" "$name.dmg.sha256" "$name.tar.gz.sha256")
hdiutil verify "$stem.dmg" >/dev/null
if [[ -n ${APPLE_INSTALLER_SIGNING_IDENTITY:-} ]]; then
    signature=$(LC_ALL=C pkgutil --check-signature "$pkg")
    printf '%s\n' "$signature"
    grep -Eq '^[[:space:]]*1\. Developer ID Installer:' <<<"$signature" || {
        echo "$pkg lacks a Developer ID Installer signature" >&2
        exit 1
    }
fi
if [[ -n ${APPLE_SIGNING_IDENTITY:-} ]]; then
    codesign --verify --strict "$stem.dmg"
fi
tar -xpzf "$stem.tar.gz" -C "$work"
tar_payload="$work/$name"
share="$payload/usr/local/share/vzctl"
for metadata in "$share/VERSION.json" "$tar_payload/VERSION.json"; do
    mode=$(stat -f '%Lp' "$metadata")
    [[ $mode == 644 ]] || { echo "$metadata: expected mode 644, found $mode" >&2; exit 1; }
done
cmp "$share/VERSION.json" "$tar_payload/VERSION.json"
cmp "$share/THIRD_PARTY_LICENSES" "$tar_payload/THIRD_PARTY_LICENSES"
cmp "$share/THIRD_PARTY_LICENSES" "$payload/Applications/vzctl.app/Contents/Resources/THIRD_PARTY_LICENSES"
if [[ $PACKAGE_UI == native ]]; then
    python3 "$root/scripts/package-metadata.py" --check-native-notices "$root" "$payload/Applications/vzctl.app/Contents/Resources"
fi
diff -qr "$app" "$payload/Applications/vzctl.app"
codesign --verify --deep --strict "$payload/Applications/vzctl.app"
if [[ ${2:-} == --gatekeeper ]]; then
    echo "Assessing $name on macOS with Gatekeeper"
    spctl --assess --type install -vvv "$pkg"
    spctl --assess --type open --context context:primary-signature -vvv "$stem.dmg"
    syspolicy_check distribution "$payload/Applications/vzctl.app"
fi

mkdir "$mountpoint"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" "$stem.dmg" >/dev/null
for entry in vzctl.app "Install vzctl.pkg" LICENSE.txt THIRD_PARTY_LICENSES.txt; do
    [[ -e "$mountpoint/$entry" && ! -L "$mountpoint/$entry" ]] || { echo "Invalid DMG entry: $entry" >&2; exit 1; }
done
[[ -L "$mountpoint/Applications" && $(readlink "$mountpoint/Applications") == /Applications ]]
diff -qr "$app" "$mountpoint/vzctl.app"
codesign --verify --deep --strict "$mountpoint/vzctl.app"
cmp "$root/LICENSE" "$mountpoint/LICENSE.txt"
cmp "$share/THIRD_PARTY_LICENSES" "$mountpoint/THIRD_PARTY_LICENSES.txt"
embedded="$mountpoint/Install vzctl.pkg"
if [[ ${2:-} == --gatekeeper ]]; then
    syspolicy_check distribution "$mountpoint/vzctl.app"
    spctl --assess --type install -vvv "$embedded"
fi
if ! cmp -s "$pkg" "$embedded"; then
    # Stapling the external PKG can change its envelope after the DMG is built.
    # Compare every archived install component, including the BOM and scripts.
    if [[ -n ${APPLE_INSTALLER_SIGNING_IDENTITY:-} ]]; then
        pkgutil --check-signature "$embedded"
    fi
    pkgutil --expand "$pkg" "$work/external"
    pkgutil --expand "$embedded" "$work/embedded"
    diff -qr "$work/external" "$work/embedded"
fi

for binary in vzctl vzctl-mcp vzctl-oidc-simple vz-net vz-edge vz-supervisor vz-helper vz-dns-bind; do
    file="$payload/usr/local/bin/$binary"
    test -x "$file"
    cmp "$file" "$tar_payload/$binary"
    codesign --verify --strict "$file"
done
for vendor in caddy dex qemu-img; do
    dir="$payload/usr/local/libexec/vzctl/$vendor"
    test -x "$dir/$vendor"
    test -s "$dir/LICENSE"
    test -s "$dir/VERSION"
    diff -qr "$dir" "$tar_payload/libexec/$vendor"
done
for hook in preinstall postinstall installer-common.sh; do
    cmp "$root/packaging/macos/$hook" "$work/pkg/Scripts/$hook"
done
cmp "$root/daemon/scripts/stop-vz-helpers.sh" "$work/pkg/Scripts/stop-vz-helpers.sh"
for hook in preinstall postinstall installer-common.sh stop-vz-helpers.sh; do test -x "$work/pkg/Scripts/$hook"; done
python3 - "$share/VERSION.json" "$work/pkg/PackageInfo" "$PACKAGE_UI" "$(git -C "$root" rev-parse HEAD)" <<'PY'
import json, sys, xml.etree.ElementTree as ET
metadata = json.load(open(sys.argv[1]))
receipt = ET.parse(sys.argv[2]).getroot()
assert receipt.get("identifier") == "dev.vzctl.installer"
assert receipt.get("version") == metadata["pkg_version"]
assert receipt.get("install-location") == "/"
assert metadata["package_ui"] == sys.argv[3] and metadata["git_commit"] == sys.argv[4]
print(json.dumps(metadata, indent=2))
PY

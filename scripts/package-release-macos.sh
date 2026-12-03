#!/bin/bash
# Run one release stage for the selected primary UI and its transition packages.
set -euo pipefail
cd "$(dirname "$0")/.."

case "${PACKAGE_UI:-tauri}" in
    tauri) variants=(tauri) ;;
    native) variants=(native tauri-compat) ;;
    *) echo "Unsupported primary release UI: $PACKAGE_UI" >&2; exit 1 ;;
esac

case "${1:-}" in
    build-apps)
        for variant in "${variants[@]}"; do
            export PACKAGE_UI="$variant"
            make package-ui
            app=$(scripts/package-macos.sh --app-path)
            scripts/sign-macos.sh verify "$app"
        done
        ;;
    notarize-apps)
        apps=()
        for variant in "${variants[@]}"; do
            app=$(PACKAGE_UI="$variant" scripts/package-macos.sh --app-path)
            apps+=("$app")
        done
        # A single result covers every submitted and stapled bundle.
        scripts/sign-macos.sh notarize "${apps[@]}"
        ;;
    package)
        for variant in "${variants[@]}"; do
            export PACKAGE_UI="$variant"
            scripts/package-macos.sh
            pkg=$(scripts/package-macos.sh --pkg-path)
            scripts/check-package-macos.sh "$pkg" | tee "dist/check-$variant.log"
        done
        ;;
    *) echo "usage: $0 build-apps|notarize-apps|package" >&2; exit 2 ;;
esac
